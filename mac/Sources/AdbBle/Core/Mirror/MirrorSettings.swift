import Foundation

extension AppModelSettingsStore {
    var usesLiveActivities: Bool {
        #if NO_LIVE_ACTIVITIES
        return false
        #else
        if #available(macOS 27.3, *) {
            return useLiveActivitiesForPills
        }
        return false
        #endif
    }
}
