import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

/// The whole mirror window: a glass frame with the phone picture inside.
/// No chrome — closing is ⌘Esc, starting is automatic on open.
struct MirrorWindowView: View {
    @Bindable var session: MirrorSession
    @Bindable var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive
    private var isFlipBlurred: Bool {
        !reduceMotion && session.isRotating
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
    }

    private var videoShape: RoundedRectangle {
        // Concentric with the outer 22pt frame at 8pt padding (22 - 8).
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    var body: some View {
        let theme = model.phoneTheme
        let frameTint = theme?.adaptivePrimary(for: colorScheme) ?? .teal
        let secondaryTint = theme?.secondaryColor ?? frameTint
        let tertiaryTint = theme?.tertiaryColor ?? secondaryTint
        let rimHighlight = colorScheme == .dark
            ? (theme?.primaryContainerColor ?? theme?.surfaceColor ?? frameTint)
            : frameTint
        let innerBezel = theme?.primaryDarkColor ?? theme?.primaryContainerColor ?? frameTint

        let activePackage = session.singleAppPackage ?? session.requestedSingleAppPackage

        return ZStack {
            VStack(spacing: 0) {
                if let activePackage {
                    SingleAppStatusBar(
                        title: model.appLabel(forPackage: activePackage),
                        topEdgeColor: session.topEdgeColor
                    )
                    .frame(height: MirrorPanelController.singleAppStatusBarHeight)
                }
                MirrorVideoCanvas(session: session, roundCorners: activePackage == nil)
            }
            .clipShape(videoShape)
            .scaleEffect(isFlipBlurred ? 1.03 : 1.0)
                .blur(radius: isFlipBlurred ? 20 : 0)
                .overlay {
                    if isFlipBlurred {
                        videoShape
                            .fill(.ultraThinMaterial)
                            .opacity(0.28)
                            .transition(.opacity)
                    }
                }
                .animation(
                    reduceMotion ? nil : .easeOut(duration: isFlipBlurred ? 0.12 : 0.24),
                    value: isFlipBlurred
                )

            if let overlay = activeOverlay {
                MirrorStateOverlay(
                    state: overlay,
                    theme: theme,
                    fallbackTint: frameTint,
                    typedCount: session.lockedTypedCount,
                    hoverToWake: model.isMirrorHoverFocusEnabled
                )
                .clipShape(videoShape)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .overlay(
            videoShape.strokeBorder(
                (appearsActive ? innerBezel : secondaryTint).opacity(appearsActive ? 0.65 : 0.20),
                lineWidth: 1
            )
        )
        .animation(.easeOut(duration: 0.18), value: activeOverlay)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            shape.fill(
                LinearGradient(
                    colors: appearsActive
                        ? [frameTint.opacity(0.46), secondaryTint.opacity(0.40)]
                        : [secondaryTint.opacity(0.24), secondaryTint.opacity(0.18)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
        )
        .liquidGlass(
            tint: appearsActive ? frameTint : secondaryTint,
            tintOpacity: appearsActive ? 0.42 : 0.18,
            in: shape
        )
        .overlay(shape.strokeBorder(Color.black.opacity(0.32), lineWidth: 1))
        .overlay(
            shape
                .inset(by: 0.75)
                .strokeBorder(
                    LinearGradient(
                        colors: appearsActive
                            ? [rimHighlight.opacity(0.90), tertiaryTint.opacity(0.70)]
                            : [secondaryTint.opacity(0.38), secondaryTint.opacity(0.32)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: appearsActive ? 1.75 : 1.0
                )
        )
        .overlay(
            MirrorMicGlowOverlay(
                isActive: session.isMicActive,
                level: session.micLevel,
                appearsActive: appearsActive,
                shape: shape
            )
        )
        // Clip everything (glass backdrop included) to the rounded frame:
        // the window alpha becomes the rounded shape, so the panel shadow
        // follows the curve instead of outlining a square.
        .clipShape(shape)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: appearsActive)
        .accessibilityLabel("Phone mirror")
    }

    private var activeOverlay: MirrorOverlayState? {
        if model.isGattConnected && model.phoneScreenStateKnown && !model.isPhoneScreenOn {
            return .asleep
        }
        if model.isGattConnected && model.isPhoneLocked && session.isBlackFrame {
            return .lockedPin
        }
        if session.isBlackFrame {
            return .privateScreen
        }
        return nil
    }
}

private enum MirrorOverlayState: Equatable {
    case asleep
    case lockedPin
    case privateScreen
}

/// Dark-orange privacy-indicator glow along the upper rim of the glass
/// bezel while the Mac microphone is actively linked to Android. Stays slim
/// vertically and widens sideways along the rim with incoming mic beats.
private struct MirrorMicGlowOverlay: View {
    let isActive: Bool
    let level: Double
    let appearsActive: Bool
    let shape: RoundedRectangle

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var micOrange: Color {
        Color(red: 1.0, green: 0.45, blue: 0.05)
    }

    var body: some View {
        let clamped = min(1.0, max(0.0, level))
        let spread = 0.28 + 0.70 * clamped
        let leftEdge = max(0.0, 0.5 - spread * 0.5)
        let rightEdge = min(1.0, 0.5 + spread * 0.5)
        let washOpacity = (0.26 + 0.22 * clamped) * (appearsActive ? 1.0 : 0.55)
        let rimOpacity = min(1.0, (0.80 + 0.20 * clamped) * (appearsActive ? 1.0 : 0.55))
        let bloomOpacity = (0.40 + 0.45 * clamped) * (appearsActive ? 1.0 : 0.50)

        let horizontalMask = LinearGradient(
            stops: [
                .init(color: .clear, location: leftEdge),
                .init(color: .white, location: 0.5),
                .init(color: .clear, location: rightEdge)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )

        return ZStack {
            LinearGradient(
                colors: [
                    micOrange.opacity(washOpacity),
                    micOrange.opacity(washOpacity * 0.30),
                    .clear
                ],
                startPoint: .top,
                endPoint: UnitPoint(x: 0.5, y: 0.09)
            )
            shape
                .inset(by: 0.75)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            micOrange.opacity(rimOpacity),
                            micOrange.opacity(rimOpacity * 0.28),
                            .clear
                        ],
                        startPoint: .top,
                        endPoint: UnitPoint(x: 0.5, y: 0.11)
                    ),
                    lineWidth: 2.75
                )
                .shadow(color: micOrange.opacity(bloomOpacity), radius: 7 + 4 * clamped, y: 1)
        }
        .mask(horizontalMask)
        .opacity(isActive ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: clamped)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: isActive)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct MirrorStateOverlay: View {
    let state: MirrorOverlayState
    let theme: PhoneTheme?
    let fallbackTint: Color
    let typedCount: Int
    let hoverToWake: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var primary: Color {
        theme?.adaptivePrimary(for: colorScheme) ?? fallbackTint
    }

    private var secondary: Color {
        theme?.secondaryColor ?? primary.opacity(0.8)
    }

    private var tertiary: Color {
        theme?.tertiaryColor ?? primary.opacity(0.6)
    }

    var body: some View {
        ZStack {
            MirrorWallpaperBackdrop(
                primary: primary,
                secondary: secondary,
                tertiary: tertiary,
                container: theme?.primaryContainerColor ?? primary
            )

            GlassGroup(spacing: 14) {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(
                                RadialGradient(
                                    colors: [primary.opacity(0.28), primary.opacity(0.06)],
                                    center: .center,
                                    startRadius: 2,
                                    endRadius: 30
                                )
                            )
                            .frame(width: 58, height: 58)

                        Image(systemName: symbolName)
                            .font(.system(size: 24, weight: .semibold))
                            .foregroundStyle(primary, secondary)
                            .symbolRenderingMode(.palette)
                            .symbolReplaceTransition()
                            .symbolEffect(
                                .pulse,
                                options: .repeating,
                                isActive: state == .asleep && !reduceMotion
                            )
                    }
                    .frame(width: 58, height: 58)
                    .liquidGlass(tint: primary, tintOpacity: 0.30, in: Circle())
                    .scaleEffect(state == .lockedPin && typedCount > 0 ? 0.96 : 1.0)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.7),
                        value: typedCount
                    )

                    VStack(spacing: 4) {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.96))

                        Text(subtitle)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.70))
                            .multilineTextAlignment(.center)
                    }

                    bottomAccessory
                }
                .padding(.horizontal, 20)
            }
        }
    }

    @ViewBuilder
    private var bottomAccessory: some View {
        switch state {
        case .asleep:
            Label(
                hoverToWake ? "Hover or click to wake" : "Click to wake",
                systemImage: hoverToWake ? "cursorarrow.motionlines" : "hand.tap"
            )
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.80))
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .liquidGlass(tint: primary, tintOpacity: 0.16, in: Capsule())

        case .lockedPin:
            if typedCount > 0 {
                MirrorPinDotsPill(count: typedCount, primary: primary, secondary: secondary)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            } else {
                Text("Type on Mac · ⏎ to unlock")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .liquidGlass(tint: primary, tintOpacity: 0.16, in: Capsule())
            }

        case .privateScreen:
            Text("Biometrics on phone · Esc Back")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .liquidGlass(tint: primary, tintOpacity: 0.16, in: Capsule())
        }
    }

    private var symbolName: String {
        switch state {
        case .asleep: return "moon.zzz.fill"
        case .lockedPin: return "lock.fill"
        case .privateScreen: return "lock.shield.fill"
        }
    }

    private var title: String {
        switch state {
        case .asleep: return "Phone Asleep"
        case .lockedPin: return "Phone Locked"
        case .privateScreen: return "Private Screen"
        }
    }

    private var subtitle: String {
        switch state {
        case .asleep:
            return "Display is off to save battery"
        case .lockedPin:
            return typedCount > 0 ? "Press ⏎ to unlock · ⌫ to edit" : "Enter PIN or password"
        case .privateScreen:
            return "Protected by Android · input active"
        }
    }
}

/// Ambient Material You wallpaper aura behind the mirror overlay.
private struct MirrorWallpaperBackdrop: View {
    let primary: Color
    let secondary: Color
    let tertiary: Color
    let container: Color

    var body: some View {
        ZStack {
            if #available(macOS 15.0, *) {
                MeshGradient(
                    width: 3,
                    height: 3,
                    points: [
                        [0.0, 0.0], [0.5, 0.0], [1.0, 0.0],
                        [0.0, 0.5], [0.5, 0.5], [1.0, 0.5],
                        [0.0, 1.0], [0.5, 1.0], [1.0, 1.0],
                    ],
                    colors: [
                        primary.opacity(0.32), container.opacity(0.22), secondary.opacity(0.26),
                        tertiary.opacity(0.22), Color.black.opacity(0.68), primary.opacity(0.24),
                        secondary.opacity(0.24), Color.black.opacity(0.75), tertiary.opacity(0.28),
                    ]
                )
            } else {
                LinearGradient(
                    colors: [primary.opacity(0.26), Color.black.opacity(0.72), secondary.opacity(0.24)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

            Rectangle()
                .fill(.ultraThinMaterial)
                .opacity(0.72)

            Rectangle()
                .fill(Color.black.opacity(0.34))
        }
    }
}

/// Spring-animated masked PIN/password dots pill for blind lockscreen typing.
private struct MirrorPinDotsPill: View {
    let count: Int
    let primary: Color
    let secondary: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<min(count, 16), id: \.self) { index in
                Circle()
                    .fill(index.isMultiple(of: 2) ? primary : secondary)
                    .overlay(Circle().fill(Color.white.opacity(0.55)).padding(1.5))
                    .frame(width: 8, height: 8)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
            if count > 16 {
                Text("+\(count - 16)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .liquidGlass(tint: primary, tintOpacity: 0.24, in: Capsule())
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.68), value: count)
    }
}

/// Synthetic status-bar strip shown above single-app mirrors (virtual displays
/// have no Android status bar). Bleeds the sampled top-edge color of the app.
private struct SingleAppStatusBar: View {
    let title: String
    let topEdgeColor: MirrorTopEdgeColor?

    var body: some View {
        let bg = topEdgeColor.map { Color(red: $0.red, green: $0.green, blue: $0.blue) } ?? Color.black
        let isLight = (topEdgeColor?.luminance ?? 0) > 0.55
        ZStack {
            bg
            Text(title.uppercased())
                .font(.system(size: 9.5, weight: .semibold))
                .tracking(1.1)
                .foregroundStyle(isLight ? Color.black.opacity(0.72) : Color.white.opacity(0.78))
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.25), value: topEdgeColor)
    }
}

/// Isolates 60fps `latestFrame` updates so `MirrorWindowView` (glass frame,
/// overlays, blur state) never re-evaluates on every decoded video frame.
private struct MirrorVideoCanvas: View {
    let session: MirrorSession
    let roundCorners: Bool

    var body: some View {
        if let frame = session.latestFrame {
            MirrorVideoView(buffer: frame, roundCorners: roundCorners)
        } else {
            Color.black.opacity(0.01)
        }
    }
}

/// The decoded phone picture as layer contents. CIImage-as-contents and
/// IOSurface-as-contents both rendered black for VT buffers on this OS
/// (verified offscreen against a red test frame), so frames go through one
/// shared CIContext to CGImage on a background queue (coalescing to latest
/// frame) so the main thread never blocks on image conversion. The view never
/// hit-tests, so mouse and key events reach the hosting view instantly.
private struct MirrorVideoView: NSViewRepresentable {
    let buffer: CVPixelBuffer
    let roundCorners: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let view = MirrorVideoPassthroughView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.cornerRadius = roundCorners ? 14 : 0
        view.layer?.masksToBounds = true
        context.coordinator.layer = view.layer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let targetRadius: CGFloat = roundCorners ? 14 : 0
        if nsView.layer?.cornerRadius != targetRadius {
            nsView.layer?.cornerRadius = targetRadius
        }
        context.coordinator.layer = nsView.layer
        context.coordinator.enqueue(buffer)
    }

    final class Coordinator: @unchecked Sendable {
        private static let ciContext = CIContext()
        private let renderQueue = DispatchQueue(label: "adbble.mirror-render", qos: .userInteractive)
        private let lock = NSLock()
        private var pendingBuffer: CVPixelBuffer?
        private var isRendering = false
        @MainActor weak var layer: CALayer?

        func enqueue(_ buffer: CVPixelBuffer) {
            lock.lock()
            pendingBuffer = buffer
            let shouldStart = !isRendering
            if shouldStart {
                isRendering = true
            }
            lock.unlock()
            guard shouldStart else { return }
            renderQueue.async { [weak self] in
                self?.drainNext()
            }
        }

        private func drainNext() {
            while true {
                lock.lock()
                let next = pendingBuffer
                pendingBuffer = nil
                guard let buffer = next else {
                    isRendering = false
                    lock.unlock()
                    return
                }
                lock.unlock()

                let image = CIImage(cvPixelBuffer: buffer)
                guard let cgImage = Self.ciContext.createCGImage(image, from: image.extent) else {
                    continue
                }
                DispatchQueue.main.async { [weak self] in
                    guard let layer = self?.layer else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer.contents = cgImage
                    CATransaction.commit()
                }
            }
        }
    }
}

private final class MirrorVideoPassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
