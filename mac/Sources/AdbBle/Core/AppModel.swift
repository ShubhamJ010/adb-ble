import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Observation

/// The main application tabs.
enum AppTab: String, CaseIterable, Identifiable {
    case device = "Device"
    case alerts = "Notification"
    case clipboard = "Clip"
    case settings = "Settings"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .device: return "iphone.gen3"
        case .alerts: return "bell.badge.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .settings: return "gearshape.fill"
        }
    }
}

/// One row of the clipboard list. `index` is 1-based; index 1 is the freshest entry.
struct ClipEntry: Identifiable {
    let id: Int
    let text: String

    var index: Int { id + 1 }
}

extension String {
    /// The URL when the whole string is a single-token `http(s)` link — the only
    /// shape the UI treats as a link (openable on the Mac, tappable on the phone).
    var singleLinkURL: URL? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(" "), !trimmed.contains("\n"),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else { return nil }
        return url
    }
}

/// Lifecycle of the always-on BLE link (only meaningful when Smart Always-On is enabled).
enum SmartLinkPhase: Equatable {
    case off
    case connected
    case reconnecting
    case sleeping
}

/// Menu bar state and commands. All access happens on the main thread:
/// CoreBluetooth callbacks arrive on the main queue, and SwiftUI invokes
/// the views on it.
@Observable
final class AppModel {
    private enum Keys {
        static let autoConnect = "autoConnect"
        static let autoGattConnect = "autoGattConnect"
        static let timeout = "timeout"
        static let smartAutoSync = "smartAutoSync"
        /// Older builds stored the always-on toggle separately; kept for migration.
        static let legacySmartAlwaysOn = "smartAlwaysOn"
        static let clipboardNotify = "clipboardNotify"
        static let linkNotify = "linkNotify"
        static let syncClipboardImages = "syncClipboardImages"
        static let autoSyncScreenshots = "autoSyncScreenshots"
        static let filterMacPushes = "filterMacPushes"
        static let pushedClips = "pushedClips"
        static let notifForwardEnabled = "notifForwardEnabled"
        static let screenGateEnabled = "screenGateEnabled"
        static let dndSyncEnabled = "dndSyncEnabled"
        static let quietHoursEnabled = "quietHoursEnabled"
        static let quietStartHour = "quietStartHour"
        static let quietEndHour = "quietEndHour"
        static let appSounds = "appSounds"
        static let notifHistory = "notifHistory"
        static let topAppLimit = "topAppLimit"
    }

    // MARK: - Navigation

    var selectedTab: AppTab = .device {
        didSet {
            if selectedTab == .alerts {
                clearMenuBarAlerts()
            }
        }
    }

    // MARK: - Published state: ADB

    private(set) var isProbing = false
    private(set) var probeStarted: Date?
    private(set) var endpoint: Endpoint?
    private(set) var deviceName: String?
    private(set) var isAdbConnected = false {
        didSet { updateMetricsPolling() }
    }
    private(set) var isAdbConnecting = false
    private(set) var rssi: Int?
    private(set) var lastSync: Date?
    private(set) var errorText: String?
    private(set) var bluetoothState: CBManagerState = .unknown
    private(set) var logs: [LogEntry] = []
    private(set) var launchAtLogin = LaunchAtLogin.isEnabled

    // MARK: - Published state: Clipboard

    private(set) var phoneClipboard: String = ""
    private(set) var clipboardHistory: [String] = []
    private(set) var isClipOperating = false
    private(set) var isRefreshing = false
    private(set) var clipSyncCount = 0
    private(set) var isGattConnected = false

    // MARK: - Published state: Image Clipboard

    private(set) var phoneClipboardImageURL: URL?
    private(set) var phoneClipboardImageThumbnail: NSImage?
    private(set) var phoneClipboardImageDimensions: CGSize?
    private(set) var phoneClipboardImageSize: Int?
    private(set) var phoneClipboardImageDate: Date?
    private(set) var lastSyncedImageSha256: String?
    private static let maxImageBytes = 12 * 1024 * 1024

    /// Smart Auto Sync — seamless two-way clipboard mirroring between Mac and phone
    /// with intelligent standby and automatic handover on sleep and wake.
    /// Off by default: Pull / Push stay manual.
    private(set) var isSmartAutoSync: Bool {
        didSet {
            defaults.set(isSmartAutoSync, forKey: Keys.smartAutoSync)
            applySmartSyncState()
        }
    }

    /// “Notify Clipboard Changes” — a Mac notification every time the clipboard
    /// changes on either side.
    private(set) var isClipboardNotifyEnabled: Bool {
        didSet {
            defaults.set(isClipboardNotifyEnabled, forKey: Keys.clipboardNotify)
            updateClipboardWatch()
        }
    }

    /// “Notify Shared Links” — a rich Mac notification with domain and Open Link action
    /// whenever a link is shared. Defaults to ON.
    private(set) var isLinkNotifyEnabled: Bool {
        didSet {
            defaults.set(isLinkNotifyEnabled, forKey: Keys.linkNotify)
            applySmartSyncState()
        }
    }

    /// “Sync Clipboard Images” — automatically syncs images copied to clipboard between
    /// Mac and phone. Defaults to ON.
    private(set) var isSyncClipboardImagesEnabled: Bool {
        didSet {
            defaults.set(isSyncClipboardImagesEnabled, forKey: Keys.syncClipboardImages)
            ble.syncClipboardImagesEnabled = isSyncClipboardImagesEnabled
            ble.writeClipboardImageSyncEnabled(isSyncClipboardImagesEnabled)
        }
    }

    /// “Auto-Sync Screenshots” — watches phone OEM screenshot folders via MediaStore
    /// and syncs newly captured screenshots without tapping Copy. Off by default.
    private(set) var isAutoSyncScreenshotsEnabled: Bool {
        didSet {
            defaults.set(isAutoSyncScreenshotsEnabled, forKey: Keys.autoSyncScreenshots)
            ble.writeScreenshotSyncEnabled(isAutoSyncScreenshotsEnabled)
        }
    }

    /// The link policy is needed by two-way sync, clip notifications, notif forwarding, and auto GATT connect.
    private var wantsLiveLink: Bool {
        isSmartAutoSync || isClipboardNotifyEnabled || isLinkNotifyEnabled || isNotifForwardEnabled || autoGattConnect
    }

    // MARK: - Published state: Phone Notification Forwarding (CB06)

    private(set) var isNotifForwardEnabled: Bool {
        didSet {
            defaults.set(isNotifForwardEnabled, forKey: Keys.notifForwardEnabled)
            ble.setNotifForwarding(isNotifForwardEnabled)
            applySmartSyncState()
        }
    }

    private(set) var isScreenGateEnabled: Bool {
        didSet {
            defaults.set(isScreenGateEnabled, forKey: Keys.screenGateEnabled)
            syncPhoneNotifSettings()
        }
    }

    private(set) var isDndSyncEnabled: Bool {
        didSet {
            defaults.set(isDndSyncEnabled, forKey: Keys.dndSyncEnabled)
            syncPhoneNotifSettings()
        }
    }

    private(set) var isQuietHoursEnabled: Bool {
        didSet {
            defaults.set(isQuietHoursEnabled, forKey: Keys.quietHoursEnabled)
            if !isInQuietHours {
                NotificationForwarder.shared.flushQuietQueueIfNeeded(inQuietHours: false)
            }
        }
    }

    var quietStartHour: Int {
        didSet { defaults.set(quietStartHour, forKey: Keys.quietStartHour) }
    }

    var quietEndHour: Int {
        didSet { defaults.set(quietEndHour, forKey: Keys.quietEndHour) }
    }

    private(set) var topAppLimit: Int = 5
    private(set) var topApps: [TopAppInfo] = []
    private(set) var notifHistory: [NotifEntry] = []
    private var persistNotifWork: DispatchWorkItem?
    var notifFilterAppHash: UInt16? = nil
    private(set) var isPhoneScreenOn = false
    private(set) var phoneNotifPermGranted = true
    private(set) var phoneUsagePermGranted = true
    private(set) var phoneHttpPort = 0
    private(set) var phoneL2capPsm = 0
    private(set) var phoneDndFilter = 1
    private(set) var activeCall: PhoneCallState?
    private(set) var mediaState: PhoneMediaState?
    /// Incremented when cached app icons finish downloading so SwiftUI re-reads IconCache.
    private(set) var iconCacheEpoch = 0
    /// Temporary menubar badge count; auto-clears after 20s or when opening Alerts tab.
    private(set) var menuBarAlertCount = 0
    private var menuBarAlertTask: Task<Void, Never>?
    private var appSounds: [String: String] = [:]

    // MARK: - Published state: Device telemetry

    /// Battery percentage last read from the phone, `nil` before the first read.
    private(set) var batteryPct: Int?
    /// Whether the phone is charging / plugged in.
    private(set) var isCharging = false
    /// Current sound profile of the phone.
    private(set) var ringerMode: RingerMode?
    /// Number of active notifications on the phone.
    private(set) var notificationCount = 0
    /// A telemetry read is in flight.
    private(set) var isRefreshingMetrics = false
    /// The clear-notifications call is in flight.
    private(set) var isClearingNotifications = false
    /// Background poll so the menu-bar readout can't go stale between opens.
    private var metricsPollTask: Task<Void, Never>?
    private var metricsRequestID = 0
    /// Pasteboard polling for “Notify Clipboard Changes”.
    private var clipboardWatchTask: Task<Void, Never>?
    private var lastMacClipboardChange = NSPasteboard.general.changeCount
    /// Last clip announced (either side), so a phone copy isn't echoed as a Mac one.
    private var lastNotifiedClip: String?

    // MARK: - Smart link state

    private(set) var smartLinkPhase: SmartLinkPhase = .off
    private(set) var nextReconnectAt: Date?

    private var backoffStep = 0
    private let backoffDelays: [TimeInterval] = [5, 30]
    private var reconnectWork: DispatchWorkItem?
    private var linkGeneration = 0

    /// Run `adb connect` automatically when the phone replies.
    var autoConnect: Bool {
        didSet { defaults.set(autoConnect, forKey: Keys.autoConnect) }
    }

    /// Automatically connect to Phone GATT server (CB00) when discovered.
    var autoGattConnect: Bool {
        didSet {
            defaults.set(autoGattConnect, forKey: Keys.autoGattConnect)
            ble.autoGattConnect = autoGattConnect
            applySmartSyncState()
            if autoGattConnect && !isGattConnected {
                connectGatt()
            } else if !wantsLiveLink && isGattConnected {
                ble.disconnectGatt()
            }
            appendLog("auto gatt connect \(autoGattConnect ? "on" : "off")")
        }
    }

    /// Seconds to wait for the phone's beacon.
    var timeout: Double {
        didSet { defaults.set(timeout, forKey: Keys.timeout) }
    }

    /// Exclude clips pushed from Mac from appearing in phone clipboard history and pull.
    /// Defaults to true (defaults-on). Can be changed in Settings or via CLI:
    /// `defaults write in.sj010.adbble.mac filterMacPushes -bool false`
    var filterMacPushes: Bool {
        didSet {
            defaults.set(filterMacPushes, forKey: Keys.filterMacPushes)
            appendLog("filter mac pushes \(filterMacPushes ? "on" : "off")")
        }
    }

    private var pushedClipsList: [String] = []
    private var pushedClips: Set<String> = []

    func recordPushedClip(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pushedClips.insert(trimmed)
        if pushedClipsList.contains(trimmed) {
            pushedClipsList.removeAll { $0 == trimmed }
        }
        pushedClipsList.insert(trimmed, at: 0)
        if pushedClipsList.count > 50 {
            let removed = pushedClipsList.removeLast()
            pushedClips.remove(removed)
        }
        defaults.set(pushedClipsList, forKey: Keys.pushedClips)
    }

    func isMacPushed(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if pushedClips.contains(trimmed) { return true }

        // A push can come back clamped by the phone's byte cap. Only then is a
        // prefix/contains match meaningful, and only for long enough text.
        guard trimmed.hasSuffix("…") || trimmed.hasSuffix("...") else { return false }
        // Strip only the trailing ellipsis, so ellipses inside the clip survive.
        let unclipped = trimmed.hasSuffix("…") ? String(trimmed.dropLast()) : String(trimmed.dropLast(3))
        let clean = unclipped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 20 else { return false }
        return pushedClips.contains { $0.hasPrefix(clean) || $0.contains(clean) }
    }

    // MARK: - Dependencies

    private let ble = BleHandshake()
    private let adb: AdbRunning = AdbRunner()
    private let defaults = UserDefaults.standard
    private static let maxLogLines = 25

    init() {
        defaults.register(defaults: [
            Keys.filterMacPushes: true,
            Keys.linkNotify: true,
            Keys.syncClipboardImages: true,
            Keys.autoGattConnect: true,
            Keys.autoConnect: false
        ])
        autoConnect = defaults.bool(forKey: Keys.autoConnect)
        let storedAutoGatt = defaults.object(forKey: Keys.autoGattConnect) as? Bool ?? true
        autoGattConnect = storedAutoGatt
        let storedTimeout = defaults.double(forKey: Keys.timeout)
        timeout = storedTimeout > 0 ? storedTimeout : BleProtocol.defaultTimeout
        // The old standalone always-on toggle is folded into Smart Auto Sync.
        isSmartAutoSync = defaults.bool(forKey: Keys.smartAutoSync)
            || defaults.bool(forKey: Keys.legacySmartAlwaysOn)
        isClipboardNotifyEnabled = defaults.bool(forKey: Keys.clipboardNotify)
        isLinkNotifyEnabled = defaults.object(forKey: Keys.linkNotify) as? Bool ?? true
        isSyncClipboardImagesEnabled = defaults.object(forKey: Keys.syncClipboardImages) as? Bool ?? true
        isAutoSyncScreenshotsEnabled = defaults.bool(forKey: Keys.autoSyncScreenshots)
        filterMacPushes = defaults.object(forKey: Keys.filterMacPushes) as? Bool ?? true
        isNotifForwardEnabled = defaults.bool(forKey: Keys.notifForwardEnabled)
        isScreenGateEnabled = defaults.object(forKey: Keys.screenGateEnabled) as? Bool ?? true
        isDndSyncEnabled = defaults.object(forKey: Keys.dndSyncEnabled) as? Bool ?? true
        isQuietHoursEnabled = defaults.bool(forKey: Keys.quietHoursEnabled)
        let qs = defaults.object(forKey: Keys.quietStartHour) as? Int
        let qe = defaults.object(forKey: Keys.quietEndHour) as? Int
        quietStartHour = qs ?? 22
        quietEndHour = qe ?? 7
        let storedLimit = defaults.object(forKey: Keys.topAppLimit) as? Int
        topAppLimit = min(12, max(1, storedLimit ?? 5))
        appSounds = (defaults.dictionary(forKey: Keys.appSounds) as? [String: String]) ?? [:]
        if let histData = defaults.data(forKey: Keys.notifHistory),
           let decoded = try? JSONDecoder().decode([NotifEntry].self, from: histData) {
            notifHistory = decoded
        }

        pushedClipsList = defaults.stringArray(forKey: Keys.pushedClips) ?? []
        pushedClips = Set(pushedClipsList)

        ble.autoGattConnect = storedAutoGatt
        ble.syncClipboardImagesEnabled = isSyncClipboardImagesEnabled
        ble.setNotifForwarding(isNotifForwardEnabled)

        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let val = self.defaults.object(forKey: Keys.filterMacPushes) as? Bool ?? true
            if val != self.filterMacPushes {
                self.filterMacPushes = val
            }
        }

        ble.onEndpoint = { [weak self] endpoint, rssi, name in
            self?.handleReply(endpoint, rssi: rssi, name: name)
        }
        ble.onTimeout = { [weak self] in
            self?.handleTimeout()
        }
        ble.onStateChange = { [weak self] state in
            self?.handleBluetoothStateChange(state)
        }
        ble.onPhoneClipReceived = { [weak self] text in
            self?.handlePhoneClipNotify(text)
        }
        ble.onPhoneImageAvailable = { [weak self] port, size, sha256 in
            self?.handlePhoneImageAvailable(port: port, size: size, sha256: sha256)
        }
        ble.onMacImageDetected = { [weak self] rawData, mimeType in
            self?.handleMacImageDetected(rawData, mimeType: mimeType)
        }
        ble.onClipPushed = { [weak self] text in
            self?.recordPushedClip(text)
        }
        ble.onGattStatusChange = { [weak self] connected in
            self?.handleGattStatus(connected)
        }
        ble.onLinkLost = { [weak self] in
            self?.handleLinkLost()
        }
        ble.onNotifConfigReceived = { [weak self] dict in
            self?.handleNotifConfig(dict)
        }
        ble.onPhoneNotifReceived = { [weak self] dict in
            self?.handlePhoneNotif(dict)
        }
        ble.onPhoneNotifBatchReceived = { [weak self] arr in
            for item in arr { self?.handlePhoneNotif(item) }
        }
        ble.onPhoneNotifDelta = { [weak self] dict in
            self?.handlePhoneNotifDelta(dict)
        }
        ble.onPhoneNotifRemoved = { [weak self] nk in
            self?.handlePhoneNotifRemoved(nk)
        }
        ble.onPhoneCallState = { [weak self] dict in
            self?.handlePhoneCallState(dict)
        }
        ble.onPhoneMediaState = { [weak self] dict in
            self?.handlePhoneMediaState(dict)
        }
        ble.onPhoneScreenState = { [weak self] on in
            self?.isPhoneScreenOn = on
        }
        ble.onPhoneBatteryAlert = { [weak self] pct, charging in
            guard let self, self.isNotifForwardEnabled, !charging else { return }
            NotificationForwarder.shared.showLowBatteryAlert(pct: pct)
            self.appendLog("phone battery low: \(pct)%")
        }

        NotificationForwarder.shared.onReplyAction = { [weak self] nk, text in
            self?.replyToNotif(notifKey: nk, text: text)
        }
        NotificationForwarder.shared.onMarkReadAction = { [weak self] nk in
            self?.markNotifRead(notifKey: nk)
        }
        NotificationForwarder.shared.onDismissAction = { [weak self] nk in
            self?.dismissNotif(notifKey: nk)
        }
        NotificationForwarder.shared.onCallAction = { [weak self] action in
            self?.respondToCall(action)
        }

        ble.prepare()

        // Restore persistent log history from ~/Library/Logs/AdbBle/app.log
        let historicalLogs = PersistentLogStore.shared.loadRecentEntries(limit: Self.maxLogLines)
        if !historicalLogs.isEmpty {
            self.logs = historicalLogs
        }

        appendLog("ready")

        observeSystemWake()
        updateClipboardWatch()
        applySmartSyncState()

        if !CommandLine.arguments.contains("--snapshot") {
            Task { @MainActor [weak self] in
                await self?.checkInitialAdbState()
            }
        }
    }

    // MARK: - Derived UI state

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
        if isAdbConnected, let endpoint { return endpoint.address }
        if isGattConnected { return "Connected" }
        if let endpoint { return endpoint.hasAdb ? endpoint.address : endpoint.ip }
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

    /// Clipboard list: freshest phone clip first, then de-duplicated history.
    var clipboardEntries: [ClipEntry] {
        var seen = Set<String>()
        var texts: [String] = []

        let candidates = ([phoneClipboard] + clipboardHistory)
        for raw in candidates {
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            if filterMacPushes && isMacPushed(text) {
                continue
            }
            guard seen.insert(text).inserted else { continue }
            texts.append(text)
        }

        return texts.enumerated().map { ClipEntry(id: $0.offset, text: $0.element) }
    }

    var smartLinkText: String {
        guard isSmartAutoSync else { return "Off" }
        switch smartLinkPhase {
        case .connected:
            return "Live Sync"
        case .reconnecting:
            if let next = nextReconnectAt {
                let secs = Int(next.timeIntervalSinceNow.rounded())
                return secs > 0 ? "Connecting in \(secs)s…" : "Connecting…"
            }
            return "Connecting…"
        case .sleeping:
            return "Standby"
        case .off:
            return "Off"
        }
    }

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

    private func resetTelemetry() {
        batteryPct = nil
        isCharging = false
        ringerMode = nil
        notificationCount = 0
    }

    /// Repeats `tick` on the main actor every `interval` seconds until the task
    /// is cancelled. Both background pollers below share this shape.
    private func repeatingTask(every interval: TimeInterval, _ tick: @escaping @MainActor () -> Void) -> Task<Void, Never> {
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
    private func updateClipboardWatch() {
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

    private func checkMacClipboardForNotification() {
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
    private func notifyClipAlert(_ text: String, source: String) {
        if let url = text.singleLinkURL, isLinkNotifyEnabled {
            ClipboardNotifier.shared.notifyLink(url: url, source: source)
        } else if isClipboardNotifyEnabled {
            ClipboardNotifier.shared.notifyText(title: "From \(source)", body: text)
        }
    }

    /// Polls telemetry while ADB is connected (the menu bar is the only always
    /// visible surface, so it may not wait for the popover to open).
    private func updateMetricsPolling() {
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

    // MARK: - Clipboard Commands

    private func withClipWatchdog(actionName: String, execute: @escaping (@escaping () -> Void) -> Void) {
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
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        finish()
                        self.pullClipboard(isRetry: true)
                    } else {
                        finish()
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
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        finish()
                        self.pushClipboard(isRetry: true)
                    } else {
                        finish()
                        self.errorText = err.localizedDescription
                        self.appendLog("push clip error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    // MARK: - Image Synchronization & Management

    func handlePhoneImageAvailable(port: Int, size: Int, sha256: String) {
        guard isSyncClipboardImagesEnabled || isAutoSyncScreenshotsEnabled else { return }
        guard size > 0, size <= Self.maxImageBytes else {
            appendLog("skipped oversized image (\(size / 1024) KB)")
            return
        }
        guard sha256 != lastSyncedImageSha256 else { return }
        guard let endpoint = self.endpoint, endpoint.isDiscovered else { return }
        appendLog("downloading image from phone (\(size / 1024) KB)…")

        let urlStr = "http://\(endpoint.ip):\(port)/clip/image"
        guard let url = URL(string: urlStr) else { return }

        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        PhoneHttp.authorize(&request)

        URLSession.shared.downloadTask(with: request) { [weak self] downloadedURL, _, error in
            guard let self else { return }
            if let downloadedURL {
                let mime = Self.detectImageMime(at: downloadedURL)
                let stagedURL = Self.persistTempImageFile(from: downloadedURL, mimeType: mime)
                DispatchQueue.main.async {
                    if let stagedURL {
                        self.lastSyncedImageSha256 = sha256
                        self.applyDownloadedImageFile(stagedURL, wireSha256: sha256, mimeType: mime)
                    } else {
                        self.appendLog("image download failed: empty payload")
                    }
                }
            } else if let error = error {
                DispatchQueue.main.async {
                    if self.isAdbConnected {
                        self.appendLog("direct Wi-Fi failed, trying ADB forward fallback…")
                        self.downloadImageViaAdbForward(phonePort: port, sha256: sha256)
                    } else {
                        self.appendLog("image download failed: \(error.localizedDescription)")
                    }
                }
            }
        }.resume()
    }

    private func downloadImageViaAdbForward(phonePort: Int, sha256: String) {
        Task {
            guard let endpoint else { return }
            do {
                _ = try await adb.forward(localPort: 41931, remotePort: phonePort, endpoint: endpoint)
                let localUrl = URL(string: "http://127.0.0.1:41931/clip/image")!
                var request = URLRequest(url: localUrl)
                PhoneHttp.authorize(&request)
                let (downloadedURL, _) = try await URLSession.shared.download(for: request)
                let mime = Self.detectImageMime(at: downloadedURL)
                let stagedURL = Self.persistTempImageFile(from: downloadedURL, mimeType: mime)
                await MainActor.run {
                    if let stagedURL {
                        self.lastSyncedImageSha256 = sha256
                        self.applyDownloadedImageFile(stagedURL, wireSha256: sha256, mimeType: mime)
                    }
                }
            } catch {
                await MainActor.run {
                    self.appendLog("ADB image forward failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func applyDownloadedImageFile(_ fileURL: URL, wireSha256: String, mimeType: String) {
        if let oldURL = phoneClipboardImageURL, oldURL != fileURL {
            try? FileManager.default.removeItem(at: oldURL)
        }

        let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        phoneClipboardImageURL = fileURL
        phoneClipboardImageSize = fileSize
        phoneClipboardImageDate = Date()

        // Generate thumbnail + read pixel dimensions & original bytes off main thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var thumb: NSImage?
            var fullDims: CGSize?
            if let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) {
                if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                   let w = props[kCGImagePropertyPixelWidth] as? CGFloat,
                   let h = props[kCGImagePropertyPixelHeight] as? CGFloat {
                    fullDims = CGSize(width: w, height: h)
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 160
                ]
                if let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    let size = NSSize(width: cgThumb.width, height: cgThumb.height)
                    thumb = NSImage(cgImage: cgThumb, size: size)
                    if fullDims == nil {
                        fullDims = CGSize(width: cgThumb.width, height: cgThumb.height)
                    }
                }
            }
            let pbData = try? Data(contentsOf: fileURL)

            DispatchQueue.main.async {
                guard let self, self.phoneClipboardImageURL == fileURL else { return }
                self.phoneClipboardImageThumbnail = thumb
                self.phoneClipboardImageDimensions = fullDims

                if let pbData, !pbData.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setData(pbData, forType: Self.pasteboardType(for: mimeType))
                    self.lastMacClipboardChange = NSPasteboard.general.changeCount
                    self.ble.markLocalPasteboardChange()
                }
                // Keep exact wire hash so identical phone notifications remain deduplicated.
                self.lastSyncedImageSha256 = wireSha256
                self.lastSync = Date()
                self.appendLog("copied image from phone (\(fileSize / 1024) KB) ✅")

                ClipboardNotifier.shared.notifyImage(tempFileURL: fileURL, source: self.deviceName ?? "Phone", sizeBytes: fileSize)
            }
        }
    }

    func copySyncedImageToPasteboard() {
        guard let url = phoneClipboardImageURL,
              let data = try? Data(contentsOf: url) else { return }
        let mime = Self.detectImageMime(at: url)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: Self.pasteboardType(for: mime))
        lastMacClipboardChange = NSPasteboard.general.changeCount
        ble.markLocalPasteboardChange()
        NSSound(named: "Tink")?.play()
    }

    func saveImageToDownloads() {
        guard let url = phoneClipboardImageURL, FileManager.default.fileExists(atPath: url.path) else {
            errorText = "No image to save"
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let ext = url.pathExtension.isEmpty ? "png" : url.pathExtension
        let filename = "SyncedImage_\(formatter.string(from: Date())).\(ext)"
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first!
        let dest = downloads.appendingPathComponent(filename)
        do {
            try FileManager.default.copyItem(at: url, to: dest)
            appendLog("saved image to Downloads: \(filename) ⬇️")
            NSSound(named: "Glass")?.play()
        } catch {
            appendLog("failed saving image to Downloads: \(error.localizedDescription)")
        }
    }

    func openImageInPreview() {
        guard let url = phoneClipboardImageURL, FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.open(url)
    }

    func handleMacImageDetected(_ rawData: Data, mimeType: String) {
        guard isSyncClipboardImagesEnabled else { return }
        prepareAndPushMacImage(rawData, mimeType: mimeType, ignoreShaMatch: false)
    }

    private func prepareAndPushMacImage(_ rawData: Data, mimeType: String, ignoreShaMatch: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outData: Data
            let outMime: String
            if mimeType == "image/tiff" {
                outData = Self.convertToPNG(rawData) ?? rawData
                outMime = "image/png"
            } else {
                outData = rawData
                outMime = mimeType
            }
            guard !outData.isEmpty, outData.count <= Self.maxImageBytes else {
                DispatchQueue.main.async {
                    self?.appendLog("skipped oversized image (\(outData.count / 1024) KB)")
                }
                return
            }
            let sha256 = Self.sha256Hex(outData)
            DispatchQueue.main.async {
                guard let self else { return }
                if !ignoreShaMatch && sha256 == self.lastSyncedImageSha256 { return }
                self.lastSyncedImageSha256 = sha256
                self.appendLog("pushing image to phone (\(outData.count / 1024) KB)…")
                self.pushImageToPhone(outData, mimeType: outMime, sha256: sha256)
            }
        }
    }

    func pushImageToPhone(_ imageData: Data, mimeType: String = "image/png", sha256: String) {
        ble.requestImagePushPort { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let port):
                guard let endpoint = self.endpoint, endpoint.isDiscovered else { return }
                self.uploadImageToPhone(imageData, mimeType: mimeType, ip: endpoint.ip, port: port, sha256: sha256)
            case .failure(let err):
                self.appendLog("failed getting image push port: \(err.localizedDescription)")
            }
        }
    }

    private func uploadImageToPhone(_ imageData: Data, mimeType: String, ip: String, port: Int, sha256: String) {
        let urlStr = "http://\(ip):\(port)/clip/image"
        guard let url = URL(string: urlStr) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")
        request.setValue(sha256, forHTTPHeaderField: "X-SHA256")
        request.timeoutInterval = 8
        PhoneHttp.authorize(&request)

        URLSession.shared.uploadTask(with: request, from: imageData) { [weak self] _, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let httpRes = response as? HTTPURLResponse, (200...299).contains(httpRes.statusCode) {
                    self.lastSyncedImageSha256 = sha256
                    self.lastSync = Date()
                    self.appendLog("pushed image to phone (\(imageData.count / 1024) KB) ✅")
                } else if let error = error {
                    let nsErr = error as NSError
                    if nsErr.domain == NSURLErrorDomain,
                       nsErr.code == NSURLErrorTimedOut || nsErr.code == NSURLErrorCannotConnectToHost
                    {
                        self.appendLog("failed uploading image: phone (\(ip)) unreachable on Wi-Fi")
                    } else {
                        self.appendLog("failed uploading image: \(error.localizedDescription)")
                    }
                }
            }
        }.resume()
    }

    private static func persistTempImageFile(from downloadedURL: URL, mimeType: String) -> URL? {
        let fileSize = (try? downloadedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard fileSize > 0 else { return nil }
        let ext = mimeType == "image/jpeg" ? "jpg" : (mimeType == "image/webp" ? "webp" : "png")
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("synced_clip_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6)).\(ext)")
        do {
            try FileManager.default.moveItem(at: downloadedURL, to: dest)
            return dest
        } catch {
            return nil
        }
    }

    private static func detectImageMime(at url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "image/png" }
        defer { try? handle.close() }
        let header = (try? handle.read(upToCount: 12)) ?? Data()
        if header.count >= 3 && header[0] == 0xFF && header[1] == 0xD8 && header[2] == 0xFF {
            return "image/jpeg"
        }
        if header.count >= 12,
           let riff = String(data: header.prefix(4), encoding: .ascii), riff == "RIFF",
           let webp = String(data: header.suffix(4), encoding: .ascii), webp == "WEBP" {
            return "image/webp"
        }
        return "image/png"
    }

    private static func pasteboardType(for mimeType: String) -> NSPasteboard.PasteboardType {
        switch mimeType {
        case "image/jpeg": return NSPasteboard.PasteboardType("public.jpeg")
        case "image/webp": return NSPasteboard.PasteboardType("org.webmproject.webp")
        default: return .png
        }
    }

    private static func convertToPNG(_ data: Data) -> Data? {
        if let rep = NSBitmapImageRep(data: data) {
            return rep.representation(using: .png, properties: [:])
        }
        return nil
    }

    private static func sha256Hex(_ data: Data) -> String {
        let hash = SHA256.hash(data: data)
        return hash.map { String(format: "%02x", $0) }.joined()
    }

    /// Pull-to-refresh of the clipboard list (triggered by a two-finger swipe up).
    func refreshClipboard(isRetry: Bool = false) {
        guard bluetoothOK else {
            errorText = "Bluetooth is \(bluetoothText)"
            return
        }
        guard !isClipOperating else { return }

        isRefreshing = true
        if !isRetry {
            appendLog(isGattConnected ? "refreshing clipboard list…" : "connecting to phone…")
        }
        withClipWatchdog(actionName: "Clipboard refresh") { [weak self] finish in
            guard let self else { finish(); return }
            self.ble.readHistory { [weak self] result in
                guard let self else { finish(); return }
                switch result {
                case .success(let items):
                    finish()
                    self.isRefreshing = false
                    self.clipboardHistory = items
                    // The phone's newest entry is authoritative: keep the top card
                    // in step with the refreshed list instead of leaving it stale.
                    let visible = self.filterMacPushes ? items.filter { !self.isMacPushed($0) } : items
                    self.phoneClipboard = visible.first ?? ""
                    let visibleCount = visible.count
                    self.appendLog(visibleCount == 0 ? "phone history is empty" : "loaded \(visibleCount) history items")
                case .failure(let err):
                    if !isRetry {
                        self.appendLog("re-connecting to phone…")
                        finish()
                        self.refreshClipboard(isRetry: true)
                    } else {
                        finish()
                        self.isRefreshing = false
                        self.errorText = err.localizedDescription
                        self.appendLog("refresh error: \(err.localizedDescription)")
                    }
                }
            }
        }
    }

    func copyHistoryItem(_ item: String) {
        copyToMacPasteboard(item)
        appendLog("copied item to clipboard")
    }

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
    private func applySmartSyncState() {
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

    private func beginLinkSession(reason: String) {
        guard wantsLiveLink else { return }
        cancelReconnect()
        backoffStep = 0
        smartLinkPhase = .reconnecting
        nextReconnectAt = Date()
        appendLog("smart link: probing (\(reason))")
        probeSmartLink(timeout: max(4, timeout), successLog: "connected")
    }

    /// One probe shared by the initial session and every back-off retry, so the
    /// success/failure handling lives in a single place.
    private func probeSmartLink(timeout: TimeInterval, successLog: String) {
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

    private func scheduleSmartReconnect() {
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
            self.probeSmartLink(timeout: 4, successLog: "reconnected")
        }
        reconnectWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelReconnect() {
        linkGeneration += 1
        reconnectWork?.cancel()
        reconnectWork = nil
        nextReconnectAt = nil
    }

    func forceReconnectSmartLink() {
        cancelReconnect()
        smartLinkPhase = .reconnecting
        appendLog("smart link: manual reconnect")
        beginLinkSession(reason: "manual")
    }

    /// Restarts the always-on link when the Mac's radio comes back, and kicks the
    /// first probe once CoreBluetooth is actually ready. Without this a probe at
    /// launch (or after a radio toggle) fails against a half-initialized stack
    /// and leaves the phone unreachable until the 5s back-off fires.
    private func handleBluetoothStateChange(_ state: CBManagerState) {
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

    private func handleGattStatus(_ connected: Bool) {
        let wasConnected = isGattConnected
        isGattConnected = connected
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
            if isNotifForwardEnabled {
                syncPhoneNotifSettings()
            }
        } else {
            isPhoneScreenOn = false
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

    private func handleLinkLost() {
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

    // MARK: - Smart Auto Sync & Clipboard Alerts

    /// Toggles clipboard-change alerts and, when on, brings up the link they
    /// need (the phone only notifies `CB01` while a GATT link exists).
    func setClipboardNotify(_ enabled: Bool) {
        guard enabled != isClipboardNotifyEnabled else { return }
        isClipboardNotifyEnabled = enabled
        if enabled {
            ClipboardNotifier.shared.requestAuthorization()
        }
        updateClipboardWatch()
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

    // MARK: - Phone Notification Forwarding Commands

    var isInQuietHours: Bool {
        guard isQuietHoursEnabled else { return false }
        let hour = Calendar.current.component(.hour, from: Date())
        if quietStartHour == quietEndHour { return false }
        if quietStartHour < quietEndHour {
            return hour >= quietStartHour && hour < quietEndHour
        } else {
            return hour >= quietStartHour || hour < quietEndHour
        }
    }

    var filteredNotifHistory: [NotifEntry] {
        notifHistory.filter { entry in
            if let filterHash = notifFilterAppHash, entry.appHash != filterHash {
                return false
            }
            return true
        }
    }

    func setNotifForwardEnabled(_ enabled: Bool) {
        guard enabled != isNotifForwardEnabled else { return }
        isNotifForwardEnabled = enabled
        if enabled {
            ClipboardNotifier.shared.requestAuthorization()
            syncPhoneNotifSettings()
        }
        appendLog("notification forwarding: \(enabled ? "on" : "off")")
    }

    func setScreenGateEnabled(_ enabled: Bool) {
        guard enabled != isScreenGateEnabled else { return }
        isScreenGateEnabled = enabled
    }

    func setDndSyncEnabled(_ enabled: Bool) {
        guard enabled != isDndSyncEnabled else { return }
        isDndSyncEnabled = enabled
    }

    func setQuietHoursEnabled(_ enabled: Bool) {
        guard enabled != isQuietHoursEnabled else { return }
        isQuietHoursEnabled = enabled
    }

    func setTopAppLimit(_ limit: Int) {
        let clamped = min(12, max(1, limit))
        guard clamped != topAppLimit else { return }
        topAppLimit = clamped
        defaults.set(clamped, forKey: Keys.topAppLimit)
        syncPhoneNotifSettings()
    }

    func sound(forPkg pkg: String) -> NotifSound {
        guard let raw = appSounds[pkg], let val = NotifSound(rawValue: raw) else {
            return .default
        }
        return val
    }

    func setSound(_ sound: NotifSound, forPkg pkg: String) {
        appSounds[pkg] = sound.rawValue
        defaults.set(appSounds, forKey: Keys.appSounds)
    }

    func refreshTopApps() {
        ble.writeNotifCommand(opcode: 0x03)
        ble.readNotifConfig()
    }

    func toggleTopApp(_ app: TopAppInfo) {
        let next = !app.enabled
        if let idx = topApps.firstIndex(where: { $0.hash == app.hash }) {
            topApps[idx].enabled = next
        }
        ble.writeNotifCommand(opcode: 0x04, body: ["h": Int(app.hash), "on": next])
    }

    func togglePinApp(_ app: TopAppInfo) {
        let next = !app.pinned
        if let idx = topApps.firstIndex(where: { $0.hash == app.hash }) {
            topApps[idx].pinned = next
        }
        ble.writeNotifCommand(opcode: 0x05, body: ["h": Int(app.hash), "pin": next])
    }

    func requestPhonePermissions() {
        ble.writeNotifCommand(opcode: 0x14)
        appendLog("requested phone notification/usage permissions")
    }

    func replyToNotif(notifKey: String, text: String) {
        ble.writeNotifCommand(opcode: 0x10, body: ["nk": notifKey, "text": text])
        if let idx = notifHistory.firstIndex(where: { $0.notifKey == notifKey }) {
            notifHistory[idx].replied = true
            persistNotifHistory()
        }
        appendLog("replied to notification on phone")
    }

    func markNotifRead(notifKey: String) {
        ble.writeNotifCommand(opcode: 0x11, body: ["nk": notifKey])
        if let idx = notifHistory.firstIndex(where: { $0.notifKey == notifKey }) {
            notifHistory[idx].dismissed = true
            persistNotifHistory()
        }
        decrementMenuBarAlert()
        NotificationForwarder.shared.removeDelivered(notifKey: notifKey)
    }

    func dismissNotif(notifKey: String) {
        ble.writeNotifCommand(opcode: 0x02, body: ["nk": notifKey])
        if let idx = notifHistory.firstIndex(where: { $0.notifKey == notifKey }) {
            notifHistory[idx].dismissed = true
            persistNotifHistory()
        }
        decrementMenuBarAlert()
        NotificationForwarder.shared.removeDelivered(notifKey: notifKey)
    }

    func clearNotifHistory() {
        notifHistory.removeAll()
        persistNotifHistory()
        clearMenuBarAlerts()
    }

    func clearMenuBarAlerts() {
        menuBarAlertTask?.cancel()
        menuBarAlertTask = nil
        menuBarAlertCount = 0
    }

    private func bumpMenuBarAlert() {
        guard selectedTab != .alerts, !isInQuietHours else { return }
        menuBarAlertCount += 1
        menuBarAlertTask?.cancel()
        menuBarAlertTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            guard !Task.isCancelled else { return }
            self?.menuBarAlertCount = 0
        }
    }

    private func decrementMenuBarAlert() {
        if menuBarAlertCount > 1 {
            menuBarAlertCount -= 1
        } else {
            clearMenuBarAlerts()
        }
    }

    func respondToCall(_ action: String) {
        ble.writeNotifCommand(opcode: 0x12, body: ["action": action])
        if action == "reject" {
            activeCall = nil
            showCallAlert(PhoneCallState(state: "ended", name: "", number: nil, contactHash: nil, notifKey: nil))
        }
    }

    func sendMediaCommand(_ cmd: String) {
        if cmd == "play" || cmd == "pause", let current = mediaState {
            let newPlaying = (cmd == "play")
            mediaState = PhoneMediaState(
                appHash: current.appHash,
                pkg: current.pkg,
                track: current.track,
                artist: current.artist,
                playing: newPlaying,
                posSec: current.posSec,
                durSec: current.durSec,
                artHash: current.artHash
            )
        }
        ble.writeNotifCommand(opcode: 0x13, body: ["cmd": cmd])
    }

    private func syncPhoneNotifSettings() {
        ble.writeNotifCommand(opcode: 0x06, body: [
            "screenGate": isScreenGateEnabled,
            "dndSync": isDndSyncEnabled,
            "maxApps": topAppLimit,
        ])
    }

    private func makeL2capFetcher() -> ((String) async -> Data?)? {
        guard phoneL2capPsm > 0 else { return nil }
        let psm = UInt16(phoneL2capPsm)
        return { [weak self] path in
            await self?.ble.fetchViaL2cap(psm: psm, path: path)
        }
    }

    private func handleNotifConfig(_ dict: [String: Any]) {
        if let hp = (dict["httpPort"] as? Int64).map(Int.init) { phoneHttpPort = hp }
        if let token = dict["httpToken"] as? String, token.count == PhoneHttp.tokenLength {
            PhoneHttp.setToken(token)
        }
        if let psm = (dict["psm"] as? Int64).map(Int.init) { phoneL2capPsm = psm }
        if let uPerm = dict["usagePerm"] as? Bool { phoneUsagePermGranted = uPerm }
        if let nPerm = dict["notifPerm"] as? Bool { phoneNotifPermGranted = nPerm }
        if let dnd = (dict["dnd"] as? Int64).map(Int.init) { phoneDndFilter = dnd }

        if let rawApps = dict["apps"] as? [[String: Any]] {
            let parsed: [TopAppInfo] = rawApps.compactMap { m in
                guard let pkg = m["pkg"] as? String else { return nil }
                let h = UInt16(truncatingIfNeeded: (m["h"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
                let label = (m["label"] as? String) ?? pkg
                let iv = (m["iv"] as? Int64) ?? 1
                let mins = Int((m["min"] as? Int64) ?? 0)
                let ix = Int((m["ix"] as? Int64) ?? 0)
                let sc = Int((m["sc"] as? Int64) ?? 0)
                let on = (m["on"] as? Bool) ?? true
                let pin = (m["pin"] as? Bool) ?? false
                return TopAppInfo(hash: h, pkg: pkg, label: label, versionCode: iv, foregroundMinutes: mins, interactions: ix, score: sc, enabled: on, pinned: pin)
            }
            topApps = parsed

            let activeHashes = Set(parsed.map(\.hash))
            IconCache.shared.pruneStale(activeHashes: activeHashes)

            // Prefetch missing/outdated icons in a single /app/icons sprite bundle when on Wi-Fi (or L2CAP fallback)
            let batchInput = parsed.map { ($0.pkg, $0.hash, $0.label, $0.versionCode) }
            IconCache.shared.prefetchBatch(
                apps: batchInput,
                endpoint: endpoint,
                httpPort: phoneHttpPort,
                l2capFetcher: makeL2capFetcher()
            ) { [weak self] in
                self?.iconCacheEpoch += 1
            }
        }
    }

    private func handlePhoneNotif(_ dict: [String: Any]) {
        guard isNotifForwardEnabled else { return }
        guard let nk = dict["nk"] as? String else { return }
        let pkg = (dict["pkg"] as? String) ?? ""
        let appHash = UInt16(truncatingIfNeeded: (dict["h"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
        let appLabel = (dict["app"] as? String) ?? topApps.first(where: { $0.hash == appHash })?.label ?? pkg
        let title = (dict["t"] as? String) ?? ""
        let body = (dict["b"] as? String) ?? ""
        let tsSec = (dict["ts"] as? Int64) ?? Int64(Date().timeIntervalSince1970)
        let prio = Int((dict["p"] as? Int64) ?? 1)
        let ver = (dict["iv"] as? Int64) ?? 0
        let canReply = (dict["ri"] as? Bool) ?? false
        let canMarkRead = (dict["mr"] as? Bool) ?? false
        let cat = (dict["ct"] as? String) ?? "generic"
        let sender = (dict["sn"] as? String) ?? title
        let imgKey = dict["ih"] as? String
        let contactHash = dict["ch"] as? String

        let entry = NotifEntry(
            id: UUID(),
            notifKey: nk,
            appHash: appHash,
            pkg: pkg,
            appLabel: appLabel,
            title: title,
            body: body,
            senderName: sender,
            category: cat,
            priority: prio,
            canReply: canReply,
            canMarkRead: canMarkRead,
            imageKey: imgKey,
            contactHash: contactHash,
            timestamp: Date(timeIntervalSince1970: TimeInterval(tsSec))
        )

        notifHistory.removeAll { $0.notifKey == nk }
        notifHistory.insert(entry, at: 0)
        if notifHistory.count > 100 {
            notifHistory = Array(notifHistory.prefix(100))
        }
        persistNotifHistory()
        bumpMenuBarAlert()

        presentPhoneNotif(entry, sound: sound(forPkg: pkg), versionCode: ver)
    }

    /// Single path for delivering a forwarded notification banner, so every
    /// caller supplies the same endpoint/cache context.
    private func presentPhoneNotif(_ entry: NotifEntry, sound: NotifSound, versionCode: Int64) {
        NotificationForwarder.shared.presentNotification(
            entry,
            sound: sound,
            inQuietHours: isInQuietHours,
            appVersionCode: versionCode,
            endpoint: endpoint,
            httpPort: phoneHttpPort,
            l2capFetcher: makeL2capFetcher()
        )
    }

    private func handlePhoneNotifDelta(_ dict: [String: Any]) {
        guard isNotifForwardEnabled, let nk = dict["nk"] as? String else { return }
        guard let idx = notifHistory.firstIndex(where: { $0.notifKey == nk }) else { return }
        if let t = dict["t"] as? String { notifHistory[idx].title = t }
        if let b = dict["b"] as? String { notifHistory[idx].body = b }
        persistNotifHistory()

        let updated = notifHistory[idx]
        let ver = topApps.first(where: { $0.hash == updated.appHash })?.versionCode ?? 0
        presentPhoneNotif(updated, sound: .none, versionCode: ver)
    }

    private func handlePhoneNotifRemoved(_ nk: String) {
        if let idx = notifHistory.firstIndex(where: { $0.notifKey == nk }) {
            notifHistory[idx].dismissed = true
            persistNotifHistory()
        }
        decrementMenuBarAlert()
        NotificationForwarder.shared.removeDelivered(notifKey: nk)
    }

    private func handlePhoneCallState(_ dict: [String: Any]) {
        guard isNotifForwardEnabled, let state = dict["state"] as? String else { return }
        let name = (dict["name"] as? String) ?? "Incoming Call"
        let number = dict["number"] as? String
        let contactHash = dict["ch"] as? String
        let nk = dict["nk"] as? String
        let call = PhoneCallState(state: state, name: name, number: number, contactHash: contactHash, notifKey: nk)
        activeCall = state == "ended" ? nil : call
        showCallAlert(call)
    }

    private func showCallAlert(_ call: PhoneCallState) {
        NotificationForwarder.shared.showCallAlert(
            call, endpoint: endpoint, httpPort: phoneHttpPort, l2capFetcher: makeL2capFetcher()
        )
    }

    private func handlePhoneMediaState(_ dict: [String: Any]) {
        guard isNotifForwardEnabled else { return }
        let pkg = (dict["pkg"] as? String) ?? ""
        let appHash = UInt16(truncatingIfNeeded: (dict["app"] as? Int64) ?? Int64(CborCodec.appHash16(pkg)))
        let track = (dict["track"] as? String) ?? ""
        let artist = (dict["artist"] as? String) ?? ""
        let playing = (dict["playing"] as? Bool) ?? false
        let pos = Int((dict["pos"] as? Int64) ?? 0)
        let dur = Int((dict["dur"] as? Int64) ?? 0)
        let artHash = dict["ah"] as? String
        mediaState = (track.isEmpty && artist.isEmpty) ? nil : PhoneMediaState(
            appHash: appHash,
            pkg: pkg,
            track: track,
            artist: artist,
            playing: playing,
            posSec: pos,
            durSec: dur,
            artHash: artHash
        )

        if let artHash, !artHash.isEmpty, IconCache.shared.cachedAlbumArtURL(for: artHash) == nil {
            let ep = endpoint
            let port = phoneHttpPort
            let fetcher = makeL2capFetcher()
            Task { @MainActor [weak self] in
                if await IconCache.shared.ensureAlbumArt(hash: artHash, endpoint: ep, httpPort: port, l2capFetcher: fetcher) != nil {
                    self?.iconCacheEpoch += 1
                }
            }
        }
    }

    private func persistNotifHistory() {
        // Encoding 100 entries on the main actor stalls the UI during notif bursts;
        // coalesce rapid updates and encode off the main thread.
        persistNotifWork?.cancel()
        let snapshot = notifHistory
        let defaults = self.defaults
        let work = DispatchWorkItem {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            defaults.set(data, forKey: Keys.notifHistory)
        }
        persistNotifWork = work
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.75, execute: work)
    }

    /// Toggles link-specific notifications with rich domain and "Open Link" button.
    func setLinkNotify(_ enabled: Bool) {
        guard enabled != isLinkNotifyEnabled else { return }
        isLinkNotifyEnabled = enabled
        if enabled {
            ClipboardNotifier.shared.requestAuthorization()
        }
        applySmartSyncState()
        appendLog("link notifications: \(enabled ? "on" : "off")")
    }

    /// On wake/reconnect with Smart Auto Sync, pull phone's latest clipboard.
    /// Only copies to Mac pasteboard if it is a genuinely new clip from the phone.
    private func pullLatestPhoneClipOnReconnect() {
        ble.readLatestClip { [weak self] result in
            guard let self, case .success(let text) = result else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[Empty]" else { return }

            // Skip echo: phone clip already matches Mac pasteboard
            let currentMacClip = NSPasteboard.general.string(forType: .string)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed != currentMacClip else { return }

            // Skip echo: phone clip originated from a Mac push
            guard !self.isMacPushed(trimmed) else { return }

            self.phoneClipboard = trimmed
            self.recordHistoryEntry(trimmed)
            self.copyToMacPasteboard(trimmed)
            self.lastSync = Date()
            self.notifyClipAlert(trimmed, source: "Phone")
            let preview = trimmed.count > 25 ? String(trimmed.prefix(25)) + "…" : trimmed
            self.appendLog("synced from phone on wake: \"\(preview)\"")
        }
    }

    private func handleSystemWake(_ reason: String) {
        guard wantsLiveLink else { return }
        if isGattConnected {
            cancelReconnect()
            backoffStep = 0
            smartLinkPhase = .connected
            return
        }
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

    private func observeSystemWake() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake("screen wake") }
        }
        center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.handleSystemWake("system wake") }
        }
        center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.handleSystemWake("Mac unlock")
                if let self, !self.isInQuietHours {
                    NotificationForwarder.shared.flushQuietQueueIfNeeded(inQuietHours: false)
                }
            }
        }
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
        PersistentLogStore.shared.clear()
    }

    // MARK: - Handshake Results

    private func handleReply(_ endpoint: Endpoint, rssi: Int, name: String?) {
        stopProbing()
        self.rssi = rssi

        self.endpoint = endpoint
        if let name, !name.isEmpty {
            self.deviceName = name
        }
        lastSync = Date()
        errorText = nil

        if endpoint.hasAdb {
            appendLog("found \(endpoint.address) · \(rssi) dBm")
            if autoConnect {
                adbConnect()
            } else {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let connected = await self.adb.isDeviceConnected(endpoint: endpoint)
                    self.isAdbConnected = connected
                    if let resolved = await self.adb.fetchDeviceName(endpoint: endpoint) {
                        self.deviceName = resolved
                    }
                    self.refreshDeviceMetrics()
                }
            }
        } else {
            appendLog("found \(endpoint.ip) · \(rssi) dBm")
        }

        if autoGattConnect && !isGattConnected {
            connectGatt()
        }
    }

    func configureMockState(name: String = "Pixel 8 Pro", ip: String = "192.168.1.80", hasAdb: Bool = false) {
        self.bluetoothState = .poweredOn
        self.deviceName = name
        self.endpoint = Endpoint(ip: ip, port: hasAdb ? 41929 : 0)
        self.isGattConnected = true
        self.isAdbConnected = hasAdb
        if hasAdb {
            self.batteryPct = 85
            self.isCharging = true
            self.ringerMode = .normal
            self.notificationCount = 3
        }
        self.topApps = [
            TopAppInfo(hash: CborCodec.appHash16("com.whatsapp"), pkg: "com.whatsapp", label: "WhatsApp", versionCode: 1, foregroundMinutes: 142, interactions: 24, score: 120, enabled: true, pinned: true),
            TopAppInfo(hash: CborCodec.appHash16("org.telegram.messenger"), pkg: "org.telegram.messenger", label: "Telegram", versionCode: 1, foregroundMinutes: 88, interactions: 14, score: 70, enabled: true, pinned: false),
            TopAppInfo(hash: CborCodec.appHash16("com.instagram.android"), pkg: "com.instagram.android", label: "Instagram", versionCode: 1, foregroundMinutes: 64, interactions: 8, score: 40, enabled: true, pinned: false),
        ]
        self.notifHistory = [
            NotifEntry(id: UUID(), notifKey: "mock1", appHash: CborCodec.appHash16("com.whatsapp"), pkg: "com.whatsapp", appLabel: "WhatsApp", title: "John", body: "Are we still on for lunch?", senderName: "John", category: "msg", priority: 2, canReply: true, canMarkRead: true, imageKey: nil, contactHash: nil, timestamp: Date().addingTimeInterval(-120)),
            NotifEntry(id: UUID(), notifKey: "mock2", appHash: CborCodec.appHash16("org.telegram.messenger"), pkg: "org.telegram.messenger", appLabel: "Telegram", title: "Design Group", body: "Uploaded new assets", senderName: "Design Group", category: "msg", priority: 1, canReply: true, canMarkRead: true, imageKey: nil, contactHash: nil, timestamp: Date().addingTimeInterval(-600)),
        ]
    }

    /// On-demand: requests ADB activation and port from phone via GATT CB04, then connects ADB.
    func enableAdb(allowAdbRecovery: Bool = true) {
        guard !isAdbConnecting else { return }
        isAdbConnecting = true
        errorText = nil
        appendLog("requesting ADB from phone…")

        ble.requestAdbPort { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let info):
                let resolvedIp = info.ip ?? self.endpoint?.ip
                self.appendLog("received ADB endpoint: \(resolvedIp ?? "?"):\(info.port)")
                guard let currentIp = resolvedIp, currentIp != "0.0.0.0", !currentIp.isEmpty else {
                    self.isAdbConnecting = false
                    self.errorText = "Phone Wi-Fi IP missing — connect phone & Mac to same Wi-Fi"
                    self.appendLog("adb connect failed · phone Wi-Fi IP missing")
                    return
                }
                let updated = Endpoint(ip: currentIp, port: info.port)
                self.endpoint = updated
                self.adbConnect(allowRecovery: allowAdbRecovery)
            case .failure(let err):
                self.isAdbConnecting = false
                self.errorText = err.localizedDescription
                self.appendLog("adb request failed · \(err.localizedDescription)")
            }
        }
    }

    /// Explicitly connect GATT link to phone
    func connectGatt() {
        ble.ensureAdaptiveLink(timeout: 4) { [weak self] ok in
            self?.appendLog("auto gatt: \(ok ? "connected" : "failed")")
        }
    }

    private func handleTimeout() {
        stopProbing()
        errorText = "Phone did not answer in \(Int(timeout))s"
        appendLog("timeout · no reply")
    }

    private func handlePhoneClipNotify(_ text: String) {
        guard !text.isEmpty else { return }
        phoneClipboard = text
        recordHistoryEntry(text)

        // Alert on incoming phone clipboard changes if enabled.
        if (isClipboardNotifyEnabled || isLinkNotifyEnabled), text != lastNotifiedClip {
            lastNotifiedClip = text
            notifyClipAlert(text, source: "Phone")
        }
        guard isSmartAutoSync else { return }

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

    private func recordHistoryEntry(_ text: String) {
        var items = clipboardHistory.filter { $0 != text }
        items.insert(text, at: 0)
        clipboardHistory = Array(items.prefix(10))
    }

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
        let entry = LogEntry(time: Date(), text: text)
        logs.append(entry)
        if logs.count > Self.maxLogLines {
            logs.removeFirst(logs.count - Self.maxLogLines)
        }
        PersistentLogStore.shared.log(text, time: entry.time)
    }
}
