import SwiftUI

/// The Device tab's mirror button: a circular two-tone liquid-wave tile
/// tinted by the phone's Material You wallpaper theme (`PhoneTheme`).
/// Always tappable: with ADB down the tap starts the ADB connect and the
/// window opens once the first video frame is live. While starting or waiting
/// on ADB, the liquid wave animates continuously instead of using a spinner.
struct ScrcpyLaunchTile: View {
    let isEnabled: Bool
    let isLoading: Bool
    var isAudioOnlyActive: Bool = false
    let theme: PhoneTheme?
    let errorText: String?
    let isPocketAlways: Bool
    let isPocketVisible: Bool
    var onAudioOnly: (() -> Void)? = nil
    let onOpen: () -> Void

    private var isRemoveAction: Bool { isPocketAlways && isPocketVisible }
    private var title: String {
        isRemoveAction ? "Remove" : "Mirror"
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    @State private var isAudioHovered = false

    private let size: CGFloat = 46

    var body: some View {
        let base = theme?.adaptivePrimary(for: colorScheme) ?? .teal
        let showAudioButton = onAudioOnly != nil && (isHovered || isAudioOnlyActive)

        ZStack(alignment: .topTrailing) {
            Button(action: onOpen) {
                VStack(spacing: 4) {
                    tileBody()

                    Text(title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 96)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText)
            .opacity(isEnabled || isLoading ? 1 : 0.48)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(title)
            .accessibilityValue(isLoading ? "Starting" : (isEnabled ? "Ready" : "ADB disconnected"))
            .accessibilityHint(accessibilityHint)

            if let onAudioOnly {
                GlassGroup(spacing: 0) {
                    Button(action: onAudioOnly) {
                        Image(systemName: isAudioOnlyActive ? "waveform" : "headphones")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isAudioOnlyActive ? .white : base)
                            .symbolReplaceTransition()
                            .frame(width: 24, height: 24)
                            .background(
                                Circle().fill(isAudioOnlyActive ? base.opacity(0.62) : Color.clear)
                            )
                            .liquidGlass(
                                tint: base,
                                tintOpacity: isAudioOnlyActive ? 0.52 : (isAudioHovered ? 0.42 : 0.28),
                                interactive: true,
                                clear: false,
                                in: Circle()
                            )
                            .overlay(
                                Circle().strokeBorder(
                                    (isAudioOnlyActive ? Color.white : base).opacity(
                                        isAudioHovered || isAudioOnlyActive ? 0.70 : 0.48
                                    ),
                                    lineWidth: 0.85
                                )
                            )
                            .shadow(color: .black.opacity(0.30), radius: 5, y: 2)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
                .compositingGroup()
                .scaleEffect(showAudioButton ? (isAudioHovered ? 1.08 : 1.0) : 0.55)
                .opacity(showAudioButton ? 1.0 : 0.0)
                .padding(.top, -7)
                .padding(.trailing, -9)
                .allowsHitTesting(showAudioButton)
                .onHover { hovering in
                    withAnimation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.78)) {
                        isAudioHovered = hovering
                    }
                }
                .help(isAudioOnlyActive ? "Stop audio passthrough" : "Audio only (phone → Mac)")
                .accessibilityLabel(
                    isAudioOnlyActive ? "Stop audio passthrough" : "Audio only passthrough"
                )
                .accessibilityHidden(!showAudioButton)
                .zIndex(10)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.78), value: showAudioButton)
        .onHover { hovering in
            withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.78)) {
                isHovered = hovering
            }
        }
    }

    private func tileBody() -> some View {
        let base = theme?.adaptivePrimary(for: colorScheme) ?? .teal
        let lowerFill = theme?.primaryContainerColor ?? base
        let rimOpacity = isLoading ? 0.52 : (isHovered ? 0.45 : 0.18)
        let waveLevel: CGFloat = 0.55 + (isHovered && !isLoading ? -0.025 : 0)

        return ZStack {
            // Subtle frost (+15%) over the clear glass base (static outside TimelineView)
            Circle()
                .fill(.ultraThinMaterial)
                .opacity(0.18)

            if isRemoveAction {
                Image(systemName: "xmark")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(base)
            } else {
                // Diffused SVG color leak into the frost
                ScrcpyMark()
                    .frame(width: 24, height: 24)
                    .scaleEffect(1.18)
                    .blur(radius: 6)
                    .opacity(isHovered || isLoading ? 0.52 : 0.38)
                    .offset(y: isHovered && !isLoading ? -0.5 : 0)

                // Scrcpy logo SVG below the wave
                ScrcpyMark()
                    .frame(width: 24, height: 24)
                    .offset(y: isHovered && !isLoading ? -0.5 : 0)

                // Only the wave shapes animate at 30fps while loading; heavy blur/glass stays static.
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
                    let crestOpacity = (isHovered || isLoading ? 0.85 : 0.58) * pulse

                    ZStack {
                        MirrorWaveFillShape(level: waveLevel, amplitude: amplitude, phase: phase, offsetY: bob)
                            .fill(lowerFill.opacity(colorScheme == .dark ? 0.26 : 0.22))

                        MirrorWaveCrestShape(level: waveLevel, amplitude: amplitude, phase: phase, offsetY: bob)
                            .stroke(
                                Color.white.opacity(crestOpacity),
                                style: StrokeStyle(lineWidth: 1.1, lineCap: .round)
                            )
                    }
                }
            }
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
        if isRemoveAction { return "Removes the mirror window" }
        if isPocketAlways { return "Opens the mirror in always-on pocket mode" }
        return isEnabled ? "Opens the phone mirror window" : "Connects ADB, then opens the mirror"
    }

    private var helpText: String {
        if isRemoveAction { return "Remove the mirror window" }
        if isPocketAlways { return "Show the mirror" }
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
