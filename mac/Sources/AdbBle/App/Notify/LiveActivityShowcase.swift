import SwiftUI

// shortcut: NO_LIVE_ACTIVITIES builds pills-only on pre-27.3 SDKs (CI runners without SDK 27.3); drop guards when hosted runners ship Xcode 27.3.
#if !NO_LIVE_ACTIVITIES
/// Design-review board for the macOS 27.3 Live Activity cards, rendered by
/// `AdbBle --snapshot-live-activity <path>`. Each card sits in a rounded
/// surface so the system glyphs, push buttons and progress bars can be
/// checked without a phone.
@available(macOS 27.3, *)
struct LiveActivityShowcase: View {
    var body: some View {
        ZStack {
            backdrop

            VStack(alignment: .leading, spacing: 14) {
                row("CALL · RINGING") {
                    LiveCallCard(
                        attributes: CallActivityAttributes(callerName: "Aarav Mehta", callerNumber: "+91 98765 43210"),
                        state: CallActivityAttributes.ContentState(phase: CallActivityPhase.ringing, startedAt: Date(), contactHash: nil, hasArt: false)
                    )
                }
                row("CALL · ACTIVE") {
                    LiveCallCard(
                        attributes: CallActivityAttributes(callerName: "Aarav Mehta", callerNumber: "+91 98765 43210"),
                        state: CallActivityAttributes.ContentState(phase: CallActivityPhase.active, startedAt: Date().addingTimeInterval(-95), contactHash: nil, hasArt: false)
                    )
                }
                row("SENDING") {
                    LiveTransferCard(
                        attributes: TransferActivityAttributes(transferID: "1", displayName: "calm_heron", isIncoming: false, isFolder: true),
                        state: TransferActivityAttributes.ContentState(
                            phase: TransferActivityPhase.progress,
                            percent: 62,
                            fraction: 0.62,
                            statusText: "Sending · 62%",
                            detailText: "Sending · 62%",
                            totalBytes: 48_000_000,
                            hasInstall: false
                        )
                    )
                }
                row("OFFLINE SHARE") {
                    LiveTransferCard(
                        attributes: TransferActivityAttributes(transferID: "2", displayName: "trip_photos", isIncoming: true, isFolder: true),
                        state: TransferActivityAttributes.ContentState(
                            phase: TransferActivityPhase.awaitingAcceptance,
                            percent: 0,
                            fraction: 0,
                            statusText: "3 items · 22 MB",
                            detailText: "3 items · 22 MB",
                            totalBytes: 22_000_000,
                            hasInstall: false
                        )
                    )
                }
                row("SAVED") {
                    LiveTransferCard(
                        attributes: TransferActivityAttributes(transferID: "3", displayName: "clip.mov", isIncoming: true, isFolder: false),
                        state: TransferActivityAttributes.ContentState(
                            phase: TransferActivityPhase.succeeded,
                            percent: 100,
                            fraction: 1,
                            statusText: "Saved",
                            detailText: "Saved to Downloads",
                            totalBytes: 12_500_000,
                            hasInstall: false
                        )
                    )
                }
                row("FAILED") {
                    LiveTransferCard(
                        attributes: TransferActivityAttributes(transferID: "4", displayName: "clip.mov", isIncoming: false, isFolder: false),
                        state: TransferActivityAttributes.ContentState(
                            phase: TransferActivityPhase.failed,
                            percent: 38,
                            fraction: 0.38,
                            statusText: "Failed",
                            detailText: "Connection lost",
                            totalBytes: 12_500_000,
                            hasInstall: false
                        )
                    )
                }
            }
            .padding(24)
        }
        .frame(width: 470, height: 690)
        .clipped()
        .preferredColorScheme(.dark)
    }

    private func row<Content: View>(_ caption: String, @ViewBuilder card: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(caption)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .tracking(1.4)
                .foregroundStyle(.white.opacity(0.55))
            card()
                .frame(width: 371)
                .background(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(.regularMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                )
        }
    }

    private var backdrop: some View {
        Group {
            if let image = Self.desktopImage {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color(white: 0.16)
            }
        }
        .overlay(Color.black.opacity(0.22))
    }

    private static let desktopImage: NSImage? = {
        if let screen = NSScreen.main,
           let url = NSWorkspace.shared.desktopImageURL(for: screen),
           let image = NSImage(contentsOf: url) {
            return image
        }
        let fallbacks = [
            "/System/Library/Desktop Pictures/.wallpapers/Sonoma Horizon/Sonoma Horizon.heic",
            "/System/Library/Desktop Pictures/.thumbnails/Big Sur Horizon.heic",
            "/System/Library/Desktop Pictures/iMac Blue.heic"
        ]
        for path in fallbacks {
            if let image = NSImage(contentsOfFile: path) {
                return image
            }
        }
        return nil
    }()
}
#endif
