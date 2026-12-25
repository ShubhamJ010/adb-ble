import AppKit
import Observation
import SwiftUI

/// Sound-profile badge (Ring/Vibrate/Silent + tint), icon-only at 32pt to
/// match the notification row. Do Not Disturb overrides the ringer profile:
/// the phone reports Silent under DND, and the moon glyph reads as the
/// stronger state. The mode name is the tooltip/accessibility label.
struct SoundProfileBadge: View {
    let ringerMode: RingerMode?
    var isDnd: Bool = false

    private var icon: String {
        if isDnd { return "moon.fill" }
        switch ringerMode {
        case .normal:  return "speaker.wave.2.fill"
        case .vibrate: return "iphone.radiowaves.left.and.right"
        case .silent:  return "speaker.slash.fill"
        case .none:    return "speaker.wave.2"
        }
    }

    private var label: String {
        if isDnd { return "Do Not Disturb" }
        switch ringerMode {
        case .normal:  return "Ring"
        case .vibrate: return "Vibrate"
        case .silent:  return "Silent"
        case .none:    return "Sound"
        }
    }

    private var tint: Color {
        if isDnd { return .purple }
        switch ringerMode {
        case .normal:  return .green
        case .vibrate: return .indigo
        case .silent:  return .orange
        case .none:    return .secondary
        }
    }

    var body: some View {
        LiquidGlassCircleSymbolBadge(
            systemImage: icon,
            tint: tint,
            size: 32,
            symbolSize: 15.5,
            tintOpacity: 0.46,
            trigger: label
        )
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Smooth capsule button used in the disconnected/reconnecting link card.
struct LinkActionButtonStyle: ButtonStyle {
    var prominent: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, prominent: prominent)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let prominent: Bool
        @State private var isHovered = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            if #available(macOS 26.0, *) {
                let glass: Glass = prominent
                    ? .regular.tint(Color.accentColor.opacity(0.42)).interactive()
                    : .regular.interactive()
                configuration.label
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .glassEffect(glass, in: Capsule())
                    .scaleEffect((configuration.isPressed && !reduceMotion) ? 0.96 : 1.0)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72),
                        value: configuration.isPressed
                    )
            } else {
                configuration.label
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(prominent ? Color.white : Color.primary)
                    .padding(.horizontal, 11)
                    .frame(height: 25)
                    .background(background)
                    .overlay(border)
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                    .shadow(
                        color: prominent
                            ? Color.accentColor.opacity(configuration.isPressed ? 0.12 : (isHovered ? 0.30 : 0.18))
                            : .clear,
                        radius: configuration.isPressed ? 2 : 5,
                        y: configuration.isPressed ? 1 : 2
                    )
                    .scaleEffect((configuration.isPressed && !reduceMotion) ? 0.96 : 1.0)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72),
                        value: configuration.isPressed
                    )
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 0.14),
                        value: isHovered
                    )
                    .onHover { isHovered = $0 }
            }
        }

        @ViewBuilder
        private var background: some View {
            if prominent {
                Capsule().fill(
                    LinearGradient(
                        colors: [
                            Color.accentColor.opacity(configuration.isPressed ? 0.85 : (isHovered ? 1.0 : 0.94)),
                            Color.accentColor.opacity(configuration.isPressed ? 0.72 : (isHovered ? 0.88 : 0.80))
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            } else {
                Capsule().fill(
                    Color.primary.opacity(
                        configuration.isPressed ? 0.14 : (isHovered ? 0.11 : 0.07)
                    )
                )
            }
        }

        private var border: some View {
            Capsule().strokeBorder(
                LinearGradient(
                    colors: prominent
                        ? [Color.white.opacity(isHovered ? 0.34 : 0.24), Color.white.opacity(0.05)]
                        : [Color.primary.opacity(isHovered ? 0.18 : 0.11), Color.primary.opacity(0.05)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.75
            )
        }
    }
}

struct LinkRetryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "arrow.clockwise")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .frame(height: 36)
                .liquidGlass(tint: .blue, tintOpacity: 0.24, interactive: true, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// Small ring spinner tinted to the link state.
struct LoadingRing: View {
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { timeline in
            let angle = reduceMotion
                ? 0
                : (timeline.date.timeIntervalSinceReferenceDate / 0.85)
                    .truncatingRemainder(dividingBy: 1.0) * 360.0
            ZStack {
                Circle()
                    .stroke(tint.opacity(0.16), lineWidth: 1.6)
                Circle()
                    .trim(from: 0, to: 0.3)
                    .stroke(tint, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .rotationEffect(.degrees(angle))
            }
            .frame(width: 12, height: 12)
        }
    }
}

/// Shared glass-marble shading & blended rim for circular notification badges.
struct MarbleCircleOverlay: View {
    var body: some View {
        ZStack {
            // Subtle spherical depth: soft shadow along the lower-right limb
            Circle()
                .fill(
                    RadialGradient(
                        colors: [.clear, .clear, Color.black.opacity(0.24)],
                        center: UnitPoint(x: 0.35, y: 0.3),
                        startRadius: 2,
                        endRadius: 14
                    )
                )

            // Top-left glossy marble specular highlight
            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color.white.opacity(0.52), Color.white.opacity(0.12), .clear],
                        center: UnitPoint(x: 0.30, y: 0.24),
                        startRadius: 0,
                        endRadius: 9
                    )
                )

            // Blended translucent rim so edges melt smoothly into the glass pill
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.50),
                            Color.white.opacity(0.10),
                            Color.white.opacity(0.24),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
        }
        .allowsHitTesting(false)
    }
}

/// `+N` marble circle shown when more than five apps have notifications.
struct NotifOverflowIcon: View {
    let count: Int
    var size: CGFloat = 20

    var body: some View {
        Text("+\(count)")
            .font(.system(size: 8.5, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(MarbleCircleOverlay())
            .clipShape(Circle())
            .shadow(color: .black.opacity(0.22), radius: 2.5, y: 1)
            .help(count == 1 ? "1 more app with notifications" : "\(count) more apps with notifications")
            .accessibilityLabel("\(count) more apps with notifications")
    }
}

/// Small circular app icon styled as a blended glass marble in the notification stack.
struct NotifAppIcon: View {
    let hash: UInt16
    let label: String
    let epoch: Int
    var size: CGFloat = 20

    var body: some View {
        let _ = epoch // subscribe to icon downloads
        let marble = IconCache.shared.cachedMarbleAppIcon(for: hash)
        let baseColor = marble.map { Color(nsColor: $0.mainColor) } ?? fallbackColor

        ZStack {
            Circle()
                .fill(.ultraThinMaterial)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            baseColor.opacity(0.38),
                            baseColor.opacity(0.78),
                        ],
                        center: UnitPoint(x: 0.35, y: 0.3),
                        startRadius: 1,
                        endRadius: size * 0.65
                    )
                )

            if let marble {
                Image(nsImage: marble.image)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(marble.strippedBackground ? 0.92 : 1.06)
            } else if let initial = label.first {
                Text(String(initial))
                    .font(.system(size: size * 0.52, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: size * 0.48))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        // Softly feather the outer edge so the marble blends smoothly into the glass pill
        .mask(
            RadialGradient(
                stops: [
                    .init(color: .white, location: 0.0),
                    .init(color: .white, location: 0.84),
                    .init(color: .white.opacity(0.75), location: 0.96),
                    .init(color: .clear, location: 1.0),
                ],
                center: .center,
                startRadius: 0,
                endRadius: size * 0.5
            )
        )
        .overlay(MarbleCircleOverlay())
        .clipShape(Circle())
        .shadow(color: .black.opacity(0.24), radius: 2.5, y: 1)
        .help(label)
        .accessibilityLabel(label)
    }

    private var fallbackColor: Color {
        let palette: [Color] = [.blue, .green, .orange, .pink, .indigo, .teal]
        return palette[Int(hash) % palette.count]
    }
}
