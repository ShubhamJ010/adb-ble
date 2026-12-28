import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Android storage on the Device tab: capacity ring, hardware facts and the mount
/// switch on one neutral card, so `/sdcard` reads as part of the device rather
/// than a settings row. The loopback WebDAV server mounts under the phone's
/// share path (`/Volumes/<DeviceName>`).
struct HeadlessSyncCard: View {
    let bytes: Int64
    let folder: String?
    /// True when the phone sent the file, so data moved phone to Mac.
    let download: Bool
    let rate: Double?
    let isDone: Bool
    let url: String?
    let isBusy: Bool
    var statusText: String?
    var tintOverride: Color?
    var actionTitle: String = "Stop"
    var isBidirectional: Bool = false
    let onStop: () -> Void

    @State var copied = false
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    var tint: Color { tintOverride ?? (isDone ? .green : .teal) }
    var folderText: String { folder ?? "/sdcard" }
    var fromText: String { download ? folderText : "This Mac" }
    var toText: String { download ? "This Mac" : folderText }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Text(statusText ?? (isDone ? "Done" : Self.bytes(bytes)))
                    .font(.system(size: statusText == nil ? 22 : 16, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .animation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: bytes)
                Spacer(minLength: 8)
                stopButton
            }
            subtitleRow
            if isDone {
                Capsule().fill(tint).frame(height: 5)
            } else {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            }
            footerRow
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var stopButton: some View {
        Button(action: onStop) {
            HStack(spacing: 5) {
                Image(systemName: actionTitle == "Stop" ? "eject.fill" : "xmark")
                Text(actionTitle).lineLimit(1)
            }
            .font(.system(size: 10.5, weight: .semibold))
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .contentShape(Capsule())
            .liquidGlass(tint: tint, tintOpacity: 0.55, interactive: true, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .help(actionTitle == "Stop" ? "Stop the headless server" : "Dismiss sync banner")
        .accessibilityLabel(actionTitle == "Stop" ? "Stop headless sync" : "Dismiss sync banner")
    }

    /// Full width row under the header showing source, direction, and target.
    var subtitleRow: some View {
        HStack(spacing: 6) {
            Text(fromText).lineLimit(1)
            Image(systemName: isBidirectional ? "arrow.left.arrow.right" : "arrow.right")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(tint.opacity(0.85))
            Text(toText).lineLimit(1)
            Spacer(minLength: 6)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(fromText), \(isBidirectional ? "Two-way sync" : (download ? "Phone to Mac" : "Mac to Phone")), \(toText)"))
    }

    var footerRow: some View {
        HStack(spacing: 6) {
            if statusText == nil || rate != nil {
                HStack(spacing: 4) {
                    Image(systemName: download ? "arrow.down" : "arrow.up")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundStyle(tint.opacity(0.9))
                    Text(rateText)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(tint.opacity(0.9))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .padding(.horizontal, 7)
                .frame(height: 20)
                .liquidGlass(tint: nil, in: Capsule())
                .help("Current transfer speed")
            }
            Spacer(minLength: 0)
            if url != nil {
                Text("Headless")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                copyButton
            }
        }
    }

    var rateText: String {
        guard !isDone, let rate else { return "0 B/s" }
        return "\(Self.formatter.string(fromByteCount: Int64(rate)))/s"
    }

    var copyButton: some View {
        Button {
            guard let url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url, forType: .string)
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "link")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 22)
                .contentShape(Circle())
                .liquidGlass(tint: copied ? .green : nil, tintOpacity: 0.3, interactive: true, in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(url == nil)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
        .help("Copy the WebDAV URL")
        .accessibilityLabel("Copy the WebDAV URL")
    }

    static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useBytes, .useMB, .useGB]
        return formatter
    }()

    static func bytes(_ value: Int64) -> String {
        formatter.string(fromByteCount: value)
    }
}
