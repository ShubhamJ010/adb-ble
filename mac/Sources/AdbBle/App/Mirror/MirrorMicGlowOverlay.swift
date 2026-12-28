import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

struct MirrorMicGlowOverlay: View {
    let isActive: Bool
    let level: Double
    let appearsActive: Bool
    let shape: RoundedRectangle

    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var micOrange: Color {
        Color(red: 1.0, green: 0.45, blue: 0.05)
    }

    var body: some View {
        let clamped = min(1.0, max(0.0, level))
        let spread = 0.36 + 0.64 * clamped
        let leftEdge = max(0.0, 0.5 - spread * 0.5)
        let rightEdge = min(1.0, 0.5 + spread * 0.5)
        let washOpacity = (0.34 + 0.24 * clamped) * (appearsActive ? 1.0 : 0.65)
        let rimOpacity = min(1.0, (0.88 + 0.12 * clamped) * (appearsActive ? 1.0 : 0.65))
        let bloomOpacity = (0.50 + 0.45 * clamped) * (appearsActive ? 1.0 : 0.60)

        let horizontalMask = LinearGradient(
            stops: [
                .init(color: .clear, location: leftEdge),
                .init(color: .white, location: 0.5),
                .init(color: .clear, location: rightEdge)
            ],
            startPoint: .leading,
            endPoint: .trailing
        )

        return ZStack(alignment: .top) {
            ZStack {
                LinearGradient(
                    colors: [
                        micOrange.opacity(washOpacity),
                        micOrange.opacity(washOpacity * 0.32),
                        .clear
                    ],
                    startPoint: .top,
                    endPoint: UnitPoint(x: 0.5, y: 0.11)
                )
                shape
                    .inset(by: 0.75)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                micOrange.opacity(rimOpacity),
                                micOrange.opacity(rimOpacity * 0.32),
                                .clear
                            ],
                            startPoint: .top,
                            endPoint: UnitPoint(x: 0.5, y: 0.14)
                        ),
                        lineWidth: 3.25
                    )
                    .shadow(color: micOrange.opacity(bloomOpacity), radius: 8 + 5 * clamped, y: 1)
            }
            .mask(horizontalMask)
            .opacity(isActive ? 1 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: clamped)

            if isActive {
                HStack(spacing: 5) {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(micOrange)
                    HStack(spacing: 2) {
                        ForEach(0..<3, id: \.self) { idx in
                            let weight = idx == 1 ? 1.0 : 0.72
                            Capsule()
                                .fill(micOrange)
                                .frame(
                                    width: 2.2,
                                    height: max(3.5, (4.0 + 9.0 * clamped) * weight)
                                )
                        }
                    }
                    .frame(height: 12)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: clamped)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.black.opacity(0.32)))
                .liquidGlass(tint: micOrange, tintOpacity: 0.28, clear: false, in: Capsule())
                .overlay(Capsule().strokeBorder(micOrange.opacity(0.60), lineWidth: 0.75))
                .shadow(color: micOrange.opacity(0.42), radius: 6, y: 1)
                .padding(.top, 10)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .scale(scale: 0.85, anchor: .top).combined(with: .opacity)
                )
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.82), value: isActive)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
