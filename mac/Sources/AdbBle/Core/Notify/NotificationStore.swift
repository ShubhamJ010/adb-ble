import Foundation
import Observation

@Observable
final class NotificationStore: SettingsAccessing {
    struct Dependencies {
        let settings: AppModelSettingsStore
        let ble: BleLink
        let link: LinkStore
        let media: MediaStore
        let appList: () -> AppListStore?
        let clipboard: () -> ClipboardStore?
        let clipStore: () -> MacClipStore?
        let log: (String) -> Void
        let fetchImagePort: () async -> (port: Int, psm: Int)?
        let publishClipboardState: () -> Void
        let openMirrorForNotification: (String) -> Void
        let isNotifForwardEnabled: () -> Bool
        let isScreenGateEnabled: () -> Bool
        let isDndSyncEnabled: () -> Bool
        let isTopAppsNotifEnabled: () -> Bool
        let topAppLimit: () -> Int
        let clipRetentionHours: () -> Int
        let isAutoCopySharedImageEnabled: () -> Bool
        let isBleHighTxPowerEnabled: () -> Bool
        let writeNotifCommand: (UInt8, [String: Any]) -> Void
    }

    var notifHistory: [NotifEntry] = []
    @ObservationIgnored var persistNotifWork: DispatchWorkItem?
    var notifFilterAppHash: UInt16? = nil
    var notifShowAll = false
    var otherActiveNotifs: [NotifEntry] = []
    var isLoadingOtherNotifs = false
    @ObservationIgnored var otherNotifsTask: Task<Void, Never>?
    var isPhoneScreenOn = false
    var phoneScreenStateKnown = false
    var isPhoneLocked = false
    var phoneLockStateKnown = false
    var phoneForegroundApp: String?
    var phonePreviousApp: String?
    var phoneNotifPermGranted = true
    var phoneUsagePermGranted = true
    var phoneDndFilter = 1
    var activeCall: PhoneCallState?
    #if DEBUG
    var isStubCall = false
    #endif
    var menuBarNotificationCount = 0
    @ObservationIgnored var menuBarNotificationTask: Task<Void, Never>?
    var appSounds: [String: String] = [:]
    var isClearingNotifications = false
    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var ble: BleLink { dependencies!.ble }
    var link: LinkStore { dependencies!.link }
    var media: MediaStore { dependencies!.media }
    var appList: AppListStore { dependencies!.appList()! }
    var clipboard: ClipboardStore { dependencies!.clipboard()! }
    var clipStore: MacClipStore { dependencies!.clipStore()! }
    var defaults: UserDefaults { settings.defaults }

    func appendLog(_ text: String) {
        dependencies?.log(text)
    }

    func requestImagePort() async -> (port: Int, psm: Int)? {
        await dependencies?.fetchImagePort()
    }

    func syncPhoneNotifSettings() {
        guard let d = dependencies else { return }
        d.writeNotifCommand(0x06, [
            "forwarding": d.isNotifForwardEnabled(),
            "screenGate": d.isScreenGateEnabled(),
            "dndSync": d.isDndSyncEnabled(),
            "maxApps": d.isTopAppsNotifEnabled() ? d.topAppLimit() : 0,
            "clipRetentionHours": d.clipRetentionHours(),
            "autoCopySharedImage": d.isAutoCopySharedImageEnabled(),
            "bleHighTxPower": d.isBleHighTxPowerEnabled(),
        ])
    }

    /// Clip retention and BLE range share the config channel; keep them in
    /// step even when notification forwarding is off.
    func syncConfigWhenForwardingDisabled() {
        guard let d = dependencies else { return }
        d.writeNotifCommand(0x06, [
            "forwarding": false,
            "clipRetentionHours": d.clipRetentionHours(),
            "autoCopySharedImage": d.isAutoCopySharedImageEnabled(),
            "bleHighTxPower": d.isBleHighTxPowerEnabled(),
        ])
    }
}
