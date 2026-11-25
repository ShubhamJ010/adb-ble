import AppKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - ADB Commands

    func checkInitialAdbState() async {
        if let first = await adb.getConnectedEndpoints().first {
            self.endpoint = first
            self.isAdbConnected = true
            if let name = await adb.fetchDeviceName(endpoint: first) {
                self.deviceName = name
            }
            appendLog("adb active on \(first.address)")
            refreshDeviceMetrics()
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
                appendLog(output.isEmpty ? "adb connected" : output)
                if let name = await adb.fetchDeviceName(endpoint: endpoint) {
                    self.deviceName = name
                }
                refreshDeviceMetrics()
            } catch {
                isAdbConnected = false
                isAdbConnecting = false
                // Clear stale port so subsequent taps don't hammer a dead ip:port forever.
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
                resetTelemetry()
                appendLog(output.isEmpty ? "adb disconnected" : output)
            } catch {
                isAdbConnected = false
                isAdbConnecting = false
                resetTelemetry()
                errorText = error.localizedDescription
                appendLog("adb error · \(error.localizedDescription)")
            }
        }
    }

    /// Disconnects wireless ADB enhancement while keeping the BLE GATT connection alive.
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

    // MARK: - Device Telemetry

    /// Reads battery, charging state, sound profile and notification count in
    /// one adb shell roundtrip.
    func refreshDeviceMetrics() {
        guard let endpoint, isAdbConnected, !isRefreshingMetrics else { return }
        metricsRequestID += 1
        let requestID = metricsRequestID
        isRefreshingMetrics = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let metrics = await self.adb.fetchDeviceMetrics(endpoint: endpoint)
            guard requestID == self.metricsRequestID else { return }
            self.isRefreshingMetrics = false
            guard let metrics else {
                if self.isAdbConnected {
                    self.appendLog("adb connection lost · falling back to basic link")
                    self.isAdbConnected = false
                    self.resetTelemetry()
                }
                return
            }
            self.batteryPct = min(100, max(0, metrics.batteryPct))
            self.isCharging = metrics.isCharging
            self.ringerMode = metrics.ringerMode
            self.notificationCount = metrics.notificationCount
        }
    }

    /// Clears notifications through the phone's NotificationListenerService,
    /// then reads telemetry again to confirm the result.
    func clearNotifications() {
        guard let endpoint, isAdbConnected, isGattConnected, !isClearingNotifications else { return }
        guard phoneNotifPermGranted else {
            errorText = "Enable Notification Access on the phone to clear notifications"
            appendLog("clear notifications unavailable · notification access is off")
            return
        }

        metricsRequestID += 1
        let requestID = metricsRequestID
        isClearingNotifications = true
        isRefreshingMetrics = true
        errorText = nil
        appendLog("clearing phone notifications…")
        ble.writeNotifCommand(opcode: 0x15)
        Task { @MainActor [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            let metrics = await self.adb.fetchDeviceMetrics(endpoint: endpoint)
            guard requestID == self.metricsRequestID else { return }
            self.isClearingNotifications = false
            self.isRefreshingMetrics = false
            guard let metrics else {
                self.errorText = "Could not verify notification clear"
                self.appendLog("clear notifications failed · telemetry read unavailable")
                return
            }
            self.batteryPct = min(100, max(0, metrics.batteryPct))
            self.isCharging = metrics.isCharging
            self.ringerMode = metrics.ringerMode
            self.notificationCount = metrics.notificationCount
            if metrics.notificationCount == 0 {
                self.appendLog("phone notifications cleared")
            } else {
                self.errorText = "\(metrics.notificationCount) notifications remain"
                self.appendLog("clear notifications incomplete · \(metrics.notificationCount) remain")
            }
        }
    }

    func resetTelemetry() {
        batteryPct = nil
        isCharging = false
        ringerMode = nil
        notificationCount = 0
    }

    /// Repeats `tick` on the main actor every `interval` seconds until the task
    /// is cancelled. Both background pollers below share this shape.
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

    /// Polls telemetry while ADB is connected (the menu bar is the only always
    /// visible surface, so it may not wait for the popover to open).
    func updateMetricsPolling() {
        guard isAdbConnected else {
            metricsPollTask?.cancel()
            metricsPollTask = nil
            return
        }
        guard metricsPollTask == nil else { return }
        metricsPollTask = repeatingTask(every: 90) { [weak self] in
            self?.refreshDeviceMetrics()
        }
    }
}
