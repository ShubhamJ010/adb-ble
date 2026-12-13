import SwiftUI

/// The Device tab's mirror button: a Liquid Glass tile with the scrcpy mark.
/// Always tappable: with ADB down the tap starts the ADB connect and the
/// window opens once the transport is up (see `AppDelegate.showMirrorWindow`).
/// Dimmed while ADB is down so the state still reads at a glance.
struct ScrcpyLaunchTile: View {
    let isEnabled: Bool
    let onOpen: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
    }

    var body: some View {
        // The label is inside the button: the whole tile is the tap target.
        Button(action: onOpen) {
            VStack(spacing: 3) {
                ScrcpyMark()
                    .frame(width: 21, height: 21)
                    .frame(width: 38, height: 38)
                    .contentShape(shape)
                    .liquidGlass(
                        tint: .teal,
                        tintOpacity: isHovered ? 0.44 : 0.32,
                        interactive: true,
                        in: shape
                    )
                    .scaleEffect(isHovered && isEnabled && !reduceMotion ? 1.04 : 1)
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.7),
                        value: isHovered
                    )

                Text("Mirror")
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(isEnabled ? "Mirror the phone in its own window" : "Connect ADB, then mirror")
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Mirror")
        .accessibilityHint(isEnabled ? "Opens the phone mirror window" : "Connects ADB, then opens the mirror")
    }
}
