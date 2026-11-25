import AppKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - Enhanced ADB Monitoring & Control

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
            if changed {
                ble.reportAdbConnectionState(true)
                appendLog("enhanced adb active on \(active.address)")
            }
        } else if isAdbConnected {
            isAdbConnected = false
            endpoint = enhancedAdbState.endpoint
            ble.reportAdbConnectionState(false)
            appendLog("enhanced adb disconnected")
        }
    }

    func handleEnhancedAdbState(_ state: EnhancedAdbState) {
        enhancedAdbState = state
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
                appendLog(output.isEmpty ? "enhanced adb connected" : output)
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
        guard let endpoint else { return }
        appendLog("adb disconnect \(endpoint.address)")
        Task { @MainActor in
            do {
                let output = try await adb.disconnect(endpoint)
                isAdbConnected = false
                isAdbConnecting = false
                ble.reportAdbConnectionState(false)
                appendLog(output.isEmpty ? "enhanced adb disconnected" : output)
            } catch {
                isAdbConnected = false
                isAdbConnecting = false
                ble.reportAdbConnectionState(false)
                errorText = error.localizedDescription
                appendLog("adb error · \(error.localizedDescription)")
            }
        }
    }

    /// Disconnects Enhanced ADB while keeping the BLE GATT connection alive.
    func disconnectAdbEnhancement() {
        adbDisconnect()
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

    /// Repeats `tick` on the main actor every `interval` seconds until cancelled.
    func repeatingTask(every interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            while !Task.isCancelled, self != nil {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, self != nil else { return }
                tick()
            }
        }
    }

    /// Polls the Mac pasteboard while “Notify Clipboard Changes” is on.
    /// The phone side arrives through `CB01` notifications instead.
    func updateClipboardWatch() {
        guard isClipboardNotifyEnabled else {
            clipboardWatchTask?.cancel()
            clipboardWatchTask = nil
            return
        }
        lastMacClipboardChange = NSPasteboard.general.changeCount
        guard clipboardWatchTask == nil else { return }
        clipboardWatchTask = repeatingTask(every: 0.8) { [weak self] in
            self?.checkMacClipboardForNotification()
        }
    }

    func checkMacClipboardForNotification() {
        let count = NSPasteboard.general.changeCount
        guard count != lastMacClipboardChange else { return }
        lastMacClipboardChange = count

        guard let text = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else { return }
        // A phone copy already announced itself; don't echo it as a Mac copy.
        guard text != lastNotifiedClip else { return }
        lastNotifiedClip = text

        notifyClipAlert(text, source: "Mac")
    }

    /// Single point of dispatch for clipboard and rich link notifications.
    /// Replaces previous notification rather than stacking.
    func notifyClipAlert(_ text: String, source: String) {
        if let url = text.singleLinkURL, isLinkNotifyEnabled {
            ClipboardNotifier.shared.notifyLink(url: url, source: source)
        } else if isClipboardNotifyEnabled {
            ClipboardNotifier.shared.notifyText(title: "From \(source)", body: text)
        }
    }
}
