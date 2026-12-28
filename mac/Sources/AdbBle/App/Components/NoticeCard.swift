import AppKit
import Observation
import SwiftUI

struct NoticeCard: View {
    let title: String
    let detail: String?
    var detailAccent: String?
    let symbol: String?
    let tint: Color
    var showsSpinner = false
    var action: (title: String, handler: () -> Void)?
    var autoDismissAfter: TimeInterval?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            WidgetIconWell(tint: tint, symbol: symbol, showsSpinner: showsSpinner)

            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                subtitleLine
            }

            Spacer(minLength: 6)

            trailingControl
        }
        .widgetCardRow(tint: tint)
        .autoDismiss(after: autoDismissAfter, key: "\(title)|\(detail ?? "")", onDismiss: onDismiss)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    var subtitleLine: some View {
        if let detailAccent, let detail, !detail.isEmpty {
            HStack(spacing: 5) {
                Text(detailAccent)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(tint.opacity(0.92))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Text("·")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        } else if let detail, !detail.isEmpty {
            Text(detail)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    var trailingControl: some View {
        if let action {
            Button(action.title, action: action.handler)
                .buttonStyle(NoticePillButtonStyle(tint: tint))
        } else if let onDismiss {
            WidgetCircleButton(
                systemImage: "xmark",
                tint: .secondary,
                label: "Dismiss notice",
                tintOpacity: 0.16,
                action: onDismiss
            )
        }
    }
}
