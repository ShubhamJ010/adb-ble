import AppKit
import CoreBluetooth
import Foundation
import Observation

/// The main application tabs.
enum AppTab: String, CaseIterable, Identifiable {
    case adb = "ADB"
    case clipboard = "Clipboard"
    case settings = "Settings"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .adb: return "bolt.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

/// Menu bar state and commands. All access happens on the main thread:
/// CoreBluetooth callbacks arrive on the main queue, and SwiftUI invokes
/// the views on it.
@Observable
final class AppModel {
    private enum Keys {
        static let autoConnect = "autoConnect"
        static let timeout = "timeout"
    }

    // MARK: - Navigation

    var selectedTab: AppTab = .adb

    // MARK: - Published state: ADB

    private(set) var isProbing = false
    private(set) var probeStarted: Date?
    private(set) var endpoint: Endpoint?
    private(set) var rssi: Int?
    private(set) var lastSync: Date?
    private(set) var errorText: String?
    private(set) var bluetoothState: CBManagerState = .unknown
    private(set) var logs: [LogEntry] = []
    private(set) var launchAtLogin = LaunchAtLogin.isEnabled

    // MARK: - Published state: Clipboard

    private(set) var phoneClipboard: String = ""
    private(set) var clipboardHistory: [String] = []
    private(set) var isClipWatching = false
    private(set) var isClipOperating = false
    private(set) var clipSyncCount = 0
    private(set) var isGattConnected = false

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
    private static let maxLogLines = 25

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
        ble.onPhoneClipReceived = { [weak self] text in
            self?.handlePhoneClipNotify(text)
        }
        ble.onGattStatusChange = { [weak self] connected in
            self?.isGattConnected = connected
        }

        ble.prepare()
        appendLog("ready")
    }

    // MARK: - Derived UI state

    var menuIcon: String {
        if isClipWatching {
            return "arrow.triangle.2.circlepath.circle.fill"
        }
        return endpoint == nil ? "dot.radiowaves.left.and.right" : "checkmark.circle"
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

    // MARK: - ADB Commands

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

    // MARK: - Clipboard Commands

    func pullClipboard() {
        guard !isClipOperating else { return }
        isClipOperating = true
        errorText = nil
        appendLog("pulling phone clipboard…")

        // Safety watchdog: reset UI after 10s if BLE hangs
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.isClipOperating else { return }
            self.isClipOperating = false
            self.errorText = "Clipboard pull timed out"
            self.appendLog("clip error: pull timed out")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: watchdog)

        ble.readLatestClip { [weak self] result in
            guard let self else { return }
            watchdog.cancel()
            self.isClipOperating = false
            switch result {
            case .success(let text):
                if text.isEmpty {
                    self.phoneClipboard = "(Empty on phone)"
                    self.appendLog("phone clipboard is empty")
                } else {
                    self.phoneClipboard = text
                    self.copyToMacPasteboard(text)
                    self.lastSync = Date()
                    let preview = text.count > 25 ? String(text.prefix(25)) + "…" : text
                    self.appendLog("copied from phone: \"\(preview)\"")
                }
            case .failure(let err):
                self.errorText = err.localizedDescription
                self.appendLog("clip error: \(err.localizedDescription)")
            }
        }
    }

    func pushClipboard() {
        guard !isClipOperating else { return }
        guard let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty
        else {
            errorText = "Mac clipboard is empty"
            return
        }

        isClipOperating = true
        errorText = nil
        let preview = text.count > 25 ? String(text.prefix(25)) + "…" : text
        appendLog("pushing clip to phone: \"\(preview)\"")

        // Safety watchdog: reset UI after 10s if BLE hangs
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.isClipOperating else { return }
            self.isClipOperating = false
            self.errorText = "Clipboard push timed out"
            self.appendLog("push clip error: timed out")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: watchdog)

        ble.writeClip(text) { [weak self] result in
            guard let self else { return }
            watchdog.cancel()
            self.isClipOperating = false
            switch result {
            case .success:
                self.lastSync = Date()
                self.appendLog("pushed to phone clipboard ✅")
            case .failure(let err):
                self.errorText = err.localizedDescription
                self.appendLog("push clip error: \(err.localizedDescription)")
            }
        }
    }

    func fetchClipboardHistory() {
        guard !isClipOperating else { return }
        isClipOperating = true
        errorText = nil
        appendLog("fetching phone clipboard history…")

        // Safety watchdog: reset UI after 10s if BLE hangs
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.isClipOperating else { return }
            self.isClipOperating = false
            self.errorText = "History fetch timed out"
            self.appendLog("history error: timed out")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: watchdog)

        ble.readHistory { [weak self] result in
            guard let self else { return }
            watchdog.cancel()
            self.isClipOperating = false
            switch result {
            case .success(let items):
                self.clipboardHistory = items
                self.appendLog(items.isEmpty ? "phone history is empty" : "loaded \(items.count) history items")
            case .failure(let err):
                self.errorText = err.localizedDescription
                self.appendLog("history error: \(err.localizedDescription)")
            }
        }
    }

    func toggleClipWatch() {
        if isClipWatching {
            ble.stopLiveSync()
            isClipWatching = false
            appendLog("live clipboard sync: OFF")
        } else {
            ble.startLiveSync()
            isClipWatching = true
            appendLog("live clipboard sync: ON")
        }
    }

    func copyHistoryItem(_ rawItem: String) {
        var clean = rawItem
        if let dotIndex = rawItem.firstIndex(of: ".") {
            let nextIndex = rawItem.index(after: dotIndex)
            clean = String(rawItem[nextIndex...]).trimmingCharacters(in: .whitespaces)
        }
        copyToMacPasteboard(clean)
        appendLog("copied item to clipboard")
    }

    // MARK: - Settings Commands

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

    // MARK: - Handshake Results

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

    private func handlePhoneClipNotify(_ text: String) {
        guard !text.isEmpty else { return }
        phoneClipboard = text
        copyToMacPasteboard(text)
        clipSyncCount += 1
        lastSync = Date()
        let preview = text.count > 25 ? String(text.prefix(25)) + "…" : text
        appendLog("auto-synced from phone: \"\(preview)\"")
    }

    private func stopProbing() {
        isProbing = false
        probeStarted = nil
    }

    // MARK: - Pasteboard Helpers

    private func copyToMacPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func copy(_ text: String?, label: String) {
        guard let text, !text.isEmpty else { return }
        copyToMacPasteboard(text)
        appendLog("copied \(label)")
    }

    private func appendLog(_ text: String) {
        logs.append(LogEntry(time: Date(), text: text))
        if logs.count > Self.maxLogLines {
            logs.removeFirst(logs.count - Self.maxLogLines)
        }
    }
}
