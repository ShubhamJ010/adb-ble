import SwiftUI

/// Four equal, compact targets. Icon and label sit side by side so the bar stays
/// short. On macOS 26+ this uses `GlassEffectContainer` + `glassEffectID` so
/// the selected Liquid Glass capsule morphs natively between tabs.
struct AppTabBar: View {
    @Binding var selection: AppTab
    let isConnected: Bool
    @Namespace private var pill
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered: AppTab?

    private let barShape = Capsule(style: .continuous)
    private let pillShape = Capsule(style: .continuous)

    /// Alerts and Clip need the live BLE link, so they only join the bar once
    /// the phone is connected.
    private var visibleTabs: [AppTab] {
        isConnected ? AppTab.allCases : [.device, .settings]
    }

    var body: some View {
        Group {
            if #available(macOS 26.0, *) {
                GlassEffectContainer(spacing: 2) {
                    glassBar
                }
            } else {
                fallbackBar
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
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.80), value: selection)
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.84), value: isConnected)
        .onAppear { keepSelectionVisible() }
        .onChange(of: isConnected) { _, _ in keepSelectionVisible() }
    }

    @available(macOS 26.0, *)
    private var glassBar: some View {
        HStack(spacing: 2) {
            ForEach(visibleTabs) { tab in
                let isSelected = selection == tab
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.80)) {
                        selection = tab
                    }
                } label: {
                    tabLabel(for: tab, isSelected: isSelected, selectedColor: .white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .contentShape(pillShape)
                        .glassEffect(
                            isSelected
                                ? .regular.tint(Color.accentColor.opacity(0.34)).interactive()
                                : .identity,
                            in: .capsule
                        )
                        .glassEffectID(isSelected ? "selectedTab" : tab.rawValue, in: pill)
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hovered = tab
                    } else if hovered == tab {
                        hovered = nil
                    }
                }
                .help(tab.accessibilityTitle)
                .accessibilityLabel(tab.accessibilityTitle)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.06), in: barShape)
    }

    private var fallbackBar: some View {
        HStack(spacing: 2) {
            ForEach(visibleTabs) { tab in
                let isSelected = selection == tab
                Button {
                    selection = tab
                } label: {
                    ZStack {
                        if hovered == tab && !isSelected {
                            pillShape.fill(Color.primary.opacity(0.055))
                        }
                        if isSelected {
                            fallbackSelectedPill
                                .matchedGeometryEffect(id: "tabPill", in: pill)
                        }
                        tabLabel(for: tab, isSelected: isSelected, selectedColor: .white)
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
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .frame(maxWidth: .infinity)
    }

    private func tabLabel(for tab: AppTab, isSelected: Bool, selectedColor: Color = .primary) -> some View {
        HStack(spacing: 5) {
            Image(systemName: tab.icon)
                .font(.system(size: 11, weight: .semibold))
            Text(tab.shortTitle)
                .font(.system(size: 10.5, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(labelColor(for: tab, isSelected: isSelected, selectedColor: selectedColor))
    }

    private func keepSelectionVisible() {
        guard !visibleTabs.contains(selection) else { return }
        selection = .device
    }

    private var fallbackSelectedPill: some View {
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

    private func labelColor(for tab: AppTab, isSelected: Bool, selectedColor: Color) -> Color {
        if isSelected { return selectedColor }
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
