import AppKit
import Observation
import SwiftUI

struct ElasticSliverIndicator: View {
    let count: Int
    let progress: CGFloat
    let tint: Color
    let isDragging: Bool
    let onTap: () -> Void

    @Environment(\.accessibilityReduceMotion) var reduceMotion

    static let trackWidth: CGFloat = 44
    static let trackHeight: CGFloat = 2.5

    var body: some View {
        let clamped = min(CGFloat(max(0, count - 1)), max(0, progress))
        let frac = clamped - floor(clamped)
        let midPeak = reduceMotion ? 0 : sin(frac * .pi)
        let baseWidth = max(14, Self.trackWidth / CGFloat(max(1, count)))
        let thumbWidth = min(Self.trackWidth, baseWidth + midPeak * 12)
        let travel = max(0, Self.trackWidth - thumbWidth)
        let ratio = count > 1 ? clamped / CGFloat(count - 1) : 0
        let leftOffset = ratio * travel

        Button(action: onTap) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.10))
                    .frame(width: Self.trackWidth, height: Self.trackHeight)

                thumb(width: thumbWidth)
                    .offset(x: leftOffset)
            }
            .frame(width: Self.trackWidth + 16, height: 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Switch active widget")
        .accessibilityLabel("Switch active widget")
        .accessibilityValue("\(Int(clamped.rounded()) + 1) of \(count)")
        .animation(
            isDragging ? nil : (reduceMotion ? .easeOut(duration: 0.16) : .spring(response: 0.30, dampingFraction: 0.84)),
            value: clamped
        )
    }

    @ViewBuilder
    func thumb(width: CGFloat) -> some View {
        let shape = Capsule()
        let base = shape
            .fill(tint)
            .frame(width: width, height: Self.trackHeight)
        if #available(macOS 26.0, *) {
            base
                .glassEffect(.regular.tint(tint), in: shape)
                .shadow(color: tint.opacity(0.45), radius: 3, y: 0)
        } else {
            base
                .shadow(color: tint.opacity(0.55), radius: 3, y: 0)
        }
    }
}
