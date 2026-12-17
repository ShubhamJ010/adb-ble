import SwiftUI

/// The Device tab's mirror button: a circular two-tone liquid-wave tile
/// tinted by the phone's Material You wallpaper theme (`PhoneTheme`).
/// Always tappable: with ADB down the tap starts the ADB connect and the
/// window opens once the first video frame is live. While starting or waiting
/// on ADB, the liquid wave animates continuously instead of using a spinner.
struct ScrcpyLaunchTile: View {
    let isEnabled: Bool
    let isLoading: Bool
    let theme: PhoneTheme?
    let errorText: String?
    let onOpen: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false

    private let size: CGFloat = 38

    var body: some View {
        Button(action: onOpen) {
            VStack(spacing: 3) {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isLoading || reduceMotion)) { timeline in
                    let t = timeline.date.timeIntervalSinceReferenceDate
                    let phase: CGFloat = isLoading && !reduceMotion
                        ? CGFloat((t * 3.4).truncatingRemainder(dividingBy: .pi * 2))
                        : 0.45
                    let bob: CGFloat = isLoading && !reduceMotion
                        ? CGFloat(sin(t * 2.6)) * 1.3
                        : 0
                    let amplitude: CGFloat = isLoading && !reduceMotion
                        ? 2.4
                        : (isHovered ? 2.0 : 1.55)
                    let pulse: Double = isLoading && reduceMotion
                        ? (0.55 + 0.35 * sin(t * 3.0))
                        : 1.0

                    tileBody(phase: phase, bob: bob, amplitude: amplitude, pulse: pulse)
                }

                Text("Mirror")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 96)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                isHovered = hovering
            }
        }
        .help(helpText)
        .opacity(isEnabled || isLoading ? 1 : 0.48)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Mirror")
        .accessibilityValue(isLoading ? "Starting" : (isEnabled ? "Ready" : "ADB disconnected"))
        .accessibilityHint(accessibilityHint)
    }

    private func tileBody(phase: CGFloat, bob: CGFloat, amplitude: CGFloat, pulse: Double) -> some View {
        let base = theme?.adaptivePrimary(for: colorScheme) ?? .teal
        let lowerFill = theme?.primaryContainerColor ?? base
        let crestOpacity = (isHovered || isLoading ? 0.85 : 0.58) * pulse
        let rimOpacity = isLoading ? 0.52 : (isHovered ? 0.45 : 0.18)
        let waveLevel: CGFloat = 0.55 + (isHovered && !isLoading ? -0.025 : 0)

        return ZStack {
            // Subtle frost (+15%) over the clear glass base
            Circle()
                .fill(.ultraThinMaterial)
                .opacity(0.18)

            // Diffused SVG color leak into the frost
            ScrcpyMark()
                .frame(width: 21, height: 21)
                .scaleEffect(1.18)
                .blur(radius: 6)
                .opacity(isHovered || isLoading ? 0.52 : 0.38)
                .offset(y: (isHovered && !isLoading ? -0.5 : 0) + bob * 0.25)

            // Scrcpy logo SVG below the wave
            ScrcpyMark()
                .frame(width: 21, height: 21)
                .offset(y: (isHovered && !isLoading ? -0.5 : 0) + bob * 0.25)

            // See-through lower liquid wave washing over the bottom of the SVG
            MirrorWaveFillShape(level: waveLevel, amplitude: amplitude, phase: phase, offsetY: bob)
                .fill(lowerFill.opacity(colorScheme == .dark ? 0.26 : 0.22))

            // Crisp wave horizon line
            MirrorWaveCrestShape(level: waveLevel, amplitude: amplitude, phase: phase, offsetY: bob)
                .stroke(
                    Color.white.opacity(crestOpacity),
                    style: StrokeStyle(lineWidth: 1.1, lineCap: .round)
                )
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .liquidGlass(
            tint: base,
            tintOpacity: isHovered || isLoading ? 0.35 : 0.27,
            interactive: true,
            clear: true,
            in: Circle()
        )
        .overlay(
            Circle()
                .strokeBorder(
                    Color.white.opacity(rimOpacity),
                    lineWidth: isHovered || isLoading ? 1.0 : 0.75
                )
        )
        .shadow(color: base.opacity(isHovered || isLoading ? 0.24 : 0), radius: 5, y: 1)
    }

    private var accessibilityHint: String {
        return isEnabled ? "Opens the phone mirror window" : "Connects ADB, then opens the mirror"
    }

    private var helpText: String {
        if let errorText, !errorText.isEmpty {
            return errorText
        }
        if isLoading {
            return "Starting phone mirror…"
        }
        guard isEnabled else { return "Connect ADB, then mirror" }
        return "Mirror the phone in its own window"
    }
}

private struct MirrorWaveFillShape: Shape {
    var level: CGFloat
    var amplitude: CGFloat
    var phase: CGFloat
    var offsetY: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(amplitude, phase) }
        set {
            amplitude = min(max(newValue.first, 0), 6)
            phase = newValue.second.truncatingRemainder(dividingBy: .pi * 2)
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = MirrorWaveCrestShape(level: level, amplitude: amplitude, phase: phase, offsetY: offsetY)
            .path(in: rect)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

private struct MirrorWaveCrestShape: Shape {
    var level: CGFloat
    var amplitude: CGFloat
    var phase: CGFloat
    var offsetY: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(amplitude, phase) }
        set {
            amplitude = min(max(newValue.first, 0), 6)
            phase = newValue.second.truncatingRemainder(dividingBy: .pi * 2)
        }
    }

    func path(in rect: CGRect) -> Path {
        let midY = rect.height * level + offsetY
        let step: CGFloat = 1.5
        var path = Path()
        var x: CGFloat = 0
        while x <= rect.width + step {
            let clampedX = min(x, rect.width)
            let progress = clampedX / max(rect.width, 1)
            let y = midY + sin(progress * .pi * 2 + phase) * amplitude
            if x == 0 {
                path.move(to: CGPoint(x: clampedX, y: y))
            } else {
                path.addLine(to: CGPoint(x: clampedX, y: y))
            }
            x += step
        }
        return path
    }
}
