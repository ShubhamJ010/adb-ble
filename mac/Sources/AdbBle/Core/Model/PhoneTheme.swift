import Foundation
import SwiftUI

/// Material You wallpaper palette synced from the phone over `CB07` telemetry
/// and cached locally until the next wallpaper change.
struct PhoneTheme: Codable, Equatable, Sendable {
    let primary: UInt32
    let primaryDark: UInt32?
    let primaryContainer: UInt32?
    let secondary: UInt32?
    let tertiary: UInt32?
    let surface: UInt32?

    init(
        primary: UInt32,
        primaryDark: UInt32? = nil,
        primaryContainer: UInt32? = nil,
        secondary: UInt32? = nil,
        tertiary: UInt32? = nil,
        surface: UInt32? = nil
    ) {
        self.primary = primary & 0xFFFFFF
        self.primaryDark = primaryDark.map { $0 & 0xFFFFFF }
        self.primaryContainer = primaryContainer.map { $0 & 0xFFFFFF }
        self.secondary = secondary.map { $0 & 0xFFFFFF }
        self.tertiary = tertiary.map { $0 & 0xFFFFFF }
        self.surface = surface.map { $0 & 0xFFFFFF }
    }

    init?(cborDict dict: [String: Any]) {
        guard let rawPrimary = Self.rgbValue(dict["p"]) else { return nil }
        self.init(
            primary: rawPrimary,
            primaryDark: Self.rgbValue(dict["pd"]),
            primaryContainer: Self.rgbValue(dict["pc"]),
            secondary: Self.rgbValue(dict["s"]),
            tertiary: Self.rgbValue(dict["t"]),
            surface: Self.rgbValue(dict["sf"])
        )
    }

    var primaryColor: Color { Self.color(rgb: primary) }
    var primaryDarkColor: Color? { primaryDark.map(Self.color(rgb:)) }
    var primaryContainerColor: Color? { primaryContainer.map(Self.color(rgb:)) }
    var secondaryColor: Color? { secondary.map(Self.color(rgb:)) }
    var tertiaryColor: Color? { tertiary.map(Self.color(rgb:)) }
    var surfaceColor: Color? { surface.map(Self.color(rgb:)) }

    func adaptivePrimary(for colorScheme: ColorScheme) -> Color {
        if colorScheme == .dark, let dark = primaryDarkColor {
            return dark
        }
        return primaryColor
    }

    static func color(rgb: UInt32) -> Color {
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0
        return Color(.sRGB, red: r, green: g, blue: b, opacity: 1.0)
    }

    static func loadCached(from defaults: UserDefaults, key: String) -> PhoneTheme? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(PhoneTheme.self, from: data)
    }

    func saveCached(to defaults: UserDefaults, key: String) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: key)
        }
    }

    private static func rgbValue(_ value: Any?) -> UInt32? {
        guard let intVal = value as? Int64, intVal >= 0 else { return nil }
        return UInt32(truncatingIfNeeded: intVal) & 0xFFFFFF
    }
}
