import AdbBleControl
import AppKit
import SwiftUI

/// Guided 1-2-3 Settings section for the generic CB06 event bridge (ADR-019).
/// Keeps copyable setup fields plain and includes a Mac-Drive-style "Send to phone" notification.
struct EventBridgeSection: View {
    let events: EventStore
    let isGattConnected: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var direction: Direction = .receive
    @State private var tokenRevealed = false
    @State private var copiedFields = false
    @State private var copiedToken = false
    @State private var copiedPrompt = false
    @State private var sentToPhone = false
    @State private var promptExpanded = false
    @State private var feedbackTasks: [String: Task<Void, Never>] = [:]

    private enum Direction: String, CaseIterable, Identifiable {
        case receive = "Receive on phone"
        case send = "Send to Mac"
        var id: String { rawValue }
    }

    private static let technicalDetails =
        "Rides on the existing CB06 notification channel (no new BLE service or UUID). "
        + "Config pushes via 0x06, phone emits via 0x10 (in.sj010.adbble.EVENT_EMIT), "
        + "and Mac emits via 0x1D (in.sj010.adbble.EVENT_RECEIVED). "
        + "Inbound phone intents require a constant-time eventToken check, "
        + "2048 B payload cap, and 1 s latest-wins coalescing with ordered-broadcast JSON ack. "
        + "Outbound events never include the token. Zero Android UI, threads, or polling."

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Event bridge", icon: "bolt.horizontal")

            SettingCard {
                stepOneRow
                if events.enabled {
                    SettingDivider()
                    EventBridgeActivityView(events: events)
                        .padding(.vertical, 10)
                        .transition(sectionTransition)
                    SettingDivider()
                    stepTwoRow
                        .transition(sectionTransition)
                    SettingDivider()
                    stepThreeRow
                        .transition(sectionTransition)

                    if promptExpanded {
                        promptPreview
                            .transition(sectionTransition)
                    }
                }
            }
            .animation(
                reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.22),
                value: events.enabled
            )
            .animation(
                reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.22),
                value: promptExpanded
            )
        }
        .onDisappear {
            feedbackTasks.values.forEach { $0.cancel() }
            feedbackTasks.removeAll()
        }
    }

    private var sectionTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
    }

    private var stepOneRow: some View {
        HStack(alignment: .top, spacing: 10) {
            stepBadge(1, active: events.enabled)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text("Turn on event bridge")
                        .font(.system(size: 13, weight: .medium))
                    HelpTooltip(
                        tooltip: Self.technicalDetails,
                        title: "How event bridge works",
                        tint: .secondary
                    )
                }
                Text(
                    events.enabled
                        ? "Shares your existing paired notification link. No new Bluetooth service."
                        : "Connect phone automation apps like MacroDroid, Tasker, or Termux with your Mac. "
                            + "Send a trigger from your phone to run a Mac action, or from your Mac to trigger your phone — "
                            + "offline over your paired Bluetooth link."
                )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            Toggle(
                "",
                isOn: Binding(
                    get: { events.enabled },
                    set: { events.updateConfig(enabled: $0) }
                )
            )
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.vertical, 10)
    }

    private var stepTwoRow: some View {
        HStack(alignment: .top, spacing: 10) {
            stepBadge(2, active: false)
            VStack(alignment: .leading, spacing: 8) {
                Text("Pick direction & copy into MacroDroid / Tasker")
                    .font(.system(size: 13, weight: .medium))

                Picker("Direction", selection: $direction) {
                    ForEach(Direction.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)

                Text(fieldsText(includeToken: false))
                    .font(.system(size: 10.5, design: .monospaced))
                    .lineSpacing(3.5)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        Color.primary.opacity(0.035),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.7)
                    )

                HStack(spacing: 6) {
                    glassButton(
                        title: copiedFields ? "Copied" : "Copy fields",
                        icon: copiedFields ? "checkmark" : "doc.on.doc",
                        copied: copiedFields,
                        label: "Copy setup fields",
                        action: copyFields
                    )

                    if direction == .send {
                        glassButton(
                            title: copiedToken ? "Copied" : "Copy token",
                            icon: copiedToken ? "checkmark" : "key",
                            copied: copiedToken,
                            label: "Copy event token",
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

                    Spacer(minLength: 4)

                    glassButton(
                        title: sentToPhone ? "Sent" : "Send to phone",
                        icon: sentToPhone ? "checkmark" : "bell.badge",
                        copied: sentToPhone,
                        label: "Send setup notification to phone",
                        action: {
                            events.sendSetupNotificationToPhone()
                            flash(key: "send", flag: $sentToPhone)
                        }
                    )
                    .disabled(!isGattConnected)
                    .help("Show a sticky notification on your phone with Copy Token, Copy Send, and Copy Receive buttons")
                }
            }
        }
        .padding(.vertical, 10)
    }

    private var stepThreeRow: some View {
        HStack(alignment: .top, spacing: 10) {
            stepBadge(3, active: false)
            VStack(alignment: .leading, spacing: 2) {
                Text("Optional: AI agent prompt")
                    .font(.system(size: 13, weight: .medium))
                Text("Copies contract only. Never includes your secret token.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            GlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    glassButton(
                        title: copiedPrompt ? "Copied" : "Copy prompt",
                        icon: copiedPrompt ? "checkmark" : "doc.on.doc",
                        copied: copiedPrompt,
                        label: "Copy event setup prompt",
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
        .padding(.vertical, 10)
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

    private func stepBadge(_ number: Int, active: Bool) -> some View {
        Text("\(number)")
            .font(.system(size: 10.5, weight: .bold))
            .foregroundStyle(active ? Color.white : Color.primary.opacity(0.85))
            .frame(width: 20, height: 20)
            .background(
                active ? Color.accentColor : Color.primary.opacity(0.09),
                in: Circle()
            )
            .padding(.top, 1)
    }

    private func glassButton(
        title: String,
        icon: String,
        copied: Bool,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .symbolReplaceTransition()
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(copied ? Color.green : Color.primary.opacity(0.9))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
        }
        .buttonStyle(AgentGlassButtonStyle(isCopied: copied))
        .accessibilityLabel(label)
    }

    private func fieldsText(includeToken: Bool) -> String {
        switch direction {
        case .receive:
            return """
            Trigger: Intent Received
            Action:  \(EventBridgeContract.actionReceived)
            Extra:   \(EventBridgeContract.extraTopic) = <your.topic>
            """
        case .send:
            let shownToken: String
            if !events.hasToken {
                shownToken = "(generated when enabled)"
            } else if includeToken || tokenRevealed {
                shownToken = events.currentToken(createIfMissing: false)
            } else {
                shownToken = "••••••••••••••••"
            }
            return """
            Action:  Send Intent (Broadcast)
            Intent:  \(EventBridgeContract.actionEmit)
            Package: \(EventBridgeContract.packageName)
            Extras:  \(EventBridgeContract.extraToken) = \(shownToken)
                     \(EventBridgeContract.extraTopic) = <your.topic>
            """
        }
    }

    private func copyFields() {
        writeClipboard(fieldsText(includeToken: false))
        flash(key: "fields", flag: $copiedFields)
    }

    private func copyToken() {
        writeClipboard(events.currentToken(createIfMissing: true))
        flash(key: "token", flag: $copiedToken)
    }

    private func copyPrompt() {
        writeClipboard(EventBridgeContract.setupPrompt)
        flash(key: "prompt", flag: $copiedPrompt)
    }

    private func writeClipboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    private func flash(key: String, flag: Binding<Bool>) {
        feedbackTasks[key]?.cancel()
        if reduceMotion {
            flag.wrappedValue = true
        } else {
            withAnimation(.timingCurve(0.23, 1, 0.32, 1, duration: 0.16)) {
                flag.wrappedValue = true
            }
        }
        feedbackTasks[key] = Task { @MainActor in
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
