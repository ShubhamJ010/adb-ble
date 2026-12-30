import SwiftUI

struct SetupRow<Control: View>: View {
    let title: String
    var subtitle: String? = nil
    var tooltip: String? = nil
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    if let tooltip, !tooltip.isEmpty {
                        HelpTooltip(tooltip: tooltip, title: title, tint: .secondary)
                    }
                }
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            control
        }
        .frame(minHeight: 42)
        .padding(.vertical, 8)
    }
}
