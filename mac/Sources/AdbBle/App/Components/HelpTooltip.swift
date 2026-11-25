import SwiftUI

struct HelpTooltip: View {
    let tooltip: String
    @State private var isHovered = false

    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(isHovered ? Color.primary : Color.secondary.opacity(0.55))
            .contentShape(Circle())
            .help(tooltip)
            .onHover { isHovered = $0 }
    }
}
