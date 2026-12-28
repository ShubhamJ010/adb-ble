import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DeviceStorageCard: View {
    @Bindable var model: AppModel
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Namespace var glass
    @State var finderFolderTint: Color = Self.readFinderFolderTint()
    /// Hover state for the footer pills: the row only fits them truncated.
    @State var expandedPill: FooterPill?
    /// Pointer position inside the card, for the accent glow that follows it.
    @State var hoverPoint: CGPoint?
    @State var isHoveringCard = false
    @State var syncListShown = false
    @State var syncAnchorHover = false
    @State var syncPopoverHover = false

    static let folderTintColors: [String: NSColor] = [
        "blue": NSColor(srgbRed: 0.21, green: 0.51, blue: 0.94, alpha: 1),
        "purple": NSColor(srgbRed: 0.77, green: 0.36, blue: 0.79, alpha: 1),
        "pink": NSColor(srgbRed: 0.94, green: 0.31, blue: 0.60, alpha: 1),
        "red": NSColor(srgbRed: 0.94, green: 0.32, blue: 0.34, alpha: 1),
        "orange": NSColor(srgbRed: 0.94, green: 0.53, blue: 0.23, alpha: 1),
        "yellow": NSColor(srgbRed: 0.94, green: 0.75, blue: 0.25, alpha: 1),
        "green": NSColor(srgbRed: 0.36, green: 0.79, blue: 0.19, alpha: 1),
        "graphite": NSColor(srgbRed: 0.61, green: 0.61, blue: 0.61, alpha: 1)
    ]

    static let relativeSyncFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useGB, .useMB]
        formatter.countStyle = .file
        formatter.isAdaptive = true
        return formatter
    }()

}
