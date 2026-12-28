import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

extension View {
    @ViewBuilder
    func spotlightGlassMaterialize() -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffectTransition(.materialize)
        } else {
            self.transition(.opacity)
        }
    }

    func spotlightGlass(
        cornerRadius: CGFloat,
        isHeader: Bool,
        glassID: String,
        namespace: Namespace.ID
    ) -> some View {
        modifier(
            SpotlightGlassModifier(
                cornerRadius: cornerRadius,
                isHeader: isHeader,
                glassID: glassID,
                namespace: namespace
            )
        )
    }
}
