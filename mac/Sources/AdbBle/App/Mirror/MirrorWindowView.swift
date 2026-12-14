import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

/// The whole mirror window: a glass frame with the phone picture inside.
/// No chrome — closing is Esc/⌘W, starting is automatic on open.
struct MirrorWindowView: View {
    @Bindable var session: MirrorSession
    @Bindable var model: AppModel
    @Environment(\.colorScheme) private var colorScheme

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 22, style: .continuous)
    }

    private var videoShape: RoundedRectangle {
        // Concentric with the outer 22pt frame at 8pt padding (22 - 8).
        RoundedRectangle(cornerRadius: 14, style: .continuous)
    }

    var body: some View {
        let frameTint = model.phoneTheme?.adaptivePrimary(for: colorScheme) ?? .teal
        return ZStack {
            if let frame = session.latestFrame {
                MirrorVideoView(buffer: frame)
                    .clipShape(videoShape)
            } else {
                Color.black.opacity(0.01)
                    .clipShape(videoShape)
            }

            if let overlay = activeOverlay {
                MirrorStateOverlay(
                    state: overlay,
                    tint: frameTint,
                    typedCount: session.lockedTypedCount,
                    hoverToWake: model.isMirrorHoverFocusEnabled
                )
                .clipShape(videoShape)
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: activeOverlay)
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(shape.fill(Color.black.opacity(0.22)))
        .liquidGlass(tint: frameTint, tintOpacity: 0.14, in: shape)
        // Clip everything (glass backdrop included) to the rounded frame:
        // the window alpha becomes the rounded shape, so the panel shadow
        // follows the curve instead of outlining a square.
        .clipShape(shape)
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

private struct MirrorStateOverlay: View {
    let state: MirrorOverlayState
    let tint: Color
    let typedCount: Int
    let hoverToWake: Bool

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .overlay(Color.black.opacity(0.32))
                .overlay(
                    RadialGradient(
                        colors: [tint.opacity(0.20), .clear],
                        center: .center,
                        startRadius: 10,
                        endRadius: 170
                    )
                )

            VStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(tint.opacity(0.20))
                        .frame(width: 52, height: 52)
                    Circle()
                        .strokeBorder(tint.opacity(0.45), lineWidth: 1)
                        .frame(width: 52, height: 52)
                    Image(systemName: symbolName)
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(tint)
                }

                VStack(spacing: 4) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.95))
                    Text(subtitle)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .multilineTextAlignment(.center)
                }

                if state == .lockedPin, typedCount > 0 {
                    Text(String(repeating: "•", count: typedCount))
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .tracking(3)
                        .foregroundStyle(.white.opacity(0.95))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.white.opacity(0.12)))
                        .overlay(Capsule().strokeBorder(tint.opacity(0.4), lineWidth: 0.8))
                } else if state == .privateScreen {
                    Text("Biometrics on phone · Esc Back")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
            }
            .padding(20)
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
        case .lockedPin: return "Locked · Enter PIN"
        case .privateScreen: return "Private Screen"
        }
    }

    private var subtitle: String {
        switch state {
        case .asleep:
            return hoverToWake ? "Hover or click to wake" : "Click to wake"
        case .lockedPin:
            return typedCount > 0
                ? "Press Enter to unlock · Backspace to edit"
                : "Type PIN or password · Enter to unlock"
        case .privateScreen:
            return "Protected by Android · input active"
        }
    }
}

/// The decoded phone picture as layer contents. CIImage-as-contents and
/// IOSurface-as-contents both rendered black for VT buffers on this OS
/// (verified offscreen against a red test frame), so frames go through one
/// shared CIContext to CGImage. The view never hit-tests, so mouse and key
/// events reach the hosting view instantly.
private struct MirrorVideoView: NSViewRepresentable {
    let buffer: CVPixelBuffer

    private static let context = CIContext()

    func makeNSView(context: Context) -> NSView {
        let view = MirrorVideoPassthroughView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspect
        view.layer?.backgroundColor = NSColor.black.cgColor
        view.layer?.cornerRadius = 14
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let image = CIImage(cvPixelBuffer: buffer)
        if let cgImage = Self.context.createCGImage(image, from: image.extent) {
            nsView.layer?.contents = cgImage
        }
    }
}

private final class MirrorVideoPassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
