import AppKit
import Observation
import SwiftUI

struct WidgetCircleButton: View {
    let systemImage: String
    let tint: Color
    let label: String
    var tintOpacity: Double = 0.42
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
                .liquidGlass(tint: tint, tintOpacity: tintOpacity, interactive: true, in: Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}
