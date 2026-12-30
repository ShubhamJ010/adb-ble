import AdbBleControl
import AppKit
import Foundation
import Observation

@Observable
final class DeviceStore {
    var deviceName: String?
    var adbState: AdbState = .unknown
    var isAdbConnected = false
    var isAdbConnecting = false
    var isAdbFetching = false
    var adbAutoConnectBlockedUntil: Date?
    var isAdbRefreshing = false
    @ObservationIgnored var adbRefreshTimeoutWork: DispatchWorkItem?
    var rssi: Int?
    var lastSync: Date?
    var errorText: String?
    var logs: [LogEntry] = []
    var launchAtLogin = LaunchAtLogin.isEnabled
    @ObservationIgnored var mirrorWindowRequest: ((MirrorWindowRequest) -> Void)?
    @ObservationIgnored var onMirrorDisplayPower: ((Bool, TimeInterval) -> Void)?
    @ObservationIgnored var onMirrorMacClip: ((String) -> Void)?
    var isMirrorLaunching = false
    var isMirrorLive = false
    var isAudioOnlyActive = false
    var isMirrorPocketed = false
    var mirrorErrorText: String?
    var isAdbHeldForScreenOn = false
    var isAdbHeldFetchOnly = false
    @ObservationIgnored var adbTrackTask: Task<Void, Never>?
    var hasStartedAdb = false
    var batteryPct: Int?
    var isCharging = false
    var batteryTrend = BatteryTrendTracker()
    var ringerMode: RingerMode?
    var notificationCount = 0
    var phoneAppVersionCode: Int?
    var phoneAppVersionName: String?
    var phoneAppBuild: String?
    var phonePermissions: [String: Bool] = [:]
    var phoneTheme: PhoneTheme?
    var adbPortBleTimeout: TimeInterval = 8
}
