import AppKit
import Foundation

extension AppModel {
    func finishInitialization(startsControlServer: Bool) {
        ble.pairToken = PairToken.bytes
        setup.onAdbUsed = { [weak self] in
            self?.device.hasStartedAdb = true
        }
        setup.onPairTokenWritten = { [weak self] in
            guard let self else { return }
            self.ble.writePairToken()
            if !self.link.isGattConnected && self.link.wantsLiveLink {
                self.link.forceReconnectSmartLink()
            }
        }
        ble.prepare()

        // Restore persistent log history from ~/Library/Logs/AdbBle/app.log
        let historicalLogs = PersistentLogStore.shared.loadRecentEntries(limit: Self.maxLogLines)
        if !historicalLogs.isEmpty {
            self.device.logs = historicalLogs
        }

        refreshMacShareGate()
        appendLog("ready")

        // A hard kill skips the unmount, and the orphaned NetFS mount freezes
        // every app that stats /Volumes until it is detached. One shot, off main.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = StorageMountDoctor.sweepStaleLoopbackMounts()
            guard !outcome.cleared.isEmpty || !outcome.stuck.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                for path in outcome.cleared {
                    self.appendLog("storage: dropped dead mount \(path)")
                }
                for path in outcome.stuck {
                    self.appendLog("storage: dead mount stuck \(path) · reboot clears it")
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Drop the mount while the GATT link can still tell the Android to stop.
            self?.caffeinate.stop(reason: "app quit")
            self?.cancelControlEnsureTimer()
            self?.control.controlServer?.stop()
            self?.media.mediaRemoteSource.stop()
            self?.stream.stopStream(sendCancel: false)
            self?.stopMacShare()
            self?.macShare.macSharePathMonitor.cancel()
            self?.unmountStorage(synchronous: true)
            self?.shutdownAdbForQuit()
        }

        observeSystemWake()
        observeMacSharePath()
        self.clipStore.prune()
        publishClipboardState()
        ble.setPasteboardNotificationEnabled(isClipboardNotifyEnabled)
        link.applySmartSyncState()
        // Throwaway snapshot models must not steal the live app's socket.
        if startsControlServer {
            applyControlServerState()
        }
    }
}
