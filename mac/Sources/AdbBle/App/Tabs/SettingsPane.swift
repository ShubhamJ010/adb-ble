import AppKit
import Observation
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case shortcuts
    case about
    case mirror
    case notifications
    case clipboard
    case connections
    case files
    case media

    var id: String { rawValue }

    enum Section: String, CaseIterable, Identifiable {
        case app = "App"
        case phone = "Phone"
        case linkAndFiles = "Link & Files"

        var id: String { rawValue }

        var panes: [SettingsPane] {
            switch self {
            case .app: return [.general, .shortcuts, .about]
            case .phone: return [.mirror, .notifications, .clipboard]
            case .linkAndFiles: return [.connections, .files, .media]
            }
        }
    }

    var title: String {
        switch self {
        case .general: return "General"
        case .shortcuts: return "Shortcuts"
        case .about: return "About"
        case .mirror: return "Mirror"
        case .notifications: return "Notifications & Media"
        case .clipboard: return "Clipboard"
        case .connections: return "Connections"
        case .files: return "Files"
        case .media: return "Stream"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .shortcuts: return "keyboard.fill"
        case .about: return "info.circle.fill"
        case .mirror: return "iphone.gen3"
        case .notifications: return "bell.badge.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .connections: return "antenna.radiowaves.left.and.right"
        case .files: return "folder.fill"
        case .media: return "play.rectangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: return Color(red: 0.36, green: 0.68, blue: 0.30)
        case .shortcuts: return Color(red: 0.62, green: 0.42, blue: 0.25)
        case .about: return Color(red: 0.48, green: 0.50, blue: 0.54)
        case .mirror: return Color(red: 0.24, green: 0.62, blue: 0.72)
        case .notifications: return Color(red: 0.86, green: 0.34, blue: 0.32)
        case .clipboard: return Color(red: 0.44, green: 0.38, blue: 0.82)
        case .connections: return Color(red: 0.28, green: 0.48, blue: 0.84)
        case .files: return Color(red: 0.20, green: 0.64, blue: 0.60)
        case .media: return Color(red: 0.90, green: 0.44, blue: 0.28)
        }
    }
}
