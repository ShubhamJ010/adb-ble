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

    func toggleSmartAutoSync() {
        setSmartAutoSync(!isSmartAutoSync)
    }

    // MARK: - Smart Link Management

    /// Two-way sync additionally starts the pasteboard bridge; clip notifications
    /// only need the link and the `CB01` subscription.
    func applySmartSyncState() {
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
            smartLinkPhase = .sleeping
            nextReconnectAt = nil
            reconnectWork = nil
            appendLog("smart link: sleeping · waiting for wake/unlock")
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

    func cancelReconnect() {
        linkGeneration += 1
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
    /// and leaves the phone unreachable until the 5s back-off fires.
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
        if !connected {
            adbRefreshTimeoutWork?.cancel()
            adbRefreshTimeoutWork = nil
            isAdbRefreshing = false
        }
        // Log the transition only once, not on every repeated status callback.
        if connected, !wasConnected, isRefreshing {
            appendLog("link up · reading history…")
        }
        if connected, isSmartAutoSync {
            pullLatestPhoneClipOnReconnect()
        }
        if connected {
            ble.writeClipboardImageSyncEnabled(isSyncClipboardImagesEnabled)
            ble.writeScreenshotSyncEnabled(isAutoSyncScreenshotsEnabled)
            if isAdbConnected {
                ble.reportAdbConnectionState(true)
            }
            if isNotifForwardEnabled {
                syncPhoneNotifSettings()
            }
        } else {
            isPhoneScreenOn = false
            mediaState = nil
            MacNowPlayingBridge.shared.clear()
            resetTelemetry()
            adbState = .unknown
        }
        guard wantsLiveLink else {
            smartLinkPhase = .off
            return
        }
        if connected {
            cancelReconnect()
            backoffStep = 0
            smartLinkPhase = .connected
            nextReconnectAt = nil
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
}
