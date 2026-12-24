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
