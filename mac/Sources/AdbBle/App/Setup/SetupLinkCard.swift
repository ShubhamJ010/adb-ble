import SwiftUI

struct SetupLinkCard: View {
    let link: SetupLinkStatus
    var showAdb = true

    var body: some View {
        SetupCard {
            linkRow(
                symbol: "antenna.radiowaves.left.and.right",
                title: "Bluetooth link",
                value: link.linkText,
                tone: link.linkTone
            )
            if showAdb {
                SetupCardDivider()
                linkRow(symbol: "cable.connector", title: "ADB", value: link.adbText, tone: link.adbTone)
            }
        }
    }

    func linkRow(symbol: String, title: String, value: String, tone: SetupLinkStatus.Tone) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(title)
                .font(.body.weight(.medium))
            Spacer(minLength: 6)
            Circle()
                .fill(color(for: tone))
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(minHeight: 32)
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(value)")
    }

    func color(for tone: SetupLinkStatus.Tone) -> Color {
        switch tone {
        case .good: return .green
        case .waiting: return .orange
        case .off: return .red
        }
    }
}
