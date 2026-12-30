import AppKit
import Foundation
import SwiftUI

extension ClipboardStore {
    func refreshClipHistory() {
        guard link.bluetoothOK, !clipDeltaInFlight, !isRefreshing else { return }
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

    func performDeltaRefresh(
        isRetry: Bool,
        replayAfterReset: Bool,
        completion: @escaping (DeltaRefreshOutcome) -> Void
    ) {
        let deviceID = activeClipDeviceID
        let cursor = clipStore.cursor(deviceID: deviceID)
        fetchDeltaPage(DeltaPageRequest(
            deviceID: deviceID,
            initialCursor: cursor,
            beforeTs: nil,
            beforeSeq: nil,
            seqs: [],
            upserted: 0,
            pageIndex: 0,
            replayAfterReset: replayAfterReset,
            completion: completion
        ))
    }

    struct DeltaPageRequest {
        var deviceID: String
        var initialCursor: ClipSyncCursor
        var beforeTs: Int64?
        var beforeSeq: Int64?
        var seqs: [Int64]
        var upserted: Int
        var pageIndex: Int
        var replayAfterReset: Bool
        var completion: (DeltaRefreshOutcome) -> Void
    }

    /// Fetches delta pages oldest-first-by-keyset from a newest-first endpoint:
    /// each full page hands the next request its oldest key as the upper bound.

    func fetchDeltaPage(_ request: DeltaPageRequest) {
        let deviceID = request.deviceID
        let initialCursor = request.initialCursor
        let limit = ClipConstants.defaultPageLimit
        let path = ClipImagePath.path(
            sinceSeq: initialCursor.contiguousSeq,
            sinceTs: initialCursor.lastSyncAtMs,
            limit: limit,
            beforeTs: request.beforeTs,
            beforeSeq: request.beforeSeq
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let data = await self.fetchPhoneData(path: path) else {
                request.completion(.failure(BleError.timeout("reading clipboard history")))
                return
            }
            guard let page = ClipHistoryPage.parse(data) else {
                request.completion(.failure(BleError.invalidPayload("clip history")))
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
                self.finishDeltaReset(
                    replayAfterReset: request.replayAfterReset, completion: request.completion
                )
                return
            }
            let totalUpserted = request.upserted + self.clipStore.upsertRemoteWireItems(
                deviceID: deviceID,
                items: page.items
            )
            let allSeqs = request.seqs + page.items.map(\.seq)
            if page.items.count == limit, let last = page.items.last, request.pageIndex < 15 {
                var next = request
                next.beforeTs = last.lastCopiedAtMs
                next.beforeSeq = last.seq
                next.seqs = allSeqs
                next.upserted = totalUpserted
                next.pageIndex += 1
                self.fetchDeltaPage(next)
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
                self.finishDeltaReset(
                    replayAfterReset: request.replayAfterReset, completion: request.completion
                )
            case .applied:
                self.publishClipboardState()
                request.completion(.success(totalUpserted))
            }
        }
    }

    private func finishDeltaReset(
        replayAfterReset: Bool,
        completion: @escaping (DeltaRefreshOutcome) -> Void
    ) {
        if replayAfterReset {
            performDeltaRefresh(isRetry: true, replayAfterReset: false, completion: completion)
        } else {
            completion(.success(0))
        }
    }


    // MARK: - Live phone clips & local Mac copies

    /// Live CB01 envelope from Android: upsert the quick text row, track the
    /// cursor gap, and backfill missed rows through the delta page.

    func handlePhoneClipNotify(_ envelope: ClipTextEnvelope) {
        // Mirror live: native scrcpy clipboard is the only phone -> Mac
        // auto-sync path (ADR-0014); CB01 notifies are dropped, not queued.
        guard !device.isMirrorLive else { return }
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
        if record.origin == ClipOrigin.macPush {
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
        device.lastSync = Date()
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
        dependencies?.prefetchLinkPreviewIfNeeded(record.trimmedText)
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
            notifications.syncPhoneNotifSettings()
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
            if record.origin == ClipOrigin.macPush { return false }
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

    func makeFeedImage(_ record: MacClipRecord, sha: String, cached: ClipFeedImage?) -> ClipFeedImage {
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

    func resolvedImageURL(for record: MacClipRecord, sha: String) -> URL {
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

    var activeClipDeviceID: String {
        if let switching = deviceSwitch.switchingRecord?.identity { return switching }
        if let active = deviceSwitch.activeBlePairedDevice?.identity { return active }
        return "phone"
    }

    // MARK: - Clipboard Commands

    func pullLatestPhoneClipOnReconnect() {
        ble.readLatestClip { [weak self] result in
            guard let self, case .success(let envelope) = result else { return }
            let deviceID = self.activeClipDeviceID
            let upsert = self.clipStore.upsertRemoteQuickText(
                deviceID: deviceID,
                seq: envelope.seq,
                lastCopiedAtMs: envelope.lastCopiedAtMs,
                text: envelope.text
            )
            if upsert.changed { self.publishClipboardState() }
            if envelope.seq > 0, self.clipStore.recordQuickSeq(deviceID: deviceID, seq: envelope.seq) {
                self.refreshClipHistory()
            }
            guard upsert.changed, let record = upsert.record else { return }
            let trimmed = record.trimmedText
            guard !trimmed.isEmpty else { return }
            if record.origin == ClipOrigin.macPush { return }

            // Skip echo: phone clip already matches Mac pasteboard
            let currentMacClip = NSPasteboard.general.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != currentMacClip else { return }

            self.copyToMacPasteboard(trimmed)
            self.device.lastSync = Date()
            self.notifyClipNotification(trimmed, source: "Phone")
            let preview = trimmed.count > 25 ? String(trimmed.prefix(25)) + "…" : trimmed
            self.appendLog("synced from phone on wake: \"\(preview)\"")
        }
    }

    var isPhoneClipHeldNow: Bool {
        isClipScreenGateEnabled && !notifications.isPhoneScreenOn
    }
}
