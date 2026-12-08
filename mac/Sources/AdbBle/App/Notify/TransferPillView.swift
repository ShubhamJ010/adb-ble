import AppKit
import SwiftUI

/// Every horizontal value is derived from the pill width, so content never
/// overflows the capsule. Matches the call pill's 48 pt height and 32 pt gems.
enum TransferPillMetrics {
    static let height: CGFloat = 48
    static let horizontalPadding: CGFloat = 8
    static let icon: CGFloat = 32
    static let gap: CGFloat = 10
    static let buttonGap: CGFloat = 6
    static let button: CGFloat = 32
    static let longWidth: CGFloat = 244
    static let compactWidth: CGFloat = 78
    static let failureWidth: CGFloat = 128
    static let bleed: CGFloat = 14

    static func width(for transfer: TransferState?) -> CGFloat {
        guard let transfer else { return longWidth }
        switch transfer.phase {
        case .progress, .awaitingAcceptance: return longWidth
        case .succeeded: return compactWidth
        case .failed: return failureWidth
        }
    }
}

/// Observable wrapper so the panel can update the transfer in place while
/// preserving the pill's morph animation between phases.
@Observable
final class TransferPillModel {
    var transfer: TransferState?
    var isPresented: Bool
    var onCancel: () -> Void
    var onAccept: () -> Void
    var onReject: () -> Void
    var onRetry: () -> Void
    var onDismiss: () -> Void

    init(
        transfer: TransferState? = nil,
        isPresented: Bool = true,
        onCancel: @escaping () -> Void = {},
        onAccept: @escaping () -> Void = {},
        onReject: @escaping () -> Void = {},
        onRetry: @escaping () -> Void = {},
        onDismiss: @escaping () -> Void = {}
    ) {
        self.transfer = transfer
        self.isPresented = isPresented
        self.onCancel = onCancel
        self.onAccept = onAccept
        self.onReject = onReject
        self.onRetry = onRetry
        self.onDismiss = onDismiss
    }
}

/// The only share UI: a long capsule while bytes move, a compact file/folder
/// capsule with a green tick on success, and a red cross with Retry on failure.
/// Offline batches open as the same compact prompt with accept and reject.
struct TransferPillView: View {
    var model: TransferPillModel

    private let shape = Capsule(style: .continuous)

    private var transfer: TransferState? { model.transfer }
    private var width: CGFloat { TransferPillMetrics.width(for: transfer) }

    var body: some View {
        Group {
            if let transfer {
                pill(transfer)
            } else {
                Color.clear
            }
        }
        .frame(width: width, height: TransferPillMetrics.height)
        .scaleEffect(model.isPresented ? 1.0 : 0.86, anchor: .top)
        .offset(y: model.isPresented ? 0 : -10)
        .opacity(model.isPresented ? 1.0 : 0.0)
        .animation(.spring(duration: 0.32, bounce: 0.08), value: model.isPresented)
        .animation(.spring(duration: 0.34, bounce: 0.06), value: transfer?.phase)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        guard let transfer else { return "Share transfer" }
        switch transfer.phase {
        case .progress:
            return "\(transfer.statusText) \(transfer.displayName)"
        case .awaitingAcceptance:
            return "Incoming share \(transfer.displayName)"
        case .succeeded:
            return transfer.isIncoming ? "Saved \(transfer.displayName)" : "Sent \(transfer.displayName)"
        case .failed:
            return "Transfer failed \(transfer.displayName)"
        }
    }

    private func pill(_ transfer: TransferState) -> some View {
        row(transfer)
            .padding(.horizontal, TransferPillMetrics.horizontalPadding)
            .frame(width: width, height: TransferPillMetrics.height)
            .clipShape(shape)
            .modifier(TransferPillGlass(shape: shape))
            .contentShape(shape)
            .onTapGesture {
                if transfer.phase == .succeeded {
                    model.onDismiss()
                }
            }
    }

    private func row(_ transfer: TransferState) -> some View {
        HStack(spacing: 0) {
            if transfer.phase == .succeeded {
                Spacer(minLength: 0)
                TransferPillIcon(transfer: transfer)
                Spacer(minLength: 0)
            } else {
                TransferPillIcon(transfer: transfer)

                if showsText(transfer) {
                    textColumn(transfer)
                        .padding(.leading, TransferPillMetrics.gap)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: TransferPillMetrics.gap)
                }

                actions(transfer)
            }
        }
    }

    private func showsText(_ transfer: TransferState) -> Bool {
        switch transfer.phase {
        case .progress, .awaitingAcceptance: return true
        case .succeeded, .failed: return false
        }
    }

    private func textColumn(_ transfer: TransferState) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(transfer.displayName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .allowsTightening(true)
                .truncationMode(.middle)

            HStack(spacing: 5) {
                Text(transfer.statusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }

            if transfer.phase == .progress {
                TransferPillProgressBar(fraction: transfer.fraction)
                    .frame(height: 3)
                    .padding(.top, 1)
            }
        }
    }

    @ViewBuilder
    private func actions(_ transfer: TransferState) -> some View {
        switch transfer.phase {
        case .progress:
            TransferPillGem(
                symbol: "xmark",
                tint: Color(nsColor: .systemRed),
                help: "Cancel transfer",
                action: model.onCancel
            )
        case .awaitingAcceptance:
            HStack(spacing: TransferPillMetrics.buttonGap) {
                TransferPillGem(
                    symbol: "checkmark",
                    tint: Color(nsColor: .systemGreen),
                    help: "Accept share",
                    action: model.onAccept
                )
                TransferPillGem(
                    symbol: "xmark",
                    tint: Color(nsColor: .systemRed),
                    help: "Reject share",
                    action: model.onReject
                )
            }
        case .succeeded:
            EmptyView()
        case .failed:
            HStack(spacing: TransferPillMetrics.buttonGap) {
                TransferPillGem(
                    symbol: "arrow.clockwise",
                    tint: Color(nsColor: .systemOrange),
                    help: "Retry transfer",
                    action: model.onRetry
                )
                TransferPillGem(
                    symbol: "xmark",
                    tint: Color(nsColor: .systemRed),
                    help: "Dismiss",
                    action: model.onDismiss
                )
            }
        }
    }
}

// MARK: - Icon gem

/// File or folder tile, with a status tick/cross for the compact result pill.
private struct TransferPillIcon: View {
    let transfer: TransferState

    var body: some View {
        RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(
                LinearGradient(
                    colors: [
                        Color.white.opacity(0.20),
                        Color.white.opacity(0.06)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                Image(systemName: transfer.isFolder ? "folder.fill" : "doc.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5)
            }
            .overlay(alignment: .bottomTrailing) {
                statusBadge
            }
            .frame(width: TransferPillMetrics.icon, height: TransferPillMetrics.icon)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch transfer.phase {
        case .succeeded:
            badge(symbol: "checkmark", tint: Color(nsColor: .systemGreen))
        case .failed:
            badge(symbol: "xmark", tint: Color(nsColor: .systemRed))
        case .progress, .awaitingAcceptance:
            EmptyView()
        }
    }

    private func badge(symbol: String, tint: Color) -> some View {
        Circle()
            .fill(tint)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: 7.5, weight: .bold))
                    .foregroundStyle(.white)
            }
            .overlay(Circle().strokeBorder(Color.white.opacity(0.40), lineWidth: 0.5))
            .frame(width: 14, height: 14)
            .offset(x: 3, y: 3)
    }
}

// MARK: - Progress

private struct TransferPillProgressBar: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: max(2, geometry.size.width * fraction))
            }
        }
    }
}

// MARK: - Glass shell

private struct TransferPillGlass: ViewModifier {
    let shape: Capsule

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.clear, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
        }
    }
}

// MARK: - Gem action

private struct TransferPillGem: View {
    let symbol: String
    let tint: Color
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            gemBody
        }
        .buttonStyle(TransferPillPressStyle())
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }

    private var gemBody: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(0.84))

            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(isHovered ? 0.22 : 0.14),
                            Color.white.opacity(0.02),
                            .clear
                        ],
                        startPoint: .top,
                        endPoint: .center
                    )
                )

            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.16), radius: 1.5, y: 0.5)
        }
        .frame(width: TransferPillMetrics.button, height: TransferPillMetrics.button)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isHovered ? 0.48 : 0.32),
                        Color.white.opacity(0.08),
                        Color.white.opacity(isHovered ? 0.24 : 0.14)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.5
            )
        )
        .contentShape(Circle())
    }
}

private struct TransferPillPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
