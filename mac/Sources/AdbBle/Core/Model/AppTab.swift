import SwiftUI

/// The main application tabs.
enum AppTab: String, CaseIterable, Identifiable {
    case device = "Device"
    case alerts = "Alerts"
    case clipboard = "Clip"
    case settings = "Settings"

    var id: String { rawValue }

    /// Short enough for the four-up tab bar at 360pt.
    var shortTitle: String {
        switch self {
        case .device: return "Device"
        case .alerts: return "Alerts"
        case .clipboard: return "Clip"
        case .settings: return "Settings"
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .alerts: return "Notifications"
        default: return shortTitle
        }
    }

    var icon: String {
        switch self {
        case .device: return "iphone.gen3"
        case .alerts: return "bell.badge.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .settings: return "gearshape.fill"
        }
    }
}
