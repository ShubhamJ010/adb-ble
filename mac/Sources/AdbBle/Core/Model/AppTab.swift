import SwiftUI

/// The main application tabs.
enum AppTab: String, CaseIterable, Identifiable {
    case device = "Device"
    case alerts = "Notification"
    case clipboard = "Clip"
    case settings = "Settings"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .device: return "iphone.gen3"
        case .alerts: return "bell.badge.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .settings: return "gearshape.fill"
        }
    }
}
