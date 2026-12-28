import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

struct MirrorPinDotsPill: View {
    let count: Int
    let tint: Color

    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var body: some View {
        HStack(spacing: 7) {
            ForEach(0..<min(count, 16), id: \.self) { _ in
                Circle()
                    .fill(tint)
                    .frame(width: 7, height: 7)
                    .transition(.scale(scale: 0.4).combined(with: .opacity))
            }
            if count > 16 {
                Text("+\(count - 16)")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .liquidGlass(tint: tint, tintOpacity: 0.18, clear: true, in: Capsule())
        .animation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.68), value: count)
    }
}
