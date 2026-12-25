import AdbBleControl
import AppKit
import SwiftUI

/// Native Settings section for local agent control, matching `Phones` and
/// `System` via `SettingSectionHeader` / `SettingCard` / `SettingRow`.
/// Enabled by default with no status dots or decorative chrome.
struct AIAgenticSection: View {
    @Binding var isEnabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false
    @State private var isExpanded = false
    @State private var copyTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Agent control", icon: "terminal")

            SettingCard {
                SettingToggle(
                    title: "Allow local agents",
                    subtitle: "Let coding agents connect ADB and move phone files",
                    isOn: $isEnabled
                )

                SettingDivider()

                SettingRow(
                    title: "Setup prompt",
                    subtitle: "Paste into any coding agent to connect it"
                ) {
                    GlassGroup(spacing: 6) {
                        HStack(spacing: 6) {
                            copyButton
                            expandButton
                        }
                    }
                }

                if isExpanded {
                    promptPreview
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
                        )
                }
            }
            .animation(
                reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.22),
                value: isExpanded
            )
        }
        .onDisappear {
            copyTask?.cancel()
        }
    }

    private var copyButton: some View {
        Button(action: copyPrompt) {
            HStack(spacing: 5) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10.5, weight: .semibold))
                    .symbolReplaceTransition()
                Text(copied ? "Copied" : "Copy")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(copied ? Color.green : Color.primary.opacity(0.9))
            .frame(minWidth: 66)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .buttonStyle(AgentGlassButtonStyle(isCopied: copied))
        .accessibilityLabel(copied ? "Setup prompt copied" : "Copy agent setup prompt")
    }

    private var expandButton: some View {
        Button {
            if reduceMotion {
                isExpanded.toggle()
            } else {
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.22)) {
                    isExpanded.toggle()
                }
            }
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 180 : 0))
                .frame(width: 26, height: 26)
        }
        .buttonStyle(AgentGlassIconButtonStyle())
        .accessibilityLabel(isExpanded ? "Hide setup prompt" : "Preview setup prompt")
    }

    private var promptPreview: some View {
        VStack(spacing: 0) {
            SettingDivider()

            Text(ControlSocketConfig.cavemanPrompt)
                .font(.system(size: 10.5, design: .monospaced))
                .lineSpacing(3.5)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .background(
                    Color.primary.opacity(0.035),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.7)
                )
                .padding(.vertical, 10)
        }
    }

    private func copyPrompt() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ControlSocketConfig.cavemanPrompt, forType: .string)

        copyTask?.cancel()
        if reduceMotion {
            copied = true
        } else {
            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)) {
                copied = true
            }
        }

        copyTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            if reduceMotion {
                copied = false
            } else {
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) {
                    copied = false
                }
            }
        }
    }
}

private struct AgentGlassButtonStyle: ButtonStyle {
    let isCopied: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .liquidGlass(
                tint: isCopied ? .green : nil,
                tintOpacity: isCopied ? 0.24 : 0.18,
                interactive: true,
                in: Capsule(),
                fallbackMaterial: .thinMaterial
            )
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
            .animation(
                reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.14),
                value: configuration.isPressed
            )
    }
}

private struct AgentGlassIconButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .liquidGlass(
                tint: nil,
                tintOpacity: 0.16,
                interactive: true,
                in: Circle(),
                fallbackMaterial: .thinMaterial
            )
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.93 : 1.0)
            .animation(
                reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.14),
                value: configuration.isPressed
            )
    }
}
