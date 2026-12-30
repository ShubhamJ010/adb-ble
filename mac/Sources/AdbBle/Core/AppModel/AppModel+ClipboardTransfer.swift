import AppKit
import Foundation
import SwiftUI

extension AppModel {
    var activeClipDeviceID: String {
        if let switching = deviceSwitch.switchingRecord?.identity { return switching }
        if let active = deviceSwitch.activeBlePairedDevice?.identity { return active }
        return "phone"
    }

    // MARK: - Clipboard Commands

    func withClipWatchdog(actionName: String, execute: @escaping (@escaping () -> Void) -> Void) {
        guard !clipboard.isClipOperating else { return }
        clipboard.isClipOperating = true
        device.errorText = nil

        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.clipboard.isClipOperating else { return }
            self.clipboard.isClipOperating = false
            self.clipboard.isRefreshing = false
            self.device.errorText = "\(actionName) timed out"
            self.appendLog("clip error: \(actionName.lowercased()) timed out")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: watchdog)

        execute { [weak self] in
            watchdog.cancel()
            self?.clipboard.isClipOperating = false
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
                        self.link.retryAfterReconnect { [weak self] in
                            self?.pullClipboard(isRetry: true)
                        }
                    } else {
                        self.device.errorText = err.localizedDescription
                        self.appendLog("clip error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    func applyPulledEnvelope(_ envelope: ClipTextEnvelope, isRetry: Bool) {
        let trimmed = envelope.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clipboard.phoneClipboard = ""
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
        if result.record?.origin == ClipOrigin.macPush {
            appendLog("phone clip is from Mac push (skipped)")
            return
        }
        let currentMacClip = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != currentMacClip else {
            appendLog("phone clip already on Mac clipboard (skipped)")
            return
        }
        clipboard.phoneClipboard = trimmed
        copyToMacPasteboard(trimmed)
        device.lastSync = Date()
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
            device.errorText = "Mac clipboard is empty"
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
                    self.device.lastSync = Date()
                    self.appendLog("pushed to phone clipboard ✅")
                case .failure(let err):
                    finish()
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        self.link.retryAfterReconnect { [weak self] in
                            self?.pushClipboardText(text, isRetry: true)
                        }
                    } else {
                        self.device.errorText = err.localizedDescription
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
        guard device.isMirrorLive else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        recordLocalMacText(trimmed)
        clipboard.phoneClipboard = trimmed
        copyToMacPasteboard(trimmed)
        device.lastSync = Date()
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
        clipboard.heldPhoneClip = .text(text)
        appendLog("clip held · phone screen off")
    }

    func holdPhoneImage(_ data: Data, mimeType: String) {
        clipboard.heldPhoneClip = .image(data, mimeType: mimeType)
        appendLog("image held · phone screen off")
    }

    /// Screen state arrives from CB07 telemetry (always) and CB06 (forwarding).
    func updatePhoneScreenState(_ on: Bool) {
        let wasOn = notifications.isPhoneScreenOn
        notifications.isPhoneScreenOn = on
        notifications.phoneScreenStateKnown = true
        setMacSharePhoneScreen(on)
        if on && !wasOn {
            flushHeldPhoneClip()
            flushHeldAdbConnect()
            if device.isMirrorLive && !device.isMirrorPocketed && link.isGattConnected && isMirrorScreenOffEnabled {
                device.onMirrorDisplayPower?(false, 0.25)
            }
        }
    }

    /// Sends the one held clip when the screen wakes, or when the gate is off.
    func flushHeldPhoneClip() {
        guard let held = clipboard.heldPhoneClip else { return }
        // A push already running owns the one-op watchdog; try again just after.
        guard !clipboard.isClipOperating else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                self?.flushHeldPhoneClip()
            }
            return
        }
        clipboard.heldPhoneClip = nil
        switch held {
        case .text(let text):
            appendLog("sending held clip")
            // Mirror live owns text sync natively (ADR-0014).
            if device.isMirrorLive {
                device.onMirrorMacClip?(text)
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
            device.errorText = error.localizedDescription
            appendLog("auto push clip error: \(error.localizedDescription)")
            return
        }
        appendLog("re-connecting to phone…")
        link.retryAfterReconnect { [weak self] in
            guard let self else { return }
            self.ble.writeClip(text) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success:
                    self.device.lastSync = Date()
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
        link.applySmartSyncState()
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
        guard link.bluetoothOK else {
            device.errorText = "Bluetooth is \(link.bluetoothText)"
            return
        }
        guard !clipboard.isClipOperating else { return }

        clipboard.isRefreshing = true
        if !isRetry {
            appendLog(link.isGattConnected ? "refreshing clipboard list…" : "connecting to phone…")
        }
        withClipWatchdog(actionName: "Clipboard refresh") { [weak self] finish in
            guard let self else { finish(); return }
            self.performDeltaRefresh(isRetry: isRetry, replayAfterReset: true) { [weak self] outcome in
                finish()
                guard let self else { return }
                self.clipboard.isRefreshing = false
                switch outcome {
                case .success(let count):
                    self.appendLog(count == 0 ? "phone history is up to date" : "synced \(count) history items")
                case .failure(let err):
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        self.refreshClipboard(isRetry: true)
                    } else {
                        self.device.errorText = err.localizedDescription
                        self.appendLog("refresh error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }
}
