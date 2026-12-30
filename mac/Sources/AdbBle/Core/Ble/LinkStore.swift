import CoreBluetooth
import Foundation
import Observation

@Observable
final class LinkStore: SettingsAccessing {
    struct Dependencies {
        let ble: BleLink
        let settings: AppModelSettingsStore
        let setup: SetupCoordinator
        let device: () -> DeviceStore?
        let onDemand: () -> OnDemandStore?
        let deviceSwitch: () -> DeviceSwitchStore?
        let clipboard: () -> ClipboardStore?
        let media: () -> MediaStore?
        let notifications: () -> NotificationStore?
        let appList: () -> AppListStore?
        let folderSyncSession: () -> FolderSyncSessionStore?
        let storage: () -> StorageStore?
        let stream: () -> StreamStore?
        let caffeinate: () -> CaffeinateStore?
        let macShare: () -> MacShareStore?
        let ensureControlServer: () -> Void
        let appendLog: (String) -> Void
        let setSmartAutoSync: (Bool) -> Void
        let setErrorText: (String?) -> Void
    }

    static let sleepProbeInterval: TimeInterval = 60
    let backoffDelays: [TimeInterval] = [1, 2, 5, 10, 30, 60]

    var isProbing = false
    var probeStarted: Date?
    var bluetoothState: CBManagerState = .unknown
    var isGattConnected = false
    var smartLinkPhase: SmartLinkPhase = .off
    var nextReconnectAt: Date?
    @ObservationIgnored var backoffStep = 0
    @ObservationIgnored var reconnectWork: DispatchWorkItem?
    @ObservationIgnored var linkGeneration = 0
    @ObservationIgnored var pendingReconnectRetry: (() -> Void)?
    @ObservationIgnored var reconnectRetryBudget = 0
    @ObservationIgnored var activityToken: NSObjectProtocol?

    @ObservationIgnored let dependencies: Dependencies

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var ble: BleLink { dependencies.ble }
    var settings: AppModelSettingsStore { dependencies.settings }
    var setup: SetupCoordinator { dependencies.setup }
    var device: DeviceStore { dependencies.device()! }
    var onDemand: OnDemandStore { dependencies.onDemand()! }
    var deviceSwitch: DeviceSwitchStore { dependencies.deviceSwitch()! }
    var clipboard: ClipboardStore { dependencies.clipboard()! }
    var media: MediaStore { dependencies.media()! }
    var notifications: NotificationStore { dependencies.notifications()! }
    var appList: AppListStore { dependencies.appList()! }
    var folderSyncSession: FolderSyncSessionStore { dependencies.folderSyncSession()! }
    var storage: StorageStore { dependencies.storage()! }
    var stream: StreamStore { dependencies.stream()! }
    var caffeinate: CaffeinateStore { dependencies.caffeinate()! }
    var macShare: MacShareStore { dependencies.macShare()! }
    var appendLog: (String) -> Void { dependencies.appendLog }
    var setErrorText: (String?) -> Void { dependencies.setErrorText }

    var autoGattConnect: Bool { settings.autoGattConnect }
    var timeout: TimeInterval { settings.timeout }
    var isClipboardNotifyEnabled: Bool { settings.isClipboardNotifyEnabled }
    var isLinkNotifyEnabled: Bool { settings.isLinkNotifyEnabled }
    var isNotifForwardEnabled: Bool { settings.isNotifForwardEnabled }

    var isSmartAutoSync: Bool {
        get { settings.isSmartAutoSync }
        set { dependencies.setSmartAutoSync(newValue) }
    }

    var wantsLiveLink: Bool {
        isSmartAutoSync || isClipboardNotifyEnabled || isLinkNotifyEnabled || isNotifForwardEnabled || autoGattConnect
    }

    /// Explicitly connect GATT link to Android.
    func connectGatt() {
        ble.ensureAdaptiveLink(timeout: 4) { [weak self] ok in
            self?.appendLog("auto gatt: \(ok ? "connected" : "failed")")
        }
    }

    func handleTimeout() {
        stopProbing()
        setErrorText("Android did not answer in \(Int(timeout))s")
        appendLog("timeout · no reply")
    }

    func stopProbing() {
        isProbing = false
        probeStarted = nil
    }
}
