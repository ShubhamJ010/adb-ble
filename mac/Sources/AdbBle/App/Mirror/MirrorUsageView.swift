import SwiftUI

/// First-run gate for the mirror usage sheet. Set only on dismiss
/// (Got it / Esc), so killing the app while it shows re-offers it.
struct MirrorUsageGate {
    let defaults: UserDefaults

    var hasSeen: Bool { defaults.bool(forKey: AppModel.Keys.mirrorUsageSeen) }

    func markSeen() {
        defaults.set(true, forKey: AppModel.Keys.mirrorUsageSeen)
    }

    func reset() {
        defaults.removeObject(forKey: AppModel.Keys.mirrorUsageSeen)
    }
}

private struct MirrorUsageRow: Identifiable {
    let symbol: String
    let title: String
    let detail: String

    var id: String { symbol + title }
}

/// Variant B usage sheet: plain transparent glass, two panes, shown
/// centered on the first successful mirror run only.
struct MirrorUsageView: View {
    static let sheetSize = NSSize(width: 660, height: 512)

    let model: AppModel
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var tint: Color {
        model.phoneTheme?.adaptivePrimary(for: colorScheme) ?? .teal
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Using mirror")
                .font(.system(size: 17, weight: .semibold))
            Text("First run only. Keys and gestures act on the phone, "
                 + "except frame drag, ⌘Esc and ⌘Q act on the Mac side.")
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 5)

            panes
                .padding(.top, 16)

            Spacer(minLength: 12)

            HStack(alignment: .center, spacing: 14) {
                Text("Shown on first mirror run only.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Got it", action: onDismiss)
                    .buttonStyle(.borderedProminent)
                    .tint(tint)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 12)
            .overlay(alignment: .top) {
                Divider()
            }
        }
        .padding(.init(top: 20, leading: 24, bottom: 16, trailing: 24))
        .frame(width: Self.sheetSize.width, height: Self.sheetSize.height, alignment: .topLeading)
        .background(shape.fill(Color.black.opacity(0.48)))
        .liquidGlass(tint: tint, tintOpacity: 0.14, in: shape)
        .overlay(shape.strokeBorder(tint.opacity(0.55), lineWidth: 1.2))
        .clipShape(shape)
        .environment(\.colorScheme, .dark)
        .accessibilityLabel("Using mirror")
    }

    private var panes: some View {
        let paneShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(alignment: .top, spacing: 0) {
            MirrorUsageKeyboardPane(tint: tint)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.primary.opacity(0.05))
            Rectangle()
                .fill(Color.primary.opacity(0.12))
                .frame(width: 1)
            MirrorUsageTrackpadPane(tint: tint)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .overlay(paneShape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 1))
        .clipShape(paneShape)
    }
}

private struct MirrorUsageKeyboardPane: View {
    let tint: Color

    private static let rows: [MirrorUsageRow] = [
        .init(symbol: "keyboard", title: "Type, paste with ⌘V", detail: "into phone"),
        .init(symbol: "return.left", title: "Enter sends, ⇧Enter new line", detail: "send in chat"),
        .init(symbol: "command", title: "⌘A/Z/X/C/V · ⌘⌫", detail: "shortcuts / erase word"),
        .init(symbol: "text.cursor", title: "⌘←→↑↓", detail: "line / document ends"),
        .init(symbol: "house.fill", title: "Esc Back · ⌥W Home · ⌥Tab Recents", detail: "phone keys"),
        .init(symbol: "bell.fill", title: "⌥E, then E", detail: "shade toggle / quick tiles"),
        .init(symbol: "rotate.right", title: "⌃⌘O rotate · ⌃⌘P power (hold = menu)", detail: "phone"),
        .init(symbol: "camera", title: "⌃⌘S screenshot", detail: "to Mac screenshots"),
        .init(symbol: "speaker.wave.2.fill", title: "⌃⌘+ − 0", detail: "volume, mute"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MirrorUsageSectionLabel(title: "Keyboard", tint: tint)
            ForEach(Self.rows) { row in
                MirrorUsageRowView(row: row, tint: tint)
            }
        }
        .padding(14)
    }
}

private struct MirrorUsageTrackpadPane: View {
    let tint: Color

    private static let gestureRows: [MirrorUsageRow] = [
        .init(symbol: "hand.point.up.left", title: "Click", detail: "tap"),
        .init(symbol: "hand.draw", title: "Hold and drag", detail: "phone drag"),
        .init(symbol: "arrow.up.arrow.down", title: "Mouse wheel / two-finger scroll", detail: "scroll"),
        .init(symbol: "hand.tap", title: "Two-finger tap or hold", detail: "long-press"),
        .init(symbol: "hand.raised", title: "Three-finger tap", detail: "pocket mode"),
        .init(symbol: "arrow.up.left.and.arrow.down.right", title: "Drag or top-edge swipe", detail: "move · snap / resize"),
        .init(symbol: "moon.zzz.fill", title: "Hover or click sleeping phone", detail: "wake"),
    ]

    private static let mirrorRows: [MirrorUsageRow] = [
        .init(symbol: "arrow.clockwise", title: "⌘R restart · ⌘Esc close", detail: "mirror"),
        .init(symbol: "power", title: "⌘Q", detail: "quit app"),
        .init(symbol: "slider.horizontal.3", title: "Media keys, mirror focused", detail: "volume, light, mute, power"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MirrorUsageSectionLabel(title: "Trackpad and mouse", tint: tint)
            ForEach(Self.gestureRows) { row in
                MirrorUsageRowView(row: row, tint: tint)
            }
            MirrorUsageSectionLabel(title: "Mirror itself", tint: tint)
                .padding(.top, 10)
            ForEach(Self.mirrorRows) { row in
                MirrorUsageRowView(row: row, tint: tint)
            }
        }
        .padding(14)
    }
}

private struct MirrorUsageSectionLabel: View {
    let title: String
    let tint: Color

    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.7)
            .foregroundStyle(tint)
    }
}

private struct MirrorUsageRowView: View {
    let row: MirrorUsageRow
    let tint: Color

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: row.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(row.title)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(row.detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2.5)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.title), \(row.detail)")
    }
}
