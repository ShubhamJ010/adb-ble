import SwiftUI

struct SettingSectionHeader: View {
    let title: String
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(title)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 3)
    }
}

struct SettingCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
    }
}

struct SettingRow<Control: View>: View {
    let title: String
    var tooltip: String? = nil
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)

            if let tooltip, !tooltip.isEmpty {
                HelpTooltip(tooltip: tooltip)
            }

            Spacer(minLength: 8)

            control
        }
        .frame(minHeight: 27)
        .padding(.vertical, 2)
    }
}

struct SettingDivider: View {
    var body: some View {
        Divider()
            .opacity(0.4)
            .padding(.vertical, 1)
    }
}
