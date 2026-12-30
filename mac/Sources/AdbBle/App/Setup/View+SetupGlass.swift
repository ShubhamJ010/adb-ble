import SwiftUI

extension View {
    func setupGlass<S: InsettableShape>(
        tint: Color? = nil,
        tintOpacity: Double = 0.28,
        interactive: Bool = false,
        in shape: S
    ) -> some View {
        modifier(SetupGlassModifier(tint: tint, tintOpacity: tintOpacity, interactive: interactive, shape: shape))
    }

    /// Native glass button style with a squircle border on macOS 26+.
    @ViewBuilder
    func setupGlassButtonStyle(_ shape: ButtonBorderShape = .roundedRectangle(radius: actionCornerRadius)) -> some View {
        if #available(macOS 26.0, *) {
            buttonStyle(.glass).buttonBorderShape(shape)
        } else {
            buttonStyle(.bordered).buttonBorderShape(shape)
        }
    }
}
