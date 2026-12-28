import AppKit
import Observation
import SwiftUI

struct NoticePillButtonStyle: ButtonStyle {
    let tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(Capsule())
            .liquidGlass(tint: tint, tintOpacity: 0.45, interactive: true, in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.65), value: configuration.isPressed)
    }
}
