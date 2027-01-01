import SwiftUI

/// Outline of the tilted phone frame in pocket-window coordinates (top-left
/// origin). The pocket glass cannot use `rotationEffect` on a child of
/// `GlassEffectContainer` (the container drops it), so the rotation is baked
/// into this path instead.
struct PocketSlabShape: Shape {
    let phoneSize: CGSize
    let rotationDegrees: CGFloat
    let center: CGPoint
    let cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let base = Path(
            roundedRect: CGRect(
                x: -phoneSize.width / 2,
                y: -phoneSize.height / 2,
                width: phoneSize.width,
                height: phoneSize.height),
            cornerRadius: cornerRadius,
            style: .continuous)
        let placed = base.applying(
            CGAffineTransform(rotationAngle: rotationDegrees * .pi / 180))
        return placed.offsetBy(dx: center.x, dy: center.y)
    }
}

/// Mirror slab glass + pocket Apps tab in one `GlassEffectContainer` on
/// macOS 26+. Both use the same regular glass tier with no union: proximity
/// morphing draws the native concave Liquid Glass neck as the tab slides out
/// of the mirror edge. Must stay behind the phone content layer.
@available(macOS 26.0, *)
struct MirrorPocketGlassLayer: View {
    @Bindable var model: AppModel
    let windowSize: CGSize
    let slabShape: PocketSlabShape
    let tint: Color
    let tintOpacity: Double
    let tabCenter: CGPoint
    let isRevealed: Bool
    let side: MirrorPanelController.SnapSide
    let actions: MirrorPocketTabActions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isMounted = false
    @State private var progress: CGFloat = 0
    @State private var unmountTask: Task<Void, Never>?

    static let morphSpacing: CGFloat = 36

    var body: some View {
        let glass = Glass.regular.tint(tint.opacity(tintOpacity))

        GlassEffectContainer(spacing: Self.morphSpacing) {
            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(width: windowSize.width, height: windowSize.height)
                    .glassEffect(glass, in: slabShape)
                if isMounted {
                    tabButton(glass: glass)
                        .allowsHitTesting(isRevealed)
                }
            }
            .frame(width: windowSize.width, height: windowSize.height, alignment: .topLeading)
        }
        .frame(width: windowSize.width, height: windowSize.height, alignment: .topLeading)
        .onAppear {
            if isRevealed {
                isMounted = true
                progress = 1
            }
        }
        .onChange(of: isRevealed) { _, revealed in
            unmountTask?.cancel()
            unmountTask = nil
            if revealed {
                let wasMounted = isMounted
                isMounted = true
                if reduceMotion {
                    progress = 1
                } else {
                    if !wasMounted { progress = 0 }
                    unmountTask = Task { @MainActor in
                        guard !Task.isCancelled, isRevealed else { return }
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.74)) {
                            progress = 1
                        }
                    }
                }
            } else {
                if reduceMotion {
                    progress = 0
                    isMounted = false
                } else {
                    withAnimation(.easeIn(duration: 0.16)) {
                        progress = 0
                    }
                    unmountTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(180))
                        guard !Task.isCancelled, !isRevealed else { return }
                        isMounted = false
                    }
                }
            }
        }
        .onDisappear {
            unmountTask?.cancel()
            unmountTask = nil
        }
    }

    /// Grows in place from a small point anchored on the mirror's corner edge
    /// out into the settled tab position. Unmounted when hidden so Liquid Glass
    /// renders zero blob or neck at rest.
    @ViewBuilder
    private func tabButton(glass: Glass) -> some View {
        let clamped = max(0, progress)
        let scale = 0.18 + 0.82 * clamped
        let opacity = Double(min(1, clamped * 2.0))
        let anchor = UnitPoint(x: side == .right ? 0.82 : 0.18, y: 0.82)

        MirrorPocketTabButton(model: model, side: side, actions: actions)
            .glassEffect(glass, in: Circle())
            .opacity(opacity)
            .scaleEffect(scale, anchor: anchor)
            .position(x: tabCenter.x, y: tabCenter.y)
    }
}
