import AppKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - ADB Monitoring & Control

    func startAdbTracking() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let initial = await self.adb.getConnectedEndpoints()
            self.handleTrackedAdbDevices(initial)
        }
        adbTrackTask?.cancel()
        adbTrackTask = adb.trackDevices { [weak self] endpoints in
            Task { @MainActor [weak self] in
                self?.handleTrackedAdbDevices(endpoints)
            }
        }
    }

    func handleTrackedAdbDevices(_ endpoints: [Endpoint]) {
        if let active = endpoints.first {
            let changed = !isAdbConnected || endpoint != active
            endpoint = active
            isAdbConnected = true
            isAdbConnecting = false
            isAdbHeldForScreenOn = false
            if changed {
                ble.reportAdbConnectionState(true)
                appendLog("adb active on \(active.address)")
                setup.upgradeLegacyRecordIfNeeded(forSerial: active.address)
            }
        } else if isAdbConnected {
            isAdbConnected = false
            endpoint = adbState.endpoint
            ble.reportAdbConnectionState(false)
            appendLog("adb disconnected")
        }
    }

    func handleAdbState(_ state: AdbState) {
        let wasRefreshing = isAdbRefreshing
        adbRefreshTimeoutWork?.cancel()
        adbRefreshTimeoutWork = nil
        isAdbRefreshing = false
        adbState = state
        if wasRefreshing {
            appendLog("adb: \(state.statusSummary.lowercased())")
        }
        switch state {
        case .active(let ep):
            endpoint = ep
            if autoConnect && !isAdbConnected && !isAdbConnecting {
                adbConnect()
            }
        case .ready(let ip):
            if !isAdbConnected {
                endpoint = ip == "0.0.0.0" ? nil : Endpoint(ip: ip, port: 0)
            }
        case .noWifi:
            if !isAdbConnected {
                endpoint = nil
            }
        default:
            break
        }
    }

    func toggleProbe() {
        isProbing ? cancelProbe() : startProbe()
    }

    func startProbe() {
        guard !isProbing else { return }
        guard bluetoothOK else {
            errorText = "Bluetooth is \(bluetoothText)"
            appendLog("probe blocked · Bluetooth \(bluetoothText)")
            return
        }

        errorText = nil
        endpoint = nil
        rssi = nil
        probeStarted = Date()
        isProbing = true
        appendLog("probe start · \(Int(timeout))s")
        ble.start(timeout: timeout)
    }

    func cancelProbe() {
        guard isProbing else { return }
        ble.stop()
        stopProbing()
        appendLog("probe cancelled")
    }

    func adbConnect(allowRecovery: Bool = true) {
        guard let endpoint else {
            errorText = "No endpoint yet — connect first"
            return
        }
        isAdbConnecting = true
        errorText = nil
        appendLog("adb connect \(endpoint.address)")
        Task { @MainActor in
            do {
                let output = try await adb.connect(to: endpoint)
                isAdbConnected = true
                isAdbConnecting = false
                lastSync = Date()
                ble.reportAdbConnectionState(true)
                appendLog(output.isEmpty ? "adb connected" : output)
            } catch {
                isAdbConnected = false
                isAdbConnecting = false
                self.endpoint = Endpoint(ip: endpoint.ip, port: 0)
                if allowRecovery {
                    if isGattConnected {
                        appendLog("adb endpoint stale · refreshing IP & port from phone…")
                        enableAdb(allowAdbRecovery: false)
                        return
                    } else if !isProbing {
                        appendLog("adb endpoint stale · re-scanning phone…")
                        startProbe()
                        return
                    }
                }
                errorText = error.localizedDescription
                appendLog("adb error · \(error.localizedDescription)")
            }
        }
    }

    func adbDisconnect() {
        isAdbHeldForScreenOn = false
        guard let endpoint else { return }
        appendLog("adb disconnect \(endpoint.address)")
        Task { @MainActor in
            do {
                let output = try await adb.disconnect(endpoint)
                isAdbConnected = false
                isAdbConnecting = false
                ble.reportAdbConnectionState(false)
                appendLog(output.isEmpty ? "adb disconnected" : output)
            } catch {
                isAdbConnected = false
                isAdbConnecting = false
                ble.reportAdbConnectionState(false)
                errorText = error.localizedDescription
                appendLog("adb error · \(error.localizedDescription)")
            }
        }
    }

    func refreshAdb() {
        guard !isAdbRefreshing else { return }
        appendLog("refreshing adb state…")
        isAdbRefreshing = true
        let timeout = DispatchWorkItem { [weak self] in
            self?.isAdbRefreshing = false
            self?.adbRefreshTimeoutWork = nil
        }
        adbRefreshTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
        ble.refreshAdbState()
    }

    /// Retries a screen-off-held ADB connect request once the phone screen wakes.
    func flushHeldAdbConnect() {
        guard isAdbHeldForScreenOn else { return }
        isAdbHeldForScreenOn = false
        guard isGattConnected, !isAdbConnected, !isAdbConnecting else { return }
        appendLog("phone screen on · retrying ADB connect")
        enableAdb()
    }

    func copyAddress() {
        copy(endpoint?.address, label: "address")
    }

    func copyIP() {
        copy(endpoint?.ip, label: "IP")
    }

    func copyPort() {
        copy(endpoint.map { String($0.port) }, label: "port")
    }

    // MARK: - GATT Telemetry

    func applyTelemetry(_ telemetry: DeviceTelemetry) {
        batteryPct = telemetry.batteryPct
        isCharging = telemetry.isCharging
        ringerMode = telemetry.ringerMode
        notificationCount = telemetry.notificationCount
        if let name = telemetry.deviceName, !name.isEmpty {
            deviceName = name
        }
        let versionChanged = telemetry.appVersionCode != nil
            && telemetry.appVersionCode != phoneAppVersionCode
        phoneAppVersionCode = telemetry.appVersionCode
        phoneAppVersionName = telemetry.appVersionName
        phonePermissions = telemetry.permissions
        if versionChanged {
            appendLog(
                "phone app \(telemetry.appVersionName ?? "?") (\(telemetry.appVersionCode ?? 0))"
            )
            maybeAutoUpdatePhoneApp()
        }
        // CB07 is always subscribed, so the gate's hold state is known even
        // when notification forwarding (the other screen-state source) is off.
        if let screenOn = telemetry.isScreenOn {
            updatePhoneScreenState(screenOn)
        }
        if isClearingNotifications && telemetry.notificationCount == 0 {
            isClearingNotifications = false
            appendLog("phone notifications cleared")
        }
    }

    /// Clears notifications through the phone's NotificationListenerService over GATT;
    /// updated count arrives automatically via CB07 telemetry.
    func clearNotifications() {
        guard isGattConnected, !isClearingNotifications else { return }
        guard phoneNotifPermGranted else {
            errorText = "Enable Notification Access on the phone to clear notifications"
            appendLog("clear notifications unavailable · notification access is off")
            return
        }

        isClearingNotifications = true
        errorText = nil
        appendLog("clearing phone notifications…")
        ble.writeNotifCommand(opcode: 0x15)
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, self.isClearingNotifications else { return }
            self.isClearingNotifications = false
            if self.notificationCount == 0 {
                self.appendLog("phone notifications cleared")
            }
        }
    }

    func resetTelemetry() {
        batteryPct = nil
        isCharging = false
        ringerMode = nil
        notificationCount = 0
    }

    /// Single point of dispatch for clipboard and rich link notifications.
    /// Replaces previous notification rather than stacking.
    func notifyClipAlert(_ text: String, source: String) {
        if let url = text.singleLinkURL, isLinkNotifyEnabled {
            let preview = isLinkPreviewsEnabled
                ? LinkPreviewCache.shared.cachedPreview(for: url)
                : nil
            ClipboardNotifier.shared.notifyLink(url: url, preview: preview)
            if isLinkPreviewsEnabled, case nil = preview {
                ensureLinkPreview(for: url) { [weak self] in
                    guard let self,
                          self.isLinkNotifyEnabled,
                          self.isLinkPreviewsEnabled,
                          let preview = LinkPreviewCache.shared.cachedPreview(for: url) else { return }
                    ClipboardNotifier.shared.notifyLink(url: url, preview: preview)
                }
            }
        } else if isClipboardNotifyEnabled {
            ClipboardNotifier.shared.notifyText(title: "From \(source)", body: text)
        }
    }
}
