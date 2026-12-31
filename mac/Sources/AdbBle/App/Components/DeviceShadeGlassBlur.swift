import SwiftUI

/// Liquid-glass blur shown at the lower edge of the Device shade while it can
/// still be pulled open.
@Observable
final class ShadeAnimationState {
    var progress: CGFloat = 0
    var isVisible: Bool = false
    /// Forwarded when scrolling past closed (negative) or open (positive); `nil` releases back to rest.
    @ObservationIgnored var onOverscroll: ((Double?) -> Void)?
    /// Direct non-accumulating stretch target driven by shade snap spring overshoot.
    @ObservationIgnored var onSpringBounce: ((Double) -> Void)?
}

enum ShadeEdgeMetrics {
    /// Visible frosted span above the popover bottom (53 -> 64, ~+21%).
    static let blurHeight: CGFloat = 64
    /// Hidden overflow past the left/right clip so the side glass rims stay
    /// outside the popover while the bottom edge keeps its native lensing.
    static let horizontalBleed: CGFloat = 18
    static let overlayHeight: CGFloat = blurHeight
    /// Bottom-most sliver where the glass fades out, hiding the white rim
    /// hairline while preserving the refraction above it.
    static let rimFade: CGFloat = 3
}

struct DeviceShadeGlassBlur: View {
    var body: some View {
        glassLayer(tint: Color.black.opacity(0.32))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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

    /// Smooth ease-in fade so the lensing visibly blurs content between the
    /// visible edge and the bottom of the collapsed pane without a hard seam.
    /// The last few points fade out to hide only the specular rim hairline.
    private var smoothFadeMask: some View {
        let fadeStart = 1 - ShadeEdgeMetrics.rimFade / ShadeEdgeMetrics.overlayHeight
        return LinearGradient(
            stops: [
                .init(color: .clear, location: 0.00),
                .init(color: .black.opacity(0.10), location: 0.14),
                .init(color: .black.opacity(0.30), location: 0.30),
                .init(color: .black.opacity(0.58), location: 0.48),
                .init(color: .black.opacity(0.84), location: 0.68),
                .init(color: .black.opacity(0.96), location: 0.84),
                .init(color: .black, location: fadeStart),
                .init(color: .clear, location: 1.00),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// Bottom-edge glass blur pinned directly to the popover's AppKit
/// container bottom so it can never drift or detach during resize/scroll.
struct DeviceShadeEdgeOverlay: View {
    let state: ShadeAnimationState

    var body: some View {
        let progress = min(1, max(0, state.progress))
        let blurOpacity = min(1, max(0, (1 - progress) / 0.18))
        let canShow = state.isVisible && progress < 0.999

        ZStack(alignment: .bottom) {
            if state.isVisible {
                DeviceShadeGlassBlur()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(canShow ? blurOpacity : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
