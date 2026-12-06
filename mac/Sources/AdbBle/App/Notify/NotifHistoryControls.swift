import SwiftUI

struct ClearAllIconButton: View {
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(isHovered ? Color.red : Color.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Circle())
                .liquidGlass(
                    tint: isHovered ? .red : nil,
                    tintOpacity: isHovered ? 0.28 : 0.10,
                    interactive: true,
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.06 : 1.0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: isHovered)
        .onHover { isHovered = $0 }
        .help("Clear all notifications")
        .accessibilityLabel("Clear all notifications")
    }
}

struct NotifActionPillButton: View {
    let title: String
    var tint: Color = .accentColor
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let pillShape = Capsule(style: .continuous)

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(isHovered ? 1.0 : 0.92))
                .padding(.horizontal, 11)
                .padding(.vertical, 4.5)
                .background {
                    RadialGradient(
                        colors: [
                            tint.opacity(isHovered ? 0.30 : 0.0),
                            tint.opacity(isHovered ? 0.10 : 0.0),
                            .clear,
                        ],
                        center: .center,
                        startRadius: 2,
                        endRadius: 48
                    )
                }
                .clipShape(pillShape)
                .contentShape(pillShape)
                .modifier(NotifPillGlassModifier(tint: tint, isHovered: isHovered, shape: pillShape))
        }
        .buttonStyle(NotifPillPressStyle(reduceMotion: reduceMotion))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

private struct NotifPillGlassModifier: ViewModifier {
    let tint: Color
    let isHovered: Bool
    let shape: Capsule

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(
                    (isHovered
                        ? Glass.regular.tint(tint.opacity(0.28))
                        : Glass.regular.tint(Color.white.opacity(0.10)))
                        .interactive(),
                    in: shape
                )
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .background((isHovered ? tint.opacity(0.16) : Color.primary.opacity(0.06)), in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isHovered ? 0.42 : 0.24),
                                Color.white.opacity(0.05),
                                tint.opacity(isHovered ? 0.24 : 0.06),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.6
                    )
                )
                .shadow(color: .black.opacity(0.14), radius: 3, y: 1)
        }
    }
}

private struct NotifPillPressStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72), value: configuration.isPressed)
    }
}
