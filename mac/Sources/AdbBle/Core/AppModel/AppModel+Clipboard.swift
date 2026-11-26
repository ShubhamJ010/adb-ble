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
        if let picked = BleHandshake.readPasteboardImage(maxBytes: Self.maxImageBytes) {
            prepareAndPushMacImage(picked.data, mimeType: picked.mimeType, ignoreShaMatch: true)
            return
        }

        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            errorText = "Mac clipboard is empty"
            return
        }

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
                            self?.pushClipboard(isRetry: true)
                        }
                    } else {
                        self.errorText = err.localizedDescription
                        self.appendLog("push clip error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    func handleAutoWriteFailed(text: String, error: Error, isRetry: Bool = false) {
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

    // MARK: - Smart Auto Sync & Clipboard Alerts

    /// Toggles clipboard-change alerts and, when on, brings up the link they
    /// need (the phone only notifies `CB01` while a GATT link exists).
    func setClipboardNotify(_ enabled: Bool) {
        guard enabled != isClipboardNotifyEnabled else { return }
        isClipboardNotifyEnabled = enabled
        if enabled {
            ClipboardNotifier.shared.requestAuthorization()
        }
        applySmartSyncState()
        appendLog("clipboard notifications: \(enabled ? "on" : "off")")
    }

    func setSyncClipboardImages(_ enabled: Bool) {
        guard enabled != isSyncClipboardImagesEnabled else { return }
        isSyncClipboardImagesEnabled = enabled
        appendLog("sync clipboard images: \(enabled ? "on" : "off")")
    }

    func setAutoSyncScreenshots(_ enabled: Bool) {
        guard enabled != isAutoSyncScreenshotsEnabled else { return }
        isAutoSyncScreenshotsEnabled = enabled
        appendLog("auto-sync phone screenshots: \(enabled ? "on" : "off")")
    }
}
