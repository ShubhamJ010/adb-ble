import SwiftUI

struct SetupEmblem: View {
    let symbol: String
    var tint: Color = .accentColor
    var isActive = false
    var size: CGFloat = 52
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(tint)
            .symbolReplaceTransition()
            .symbolEffect(.bounce, value: symbol)
            .symbolEffect(.pulse, options: .repeating, isActive: isActive && !reduceMotion)
            .frame(width: size, height: size)
            .setupGlass(tint: tint, tintOpacity: 0.24, in: Circle())
            .accessibilityHidden(true)
    }
}
