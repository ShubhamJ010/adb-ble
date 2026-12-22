import SwiftUI

/// Liquid-glass blur and grabber shown at the lower edge of the Device shade
/// while it can still be pulled open.
@Observable
final class ShadeAnimationState {
    var progress: CGFloat = 0
    var isVisible: Bool = false
}

enum ShadeEdgeMetrics {
    static let blurHeight: CGFloat = 62
    static let overlayHeight: CGFloat = 62
    static let handleBottom: CGFloat = 7
}

struct DeviceShadeGlassBlur: View {
    var body: some View {
        glassLayer(tint: Color.black.opacity(0.26))
            .frame(maxWidth: .infinity)
            .frame(height: ShadeEdgeMetrics.blurHeight)
            .mask(smoothFadeMask)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func glassLayer(tint: Color) -> some View {
        if #available(macOS 26.0, *) {
            Rectangle()
                .fill(.clear)
                .glassEffect(.clear.tint(tint), in: .rect(cornerRadius: 0))
        } else {
            Rectangle()
                .fill(.ultraThinMaterial)
        }
    }

    /// Cubic ease-in ramp so opacity enters with zero slope and leaves no visible seam.
    private var smoothFadeMask: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0.00),
                .init(color: .black.opacity(0.02), location: 0.16),
                .init(color: .black.opacity(0.08), location: 0.32),
                .init(color: .black.opacity(0.22), location: 0.48),
                .init(color: .black.opacity(0.45), location: 0.64),
                .init(color: .black.opacity(0.74), location: 0.80),
                .init(color: .black.opacity(0.94), location: 0.92),
                .init(color: .black, location: 1.00),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// Bottom-edge glass blur and grabber pinned directly to the popover's AppKit
/// container bottom so it can never drift or detach during resize/scroll.
struct DeviceShadeEdgeOverlay: View {
    let state: ShadeAnimationState

    var body: some View {
        let progress = min(1, max(0, state.progress))
        let blurOpacity = min(1, max(0, (1 - progress) / 0.18))
        let handleOpacity = min(1, max(0, (1 - progress) / 0.35))
        let canShow = state.isVisible && progress < 0.999

        ZStack(alignment: .bottom) {
            if canShow {
                DeviceShadeGlassBlur()
                    .frame(maxWidth: .infinity)
                    .frame(height: ShadeEdgeMetrics.blurHeight)
                    .opacity(blurOpacity)

                Capsule()
                    .fill(Color.primary.opacity(0.42))
                    .frame(width: 36, height: 3.5)
                    .padding(.bottom, ShadeEdgeMetrics.handleBottom)
                    .opacity(handleOpacity)
                    .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
