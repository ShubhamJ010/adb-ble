import SwiftUI

struct SetupLiquidPrimaryButtonStyle: ButtonStyle {
    var cornerRadius: CGFloat = actionCornerRadius

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.isEnabled) var isEnabled
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let isDark = colorScheme == .dark
        let labelColor = isDark
            ? Color(red: 0.68, green: 0.86, blue: 1.0)
            : Color.accentColor
        let rim = Color.accentColor.opacity(isDark ? 0.55 : 0.40)

        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(labelColor)
            .padding(.horizontal, 18)
            .frame(minHeight: 36)
            .background {
                if reduceTransparency {
                    shape.fill(Color.accentColor.opacity(isDark ? 0.30 : 0.16))
                } else {
                    shape.fill(Color.accentColor.opacity(configuration.isPressed ? (isDark ? 0.36 : 0.24) : (isDark ? 0.22 : 0.14)))
                }
            }
            .setupGlass(
                tint: .accentColor,
                tintOpacity: isDark ? 0.30 : 0.20,
                interactive: true,
                in: shape
            )
            .overlay(shape.strokeBorder(rim, lineWidth: 0.9))
            .shadow(color: Color.accentColor.opacity(isDark ? 0.22 : 0.12), radius: 6, y: 2)
            .opacity(isEnabled ? (configuration.isPressed ? 0.92 : 1.0) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
