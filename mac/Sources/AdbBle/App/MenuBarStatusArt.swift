import AppKit

extension AppDelegate {
    /// Chevron glyph centered in the invisible title slot while the menu bar panel is open.
    static func activePillChevronImage() -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [NSColor.labelColor.withAlphaComponent(0.78)]))
        let image = NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Close")?
            .withSymbolConfiguration(cfg)
        image?.isTemplate = false
        return image
    }

    static func profileBadgeImage(for badge: MenuBarIconStyle.ProfileBadge) -> NSImage {
        let symbol: String
        let tint: NSColor
        let description: String
        switch badge {
        case .dnd:
            symbol = "moon.fill"
            tint = .systemPurple
            description = "Do Not Disturb on phone"
        case .silent:
            symbol = "speaker.slash.fill"
            tint = .systemOrange
            description = "Silent mode on phone"
        }
        let config = NSImage.SymbolConfiguration(pointSize: 8, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [tint]))
        let image = NSImage(
            systemSymbolName: symbol,
            accessibilityDescription: description
        )?.withSymbolConfiguration(config) ?? NSImage()
        image.isTemplate = false
        return image
    }
}
