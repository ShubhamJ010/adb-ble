import AppKit
import CoreBluetooth
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - Smart Clipboard Settings

    func setSmartAutoSync(_ enabled: Bool) {
        guard enabled != isSmartAutoSync else { return }
        isSmartAutoSync = enabled
        appendLog("smart auto sync: \(enabled ? "ON" : "OFF")")
    }

    // MARK: - Smart Link Management

    /// Two-way sync additionally starts the pasteboard bridge; clip notifications
    /// only need the link and the `CB01` subscription.
    func applySmartSyncState() {
        updateActivityAssertion()
        ble.setClipNotifications(isClipboardNotifyEnabled)
        guard wantsLiveLink else {
            ble.stopLiveSync()
            cancelReconnect()
            smartLinkPhase = .off
            nextReconnectAt = nil
            return
        }
        if isSmartAutoSync {
            ble.startLiveSync()
        } else {
            ble.stopLiveSync()
        }
        if isGattConnected {
            smartLinkPhase = .connected
            nextReconnectAt = nil
        } else if reconnectWork == nil, smartLinkPhase != .reconnecting {
            let reason = isSmartAutoSync ? "always-on" : (autoGattConnect ? "auto gatt" : "clip notifications")
            beginLinkSession(reason: reason)
        }
    }

    func beginLinkSession(reason: String) {
        guard wantsLiveLink else { return }
        // Screen wake, system wake, and session active can all fire in one
        // second. The first probe covers all three.
        guard !ble.isProbing else { return }
        cancelReconnect()
        backoffStep = 0
        smartLinkPhase = .reconnecting
        nextReconnectAt = Date()
        guard bluetoothState == .poweredOn else {
            return
        }
        appendLog("smart link: probing (\(reason))")
        probeSmartLink(timeout: max(10, timeout), successLog: "connected")
    }

    /// One probe shared by the initial session and every back-off retry, so the
    /// success/failure handling lives in a single place.
    func probeSmartLink(timeout: TimeInterval, successLog: String) {
        let gen = linkGeneration
        ble.ensureAdaptiveLink(timeout: timeout) { [weak self] ok in
            guard let self, gen == self.linkGeneration else { return }
            guard ok else {
                self.scheduleSmartReconnect()
                return
            }
            self.backoffStep = 0
            self.smartLinkPhase = .connected
            self.nextReconnectAt = nil
            self.appendLog("smart link: \(successLog)")
        }
    }

    func scheduleSmartReconnect() {
        guard wantsLiveLink else {
            smartLinkPhase = .off
            return
        }

        // A failed probe and a link-lost callback can describe the same drop.
        // Keep the retry that is already queued instead of advancing the
        // back-off twice (and possibly skipping the first retry entirely).
        guard reconnectWork == nil else { return }

        guard backoffStep < backoffDelays.count else {
            let wasSleeping = smartLinkPhase == .sleeping
            smartLinkPhase = .sleeping
            if !wasSleeping {
                appendLog("smart link: sleeping · slow probe every \(Int(Self.sleepProbeInterval))s")
            }
            scheduleSlowProbe()
            return
        }

        let delay = backoffDelays[backoffStep]
        backoffStep += 1
        smartLinkPhase = .reconnecting
        nextReconnectAt = Date().addingTimeInterval(delay)
        appendLog("smart link: next probe in \(Int(delay))s")

        let gen = linkGeneration
        reconnectWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.linkGeneration else { return }
            self.reconnectWork = nil
            self.nextReconnectAt = Date()
            self.probeSmartLink(timeout: max(10, self.timeout), successLog: "reconnected")
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Standby never goes fully silent: a slow probe keeps the link reachable
    /// without the 1s→60s back-off churn while the phone is away.
    private func scheduleSlowProbe() {
        guard wantsLiveLink, reconnectWork == nil else { return }
        let delay = Self.sleepProbeInterval
        nextReconnectAt = Date().addingTimeInterval(delay)

        let gen = linkGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, gen == self.linkGeneration else { return }
            self.reconnectWork = nil
            self.nextReconnectAt = Date()
            self.probeSmartLink(timeout: max(10, self.timeout), successLog: "reconnected")
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Holds a user-initiated activity (App Nap off, system sleep still allowed)
    /// while a live link is wanted, so reconnect timers are not throttled.
    func updateActivityAssertion() {
        if wantsLiveLink {
            guard activityToken == nil else { return }
            activityToken = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep],
                reason: "AdbBle live link"
            )
        } else if let token = activityToken {
            ProcessInfo.processInfo.endActivity(token)
            activityToken = nil
        }
    }

    // MARK: - Pending Operation Retry

    /// Parks one operation to replay after the link comes back. Second failure
    /// surfaces the error; nothing is queued silently.
    func retryAfterReconnect(_ action: @escaping () -> Void) {
        guard pendingReconnectRetry == nil else { return }
        pendingReconnectRetry = action
        // Cold-start failures have no drop transition to arm the budget.
        if reconnectRetryBudget == 0 { reconnectRetryBudget = 1 }
    }

    func runPendingReconnectRetry() {
        guard reconnectRetryBudget > 0, let action = pendingReconnectRetry else { return }
        pendingReconnectRetry = nil
        reconnectRetryBudget -= 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { action() }
    }

    func cancelReconnect() {
        linkGeneration += 1
        clearReconnectTimer()
    }

    private func clearReconnectTimer() {
        reconnectWork?.cancel()
        reconnectWork = nil
        nextReconnectAt = nil
    }

    func forceReconnectSmartLink() {
        cancelReconnect()
        errorText = nil
        stopProbing()
        ble.stop()
        smartLinkPhase = .reconnecting
        appendLog("smart link: manual reconnect")
        beginLinkSession(reason: "manual")
    }

    /// Restarts the always-on link when the Mac's radio comes back, and kicks the
    /// first probe once CoreBluetooth is actually ready. Without this a probe at
    /// launch (or after a radio toggle) fails against a half-initialized stack
    /// and leaves the phone unreachable until the 1s back-off fires.
    func handleBluetoothStateChange(_ state: CBManagerState) {
        let wasOn = bluetoothState == .poweredOn
        bluetoothState = state
        guard state == .poweredOn, wantsLiveLink, !isGattConnected else { return }
        // A probe already pending covers the radio finishing its startup; the
        // state delegates start it once both managers report powered on.
        guard !ble.isProbing else { return }
        // CoreBluetooth reports the central and the advertiser separately. A
        // radio transition, a queued retry, or a sleeping link should probe now;
        // a healthy session is left alone.
        guard !wasOn || reconnectWork != nil || smartLinkPhase == .sleeping else { return }
        beginLinkSession(reason: wasOn ? "Bluetooth ready" : "Bluetooth on")
    }

    func handleGattStatus(_ connected: Bool) {
        let wasConnected = isGattConnected
        isGattConnected = connected
        // MediaRemote helper follows the link: start on connect, stop on drop.
        updateMediaRemoteHelper()
        if !connected {
            stopStream(sendCancel: false)
            stopCaffeinate(reason: "BLE disconnected")
            adbRefreshTimeoutWork?.cancel()
            adbRefreshTimeoutWork = nil
            isAdbRefreshing = false
            if wasConnected {
                // One replay per drop, so a parked op cannot loop forever.
                reconnectRetryBudget = 1
            }
        }
        // Log the transition only once, not on every repeated status callback.
        if connected, !wasConnected, isRefreshing {
            appendLog("link up · reading history…")
        }
        if connected, !wasConnected {
            triggerOnConnectFolderSyncs()
        }
        if connected, isSmartAutoSync {
            pullLatestPhoneClipOnReconnect()
        }
        if connected {
            refreshClipHistory()
        }
        // Phone→Mac WebDAV share exists only while this BLE link is live.
        syncMacShare()
        if connected {
            if isMacMediaMirrorEnabled { mediaRemoteSource.refresh() }
            ble.writeClipboardImageSyncEnabled(isSyncClipboardImagesEnabled)
            ble.writeScreenshotSyncEnabled(isAutoSyncScreenshotsEnabled)
            if isAdbConnected {
                ble.reportAdbConnectionState(true)
            }
            if isMirrorLive {
                ble.reportMirrorState(true)
                if isMirrorScreenOffEnabled && !isMirrorPocketed {
                    onMirrorDisplayPower?(false, 0)
                }
            }
            if isNotifForwardEnabled {
                syncPhoneNotifSettings()
            } else {
                // Clip retention shares the config channel; keep it in step
                // even when notification forwarding is off.
                ble.writeNotifCommand(opcode: 0x06, body: [
                    "forwarding": false,
                    "clipRetentionHours": clipRetentionHours,
                    "autoCopySharedImage": isAutoCopySharedImageEnabled,
                ])
            }
            syncInstalledApps()
        } else {
            cancelFolderSyncWakeup()
            if wasConnected && isMirrorLive && isMirrorScreenOffEnabled {
                onMirrorDisplayPower?(true, 0)
            }
            SpotlightAppIndexer.shared.clear()
            installedAppsVersion = nil
            phoneHttpPort = 0
            clearOtherActiveNotifs()
            isPhoneScreenOn = false
            isPhoneLocked = false
            phoneLockStateKnown = false
            setMacSharePhoneScreen(false)
            activeCall = nil
            mediaState = nil
            macMediaState = nil
            macMediaKey = nil
            MacNowPlayingBridge.shared.clear()
            resetTelemetry()
            adbState = .unknown
        }
        guard wantsLiveLink else {
            smartLinkPhase = .off
            return
        }
        if connected {
            clearReconnectTimer()
            backoffStep = 0
            smartLinkPhase = .connected
            if !wasConnected {
                runPendingReconnectRetry()
                if isAutoMountStorageEnabled, !isStorageMounted, !isStorageBusy {
                    mountStorage()
                }
            }
        } else if wasConnected, smartLinkPhase == .connected {
            // The link dropped: start the back-off chain here, because a failed
            // reconnect does not always produce a link-lost callback.
            smartLinkPhase = .reconnecting
            appendLog("smart link: link dropped")
            if reconnectWork == nil {
                scheduleSmartReconnect()
            }
        }
    }

    func handleLinkLost() {
        guard !isGattConnected else { return }
        guard wantsLiveLink else {
            smartLinkPhase = .off
            return
        }
        // The status callback usually schedules the chain first; never let a
        // duplicate drop callback skip a back-off step.
        guard reconnectWork == nil else { return }
        appendLog("smart link: link dropped")
        scheduleSmartReconnect()
    }

    // MARK: - Derived Link State

    var menuIcon: String {
        if !bluetoothOK {
            return "bluetooth.slash"
        }
        if isSmartAutoSync {
            switch smartLinkPhase {
            case .connected:
                return "arrow.triangle.2.circlepath.circle.fill"
            case .reconnecting:
                return "arrow.triangle.2.circlepath"
            case .sleeping, .off:
                return isGattConnected ? "arrow.triangle.2.circlepath.circle.fill" : "antenna.radiowaves.left.and.right.slash"
            }
        }
        return endpoint == nil ? "dot.radiowaves.left.and.right" : "checkmark.circle"
    }

    var statusText: String {
        if isProbing { return "Searching…" }
        if isAdbConnected, let endpoint, endpoint.hasAdb { return endpoint.address }
        if isGattConnected { return "Connected" }
        if let endpoint { return endpoint.hasAdb ? endpoint.address : endpoint.ip }
        return "No Android yet"
    }

    var bluetoothText: String {
        switch bluetoothState {
        case .poweredOn: return "on"
        case .poweredOff: return "off"
        case .unauthorized: return "denied"
        case .unsupported: return "unsupported"
        case .resetting: return "resetting"
        default: return "unknown"
        }
    }

    var bluetoothOK: Bool { bluetoothState == .poweredOn }
}
