import AdbBleControl
import AppKit
import Foundation
import Observation

@Observable
final class DeviceStore: SettingsAccessing {
    struct Dependencies {
        let settings: AppModelSettingsStore
        let adb: AdbRunning
        let ble: BleLink
        let setup: SetupCoordinator
        let defaults: UserDefaults
        let endpoint: () -> Endpoint?
        let setEndpoint: (Endpoint?) -> Void
        let cachedAdbEndpoint: () -> Endpoint?
        let setCachedAdbEndpoint: (Endpoint?) -> Void
        let link: () -> LinkStore?
        let appList: () -> AppListStore?
        let notifications: () -> NotificationStore?
        let clipboard: () -> ClipboardStore?
        let onDemand: () -> OnDemandStore?
        let deviceSwitch: () -> DeviceSwitchStore?
        let requestAdbPort: (@escaping (Result<(ip: String?, port: Int), Error>) -> Void) -> Void
        let isPhoneScreenOn: () -> Bool
        let isGattConnected: () -> Bool
        let retryAfterReconnect: (@escaping () -> Void) -> Void
    }

    static let maxLogLines = 25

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
    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var adb: AdbRunning { dependencies!.adb }
    var ble: BleLink { dependencies!.ble }
    var setup: SetupCoordinator { dependencies!.setup }
    var defaults: UserDefaults { dependencies!.defaults }
    var link: LinkStore { dependencies!.link()! }
    var appList: AppListStore { dependencies!.appList()! }
    var notifications: NotificationStore { dependencies!.notifications()! }
    var clipboard: ClipboardStore { dependencies!.clipboard()! }
    var onDemand: OnDemandStore { dependencies!.onDemand()! }
    var deviceSwitch: DeviceSwitchStore { dependencies!.deviceSwitch()! }
    var cachedAdbEndpoint: Endpoint? {
        get { dependencies?.cachedAdbEndpoint() }
        set { dependencies?.setCachedAdbEndpoint(newValue) }
    }

    struct ErrorPresentation {
        let title: String
        let detail: String
    }

    enum AdbNextAction: Equatable {
        case scan
        case cancelScan
        case refresh
        case fetchEndpoint
        case connect
        case disconnect
        case waiting(String)

        var title: String {
            switch self {
            case .scan: return "Scan Phone"
            case .cancelScan: return "Cancel Scan"
            case .refresh: return "Refresh"
            case .fetchEndpoint: return "Fetch Port"
            case .connect: return "Connect"
            case .disconnect: return "Disconnect"
            case .waiting(let text): return text
            }
        }

        var isBusy: Bool {
            if case .waiting = self { return true }
            return false
        }
    }

    func appendLog(_ text: String) {
        let entry = LogEntry(time: Date(), text: text)
        logs.append(entry)
        if logs.count > Self.maxLogLines {
            logs.removeFirst(logs.count - Self.maxLogLines)
        }
        PersistentLogStore.shared.log(text, time: entry.time)
    }
}
