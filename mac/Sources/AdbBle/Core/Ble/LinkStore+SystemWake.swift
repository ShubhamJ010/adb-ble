import AppKit
import Foundation

extension LinkStore {
    func handleSystemWake(_ reason: String) {
        // Socket heal is not BLE-gated: it must run even when no live link
        // is wanted, or a vanished `control.sock` stays missing.
        dependencies.ensureControlServer()
        guard wantsLiveLink else { return }
        // Sleep stopped the Mac share; wake restarts it when still wanted
        // (the isGattConnected early return below would otherwise skip it).
        macShare.syncMacShare()
        if isGattConnected {
            cancelReconnect()
            backoffStep = 0
            smartLinkPhase = .connected
            folderSyncSession.triggerDueFolderSyncs(reason: "wake")
            return
        }
        // An in-flight probe owns the retry. Cancelling it here would invalidate
        // its generation and leave the session with no scheduled probe.
        guard !ble.isProbing else { return }
        cancelReconnect()
        backoffStep = 0
        smartLinkPhase = .reconnecting
        appendLog("smart link: \(reason) · quick probe")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.wantsLiveLink else { return }
            if self.isGattConnected {
                self.smartLinkPhase = .connected
                self.nextReconnectAt = nil
                return
            }
            self.beginLinkSession(reason: reason)
        }
    }

    func observeSystemWake() {
        let center = NSWorkspace.shared.notificationCenter
        // A mount across sleep would answer Finder with a dead Wi-Fi route.
        center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.caffeinate.stop(reason: "Mac sleep")
                self?.storage.unmountStorage(notifyPhone: false)
                self?.macShare.stopMacShare()
            }
        }
        center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.caffeinate.stop(reason: "display sleep") }
        }
        center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.caffeinate.stop(reason: "session inactive") }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.caffeinate.stop(reason: "screen locked")
                self?.macShare.setMacShareScreenLocked(true)
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.macShare.setMacShareScreenLocked(false) }
        }
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake("screen wake") }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake("system wake") }
        }
        center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.macShare.setMacShareScreenLocked(false)
                self?.macShare.syncMacShare()
                self?.handleSystemWake("Mac unlock")
                if let self, !self.isInQuietHours {
                    PhoneNotificationBanners.shared.flushQuietQueueIfNeeded(inQuietHours: false)
                }
            }
        }
    }
}
