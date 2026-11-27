import AppKit
import SwiftUI

/// Snapshot-only stage that shows both pill states over the desktop so the
/// Liquid Glass reads the way it does in the menu bar.
struct CallPillShowcase: View {
    let ringing: PhoneCallState
    let active: PhoneCallState

    var body: some View {
        ZStack {
            backdrop

            VStack(alignment: .leading, spacing: 26) {
                stateRow("INCOMING CALL", ringing)
                stateRow("IN CALL", active)
            }
            .padding(.horizontal, 40)
        }
        .frame(width: 520, height: 300)
        .clipped()
        .preferredColorScheme(.dark)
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
        return NSImage(contentsOfFile: "/System/Library/Desktop Pictures/iMac Blue.heic")
    }()

    private func stateRow(_ caption: String, _ call: PhoneCallState) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(caption)
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .tracking(1.4)
                .foregroundStyle(.white.opacity(0.55))
            CallPillView(
                call: call,
                onAccept: {},
                onDecline: {}
            )
        }
    }
}
