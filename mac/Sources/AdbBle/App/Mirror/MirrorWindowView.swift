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
            if session.phase == .live, let frame = session.latestFrame {
                MirrorVideoView(buffer: frame)
                    .clipShape(videoShape)
            } else {
                Text(statusText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(16)
            }
        }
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

    private var statusText: String {
        switch session.phase {
        case .failed(let message):
            return message
        case .needsScrcpy:
            return "scrcpy is missing — brew install scrcpy, then ⌘R"
        default:
            return session.phase.statusLabel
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
