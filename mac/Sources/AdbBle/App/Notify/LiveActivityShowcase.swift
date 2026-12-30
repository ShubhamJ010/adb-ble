import SwiftUI

// shortcut: NO_LIVE_ACTIVITIES builds pills-only on pre-27.3 SDKs (CI runners without SDK 27.3); drop guards when hosted runners ship Xcode 27.3.
#if DEBUG && !NO_LIVE_ACTIVITIES
/// Design-review board for collapsed and expanded macOS 27.3 Live Activity
/// states, rendered by `AdbBle --snapshot-live-activity <path>`. ActivityKit's
/// system chrome is approximated; the content uses the production subviews.
@available(macOS 27.3, *)
struct LiveActivityShowcase: View {
    var body: some View {
        ZStack {
            backdrop

            VStack(alignment: .leading, spacing: 12) {
                Text("LIVE ACTIVITY STATES")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .tracking(1.6)
                    .foregroundStyle(.white.opacity(0.82))

                HStack(spacing: 14) {
                    Color.clear.frame(width: 145)
                    columnHeading("COLLAPSED", width: 170)
                    columnHeading("EXPANDED", width: 371)
                }

                sectionHeading("CALL")
                let call = CallActivityAttributes(callerName: "Aarav Mehta", callerNumber: "+91 98765 43210")
                let ringing = CallActivityAttributes.ContentState(
                    phase: .ringing, startedAt: Date(), contactHash: nil, hasArt: false
                )
                let active = CallActivityAttributes.ContentState(
                    phase: .active, startedAt: Date().addingTimeInterval(-95), contactHash: nil, hasArt: false, tick: 95
                )
                stateRow("Incoming", compact: {
                    HStack(spacing: 10) {
                        LiveCallCompactLeading(attributes: call, state: ringing)
                        LiveCallCompactTrailing(state: ringing)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }, expanded: {
                    LiveCallCard(attributes: call, state: ringing)
                })
                stateRow("In call · 1:35", compact: {
                    HStack(spacing: 10) {
                        LiveCallCompactLeading(attributes: call, state: active)
                        LiveCallCompactTrailing(state: active)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }, expanded: {
                    LiveCallCard(attributes: call, state: active)
                })

                sectionHeading("TRANSFER")
                transferRow(
                TransferRowSpec(
                    title: "Sending · 62%", id: "1", name: "calm_heron", incoming: false, folder: true, phase: .progress, percent: 62, fraction: 0.62, status: "Sending · 62%", detail: "Sending · 62%", totalBytes: 48_000_000, hasInstall: false
                )
            )
                transferRow(
                TransferRowSpec(
                    title: "Receiving · 38%", id: "2", name: "vacation_photo.jpg", incoming: true, folder: false, phase: .progress, percent: 38, fraction: 0.38, status: "Receiving · 38%", detail: "Receiving · 38%", totalBytes: 12_500_000, hasInstall: false
                )
            )
                transferRow(
                TransferRowSpec(
                    title: "Installing APK", id: "3", name: "Maps v5.2.apk", incoming: false, folder: false, phase: .installing, percent: 100, fraction: 1, status: "Installing…", detail: "Installing…", totalBytes: 48_000_000, hasInstall: false
                )
            )
                transferRow(
                TransferRowSpec(
                    title: "Offline share", id: "4", name: "trip_photos", incoming: true, folder: true, phase: .awaitingAcceptance, percent: 0, fraction: 0, status: "3 items · 22 MB", detail: "3 items · 22 MB", totalBytes: 22_000_000, hasInstall: false
                )
            )
                transferRow(
                TransferRowSpec(
                    title: "Saved to Mac", id: "5", name: "clip.mov", incoming: true, folder: false, phase: .succeeded, percent: 100, fraction: 1, status: "Saved", detail: "Saved to Downloads", totalBytes: 12_500_000, hasInstall: false
                )
            )
                transferRow(
                TransferRowSpec(
                    title: "APK sent", id: "6", name: "Maps v5.2.apk", incoming: false, folder: false, phase: .succeeded, percent: 100, fraction: 1, status: "Sent to Android", detail: "Sent to Android", totalBytes: 48_000_000, hasInstall: true
                )
            )
                transferRow(
                TransferRowSpec(
                    title: "Failed", id: "7", name: "clip.mov", incoming: false, folder: false, phase: .failed, percent: 38, fraction: 0.38, status: "Failed", detail: "Connection lost", totalBytes: 12_500_000, hasInstall: false
                )
            )
            }
            .padding(22)
        }
        .frame(width: 760, height: 1010)
        .clipped()
        .preferredColorScheme(.dark)
    }

    private func columnHeading(_ title: String, width: CGFloat) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .tracking(1.2)
            .foregroundStyle(.white.opacity(0.52))
            .frame(width: width, alignment: .leading)
    }

    private func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 9, weight: .bold, design: .rounded))
            .tracking(1.5)
            .foregroundStyle(.white.opacity(0.7))
            .padding(.top, 2)
    }

    private func stateRow<Compact: View, Expanded: View>(
        _ title: String,
        @ViewBuilder compact: () -> Compact,
        @ViewBuilder expanded: () -> Expanded
    ) -> some View {
        HStack(spacing: 14) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.82))
                .lineLimit(1)
                .frame(width: 145, alignment: .leading)

            compact()
                .frame(width: 170, height: 52)
                .background(Capsule().fill(.regularMaterial))
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))

            expanded()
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

    private struct TransferRowSpec {
        var title: String
        var id: String
        var name: String
        var incoming: Bool
        var folder: Bool
        var phase: TransferActivityPhase
        var percent: Int
        var fraction: Double
        var status: String
        var detail: String
        var totalBytes: Int64
        var hasInstall: Bool
    }

    private func transferRow(_ spec: TransferRowSpec) -> some View {
        let attributes = TransferActivityAttributes(
            transferID: spec.id, displayName: spec.name,
            isIncoming: spec.incoming, isFolder: spec.folder
        )
        let state = TransferActivityAttributes.ContentState(
            phase: spec.phase, percent: spec.percent, fraction: spec.fraction, statusText: spec.status,
            detailText: spec.detail, totalBytes: spec.totalBytes, hasInstall: spec.hasInstall
        )

        return stateRow(spec.title, compact: {
            HStack(spacing: 8) {
                LiveTransferCompactLeading(attributes: attributes, state: state)
                LiveTransferCompactTrailing(state: state)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }, expanded: {
            LiveTransferCard(attributes: attributes, state: state)
        })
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
