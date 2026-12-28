import Foundation
import Observation

enum SetupStep: Int, CaseIterable, Identifiable {
    case welcome
    case connect
    case install
    case preferences
    case done

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .welcome: return "Set up a phone"
        case .connect: return "Connect over ADB"
        case .install: return "Android app"
        case .preferences: return "Phone settings"
        case .done: return "Ready"
        }
    }

    var symbol: String {
        switch self {
        case .welcome: return "sparkles"
        case .connect: return "cable.connector"
        case .install: return "shippingbox.fill"
        case .preferences: return "slider.horizontal.3"
        case .done: return "checkmark.seal.fill"
        }
    }
}
