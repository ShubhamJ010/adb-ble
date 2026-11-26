import SwiftUI

/// Four equal, compact targets. Icon and label sit side by side so the bar stays
/// short. On macOS 26 the bar and the selected pill are Liquid Glass; the pill
/// springs between positions while the content crossfades underneath.
struct AppTabBar: View {
    @Binding var selection: AppTab
    let isConnected: Bool
    @Namespace private var pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: AppTab?

    private let barShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    private let pillShape = RoundedRectangle(cornerRadius: 9, style: .continuous)

    /// Alerts and Clip need the live BLE link, so they only join the bar once
    /// the phone is connected.
    private var visibleTabs: [AppTab] {
        isConnected ? AppTab.allCases : [.device, .settings]
    }

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 10) {
                    bar
                        .glassEffect(.regular, in: barShape)
                }
            } else {
                bar
                    .background(.thinMaterial, in: barShape)
                    .overlay(
                        barShape.strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.18), Color.white.opacity(0.03)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.8
                        )
                    )
                    .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
            }
        }
    }

    private var bar: some View {
        HStack(spacing: 2) {
            ForEach(visibleTabs) { tab in
                Button {
                    selection = tab
                } label: {
                    ZStack {
                        if hovered == tab && selection != tab {
                            pillShape.fill(Color.primary.opacity(0.055))
                        }
                        if selection == tab {
                            selectedPill
                                .matchedGeometryEffect(id: "tabPill", in: pill)
                        }
                        HStack(spacing: 5) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11, weight: .semibold))
                            Text(tab.shortTitle)
                                .font(.system(size: 10.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(labelColor(for: tab))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 26)
                    .contentShape(pillShape)
                }
                .buttonStyle(TabPressStyle())
                .onHover { inside in
                    withAnimation(.easeOut(duration: 0.12)) {
                        if inside {
                            hovered = tab
                        } else if hovered == tab {
                            hovered = nil
                        }
                    }
                }
                .help(tab.accessibilityTitle)
                .accessibilityLabel(tab.accessibilityTitle)
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(maxWidth: .infinity)
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.78), value: selection)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84), value: isConnected)
        .onAppear { keepSelectionVisible() }
        .onChange(of: isConnected) { _, _ in keepSelectionVisible() }
    }

    private func keepSelectionVisible() {
        guard !visibleTabs.contains(selection) else { return }
        selection = .device
    }

    @ViewBuilder
    private var selectedPill: some View {
        if #available(macOS 26.0, *) {
            pillShape
                .fill(Color.accentColor.opacity(0.38))
                .glassEffect(
                    .regular.tint(Color.accentColor.opacity(0.55)).interactive(),
                    in: pillShape
                )
                .overlay(
                    pillShape.strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.42), Color.white.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
                )
        } else {
            pillShape
                .fill(
                    LinearGradient(
                        colors: [Color.accentColor.opacity(0.95), Color.accentColor.opacity(0.72)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    pillShape.strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.45), Color.white.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.8
                    )
                )
                .shadow(color: Color.accentColor.opacity(0.30), radius: 4, y: 1)
        }
    }

    private func labelColor(for tab: AppTab) -> Color {
        if selection == tab { return .white }
        if hovered == tab { return .primary }
        return .secondary
    }
}

private struct TabPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}
