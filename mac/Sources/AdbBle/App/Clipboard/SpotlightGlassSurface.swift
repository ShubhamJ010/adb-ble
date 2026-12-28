import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct SpotlightGlassSurface: View {
    let cornerRadius: CGFloat
    let isHeader: Bool

    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Environment(\.colorSchemeContrast) var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let tintOpacity: Double = isHeader ? 0.44 : 0.18
        ZStack {
            shape.fill(Color.black.opacity(0.30))
                .shadow(color: .black.opacity(0.36), radius: isHeader ? 22 : 24, x: 0, y: 12)

            if reduceTransparency {
                shape.fill(Color(white: 0.14))
            } else {
                SpotlightBackdropBlur(cornerRadius: cornerRadius)
                shape.fill(Color.black.opacity(tintOpacity))
                shape.fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.08),
                            .clear,
                            Color.black.opacity(0.12)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }

            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(contrast == .increased ? 0.60 : 0.40),
                        Color.white.opacity(0.08),
                        Color.white.opacity(0.20)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.9
            )
        }
        .allowsHitTesting(false)
    }
}
