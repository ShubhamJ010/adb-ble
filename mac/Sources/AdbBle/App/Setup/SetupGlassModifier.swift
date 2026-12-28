import SwiftUI

struct SetupGlassModifier<S: InsettableShape>: ViewModifier {
    let tint: Color?
    var tintOpacity: Double = 0.28
    var interactive = false
    let shape: S

    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color.primary.opacity(0.06), in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7))
        } else if #available(macOS 26.0, *) {
            let base: Glass = tint.map { .regular.tint($0.opacity(tintOpacity)) } ?? .regular
            content.glassEffect(interactive ? base.interactive() : base, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8))
        }
    }
}
