import SwiftUI

struct TransferWidgetCard: View {
    let transfer: TransferState
    @Bindable var model: AppModel

    var tint: Color {
        switch transfer.phase {
        case .succeeded: return .green
        case .failed: return .red
        default: return .accentColor
        }
    }

    var symbol: String {
        switch transfer.phase {
        case .succeeded: return "checkmark"
        case .failed: return "exclamationmark.triangle.fill"
        case .awaitingAcceptance: return "tray.and.arrow.down.fill"
        default: return transfer.isFolder ? "folder.fill" : "doc.fill"
        }
    }

    var subtitle: String {
        switch transfer.phase {
        case .progress:
            return transfer.totalBytes > 0 ? "\(transfer.percent)% · Transferring" : "Transferring…"
        case .installing:
            return "Installing on phone…"
        case .awaitingAcceptance:
            return "Incoming share"
        case .succeeded:
            return transfer.isIncoming ? "Saved to Downloads" : "Sent"
        case .failed(let message):
            return message.isEmpty ? "Transfer failed" : message
        }
    }

    var autoDismissAfter: TimeInterval? {
        switch transfer.phase {
        case .succeeded: return transfer.installURL == nil ? 5 : 10
        case .failed: return 8
        default: return nil
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            WidgetIconWell(
                tint: tint,
                symbol: symbol,
                showsSpinner: transfer.phase == .installing
            )

            VStack(alignment: .leading, spacing: 2.5) {
                Text(transfer.displayName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                if transfer.phase == .progress {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.10))
                            Capsule()
                                .fill(tint)
                                .frame(width: geo.size.width * min(1, max(0, transfer.fraction)))
                        }
                    }
                    .frame(height: 2.5)
                    .padding(.top, 1)
                }
            }

            Spacer(minLength: 6)

            trailingActions
        }
        .widgetCardRow(tint: tint)
        .autoDismiss(after: autoDismissAfter, key: "\(transfer.id)-\(subtitle)", onDismiss: {
            model.transferStore.dismissTransfer()
        })
    }

    @ViewBuilder
    var trailingActions: some View {
        switch transfer.phase {
        case .progress, .installing:
            WidgetCircleButton(
                systemImage: "xmark",
                tint: .secondary,
                label: "Cancel transfer",
                tintOpacity: 0.18,
                action: { Task { @MainActor in model.transferStore.cancelTransfer() } }
            )
        case .awaitingAcceptance:
            HStack(spacing: 6) {
                Button("Accept") { Task { @MainActor in model.transferStore.acceptPendingShares() } }
                    .buttonStyle(NoticePillButtonStyle(tint: .green))
                WidgetCircleButton(
                    systemImage: "xmark",
                    tint: .red,
                    label: "Reject share",
                    action: { Task { @MainActor in model.transferStore.rejectPendingShares() } }
                )
            }
        case .succeeded:
            if transfer.installURL != nil {
                Button("Install") { Task { @MainActor in model.transferStore.installSharedAPK() } }
                    .buttonStyle(NoticePillButtonStyle(tint: .green))
            } else if transfer.isIncoming {
                Button("Finder") { Task { @MainActor in model.transferStore.revealTransferInFinder() } }
                    .buttonStyle(NoticePillButtonStyle(tint: .green))
            } else {
                WidgetCircleButton(
                    systemImage: "xmark",
                    tint: .secondary,
                    label: "Dismiss",
                    tintOpacity: 0.16,
                    action: { model.transferStore.dismissTransfer() }
                )
            }
        case .failed:
            Button("Retry") { Task { @MainActor in model.transferStore.retryTransfer() } }
                .buttonStyle(NoticePillButtonStyle(tint: .red))
        }
    }
}
