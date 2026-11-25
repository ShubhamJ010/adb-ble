import SwiftUI

struct ClearAllIconButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isHovered ? Color.red : Color.secondary)
                .frame(width: 22, height: 22)
                .background(
                    Circle()
                        .fill(isHovered ? Color.red.opacity(0.14) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.06 : 1.0)
        .animation(.easeInOut(duration: 0.14), value: isHovered)
        .onHover { isHovered = $0 }
        .help("Clear all notifications")
        .accessibilityLabel("Clear all notifications")
    }
}

struct NotifActionPillButton: View {
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(isHovered ? 1.0 : 0.88))
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .background(
                    Color.primary.opacity(isHovered ? 0.13 : 0.08),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
