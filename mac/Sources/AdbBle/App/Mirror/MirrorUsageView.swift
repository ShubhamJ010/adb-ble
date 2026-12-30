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
    let keys: String
    let label: String
    let detail: String?

    var id: String { keys + label }

    init(_ keys: String, _ label: String, detail: String? = nil) {
        self.keys = keys
        self.label = label
        self.detail = detail
    }
}

/// Centered Liquid Glass shortcut & gesture guide shown on first mirror run
/// and anytime with `⌘/` or `⌘?`.
struct MirrorUsageView: View {
    static let sheetSize = NSSize(width: 740, height: 536)

    let model: AppModel
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var tint: Color {
        model.device.phoneTheme?.adaptivePrimary(for: colorScheme) ?? .teal
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 20, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            panes
                .padding(.top, 14)

            footer
                .padding(.top, 14)
        }
        .padding(EdgeInsets(top: 18, leading: 22, bottom: 14, trailing: 22))
        .frame(width: Self.sheetSize.width, height: Self.sheetSize.height, alignment: .topLeading)
        .background(shape.fill(Color.black.opacity(0.58)))
        .liquidGlass(tint: nil, clear: false, in: shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
        .clipShape(shape)
        .environment(\.colorScheme, .dark)
        .accessibilityLabel("Using mirror")
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("Using mirror")
                .font(.system(size: 16, weight: .semibold))
            Text("Keys and gestures act on the phone, except frame drag, \(key(.close)), ⌘, (settings), ⌘? and ⌘Q.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
    }

    private var panes: some View {
        let paneShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(alignment: .top, spacing: 0) {
            MirrorUsagePane(
                tint: tint,
                sections: [
                    ("Keyboard", keyboardRows)
                ]
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Color.white.opacity(0.035))

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(width: 1)

            MirrorUsagePane(
                tint: tint,
                sections: [
                    ("Trackpad & Mouse", Self.gestureRows),
                    ("Mirror Window", mirrorRows)
                ]
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .overlay(paneShape.strokeBorder(Color.white.opacity(0.10), lineWidth: 1))
        .clipShape(paneShape)
    }

    private var footer: some View {
        HStack(alignment: .center, spacing: 12) {
            HStack(spacing: 6) {
                MirrorKeyCap(text: "⌘?", tint: tint)
                Text("Press anytime to reopen this guide")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Got it", action: onDismiss)
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .keyboardShortcut(.defaultAction)
        }
        .padding(.top, 11)
        .overlay(alignment: .top) {
            Divider().opacity(0.6)
        }
    }

    private func key(_ action: MirrorShortcutAction) -> String {
        model.shortcuts.mirrorChord(for: action).display
    }

    private var keyboardRows: [MirrorUsageRow] {
        [
            .init("⌘V", "Paste into phone"),
            .init("↩", "Send in chat", detail: "⇧↩ new line"),
            .init("⌘A Z X C", "Select, undo, cut, copy"),
            .init("⌘⌫", "Erase word"),
            .init("⌘← → ↑ ↓", "Line / document ends"),
            .init("Esc", "Back"),
            .init("\(key(.home)) · \(key(.recents))", "Home · Recents"),
            .init(
                "\(key(.shade)), then \(ShortcutChord.keyLabel(for: model.shortcuts.mirrorChord(for: .shade).keyCode))",
                "Shade · Quick tiles"
            ),
            .init(key(.rotate), "Rotate screen"),
            .init(key(.power), "Power", detail: "hold = menu"),
            .init(key(.screenshot), "Screenshot", detail: "to Mac"),
            .init(key(.toggleSingleApp), "Toggle app mirror", detail: "full ↔ app"),
            .init("\(key(.volumeUp)) \(key(.volumeDown)) \(key(.mute))", "Vol +, -, mute"),
        ]
    }

    private static let gestureRows: [MirrorUsageRow] = [
        .init("Click", "Tap"),
        .init("Drag", "Phone drag / swipe"),
        .init("Scroll", "Two-finger / wheel"),
        .init("2-finger", "Tap or hold = long-press"),
        .init("3-finger", "Tap = pocket mode"),
        .init("Top edge", "Click or swipe = snap / size"),
        .init("Hover", "Focus & wake phone"),
    ]

    private var mirrorRows: [MirrorUsageRow] {
        [
            .init("⌘,", "Quick settings"),
            .init(key(.pocket), "Pocket mode"),
            .init(key(.close), "Close or pocket"),
            .init(key(.restart), "Restart mirror"),
            .init("⌘/ · ⌘?", "This guide"),
            .init("⌘Q", "Quit app"),
            .init("Media keys", "Volume, brightness, mute"),
        ]
    }
}

private struct MirrorUsagePane: View {
    let tint: Color
    let sections: [(String, [MirrorUsageRow])]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(sections.enumerated()), id: \.offset) { index, section in
                MirrorUsageSectionLabel(title: section.0, tint: tint)
                    .padding(.top, index == 0 ? 0 : 12)
                    .padding(.bottom, 6)

                VStack(spacing: 4) {
                    ForEach(section.1) { row in
                        MirrorUsageRowView(row: row, tint: tint)
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

private struct MirrorUsageSectionLabel: View {
    let title: String
    let tint: Color

    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.8)
            .foregroundStyle(tint)
    }
}

private struct MirrorUsageRowView: View {
    let row: MirrorUsageRow
    let tint: Color

    var body: some View {
        HStack(spacing: 8) {
            MirrorKeyCap(text: row.keys, tint: tint)
                .frame(minWidth: 74, alignment: .leading)

            Text(row.label)
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)

            Spacer(minLength: 6)

            if let detail = row.detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(height: 22)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(row.keys), \(row.label)\(row.detail.map { ", \($0)" } ?? "")")
    }
}

private struct MirrorKeyCap: View {
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .foregroundStyle(.primary.opacity(0.95))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(tint.opacity(0.28), lineWidth: 0.75)
            )
    }
}
