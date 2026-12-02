import SwiftUI

/// Five compact nodes with connectors. The current node is tinted, finished
/// nodes show a check, and the whole rail cross-fades as the step changes.
struct SetupStepRail: View {
    let step: SetupStep
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            ForEach(SetupStep.allCases) { item in
                node(for: item)
                if item != SetupStep.allCases.last {
                    Capsule()
                        .fill(item.rawValue < step.rawValue
                              ? Color.accentColor.opacity(0.75)
                              : Color.primary.opacity(0.10))
                        .frame(height: 1.5)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: step)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Setup progress")
    }

    private func node(for item: SetupStep) -> some View {
        let isCurrent = item == step
        let isDone = item.rawValue < step.rawValue

        return Image(systemName: isDone ? "checkmark" : item.symbol)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(isCurrent || isDone ? Color.white : Color.secondary)
            .frame(width: 20, height: 20)
            .background {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isDone
                          ? Color.accentColor.opacity(0.82)
                          : (isCurrent ? Color.accentColor.opacity(0.30) : Color.primary.opacity(0.055)))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        isCurrent ? Color.accentColor.opacity(0.9) : Color.clear,
                        lineWidth: 1
                    )
            }
            .symbolEffect(.bounce, value: isCurrent)
            .help(item.title)
            .accessibilityLabel(item.title)
            .accessibilityValue(isCurrent ? "Current step" : (isDone ? "Done" : "Not started"))
    }
}

/// Glass orb for the page symbol. Pulses only while work is in flight.
struct SetupEmblem: View {
    let symbol: String
    var tint: Color = .accentColor
    var isActive = false
    var size: CGFloat = 54
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.42, weight: .semibold))
            .foregroundStyle(tint)
            .symbolReplaceTransition()
            .symbolEffect(.bounce, value: symbol)
            .symbolEffect(.pulse, options: .repeating, isActive: isActive && !reduceMotion)
            .frame(width: size, height: size)
            .background {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [tint.opacity(0.22), tint.opacity(0.06)],
                            center: .center,
                            startRadius: 1,
                            endRadius: size * 0.55
                        )
                    )
            }
            .liquidGlass(tint: tint, tintOpacity: 0.34, in: Circle())
    }
}

/// One work-status line under a button. Replaces its icon as the state changes.
struct SetupActivityLine: View {
    let activity: SetupCoordinator.Activity

    var body: some View {
        if let message = activity.message {
            HStack(alignment: .top, spacing: 6) {
                icon
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .transition(.opacity)
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch activity {
        case .working:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 12, height: 12)
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .symbolReplaceTransition()
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .symbolReplaceTransition()
        case .idle:
            EmptyView()
        }
    }

    private var color: Color {
        switch activity {
        case .failure: return .orange
        case .success: return .secondary
        case .working, .idle: return .secondary
        }
    }
}

/// Numbered instruction row for the connect page.
struct SetupInstructionRow: View {
    let index: Int
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(index)")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
                .background(Color.primary.opacity(0.07), in: Circle())

            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Quiet inline note with an SF Symbol.
struct SetupNote: View {
    let text: String
    var symbol: String = "info.circle"
    var tint: Color = .secondary

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

/// Live rows that mirror the menu bar: Bluetooth link and optionally ADB.
struct SetupLinkCard: View {
    let link: SetupLinkStatus
    var showAdb = true

    var body: some View {
        SettingCard {
            row(symbol: "antenna.radiowaves.left.and.right", title: "Bluetooth link", value: link.linkText, tone: link.linkTone)
            if showAdb {
                SettingDivider()
                row(symbol: "cable.connector", title: "ADB", value: link.adbText, tone: link.adbTone)
            }
        }
    }

    private func row(symbol: String, title: String, value: String, tone: SetupLinkStatus.Tone) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 15)
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.94))
            Spacer(minLength: 6)
            Circle()
                .fill(color(for: tone))
                .frame(width: 6, height: 6)
            Text(value)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(minHeight: 26)
        .padding(.vertical, 3)
    }

    private func color(for tone: SetupLinkStatus.Tone) -> Color {
        switch tone {
        case .good: return .green
        case .waiting: return .orange
        case .off: return .red
        }
    }
}

/// Attached phone summary with its serial and readiness.
struct SetupDeviceCard: View {
    let device: AdbDevice
    let isRegistered: Bool
    var isSelected = true
    var isSelectable = false
    var onSelect: (() -> Void)? = nil

    var body: some View {
        Group {
            if let onSelect, isSelectable {
                Button(action: onSelect) {
                    cardBody
                }
                .buttonStyle(.plain)
            } else {
                cardBody
            }
        }
    }

    private var cardBody: some View {
        let accent: Color = isSelected ? .green : .secondary
        return HStack(spacing: 9) {
            Image(systemName: "iphone.gen3")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(accent)
                .frame(width: 30, height: 30)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(device.displayName)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.96))
                    .lineLimit(1)
                Text(device.serial)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                Circle()
                    .fill(isRegistered ? Color.secondary : Color.green)
                    .frame(width: 6, height: 6)
                Text(isRegistered ? "Set up" : "Ready")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                if isSelectable {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.6))
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            (isSelectable && isSelected ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.045)),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isSelectable && isSelected ? Color.accentColor.opacity(0.65) : Color.primary.opacity(0.07),
                    lineWidth: isSelectable && isSelected ? 1 : 0.7
                )
        }
    }
}

/// Full-width primary action using the existing button style.
struct SetupPrimaryButton: View {
    let title: String
    var isLoading = false
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(FlowActionButtonStyle(tint: .accentColor, isLoading: isLoading, isLarge: true))
        .disabled(!isEnabled || isLoading)
        .opacity(isEnabled ? 1 : 0.55)
    }
}

/// Secondary text action for the same row.
struct SetupSecondaryButton: View {
    let title: String
    var isEnabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 28)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? Color.white.opacity(0.9) : Color.secondary)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.7)
        }
        .disabled(!isEnabled)
    }
}
