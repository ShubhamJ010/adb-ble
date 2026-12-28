import Foundation
import Observation

enum PhoneOption: String, CaseIterable, Identifiable {
    case suppressCopiedPopup
    case notificationAccess
    case batteryWhitelist
    case pinQuickTile

    var id: String { rawValue }

    var title: String {
        switch self {
        case .suppressCopiedPopup: return "Silence the copied popup"
        case .notificationAccess: return "Forward notifications"
        case .batteryWhitelist: return "Survive battery saver"
        case .pinQuickTile: return "Pin the Quick Settings tile"
        }
    }

    var detail: String {
        switch self {
        case .suppressCopiedPopup:
            return "Blocks the system copied toast. This also hides other System UI toasts."
        case .notificationAccess:
            return "Lets Android send app notifications to this Mac."
        case .batteryWhitelist:
            return "Keeps the Bluetooth link alive when the battery is low."
        case .pinQuickTile:
            return "Adds the Mac tile to the phone's Quick Settings. Move or remove it there whenever you like."
        }
    }

}
