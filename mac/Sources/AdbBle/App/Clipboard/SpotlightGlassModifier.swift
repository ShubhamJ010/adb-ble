import SwiftUI

struct SpotlightGlassModifier: ViewModifier {
    let cornerRadius: CGFloat
    let isHeader: Bool

    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @Environment(\.colorSchemeContrast) var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26.0, *), !reduceTransparency {
            content
                .background {
                    if isHeader {
                        shape.fill(headerFadeGradient)
                            .allowsHitTesting(false)
                    } else {
                        bodyFrostBackground(shape: shape)
                    }
                }
                .glassEffect(.clear, in: shape)
                .shadow(
                    color: .black.opacity(isHeader ? 0.32 : 0.38),
                    radius: isHeader ? 20 : 26,
                    x: 0,
                    y: isHeader ? 10 : 12
                )
        } else {
            content.background {
                SpotlightGlassSurface(cornerRadius: cornerRadius, isHeader: isHeader)
            }
        }
    }

    private var headerFadeGradient: LinearGradient {
        let high = contrast == .increased
        return LinearGradient(
            stops: [
                .init(color: .black, location: 0.0),
                .init(color: .black.opacity(high ? 1.0 : 0.97), location: 0.25),
                .init(color: .black.opacity(high ? 0.96 : 0.88), location: 0.40),
                .init(color: .black.opacity(high ? 0.88 : 0.77), location: 0.52),
                .init(color: .black.opacity(high ? 0.75 : 0.62), location: 0.64),
                .init(color: .black.opacity(high ? 0.58 : 0.44), location: 0.75),
                .init(color: .black.opacity(high ? 0.38 : 0.26), location: 0.85),
                .init(color: .black.opacity(high ? 0.18 : 0.10), location: 0.93),
                .init(color: .black.opacity(0.0), location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private func bodyFrostBackground(shape: RoundedRectangle) -> some View {
        // Light feathered inner frost keeps the card clearly see-through
        // like Spotlight while preserving pure `.clear` edge lensing.
        ZStack {
            SpotlightBackdropBlur(cornerRadius: max(0, cornerRadius - 10))
                .opacity(contrast == .increased ? 0.78 : 0.45)
                .mask {
                    RoundedRectangle(
                        cornerRadius: max(0, cornerRadius - 12),
                        style: .continuous
                    )
                    .padding(12)
                    .blur(radius: 10)
                }
            shape.fill(Color.black.opacity(contrast == .increased ? 0.38 : 0.16))
        }
        .clipShape(shape)
        .allowsHitTesting(false)
    }
}
