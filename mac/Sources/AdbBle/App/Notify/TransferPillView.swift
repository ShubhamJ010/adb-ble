import AppKit
import SwiftUI

/// Every horizontal value is derived from the pill width, so content never
/// overflows the capsule. Matches the call pill's 48 pt height and 32 pt gems.
enum TransferPillMetrics {
    static let height: CGFloat = 48
    static let horizontalPadding: CGFloat = 9
    static let icon: CGFloat = 34
    static let gap: CGFloat = 10
    static let buttonGap: CGFloat = 6
    static let button: CGFloat = 32
    static let longWidth: CGFloat = 252
    static let promptWidth: CGFloat = 264
    static let successWidth: CGFloat = 268
    static let failureWidth: CGFloat = 264
    /// Mac -> Android has nothing to reveal, so a send ends as a small chip.
    static let chipTile: CGFloat = 30
    static let chipTick: CGFloat = 26
    static let chipWidth: CGFloat = horizontalPadding * 2 + chipTile + buttonGap + chipTick
    /// A sent `.apk` adds an Install gem beside the tick.
    static let chipInstallWidth: CGFloat = chipWidth + buttonGap + button
    /// Finder drag hovering the menu bar icon, before the drop.
    static let hintWidth: CGFloat = 240

    /// Widest phase, so one panel canvas fits every morph.
    static var maxWidth: CGFloat { max(longWidth, promptWidth, successWidth, failureWidth) }

    static func width(for transfer: TransferState?) -> CGFloat {
        guard let transfer else { return longWidth }
        switch transfer.phase {
        case .progress, .installing: return longWidth
        case .awaitingAcceptance: return promptWidth
        case .succeeded:
            if transfer.isIncoming { return successWidth }
            return transfer.installURL == nil ? chipWidth : chipInstallWidth
        case .failed: return failureWidth
        }
    }
}

/// What a Finder drag over the menu bar icon is holding. The pill previews it
/// so the drop has a visible destination, then morphs into the live transfer.
struct TransferDropHint: Equatable {
    var name: String
    var isFolder: Bool
    var itemCount: Int

    var detail: String {
        itemCount > 1 ? "Release to send \(itemCount) items" : "Release to send"
    }
}

/// Observable wrapper so the panel can update the transfer in place while
/// preserving the pill's morph animation between phases.
@Observable
final class TransferPillModel {
    var transfer: TransferState?
    /// Set while a drag hovers the icon; it takes over the capsule.
    var dropHint: TransferDropHint?
    var isPresented: Bool
    var onCancel: () -> Void
    var onAccept: () -> Void
    var onReject: () -> Void
    var onRetry: () -> Void
    var onShowInFinder: () -> Void
    var onInstall: () -> Void
    var onDismiss: () -> Void

    init(
        transfer: TransferState? = nil,
        dropHint: TransferDropHint? = nil,
        isPresented: Bool = true,
        onCancel: @escaping () -> Void = {},
        onAccept: @escaping () -> Void = {},
        onReject: @escaping () -> Void = {},
        onRetry: @escaping () -> Void = {},
        onShowInFinder: @escaping () -> Void = {},
        onInstall: @escaping () -> Void = {},
        onDismiss: @escaping () -> Void = {}
    ) {
        self.transfer = transfer
        self.dropHint = dropHint
        self.isPresented = isPresented
        self.onCancel = onCancel
        self.onAccept = onAccept
        self.onReject = onReject
        self.onRetry = onRetry
        self.onShowInFinder = onShowInFinder
        self.onInstall = onInstall
        self.onDismiss = onDismiss
    }
}

/// The only share UI: a long capsule while bytes move, a finished capsule with
/// a green tick and a Finder button, and a red-tinted capsule with Retry when a
/// transfer fails. Offline batches use the same capsule for accept/reject.
struct TransferPillView: View {
    var model: TransferPillModel

    private let shape = Capsule(style: .continuous)

    private var transfer: TransferState? { model.transfer }
    private var width: CGFloat {
        model.dropHint == nil
            ? TransferPillMetrics.width(for: transfer)
            : TransferPillMetrics.hintWidth
    }

    var body: some View {
        Group {
            if let hint = model.dropHint {
                hintCapsule(hint)
            } else if let transfer {
                pill(transfer)
            } else {
                Color.clear
            }
        }
        .frame(width: TransferPillMetrics.maxWidth, height: TransferPillMetrics.height, alignment: .center)
        .scaleEffect(model.isPresented ? 1.0 : 0.86, anchor: .top)
        .offset(y: model.isPresented ? 0 : -10)
        .opacity(model.isPresented ? 1.0 : 0.0)
        .animation(.spring(duration: 0.32, bounce: 0.08), value: model.isPresented)
        .animation(.spring(duration: 0.34, bounce: 0.06), value: transfer?.phase)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        if let hint = model.dropHint {
            return "\(hint.detail) \(hint.name)"
        }
        guard let transfer else { return "Share transfer" }
        switch transfer.phase {
        case .progress:
            return "\(transfer.statusText) \(transfer.displayName)"
        case .installing:
            return "Installing \(transfer.displayName) on Android"
        case .awaitingAcceptance:
            return "Incoming share \(transfer.displayName)"
        case .succeeded:
            return transfer.isIncoming ? "Saved \(transfer.displayName)" : "Sent \(transfer.displayName)"
        case .failed:
            return "Transfer failed \(transfer.displayName)"
        }
    }

    private func pill(_ transfer: TransferState) -> some View {
        shell {
            phaseWash(transfer)
        } row: {
            content(transfer)
        }
    }

    /// Drop target: the item waiting under the pointer, with the accent saying
    /// the drop is live. Same shell as every other phase.
    private func hintCapsule(_ hint: TransferDropHint) -> some View {
        shell {
            RadialGradient(
                colors: [Color.accentColor.opacity(0.30), .clear],
                center: .leading,
                startRadius: 0,
                endRadius: 150
            )
        } row: {
            hintRow(hint)
        }
    }

    /// One capsule treatment for every phase, so the morph never re-draws the
    /// glass and the drop hint cannot drift from the pill it becomes.
    private func shell<Wash: View, Row: View>(
        @ViewBuilder wash: () -> Wash,
        @ViewBuilder row: () -> Row
    ) -> some View {
        row()
            .padding(.horizontal, TransferPillMetrics.horizontalPadding)
            .frame(width: width, height: TransferPillMetrics.height)
            .background { wash() }
            .clipShape(shape)
            .modifier(TransferPillGlass(shape: shape))
            .contentShape(shape)
    }

    /// A quiet directional tint: green for a finished transfer, red for a
    /// failure, otherwise a plain glass sheen. Keeps the capsule readable on a
    /// bright wallpaper without adding a second surface.
    @ViewBuilder
    private func phaseWash(_ transfer: TransferState) -> some View {
        switch transfer.phase {
        case .succeeded:
            resultWash(Color(nsColor: .systemGreen).opacity(0.26))
        case .failed:
            resultWash(Color(nsColor: .systemRed).opacity(0.22))
        case .progress, .installing, .awaitingAcceptance:
            LinearGradient(
                colors: [Color.white.opacity(0.06), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }

    private func resultWash(_ color: Color) -> RadialGradient {
        RadialGradient(colors: [color, .clear], center: .leading, startRadius: 0, endRadius: 140)
    }

    @ViewBuilder
    private func content(_ transfer: TransferState) -> some View {
        switch transfer.phase {
        case .progress:
            progressRow(transfer)
        case .installing:
            installingRow(transfer)
        case .awaitingAcceptance:
            promptRow(transfer)
        case .succeeded:
            if transfer.isIncoming {
                successRow(transfer)
            } else {
                sentChip(transfer)
            }
        case .failed:
            failureRow(transfer)
        }
    }

    // MARK: - Rows

    private func progressRow(_ transfer: TransferState) -> some View {
        HStack(spacing: 0) {
            TransferPillTile(isFolder: transfer.isFolder)
                .padding(.trailing, TransferPillMetrics.gap)

            VStack(alignment: .leading, spacing: 1.5) {
                TransferPillName(transfer.displayName)
                Text(transfer.statusText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                TransferPillProgressBar(fraction: transfer.fraction)
                    .frame(height: 3)
                    .padding(.top, 1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            TransferPillGem(
                symbol: "xmark",
                tint: Color(nsColor: .systemRed),
                help: "Cancel transfer",
                action: model.onCancel
            )
            .padding(.leading, TransferPillMetrics.gap - 2)
        }
    }

    /// Installing: spinner while `pm install` runs, plus a dismiss gem
    /// (the install itself cannot be cancelled, only its UI dismissed).
    private func installingRow(_ transfer: TransferState) -> some View {
        HStack(spacing: 0) {
            TransferPillTile(isFolder: transfer.isFolder)
                .padding(.trailing, TransferPillMetrics.gap)

            VStack(alignment: .leading, spacing: 2) {
                TransferPillName(transfer.displayName)
                Text(transfer.statusText)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            ProgressView()
                .controlSize(.small)
                .frame(width: TransferPillMetrics.button, height: TransferPillMetrics.button)
                .padding(.leading, TransferPillMetrics.gap - 2)
                .accessibilityLabel("Installing")

            // Dismiss only: the install keeps running on the phone and
            // its completion no-ops once the pill is gone.
            TransferPillGem(
                symbol: "xmark",
                tint: Color(nsColor: .systemRed),
                help: "Dismiss",
                action: model.onDismiss
            )
            .padding(.leading, TransferPillMetrics.buttonGap)
        }
    }

    private func promptRow(_ transfer: TransferState) -> some View {
        HStack(spacing: 0) {
            TransferPillTile(isFolder: transfer.isFolder)
                .padding(.trailing, TransferPillMetrics.gap)

            VStack(alignment: .leading, spacing: 2) {
                TransferPillName(transfer.displayName)
                Text(transfer.statusText)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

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
            .padding(.leading, TransferPillMetrics.gap - 2)
        }
    }

    /// Finished: the tick carries the result, the name stays readable, and the
    /// Finder button opens the exact file or batch folder that landed.
    private func successRow(_ transfer: TransferState) -> some View {
        HStack(spacing: 0) {
            TransferPillCheck()
                .padding(.trailing, TransferPillMetrics.gap)

            VStack(alignment: .leading, spacing: 1) {
                TransferPillName(transfer.displayName)
                Text(transfer.successDetail)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            TransferPillFinderButton(action: model.onShowInFinder)
                .padding(.leading, 8)
        }
    }

    /// Mac -> Android: the file is still local and nothing was saved, so the
    /// result is a small chip of the item's own symbol and a green tick instead
    /// of the wide result card.
    private func sentChip(_ transfer: TransferState) -> some View {
        HStack(spacing: TransferPillMetrics.buttonGap) {
            TransferPillTile(
                isFolder: transfer.isFolder,
                size: TransferPillMetrics.chipTile
            )
            TransferPillCheck(size: TransferPillMetrics.chipTick)
            if transfer.installURL != nil {
                TransferPillGem(
                    symbol: "arrow.down.app",
                    tint: Color(nsColor: .systemGreen),
                    help: "Install on Android",
                    action: model.onInstall
                )
            }
        }
        .frame(maxWidth: .infinity)
        .help(transfer.installURL == nil ? transfer.successDetail : "Sent · tap to install")
    }

    private func hintRow(_ hint: TransferDropHint) -> some View {
        HStack(spacing: 0) {
            TransferPillTile(isFolder: hint.isFolder)
                .padding(.trailing, TransferPillMetrics.gap)

            VStack(alignment: .leading, spacing: 1.5) {
                TransferPillName(hint.name)
                Text(hint.detail)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            TransferPillDropGem()
                .padding(.leading, TransferPillMetrics.gap - 2)
        }
    }

    private func failureRow(_ transfer: TransferState) -> some View {
        HStack(spacing: 0) {
            TransferPillTile(isFolder: transfer.isFolder, tint: Color(nsColor: .systemRed))
                .padding(.trailing, TransferPillMetrics.gap)

            VStack(alignment: .leading, spacing: 1) {
                TransferPillName(transfer.displayName)
                Text(transfer.failureDetail)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color(nsColor: .systemRed).opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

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
            .padding(.leading, TransferPillMetrics.gap - 2)
        }
    }
}

// MARK: - Name

private struct TransferPillName: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
            .truncationMode(.middle)
            .minimumScaleFactor(0.8)
            .allowsTightening(true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - File / folder tile

/// The item's own tile. No status corner badge: the phase owns its own leading
/// gem, so a finished capsule never shows a tick stuck to the icon. The tile is
/// a circle at every size, matching the capsule's own curvature.
private struct TransferPillTile: View {
    let isFolder: Bool
    var tint: Color? = nil
    var size: CGFloat = TransferPillMetrics.icon

    var body: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        (tint ?? .white).opacity(tint == nil ? 0.20 : 0.26),
                        (tint ?? .white).opacity(tint == nil ? 0.06 : 0.10)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            )
            .overlay {
                Image(systemName: isFolder ? "folder.fill" : "doc.fill")
                    .font(.system(size: size * 0.44, weight: .semibold))
                    .foregroundStyle(
                        tint.map { AnyShapeStyle($0.opacity(0.95)) }
                            ?? AnyShapeStyle(.primary.opacity(0.92))
                    )
            }
            .overlay {
                Circle()
                    .strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.34), Color.white.opacity(0.06)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.5
                    )
            }
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

// MARK: - Success tick

private struct TransferPillCheck: View {
    var size: CGFloat = TransferPillMetrics.icon

    var body: some View {
        ZStack {
            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color(nsColor: .systemGreen),
                            Color(nsColor: .systemGreen).opacity(0.86)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            Circle()
                .fill(
                    LinearGradient(
                        colors: [Color.white.opacity(0.28), .clear],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            Image(systemName: "checkmark")
                .font(.system(size: size * 0.44, weight: .bold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.18), radius: 1.5, y: 0.5)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.white.opacity(0.38), lineWidth: 0.5))
        .shadow(color: Color(nsColor: .systemGreen).opacity(0.38), radius: 5, y: 1)
        .accessibilityHidden(true)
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
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.accentColor.opacity(0.95),
                                Color.accentColor
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(3, geometry.size.width * fraction))
                    .shadow(color: Color.accentColor.opacity(0.35), radius: 2, y: 0)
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

// MARK: - Finder button

/// Opens the finished transfer in Finder. The real Finder app icon reads as
/// "show me the file" faster than any glyph, and it stays neutral glass so the
/// green tick keeps the only strong colour on the capsule.
private struct TransferPillFinderButton: View {
    let action: () -> Void

    @State private var isHovered = false

    private static let finderIcon: NSImage? =
        NSWorkspace.shared.icon(forFile: "/System/Library/CoreServices/Finder.app")

    var body: some View {
        Button(action: action) {
            gemBody
        }
        .buttonStyle(TransferPillPressStyle())
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .onHover { isHovered = $0 }
        .help("Show in Finder")
        .accessibilityLabel("Show in Finder")
    }

    private var gemBody: some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(isHovered ? 0.22 : 0.12))
            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(isHovered ? 0.22 : 0.12),
                            Color.white.opacity(0.02),
                            .clear
                        ],
                        startPoint: .top,
                        endPoint: .center
                    )
                )
            if let icon = Self.finderIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 22, height: 22)
                    .shadow(color: .black.opacity(0.28), radius: 2, y: 0.5)
            } else {
                Image(systemName: "folder.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
            }
        }
        .frame(width: TransferPillMetrics.button, height: TransferPillMetrics.button)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isHovered ? 0.50 : 0.34),
                        Color.white.opacity(0.08),
                        Color.white.opacity(isHovered ? 0.26 : 0.14)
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

// MARK: - Gem action

private struct TransferPillGem: View {
    let symbol: String
    let tint: Color
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            TransferPillGemBody(symbol: symbol, tint: tint, isHovered: isHovered)
        }
        .buttonStyle(TransferPillPressStyle())
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The drop affordance: the arrow says the item goes up to the phone, and the
/// halo keeps pulsing so the capsule reads as "let go now".
private struct TransferPillDropGem: View {
    @State private var isPulsing = false

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.accentColor.opacity(0.55), lineWidth: 1.5)
                .scaleEffect(isPulsing ? 1.2 : 0.86)
                .opacity(isPulsing ? 0 : 0.85)

            TransferPillGemBody(symbol: "arrow.up", tint: Color.accentColor)
        }
        .frame(width: TransferPillMetrics.button, height: TransferPillMetrics.button)
        .onAppear { isPulsing = true }
        .animation(.easeOut(duration: 1.2).repeatForever(autoreverses: false), value: isPulsing)
        .accessibilityHidden(true)
    }
}

private struct TransferPillGemBody: View {
    let symbol: String
    let tint: Color
    var isHovered = false

    var body: some View {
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
