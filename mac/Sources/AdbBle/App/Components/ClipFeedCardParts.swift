import AppKit
import SwiftUI

struct SyncFlowLane: View {
    let tint: Color
    let isLive: Bool
    let isFlashing: Bool
    let isHolding: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let live = isLive && !isHolding
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !live || reduceMotion)) { timeline in
            let elapsed = timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                Capsule()
                    .fill(tint.opacity(isFlashing || isHolding ? 0.6 : 0.18))
                    .frame(height: 2)

                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { index in
                        let phase = isHolding
                            ? (elapsed - Double(index) * 0.45) * (.pi / 0.9)
                            : (elapsed - Double(index) * 0.15) * (.pi / 0.9)
                        let yOffset: CGFloat = (live && !reduceMotion) ? CGFloat(sin(phase)) * 2.0 : 0
                        Circle()
                            .fill(tint)
                            .frame(width: isHolding ? 3.2 : 3, height: isHolding ? 3.2 : 3)
                            .opacity(live ? 1 : isHolding ? 0.5 : 0.35)
                            .offset(y: yOffset)
                    }
                }
            }
            .frame(width: 54, height: 10)
            .scaleEffect(x: isFlashing ? 1.06 : 1, y: 1, anchor: .center)
            .animation(.easeOut(duration: 0.3), value: isFlashing || isHolding)
        }
    }
}
