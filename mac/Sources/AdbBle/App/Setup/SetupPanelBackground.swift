import SwiftUI

struct SetupPanelBackground: View {
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SetupWizardLayout.cornerRadius, style: .continuous)
        if reduceTransparency {
            shape.fill(Color(nsColor: .windowBackgroundColor))
        } else if #available(macOS 26.0, *) {
            Rectangle()
                .fill(.clear)
                .glassEffect(.regular, in: shape)
        } else {
            shape
                .fill(.ultraThinMaterial)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.8))
        }
    }
}
