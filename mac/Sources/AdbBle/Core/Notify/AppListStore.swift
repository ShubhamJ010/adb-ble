import Foundation
import Observation

@Observable
final class AppListStore: SettingsAccessing {
    struct Dependencies {
        let settings: AppModelSettingsStore
        let defaults: UserDefaults
        let ble: BleLink
        let link: LinkStore
        let device: DeviceStore
        let log: (String) -> Void
        let fetchImagePort: () async -> (port: Int, psm: Int)?
        let syncPhoneNotifSettings: () -> Void
        let phoneForegroundApp: () -> String?
        let phonePreviousApp: () -> String?
        let notifications: () -> NotificationStore?
    }

    var topAppLimit: Int = 5
    var isTopAppsNotifEnabled: Bool = true
    var mirrorTopAppLimit: Int = 10
    var mirrorLaunchCounts: [String: Int] = [:]
    var pinnedMirrorPackages: Set<String> = []
    var topApps: [TopAppInfo] = []
    var phoneInstalledApps: [PhoneInstalledApp] = []
    @ObservationIgnored var installedAppsVersion: String?
    @ObservationIgnored var isSyncingInstalledApps = false
    var phoneTopUsedApps: [PhoneUsedApp] = []
    var iconCacheEpoch = 0
    @ObservationIgnored var dependencies: Dependencies?

    func configure(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    var settings: AppModelSettingsStore { dependencies!.settings }
    var defaults: UserDefaults { dependencies!.defaults }
    var ble: BleLink { dependencies!.ble }
    var link: LinkStore { dependencies!.link }
    var device: DeviceStore { dependencies!.device }
    var notifications: NotificationStore { dependencies!.notifications()! }

    func appendLog(_ text: String) {
        dependencies?.log(text)
    }

    func requestImagePort() async -> (port: Int, psm: Int)? {
        await dependencies?.fetchImagePort()
    }
}
