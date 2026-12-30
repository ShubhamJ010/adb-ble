import Foundation

enum MirrorScreenshotFolder: String, CaseIterable, Identifiable {
    case system
    case desktop
    case downloads
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "Screenshot folder"
        case .desktop: return "Desktop"
        case .downloads: return "Downloads"
        case .custom: return "Custom"
        }
    }
}
