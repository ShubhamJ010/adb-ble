import SwiftUI

/// Loop-style section label: small semibold secondary text above a card.
struct SettingSectionHeader: View {
    let title: String
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.leading, 2)
        .padding(.bottom, 2)
    }
}

/// Grouped card container: rounded translucent surface with a hairline border.
struct SettingCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(
            Color.primary.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.7)
        )
    }
}

/// One setting line: title (+ optional tooltip), subtitle, trailing control.
struct SettingRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    var tooltip: String? = nil
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.96))
                        .lineLimit(1)

                    if let tooltip, !tooltip.isEmpty {
                        HelpTooltip(tooltip: tooltip, title: title)
                    }
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 8)

            control
        }
        .frame(minHeight: 46)
        .padding(.vertical, 9)
    }
}

struct SettingDivider: View {
    var body: some View {
        Divider()
            .opacity(0.35)
            .padding(.vertical, 0.5)
    }
}

/// Status symbol for a setting row. The SF Symbol shape and tint carry the
/// state instead of a plain colored dot.
struct SettingStatusIcon: View {
    let symbol: String
    var tint: Color = .secondary
    var size: CGFloat = 20

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.85, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Small capsule tag with an optional leading SF Symbol.
struct SettingTag: View {
    var icon: String? = nil
    let text: String
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 8.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 10, weight: .medium))
                .monospacedDigit()
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 6)
        .frame(height: 18)
        .background(tint.opacity(0.12), in: Capsule())
    }
}

/// 26×26 circular icon button with a hover fill, used for row actions.
struct SettingIconButton: View {
    let symbol: String
    let help: String
    var isDisabled = false
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(iconColor)
                .frame(width: 26, height: 26)
                .background(
                    Color.primary.opacity(isHovered && !isDisabled ? 0.09 : 0),
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }

    private var iconColor: Color {
        if isDisabled { return Color.secondary.opacity(0.35) }
        return isHovered ? Color.primary.opacity(0.92) : Color.secondary
    }
}

/// Ellipsis-style menu that looks like `SettingIconButton`.
struct SettingIconMenu<Content: View>: View {
    let symbol: String
    var help: String = "More actions"
    @ViewBuilder let content: Content
    @State private var isHovered = false

    var body: some View {
        Menu {
            content
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHovered ? Color.primary.opacity(0.92) : Color.secondary)
                .frame(width: 26, height: 26)
                .background(
                    Color.primary.opacity(isHovered ? 0.09 : 0),
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

// MARK: - Folder Sync presentation

extension FolderSyncRule.Status {
    var uiColor: Color { Color(nsColor: nsColor) }

    /// SF Symbol for the status (replaces plain colored dots).
    var symbolName: String {
        switch self {
        case .synced, .upToDate: return "checkmark.circle.fill"
        case .syncing: return "arrow.triangle.2.circlepath"
        case .waitingPhone: return "clock.circle.fill"
        case .paused: return "pause.circle.fill"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    var displayName: String {
        switch self {
        case .synced, .upToDate: return "Synced"
        case .syncing: return "Syncing"
        case .waitingPhone: return "Waiting for phone"
        case .paused: return "Paused"
        case .error: return "Error"
        }
    }
}

extension FolderSyncRule.Mode {
    var displayName: String {
        switch self {
        case .copy: return "Copy"
        case .pull: return "Pull"
        case .bisync: return "Two-way"
        }
    }
}

/// Switch row with optional subtitle and tooltip.
struct SettingToggle: View {
    let title: String
    var subtitle: String? = nil
    var tooltip: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        SettingRow(title: title, subtitle: subtitle, tooltip: tooltip) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .controlSize(.small)
                .accessibilityLabel(title)
        }
    }
}
