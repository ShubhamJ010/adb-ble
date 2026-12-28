import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SetupWelcomeArt: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(Color.accentColor.opacity(0.10))
                .frame(width: 108, height: 108)

            Capsule()
                .fill(Color.primary.opacity(0.14))
                .frame(width: 74, height: 2)

            HStack(spacing: 18) {
                artTile("laptopcomputer", tint: .accentColor, width: 52, height: 52, symbolSize: 27)
                artTile("iphone.gen3", tint: .green, width: 40, height: 52, symbolSize: 21)
            }

            Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
                .shadow(color: Color.accentColor.opacity(0.7), radius: 4)
        }
        .frame(width: 132, height: 122)
        .accessibilityHidden(true)
    }

    func artTile(_ symbol: String, tint: Color, width: CGFloat, height: CGFloat, symbolSize: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Image(systemName: symbol)
            .font(.system(size: symbolSize, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: width, height: height)
            .background(Color.primary.opacity(0.07), in: shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.7))
    }
}
