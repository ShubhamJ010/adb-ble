import Foundation
import Observation

@Observable
final class NotificationStore {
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
}
