import AdbBleControl
import AppKit
import SwiftUI

/// Ultra-minimal Settings section for the generic CB06 event bridge (ADR-019).
/// Matches `AIAgenticSection`: enable toggle, hidden token with reveal/copy, and setup prompt.
struct EventBridgeSection: View {
    let events: EventStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tokenRevealed = false
    @State private var copiedToken = false
    @State private var copiedPrompt = false
    @State private var promptExpanded = false
    @State private var tokenCopyTask: Task<Void, Never>?
    @State private var promptCopyTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Event bridge", icon: "bolt.horizontal")

            SettingCard {
                SettingToggle(
                    title: "Enable event bridge",
                    subtitle: "Allow paired phone intents to exchange generic topic events",
                    isOn: Binding(
                        get: { events.enabled },
                        set: { events.updateConfig(enabled: $0) }
                    )
                )

                SettingDivider()

                tokenRow

                SettingDivider()

                promptRow

                if promptExpanded {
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
                value: promptExpanded
            )
        }
        .onDisappear {
            tokenCopyTask?.cancel()
            promptCopyTask?.cancel()
        }
    }

    private var tokenRow: some View {
        SettingRow(
            title: "Token",
            subtitle: tokenDisplayText
        ) {
            GlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    copyButton(
                        copied: copiedToken,
                        label: copiedToken ? "Token copied" : "Copy event token",
                        action: copyToken
                    )
                    Button {
                        tokenRevealed.toggle()
                    } label: {
                        Image(systemName: tokenRevealed ? "eye.slash" : "eye")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(AgentGlassIconButtonStyle())
                    .accessibilityLabel(tokenRevealed ? "Hide event token" : "Reveal event token")
                    .disabled(!events.hasToken)
                }
            }
        }
    }

    private var promptRow: some View {
        SettingRow(
            title: "Setup prompt",
            subtitle: "Paste into an agent or automation app to configure events"
        ) {
            GlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    copyButton(
                        copied: copiedPrompt,
                        label: copiedPrompt ? "Setup prompt copied" : "Copy event setup prompt",
                        action: copyPrompt
                    )
                    Button {
                        if reduceMotion {
                            promptExpanded.toggle()
                        } else {
                            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.22)) {
                                promptExpanded.toggle()
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(promptExpanded ? 180 : 0))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(AgentGlassIconButtonStyle())
                    .accessibilityLabel(promptExpanded ? "Hide setup prompt" : "Preview setup prompt")
                }
            }
        }
    }

    private var promptPreview: some View {
        VStack(spacing: 0) {
            SettingDivider()

            Text(EventBridgeContract.setupPrompt)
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

    private var tokenDisplayText: String {
        guard events.hasToken else { return "Generated when enabled" }
        return tokenRevealed ? events.currentToken(createIfMissing: false) : "••••••••••••••••"
    }

    private func copyButton(copied: Bool, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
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
        .accessibilityLabel(label)
    }

    private func copyToken() {
        let value = events.currentToken(createIfMissing: true)
        writeClipboard(value)
        flashCopy(flag: $copiedToken, task: &tokenCopyTask)
    }

    private func copyPrompt() {
        writeClipboard(EventBridgeContract.setupPrompt)
        flashCopy(flag: $copiedPrompt, task: &promptCopyTask)
    }

    private func writeClipboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func flashCopy(flag: Binding<Bool>, task: inout Task<Void, Never>?) {
        task?.cancel()
        if reduceMotion {
            flag.wrappedValue = true
        } else {
            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)) {
                flag.wrappedValue = true
            }
        }
        task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            if reduceMotion {
                flag.wrappedValue = false
            } else {
                withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) {
                    flag.wrappedValue = false
                }
            }
        }
    }
}
