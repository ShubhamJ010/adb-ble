import AppKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - Clip identity

    /// Paired phone identity used for cursors and remote records.
    var activeClipDeviceID: String {
        if let switching = switchingDeviceRecord?.identity { return switching }
        if let active = activeBlePairedDevice?.identity { return active }
        return "phone"
    }

    // MARK: - Clipboard Commands

    func withClipWatchdog(actionName: String, execute: @escaping (@escaping () -> Void) -> Void) {
        guard !isClipOperating else { return }
        isClipOperating = true
        errorText = nil

        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.isClipOperating else { return }
            self.isClipOperating = false
            self.isRefreshing = false
            self.errorText = "\(actionName) timed out"
            self.appendLog("clip error: \(actionName.lowercased()) timed out")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: watchdog)

        execute { [weak self] in
            watchdog.cancel()
            self?.isClipOperating = false
        }
    }

    func pullClipboard(isRetry: Bool = false) {
        if !isRetry {
            appendLog("pulling phone clipboard…")
        }
        withClipWatchdog(actionName: "Clipboard pull") { [weak self] finish in
            guard let self else { finish(); return }
            self.ble.readLatestClip { [weak self] result in
                guard let self else { finish(); return }
                switch result {
                case .success(let envelope):
                    finish()
                    self.applyPulledEnvelope(envelope, isRetry: isRetry)
                case .failure(let err):
                    finish()
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        self.retryAfterReconnect { [weak self] in
                            self?.pullClipboard(isRetry: true)
                        }
                    } else {
                        self.errorText = err.localizedDescription
                        self.appendLog("clip error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    private func applyPulledEnvelope(_ envelope: ClipTextEnvelope, isRetry: Bool) {
        let trimmed = envelope.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            phoneClipboard = ""
            appendLog("phone clipboard is empty")
            return
        }
        let deviceID = activeClipDeviceID
        let result = clipStore.upsertRemoteQuickText(
            deviceID: deviceID,
            seq: envelope.seq,
            lastCopiedAtMs: envelope.lastCopiedAtMs,
            text: envelope.text
        )
        if result.changed { publishClipboardState() }
        if envelope.seq > 0, clipStore.recordQuickSeq(deviceID: deviceID, seq: envelope.seq) {
            refreshClipHistory()
        }
        if filterMacPushes, result.record?.origin == ClipOrigin.macPush {
            appendLog("phone clip is from Mac push (skipped)")
            return
        }
        let currentMacClip = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != currentMacClip else {
            appendLog("phone clip already on Mac clipboard (skipped)")
            return
        }
        phoneClipboard = trimmed
        copyToMacPasteboard(trimmed)
        lastSync = Date()
        let preview = trimmed.count > 25 ? String(trimmed.prefix(25)) + "…" : trimmed
        appendLog("copied from phone: \"\(preview)\"")
    }

    func pushClipboard(isRetry: Bool = false) {
        if let picked = BleLink.readPasteboardImage(maxBytes: Self.maxImageBytes) {
            pushMacClipImage(picked.data, mimeType: picked.mimeType, ignoreShaMatch: true)
            return
        }

        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            errorText = "Mac clipboard is empty"
            return
        }

        pushClipboardText(text, isRetry: isRetry)
    }

    func pushClipboardText(_ text: String, isRetry: Bool = false) {
        if !isRetry {
            let preview = text.count > 25 ? String(text.prefix(25)) + "…" : text
            appendLog("pushing clip to phone: \"\(preview)\"")
        }

        withClipWatchdog(actionName: "Clipboard push") { [weak self] finish in
            guard let self else { finish(); return }
            self.ble.writeClip(text) { [weak self] result in
                guard let self else { finish(); return }
                switch result {
                case .success:
                    finish()
                    self.lastSync = Date()
                    self.appendLog("pushed to phone clipboard ✅")
                case .failure(let err):
                    finish()
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        self.retryAfterReconnect { [weak self] in
                            self?.pushClipboardText(text, isRetry: true)
                        }
                    } else {
                        self.errorText = err.localizedDescription
                        self.appendLog("push clip error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    /// Native mirror phone -> Mac clip (ADR-0014): same apply as the BLE
    /// notify path, minus the notification — the mirror is on screen. Echoes of
    /// our own Mac -> phone sets are dropped by the session before here.
    func applyMirrorPhoneClipboard(_ text: String) {
        guard isMirrorLive else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recordLocalMacText(trimmed)
        phoneClipboard = trimmed
        copyToMacPasteboard(trimmed)
        lastSync = Date()
        let preview = trimmed.count > 25 ? String(trimmed.prefix(25)) + "…" : trimmed
        appendLog("mirror clipboard from phone: \"\(preview)\"")
    }

    // MARK: - Phone Screen Gate (Mac-side hold)

    /// Gate-aware image send shared by manual push and the pasteboard watcher.
    func pushMacClipImage(_ data: Data, mimeType: String, ignoreShaMatch: Bool) {
        if isPhoneClipHeldNow {
            holdPhoneImage(data, mimeType: mimeType)
            return
        }
        prepareAndPushMacImage(data, mimeType: mimeType, ignoreShaMatch: ignoreShaMatch)
    }

    /// Remembers the newest clip instead of sending it while the phone screen is
    /// off, so nothing crosses the link until the phone can actually paste it.
    func holdPhoneClip(_ text: String) {
        heldPhoneClip = .text(text)
        appendLog("clip held · phone screen off")
    }

    func holdPhoneImage(_ data: Data, mimeType: String) {
        heldPhoneClip = .image(data, mimeType: mimeType)
        appendLog("image held · phone screen off")
    }

    /// Screen state arrives from CB07 telemetry (always) and CB06 (forwarding).
    func updatePhoneScreenState(_ on: Bool) {
        let wasOn = isPhoneScreenOn
        isPhoneScreenOn = on
        phoneScreenStateKnown = true
        setMacSharePhoneScreen(on)
        if on && !wasOn {
            flushHeldPhoneClip()
            flushHeldAdbConnect()
            if isMirrorLive && !isMirrorPocketed && isGattConnected && isMirrorScreenOffEnabled {
                onMirrorDisplayPower?(false, 0.25)
            }
        }
    }

    /// Sends the one held clip when the screen wakes, or when the gate is off.
    func flushHeldPhoneClip() {
        guard let held = heldPhoneClip else { return }
        // A push already running owns the one-op watchdog; try again just after.
        guard !isClipOperating else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.flushHeldPhoneClip()
            }
            return
        }
        heldPhoneClip = nil
        switch held {
        case .text(let text):
            appendLog("sending held clip")
            // Mirror live owns text sync natively (ADR-0014).
            if isMirrorLive {
                onMirrorMacClip?(text)
            } else {
                pushClipboardText(text)
            }
        case .image(let data, let mimeType):
            appendLog("sending held image")
            prepareAndPushMacImage(data, mimeType: mimeType, ignoreShaMatch: true)
        }
    }

    func handleAutoWriteFailed(text: String, error: Error, isRetry: Bool = false) {
        // A retry can land after the screen went off: hold instead of writing.
        if isPhoneClipHeldNow {
            holdPhoneClip(text)
            return
        }
        guard !isRetry else {
            errorText = error.localizedDescription
            appendLog("auto push clip error: \(error.localizedDescription)")
            return
        }
        appendLog("re-connecting to phone…")
        retryAfterReconnect { [weak self] in
            guard let self else { return }
            self.ble.writeClip(text) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    self.lastSync = Date()
                    self.appendLog("pushed to phone clipboard ✅")
                case .failure(let err):
                    self.handleAutoWriteFailed(text: text, error: err, isRetry: true)
                }
            }
        }
    }

    // MARK: - Smart Auto Sync & Clipboard Notifications

    /// Toggles clipboard-change notifications and, when on, brings up the link they
    /// need (the phone only notifies `CB01` while a GATT link exists).
    func setClipboardNotify(_ enabled: Bool) {
        guard enabled != isClipboardNotifyEnabled else { return }
        isClipboardNotifyEnabled = enabled
        if enabled {
            MacNotificationHub.shared.requestAuthorization()
        }
        applySmartSyncState()
        appendLog("clipboard notifications: \(enabled ? "on" : "off")")
    }

    func setSyncClipboardImages(_ enabled: Bool) {
        guard enabled != isSyncClipboardImagesEnabled else { return }
        isSyncClipboardImagesEnabled = enabled
        appendLog("sync clipboard images: \(enabled ? "on" : "off")")
    }

    /// Screen gate for clips pushed from this Mac: while on, the newest clip is
    /// held locally and nothing is written or uploaded until the phone screen is
    /// on. The gate runs entirely on the Mac; the phone just receives the clip.
    func setClipScreenGate(_ enabled: Bool) {
        guard enabled != isClipScreenGateEnabled else { return }
        isClipScreenGateEnabled = enabled
        appendLog("clipboard screen gate: \(enabled ? "on" : "off")")
        // Turning the gate off is also a release: send what was waiting.
        if !enabled {
            flushHeldPhoneClip()
        }
    }

    func setAutoSyncScreenshots(_ enabled: Bool) {
        let effectiveValue = enabled && isSyncClipboardImagesEnabled
        guard effectiveValue != isAutoSyncScreenshotsEnabled else { return }
        isAutoSyncScreenshotsEnabled = effectiveValue
        appendLog("auto-sync phone screenshots: \(effectiveValue ? "on" : "off")")
    }

    /// Pull-to-refresh of the clipboard list (triggered by a two-finger swipe up).
    func refreshClipboard(isRetry: Bool = false) {
        guard bluetoothOK else {
            errorText = "Bluetooth is \(bluetoothText)"
            return
        }
        guard !isClipOperating else { return }

        isRefreshing = true
        if !isRetry {
            appendLog(isGattConnected ? "refreshing clipboard list…" : "connecting to phone…")
        }
        withClipWatchdog(actionName: "Clipboard refresh") { [weak self] finish in
            guard let self else { finish(); return }
            self.performDeltaRefresh(isRetry: isRetry, replayAfterReset: true) { [weak self] outcome in
                finish()
                guard let self else { return }
                self.isRefreshing = false
                switch outcome {
                case .success(let count):
                    self.appendLog(count == 0 ? "phone history is up to date" : "synced \(count) history items")
                case .failure(let err):
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        self.refreshClipboard(isRetry: true)
                    } else {
                        self.errorText = err.localizedDescription
                        self.appendLog("refresh error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    /// Background gap backfill from quick-lane sequences.
    func refreshClipHistory() {
        guard bluetoothOK, !clipDeltaInFlight, !isRefreshing else { return }
        clipThumbFailedShas.removeAll()
        clipDeltaInFlight = true
        performDeltaRefresh(isRetry: false, replayAfterReset: true) { [weak self] outcome in
            guard let self else { return }
            self.clipDeltaInFlight = false
            if case .success(let count) = outcome, count > 0 {
                self.appendLog("backfilled \(count) phone clips")
            }
        }
    }

    enum DeltaRefreshOutcome {
        case success(Int)
        case failure(Error)
    }

    private func performDeltaRefresh(
        isRetry: Bool,
        replayAfterReset: Bool,
        completion: @escaping (DeltaRefreshOutcome) -> Void
    ) {
        let deviceID = activeClipDeviceID
        let cursor = clipStore.cursor(deviceID: deviceID)
        fetchDeltaPage(
            deviceID: deviceID,
            initialCursor: cursor,
            beforeTs: nil,
            beforeSeq: nil,
            seqs: [],
            upserted: 0,
            pageIndex: 0,
            replayAfterReset: replayAfterReset,
            completion: completion
        )
    }

    /// Fetches delta pages oldest-first-by-keyset from a newest-first endpoint:
    /// each full page hands the next request its oldest key as the upper bound.
    private func fetchDeltaPage(
        deviceID: String,
        initialCursor: ClipSyncCursor,
        beforeTs: Int64?,
        beforeSeq: Int64?,
        seqs: [Int64],
        upserted: Int,
        pageIndex: Int,
        replayAfterReset: Bool,
        completion: @escaping (DeltaRefreshOutcome) -> Void
    ) {
        let limit = ClipConstants.defaultPageLimit
        let path = ClipImagePath.path(
            sinceSeq: initialCursor.contiguousSeq,
            sinceTs: initialCursor.lastSyncAtMs,
            limit: limit,
            beforeTs: beforeTs,
            beforeSeq: beforeSeq
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let data = await self.fetchPhoneData(path: path) else {
                completion(.failure(BleError.timeout("reading clipboard history")))
                return
            }
            guard let page = ClipHistoryPage.parse(data) else {
                completion(.failure(BleError.invalidPayload("clip history")))
                return
            }
            if initialCursor.contiguousSeq > 0, page.latestSeq < initialCursor.contiguousSeq {
                _ = self.clipStore.applyDeltaCursor(
                    deviceID: deviceID,
                    seqs: [],
                    latestSeq: page.latestSeq,
                    pageComplete: true,
                    nowMs: Int64(Date().timeIntervalSince1970 * 1000)
                )
                self.publishClipboardState()
                if replayAfterReset {
                    self.performDeltaRefresh(
                        isRetry: true,
                        replayAfterReset: false,
                        completion: completion
                    )
                } else {
                    completion(.success(0))
                }
                return
            }
            let totalUpserted = upserted + self.clipStore.upsertRemoteWireItems(
                deviceID: deviceID,
                items: page.items
            )
            let allSeqs = seqs + page.items.map(\.seq)
            if page.items.count == limit, let last = page.items.last, pageIndex < 15 {
                self.fetchDeltaPage(
                    deviceID: deviceID,
                    initialCursor: initialCursor,
                    beforeTs: last.lastCopiedAtMs,
                    beforeSeq: last.seq,
                    seqs: allSeqs,
                    upserted: totalUpserted,
                    pageIndex: pageIndex + 1,
                    replayAfterReset: replayAfterReset,
                    completion: completion
                )
                return
            }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let applyResult = self.clipStore.applyDeltaCursor(
                deviceID: deviceID,
                seqs: allSeqs,
                latestSeq: page.latestSeq,
                pageComplete: page.items.count < limit,
                nowMs: nowMs
            )
            switch applyResult {
            case .reset:
                self.publishClipboardState()
                if replayAfterReset {
                    self.performDeltaRefresh(
                        isRetry: true,
                        replayAfterReset: false,
                        completion: completion
                    )
                } else {
                    completion(.success(0))
                }
            case .applied:
                self.publishClipboardState()
                completion(.success(totalUpserted))
            }
        }
    }

    // MARK: - Live phone clips & local Mac copies

    /// Live CB01 envelope from Android: upsert the quick text row, track the
    /// cursor gap, and backfill missed rows through the delta page.
    func handlePhoneClipNotify(_ envelope: ClipTextEnvelope) {
        // Mirror live: native scrcpy clipboard is the only phone -> Mac
        // auto-sync path (ADR-0014); CB01 notifies are dropped, not queued.
        guard !isMirrorLive else { return }
        let deviceID = activeClipDeviceID
        let trimmed = envelope.text.trimmingCharacters(in: .whitespacesAndNewlines)
        var record: MacClipRecord?
        var changed = false
        if envelope.seq > 0, !trimmed.isEmpty {
            let result = clipStore.upsertRemoteQuickText(
                deviceID: deviceID,
                seq: envelope.seq,
                lastCopiedAtMs: envelope.lastCopiedAtMs,
                text: envelope.text
            )
            record = result.record
            changed = result.changed
        }
        if envelope.seq > 0 {
            if clipStore.recordQuickSeq(deviceID: deviceID, seq: envelope.seq) {
                refreshClipHistory()
            }
        }
        guard changed, let record else { return }
        publishClipboardState()
        let text = record.trimmedText
        guard !text.isEmpty else { return }
        if record.origin == ClipOrigin.macPush, filterMacPushes {
            return
        }
        let currentMacClip = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != currentMacClip else { return }

        if (isClipboardNotifyEnabled || isLinkNotifyEnabled), text != lastNotifiedClip {
            lastNotifiedClip = text
            notifyClipNotification(text, source: "Android")
        }
        guard isSmartAutoSync else { return }

        copyToMacPasteboard(text)
        clipSyncCount += 1
        lastSync = Date()
        let preview = text.count > 25 ? String(text.prefix(25)) + "…" : text
        appendLog("auto-synced from Android: \"\(preview)\"")
    }

    /// One Mac-local record path shared by pasteboard detection and pushes.
    @discardableResult
    func recordLocalMacText(_ text: String) -> MacClipRecord? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let app = NSWorkspace.shared.frontmostApplication?.localizedName
        guard let record = clipStore.recordLocalText(trimmed, sourceApp: app) else { return nil }
        publishClipboardState()
        prefetchLinkPreviewIfNeeded(for: record.trimmedText)
        return record
    }

    func clearClipHistory() {
        inFlightImageTask?.cancel()
        inFlightImageSha256 = nil
        clipThumbFetchTasks.values.forEach { $0.cancel() }
        clipThumbFetchTasks.removeAll()
        clipThumbPendingShas.removeAll()
        clipThumbFailedShas.removeAll()
        phoneClipboardImageURL = nil
        lastSyncedImageSha256 = nil
        lastNotifiedClip = ""
        clipStore.clearAll()
        publishClipboardState()
        ble.writeNotifCommand(opcode: 0x06, body: ["clearClipHistory": true])
        appendLog("cleared clipboard history")
    }

    func setClipRetentionHours(_ hours: Int) {
        let clamped = MacClipStore.clampRetention(hours)
        guard clamped != clipRetentionHours else { return }
        clipRetentionHours = clamped
        defaults.set(clamped, forKey: Keys.clipRetentionHours)
        clipStore.setRetentionHours(clamped)
        publishClipboardState()
        if isNotifForwardEnabled {
            syncPhoneNotifSettings()
        } else {
            ble.writeNotifCommand(opcode: 0x06, body: ["clipRetentionHours": clamped])
        }
        appendLog("clip retention \(clamped / 24) day(s)")
    }

    // MARK: - Feed state

    /// Records visible in the connected device's clipboard feed.
    var visibleClipRecords: [MacClipRecord] {
        let deviceID = activeClipDeviceID
        return clipRecords.filter { record in
            guard record.sourceDeviceID == deviceID else { return false }
            if filterMacPushes, record.origin == ClipOrigin.macPush { return false }
            return true
        }
    }

    /// Rebuilds derived feed/cache state after store mutations.
    func publishClipboardState() {
        let all = clipStore.allRecords()
        clipRecords = all
        let cachedImages = Dictionary(
            clipFeedImages.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var lookup: [String: MacClipRecord] = [:]
        var images: [ClipFeedImage] = []
        var texts: [String] = []
        var dates: [String: Date] = [:]

        for record in visibleClipRecords {
            if record.isImage {
                guard let sha = record.sha256 ?? record.fileName else { continue }
                let image = makeFeedImage(record, sha: sha, cached: cachedImages[sha])
                images.append(image)
                lookup["image:\(sha)"] = record
            } else {
                let trimmed = record.trimmedText
                guard !trimmed.isEmpty else { continue }
                let display = record.isSensitive ? record.maskedText : trimmed
                lookup["text:\(display)"] = record
                texts.append(trimmed)
                if dates[trimmed] == nil {
                    dates[trimmed] = record.date
                }
            }
        }
        clipRecordLookupByFeedID = lookup
        clipFeedImages = images
        clipboardHistory = texts
        clipTextDates = dates
        clipHistoryStamp = Date()
        phoneClipboard = texts.first ?? ""
    }

    private func makeFeedImage(_ record: MacClipRecord, sha: String, cached: ClipFeedImage?) -> ClipFeedImage {
        let fileURL = resolvedImageURL(for: record, sha: sha)
        let width = record.width > 0 ? record.width : cached?.width
        let height = record.height > 0 ? record.height : cached?.height
        let dimensions: CGSize? = {
            if let width, let height, width > 0, height > 0 {
                return CGSize(width: width, height: height)
            }
            return cached?.dimensions
        }()
        return ClipFeedImage(
            id: sha,
            fileURL: fileURL,
            thumbnail: cached?.thumbnail,
            dimensions: dimensions,
            byteCount: Int(record.byteSize),
            date: record.date,
            displayName: record.displayName,
            mimeType: record.mimeType,
            width: width,
            height: height,
            origin: record.origin,
            recordID: record.id,
            sourceApp: record.sourceApp,
            isSensitive: record.isSensitive,
            isPinned: record.isPinned
        )
    }

    private func resolvedImageURL(for record: MacClipRecord, sha: String) -> URL {
        if let path = record.localImagePath, !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        let ext = Self.imageExtension(mimeType: record.mimeType, fileName: record.fileName)
        return clipStore.imageDirectory.appendingPathComponent("\(sha).\(ext)")
    }

    static func imageExtension(mimeType: String?, fileName: String?) -> String {
        if let mimeType, !mimeType.isEmpty {
            return ImageFormat(mimeType: mimeType).fileExtension
        }
        if let fileName {
            let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
            if ["png", "jpg", "jpeg", "webp"].contains(ext) {
                return ext == "jpeg" ? "jpg" : ext
            }
        }
        return "png"
    }

    /// Resolves a masked sensitive feed label back to its real text.
    func resolveClipText(_ displayText: String) -> String {
        clipRecordLookupByFeedID["text:\(displayText)"]?.textBody ?? displayText
    }

    /// Clipboard list: freshest clip first, de-duplicated.
    var clipboardEntries: [ClipEntry] {
        var seen = Set<String>()
        var texts: [String] = []
        for raw in clipboardHistory {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, seen.insert(text).inserted else { continue }
            texts.append(text)
        }
        return texts.enumerated().map { ClipEntry(id: $0.offset, text: $0.element) }
    }

    /// One chronological feed derived from store-backed records + image cache.
    var clipFeed: [ClipFeedItem] {
        let imagesBySHA = Dictionary(
            clipFeedImages.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var items: [ClipFeedItem] = []
        items.reserveCapacity(visibleClipRecords.count)
        for record in visibleClipRecords {
            if record.isImage {
                guard let sha = record.sha256 ?? record.fileName, let image = imagesBySHA[sha] else { continue }
                items.append(.image(image))
            } else {
                let trimmed = record.trimmedText
                guard !trimmed.isEmpty else { continue }
                let display = record.isSensitive ? record.maskedText : trimmed
                items.append(.clip(display, date: record.date))
            }
        }
        items.sort { lhs, rhs in
            if lhs.date == rhs.date { return lhs.id < rhs.id }
            return lhs.date > rhs.date
        }
        return items
    }

    // MARK: - Pasteboard Helpers

    func copyHistoryItem(_ item: String) {
        let real = resolveClipText(item)
        copyToMacPasteboard(real)
        appendLog("copied item to clipboard")
    }

    func copyToMacPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ble.markLocalPasteboardChange()
    }
}
