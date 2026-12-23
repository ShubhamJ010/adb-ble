import AppKit
import Foundation
import SwiftUI

extension AppModel {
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
                case .success(let text):
                    finish()
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        self.phoneClipboard = ""
                        self.appendLog("phone clipboard is empty")
                    } else if self.filterMacPushes && self.isMacPushed(trimmed) {
                        self.appendLog("phone clip is from Mac push (skipped)")
                    } else {
                        self.phoneClipboard = trimmed
                        self.recordHistoryEntry(trimmed)
                        self.copyToMacPasteboard(trimmed)
                        self.lastSync = Date()
                        let preview = trimmed.count > 25 ? String(trimmed.prefix(25)) + "…" : trimmed
                        self.appendLog("copied from phone: \"\(preview)\"")
                    }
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
                    self.recordPushedClip(text)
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
        phoneClipboard = trimmed
        recordHistoryEntry(trimmed)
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
                    self.recordPushedClip(text)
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
            self.ble.readHistory { [weak self] result in
                guard let self else { finish(); return }
                switch result {
                case .success(let items):
                    finish()
                    self.isRefreshing = false
                    let limit = self.clipHistoryLimit
                    self.clipboardHistory = Array(items.prefix(limit))
                    self.clipHistoryStamp = Date()
                    // The phone's newest entry is authoritative: keep the top card
                    // in step with the refreshed list instead of leaving it stale.
                    let visible = self.filterMacPushes ? items.filter { !self.isMacPushed($0) } : items
                    self.phoneClipboard = visible.first ?? ""
                    // History arrives newest-first without timestamps. Anchor the
                    // entries we have not seen live so text and images stay merged.
                    for (index, text) in self.clipboardHistory.enumerated()
                    where self.clipTextDates[text] == nil {
                        self.clipTextDates[text] = self.clipHistoryStamp
                            .addingTimeInterval(-Double(index + 1) * 0.05)
                    }
                    self.trimFeedCaches()
                    let visibleCount = visible.count
                    self.appendLog(visibleCount == 0 ? "phone history is empty" : "loaded \(visibleCount) history items")
                case .failure(let err):
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        finish()
                        self.refreshClipboard(isRetry: true)
                    } else {
                        finish()
                        self.isRefreshing = false
                        self.errorText = err.localizedDescription
                        self.appendLog("refresh error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    func copyHistoryItem(_ item: String) {
        copyToMacPasteboard(item)
        appendLog("copied item to clipboard")
    }

    // MARK: - Feed & Pasteboard Helpers

    /// Clipboard list: freshest Android clip first, then de-duplicated history.
    var clipboardEntries: [ClipEntry] {
        var seen = Set<String>()
        var texts: [String] = []

        let candidates = ([phoneClipboard] + clipboardHistory)
        for raw in candidates {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if filterMacPushes && isMacPushed(text) {
                continue
            }
            guard seen.insert(text).inserted else { continue }
            texts.append(text)
        }

        return texts.enumerated().map { ClipEntry(id: $0.offset, text: $0.element) }
    }

    /// One chronological feed: text, links, and images share the same list and
    /// the same limit. The newest card is always first.
    var clipFeed: [ClipFeedItem] {
        var items: [ClipFeedItem] = []
        items.reserveCapacity(clipboardEntries.count + clipFeedImages.count)

        for (index, entry) in clipboardEntries.enumerated() {
            let date = clipTextDates[entry.text]
                ?? clipHistoryStamp.addingTimeInterval(-Double(index + 1) * 0.05)
            items.append(.clip(entry.text, date: date))
        }
        items.append(contentsOf: clipFeedImages.map(ClipFeedItem.image))

        items.sort { lhs, rhs in
            if lhs.date == rhs.date { return lhs.id < rhs.id }
            return lhs.date > rhs.date
        }
        return Array(items.prefix(clipHistoryLimit))
    }

    // MARK: - Pasteboard Helpers

    func recordHistoryEntry(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var items = clipboardHistory.filter { $0 != trimmed }
        items.insert(trimmed, at: 0)
        clipboardHistory = Array(items.prefix(clipHistoryLimit))
        clipTextDates[trimmed] = Date()
        prefetchLinkPreviewIfNeeded(for: trimmed)
        trimFeedCaches()
    }

    /// Changes the feed size and tells the Android how many clips to keep. The
    /// Android persists the number, so its history survives a disconnected Mac.
    func setClipHistoryLimit(_ value: Int) {
        let clamped = min(50, max(5, value))
        guard clamped != clipHistoryLimit else { return }
        clipHistoryLimit = clamped
        defaults.set(clamped, forKey: Keys.clipHistoryLimit)
        clipboardHistory = Array(clipboardHistory.prefix(clamped))
        trimFeedCaches()
        if isNotifForwardEnabled {
            syncPhoneNotifSettings()
        } else {
            ble.writeNotifCommand(opcode: 0x06, body: ["clipLimit": clamped])
        }
        appendLog("clip history size \(clamped)")
    }

    /// Drops dates and image files that fell out of the feed's window.
    func trimFeedCaches() {
        let keep = Set(clipboardEntries.map(\.text))
        if clipTextDates.count > clipHistoryLimit * 2 {
            clipTextDates = clipTextDates.filter { keep.contains($0.key) }
        }
        guard clipFeedImages.count > clipHistoryLimit else { return }
        let removed = clipFeedImages.suffix(from: clipHistoryLimit)
        clipFeedImages = Array(clipFeedImages.prefix(clipHistoryLimit))
        for image in removed {
            try? FileManager.default.removeItem(at: image.fileURL)
        }
    }

    func copyToMacPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        ble.markLocalPasteboardChange()
    }
}
