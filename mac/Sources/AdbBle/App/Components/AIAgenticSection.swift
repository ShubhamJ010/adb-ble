import AdbBleControl
import AppKit
import SwiftUI

/// Topmost, quietly distinct Settings section for AI-agent control.
/// Minimal user surface: one opt-in toggle and a compact Caveman prompt copy
/// action; the agent handles CLI linking, socket verification, and skill setup.
struct AIAgenticSection: View {
    @Binding var isEnabled: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false

    private let cardShape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            headerRow

            VStack(spacing: 0) {
                SettingRow(
                    title: "Local agent control",
                    subtitle: "CLI over a private Unix socket"
                ) {
                    Toggle("", isOn: $isEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel("Local Agent Control")
                }

                SettingDivider()

                SettingRow(
                    title: "Agent prompt",
                    subtitle: "Copy a prompt to connect an agent"
                ) {
                    Button(action: copyCavemanPrompt) {
                        HStack(spacing: 4) {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text(copied ? "Copied" : "Copy")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .frame(width: 68)
                    }
                    .buttonStyle(FlowActionButtonStyle(tint: copied ? .green : .secondary))
                    .frame(width: 84)
                    .accessibilityLabel("Copy AI agent setup and usage prompt")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(cardBackground)
            .clipShape(cardShape)
            .overlay(
                cardShape.strokeBorder(.white.opacity(isEnabled ? 0.14 : 0.08), lineWidth: 0.8)
            )
        }
    }

    private var headerRow: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)

            Text("AI agent")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.9))

            Spacer()

            HStack(spacing: 4) {
                Circle()
                    .fill(isEnabled ? Color.green : Color.secondary.opacity(0.5))
                    .frame(width: 5.5, height: 5.5)
                Text(isEnabled ? "On" : "Off")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isEnabled ? .green : .secondary)
            }
            .padding(.trailing, 2)
        }
        .padding(.leading, 2)
        .padding(.bottom, 2)
    }

    private var cardBackground: some View {
        LinearGradient(
            colors: [
                Color.white.opacity(0.065),
                Color.primary.opacity(0.03)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    private func copyCavemanPrompt() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ControlSocketConfig.cavemanPrompt, forType: .string)
        if reduceMotion {
            copied = true
        } else {
            withAnimation(.easeInOut(duration: 0.15)) {
                copied = true
            }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.8))
            if reduceMotion {
                copied = false
            } else {
                withAnimation(.easeInOut(duration: 0.15)) {
                    copied = false
                }
            }
        }
    }
}
