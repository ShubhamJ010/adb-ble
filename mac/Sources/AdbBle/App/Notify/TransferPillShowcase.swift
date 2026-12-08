import AppKit
import SwiftUI

/// Design-review board for the transfer pill, mirroring `CallPillShowcase`.
/// Rendered by `AdbBle --snapshot-transfer <path>` so the glass, progress bar
/// and result states can be checked on the real desktop wallpaper.
struct TransferPillShowcase: View {
    var body: some View {
        ZStack {
            backdrop

            VStack(alignment: .leading, spacing: 18) {
                row("DRAG ONTO ICON", hint: TransferDropHint(name: "microg-7.4.0.apk", isFolder: false, itemCount: 1))
                row("SENDING FOLDER", state(.outgoing, .progress, total: 48_000_000, done: 29_000_000))
                row("RECEIVING FILE", state(.incoming, .progress, total: 12_500_000, done: 4_700_000, folder: false, itemCount: 1))
                row("OFFLINE BATCH", state(.incoming, .awaitingAcceptance, total: 22_000_000, done: 0))
                row("SENT", state(.outgoing, .succeeded, total: 48_000_000, done: 48_000_000))
                row("SAVED FILE", state(.incoming, .succeeded, total: 12_500_000, done: 12_500_000, folder: false, itemCount: 1))
                row("FAILED", state(.outgoing, .failed("Connection lost"), total: 12_500_000, done: 4_700_000, folder: false, itemCount: 1))
            }
            .padding(.horizontal, 36)
        }
        .frame(width: 520, height: 570)
        .clipped()
        .preferredColorScheme(.dark)
    }

    private func state(
        _ direction: TransferState.Direction,
        _ phase: TransferState.Phase,
        total: Int64,
        done: Int64,
        folder: Bool = true,
        itemCount: Int = 3
    ) -> TransferState {
        TransferState(
            direction: direction,
            displayName: folder ? "calm_heron" : "clip.mov",
            isFolder: folder,
            itemCount: itemCount,
            totalBytes: total,
            completedBytes: done,
            phase: phase
        )
    }

    /// The user's own wallpaper, so the preview shows what the glass samples.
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
        .overlay(Color.black.opacity(0.20))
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

    private func row(_ caption: String, _ transfer: TransferState) -> some View {
        row(caption) {
            TransferPillModel(transfer: transfer)
        }
    }

    private func row(_ caption: String, hint: TransferDropHint) -> some View {
        row(caption) {
            TransferPillModel(dropHint: hint)
        }
    }

    private func row(_ caption: String, model: () -> TransferPillModel) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(caption)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .tracking(1.4)
                .foregroundStyle(.white.opacity(0.55))
            TransferPillView(model: model())
        }
    }
}
