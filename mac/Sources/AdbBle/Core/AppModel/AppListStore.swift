import Foundation
import Observation

@Observable
final class AppListStore {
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
}
