import AppKit
import CoreBluetooth
import Foundation
import Observation

/// Menu bar state and commands. All access happens on the main thread:
/// CoreBluetooth callbacks arrive on the main queue, and SwiftUI invokes
/// the views on it.
@Observable
final class AppModel {
    private enum Keys {
        static let autoConnect = "autoConnect"
        static let timeout = "timeout"
    }

    // MARK: - Published state

    private(set) var isProbing = false
    private(set) var probeStarted: Date?
    private(set) var endpoint: Endpoint?
    private(set) var rssi: Int?
    private(set) var lastSync: Date?
    private(set) var errorText: String?
    private(set) var bluetoothState: CBManagerState = .unknown
    private(set) var logs: [LogEntry] = []
    private(set) var launchAtLogin = LaunchAtLogin.isEnabled

    /// Run `adb connect` automatically when the phone replies.
    var autoConnect: Bool {
        didSet { defaults.set(autoConnect, forKey: Keys.autoConnect) }
    }

    /// Seconds to wait for the phone's beacon.
    var timeout: Double {
        didSet { defaults.set(timeout, forKey: Keys.timeout) }
    }

    // MARK: - Dependencies

    private let ble = BleHandshake()
    private let adb: AdbRunning = AdbRunner()
    private let defaults = UserDefaults.standard
    private static let maxLogLines = 20

    init() {
        autoConnect = defaults.bool(forKey: Keys.autoConnect)
        let storedTimeout = defaults.double(forKey: Keys.timeout)
        timeout = storedTimeout > 0 ? storedTimeout : BleProtocol.defaultTimeout

        ble.onEndpoint = { [weak self] endpoint, rssi in
            self?.handleReply(endpoint, rssi: rssi)
        }
        ble.onTimeout = { [weak self] in
            self?.handleTimeout()
        }
        ble.onStateChange = { [weak self] state in
            self?.bluetoothState = state
        }
        ble.prepare()
        appendLog("ready")
    }

    // MARK: - Derived UI state

    var menuIcon: String {
        // `antenna.radiowaves.left.and.right` renders empty in the macOS 27
        // menu bar, so use the compact dot variant for idle and probing.
        endpoint == nil ? "dot.radiowaves.left.and.right" : "checkmark.circle"
    }

    var statusText: String {
        if isProbing { return "Searching for phone…" }
        if let endpoint { return endpoint.address }
        return "No phone yet"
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

    // MARK: - Commands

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

    func adbConnect() {
        guard let endpoint else {
            errorText = "No endpoint yet — connect first"
            return
        }
        appendLog("adb connect \(endpoint.address)")
        Task { @MainActor in
            do {
                let output = try await adb.connect(to: endpoint)
                lastSync = Date()
                appendLog(output.isEmpty ? "adb connected" : output)
            } catch {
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
                appendLog(output.isEmpty ? "adb disconnected" : output)
            } catch {
                errorText = error.localizedDescription
                appendLog("adb error · \(error.localizedDescription)")
            }
        }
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

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            try LaunchAtLogin.set(enabled)
            launchAtLogin = LaunchAtLogin.isEnabled
            appendLog("login item \(launchAtLogin ? "on" : "off")")
        } catch {
            launchAtLogin = LaunchAtLogin.isEnabled
            errorText = "Login item: \(error.localizedDescription)"
            appendLog("login item error · \(error.localizedDescription)")
        }
    }

    func clearLog() {
        logs.removeAll()
    }

    // MARK: - Handshake results

    private func handleReply(_ endpoint: Endpoint, rssi: Int) {
        stopProbing()
        self.rssi = rssi

        guard endpoint.isUsable else {
            errorText = "Phone replied without ADB port — enable wireless debugging"
            appendLog("reply · wireless ADB off (\(rssi) dBm)")
            return
        }

        self.endpoint = endpoint
        lastSync = Date()
        errorText = nil
        appendLog("found \(endpoint.address) · \(rssi) dBm")
        if autoConnect { adbConnect() }
    }

    private func handleTimeout() {
        stopProbing()
        errorText = "Phone did not answer in \(Int(timeout))s"
        appendLog("timeout · no reply")
    }

    private func stopProbing() {
        isProbing = false
        probeStarted = nil
    }

    // MARK: - Helpers

    private func copy(_ text: String?, label: String) {
        guard let text, !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        appendLog("copied \(label)")
    }

    private func appendLog(_ text: String) {
        logs.append(LogEntry(time: Date(), text: text))
        if logs.count > Self.maxLogLines {
            logs.removeFirst(logs.count - Self.maxLogLines)
        }
    }
}
