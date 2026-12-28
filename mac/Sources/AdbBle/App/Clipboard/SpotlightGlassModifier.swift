import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct SpotlightGlassModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isHeader: Bool
    let glassID: String
    let namespace: Namespace.ID

    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Environment(\.colorSchemeContrast) var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *), !reduceTransparency {
            content
                .background {
                    if isHeader {
                        shape.fill(
                            LinearGradient(
                                stops: [
                                    .init(color: Color.black.opacity(0.94), location: 0.0),
                                    .init(color: Color.black.opacity(0.80), location: 0.30),
                                    .init(color: Color.black.opacity(0.38), location: 0.62),
                                    .init(color: Color.black.opacity(0.0), location: 1.0),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    } else {
                        // Feathered inner frost: keeps the outer ~12pt rim and
                        // corners pure `.clear` glass while softening text behind rows.
                        ZStack {
                            SpotlightBackdropBlur(cornerRadius: max(0, cornerRadius - 10))
                                .opacity(contrast == .increased ? 0.92 : 0.68)
                                .mask {
                                    RoundedRectangle(
                                        cornerRadius: max(0, cornerRadius - 12),
                                        style: .continuous
                                    )
                                    .padding(12)
                                    .blur(radius: 10)
                                }
                            shape.fill(Color.black.opacity(contrast == .increased ? 0.42 : 0.20))
                        }
                        .clipShape(shape)
                        .allowsHitTesting(false)
                    }
                }
                .glassEffect(.clear, in: shape)
                .liquidGlassID(glassID, in: namespace)
                .overlay {
                    if isHeader {
                        shape.strokeBorder(
                            LinearGradient(
                                colors: edgeColors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.5
                        )
                        .allowsHitTesting(false)
                    }
                }
                .shadow(color: .black.opacity(isHeader ? 0.34 : 0.38), radius: 26, x: 0, y: 12)
        } else {
            content.background {
                SpotlightGlassSurface(cornerRadius: cornerRadius, isHeader: isHeader)
            }
        }
    }

    var edgeColors: [Color] {
        [
            Color.white.opacity(0.14),
            Color.white.opacity(0.02),
            Color.white.opacity(0.10),
        ]
    }
}
