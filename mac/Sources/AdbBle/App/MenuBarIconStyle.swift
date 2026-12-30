import AppKit

enum MenuBarIconStyle {
    struct SoundNotice: Equatable {
        let symbol: String
        let title: String
        let tint: NSColor

        static let dnd = SoundNotice(symbol: "moon.fill", title: "DND", tint: .systemPurple)

        static func forRinger(_ mode: RingerMode) -> SoundNotice {
            switch mode {
            case .normal:
                return SoundNotice(symbol: "speaker.wave.2.fill", title: "Ring", tint: .systemGreen)
            case .vibrate:
                return SoundNotice(symbol: "iphone.radiowaves.left.and.right", title: "Vibrate", tint: .systemIndigo)
            case .silent:
                return SoundNotice(symbol: "speaker.slash.fill", title: "Silent", tint: .systemOrange)
            }
        }
    }

    enum ProfileBadge: Equatable {
        case dnd
        case silent
    }

    /// DND always takes precedence over Silent; both respect `showSoundProfileBadge`.
    static func activeProfileBadge(for model: AppModel) -> ProfileBadge? {
        guard model.settings.showSoundProfileBadge else { return nil }
        if model.notifications.isPhoneDndOn { return .dnd }
        if model.device.ringerMode == .silent { return .silent }
        return nil
    }

    struct Style {
        let symbol: String
        let title: String?
        let tintColor: NSColor?
        /// Native dimmed look (button.appearsDisabled) for waiting states —
        /// macOS menu-bar convention, no custom tint/animation needed.
        let dimmed: Bool
        /// Small DND/Silent badge overlapping the battery glyph's top-right.
        /// Only set when the glyph is the battery itself.
        let profileBadge: ProfileBadge?

        init(
            symbol: String, title: String?, tintColor: NSColor? = nil,
            dimmed: Bool = false, profileBadge: ProfileBadge? = nil
        ) {
            self.symbol = symbol
            self.title = title
            self.tintColor = tintColor
            self.dimmed = dimmed
            self.profileBadge = profileBadge
        }
    }

    enum Motion: String {
        case pulse
    }

    /// Which status-item glyph should animate, if any. Only active scans
    /// pulse; backoff waits stay static (30fps swaps cost ~36% CPU via
    /// NSStatusItem replicant redraws — measured).
    static func motion(for model: AppModel) -> Motion? {
        guard model.link.bluetoothOK else { return nil }
        if model.link.isProbing { return .pulse }
        return nil
    }

    static func resolve(for model: AppModel) -> Style {
        guard model.link.bluetoothOK else {
            return Style(symbol: "bluetooth.slash", title: "BT Off", tintColor: .systemRed)
        }

        if model.link.isProbing {
            return Style(symbol: "dot.radiowaves.left.and.right", title: nil)
        }

        if model.settings.isSmartAutoSync {
            switch model.link.smartLinkPhase {
            case .reconnecting:
                if !model.link.isGattConnected {
                    return Style(
                        symbol: "dot.radiowaves.left.and.right",
                        title: model.device.isAdbConnected ? "ADB" : nil,
                        dimmed: true
                    )
                }
            case .sleeping, .off:
                if !model.link.isGattConnected {
                    return Style(
                        symbol: "antenna.radiowaves.left.and.right.slash",
                        title: model.device.isAdbConnected ? "ADB" : nil,
                        dimmed: true
                    )
                }
            case .connected:
                break
            }
        } else if !model.link.isGattConnected {
            // Still useful over Wi-Fi only, so say so instead of going blank.
            return Style(
                symbol: "antenna.radiowaves.left.and.right.slash",
                title: model.device.isAdbConnected ? "ADB" : nil,
                dimmed: true
            )
        }

        let unread = model.settings.isNotifForwardEnabled ? model.notifications.menuBarNotificationCount : 0

        guard model.link.isGattConnected else {
            return unread > 0
                ? Style(symbol: "bell.badge.fill", title: "\(unread)")
                : Style(symbol: model.link.menuIcon, title: nil)
        }

        let pct = model.device.batteryPct

        if let pct {
            let tint: NSColor? = model.device.isCharging ? .systemGreen : (pct <= 10 ? .systemRed : (pct <= 20 ? .systemOrange : nil))
            let title = unread > 0 ? "\(pct)% · \(unread)" : "\(pct)%"
            let isBatterySymbol = !(unread > 0 && !model.device.isCharging)
            let symbol = isBatterySymbol
                ? batterySymbol(for: pct, charging: model.device.isCharging)
                : "bell.badge.fill"
            return Style(
                symbol: symbol, title: title, tintColor: tint,
                profileBadge: isBatterySymbol ? activeProfileBadge(for: model) : nil
            )
        }

        if model.device.isCharging {
            return Style(
                symbol: "battery.100percent.bolt",
                title: unread > 0 ? "\(unread)" : nil,
                tintColor: .systemGreen,
                profileBadge: activeProfileBadge(for: model)
            )
        }

        return unread > 0
            ? Style(symbol: "bell.badge.fill", title: "\(unread)")
            : Style(symbol: model.link.menuIcon, title: nil)
    }

    /// Closest valid SF Symbol for a battery percentage.
    static func batterySymbol(for pct: Int, charging: Bool) -> String {
        if charging {
            return "battery.100percent.bolt"
        }
        switch pct {
        case 0..<13:   return "battery.0percent"
        case 13..<38:  return "battery.25percent"
        case 38..<63:  return "battery.50percent"
        case 63..<88:  return "battery.75percent"
        default:       return "battery.100percent"
        }
    }
}
