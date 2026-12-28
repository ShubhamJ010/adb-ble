import AppKit
import Observation
import SwiftUI

struct WidgetIconWell: View {
    let tint: Color
    var symbol: String?
    var image: NSImage?
    var showsSpinner = false

    var body: some View {
        let wellShape = RoundedRectangle(cornerRadius: 8.5, style: .continuous)
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .clipShape(wellShape)
                    .overlay(wellShape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
            } else {
                wellShape
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.28), tint.opacity(0.10)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay(wellShape.strokeBorder(tint.opacity(0.30), lineWidth: 0.8))
                if showsSpinner {
                    ProgressView()
                        .controlSize(.small)
                        .tint(tint)
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(tint)
                }
            }
        }
        .frame(width: 42, height: 42)
        .shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 1.5)
    }
}
