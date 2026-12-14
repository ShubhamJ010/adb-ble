import ActivityKit
import AppKit
import SwiftUI
import WidgetKit

@main
struct AdbBleLiveActivities: WidgetBundle {
    var body: some Widget {
        CallLiveActivityWidget()
        TransferLiveActivityWidget()
    }
}

// MARK: - Shared bits

/// Artwork written by the main app into this extension's container
/// (see `LiveActivityArt` in the shared attributes file).
struct ArtworkView: View {
    let kind: String
    let hash: String?
    let fallbackSymbol: String
    var size: CGFloat = 54

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
                .fill(Color.primary.opacity(0.12))
            if let image = Self.loadImage(kind: kind, hash: hash) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
    }

    private static func loadImage(kind: String, hash: String?) -> NSImage? {
        guard let hash, let fileName = LiveActivityArt.fileName(kind: kind, hash: hash),
              let dir = LiveActivityArt.directoryInWidgetContainer() else { return nil }
        return NSImage(contentsOf: dir.appendingPathComponent(fileName))
    }
}

func byteText(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

// MARK: - Call

struct CallLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: CallActivityAttributes.self) { context in
            CallExpandedView(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    ArtworkView(kind: "call", hash: context.attributes.contactHash, fallbackSymbol: "person.fill", size: 44)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Image(systemName: context.state.phase == "ringing" ? "phone.fill" : "phone.down.fill")
                        .foregroundStyle(context.state.phase == "ringing" ? Color.green : Color.red)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.callerName)
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    CallButtons(phase: context.state.phase)
                }
            } compactLeading: {
                ArtworkView(kind: "call", hash: context.attributes.contactHash, fallbackSymbol: "person.fill", size: 24)
            } compactTrailing: {
                Image(systemName: context.state.phase == "ringing" ? "phone.fill" : "phone.down.fill")
                    .foregroundStyle(context.state.phase == "ringing" ? Color.green : Color.red)
            } minimal: {
                Image(systemName: "phone.fill")
            }
        }
    }
}

struct CallExpandedView: View {
    let context: ActivityViewContext<CallActivityAttributes>

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                CallArtworkView(context: context)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.callerName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(context.attributes.callerNumber)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            if context.state.phase == "active" {
                Text(timerInterval: context.state.startedAt...context.state.startedAt.addingTimeInterval(8 * 3600))
                    .font(.title3)
                    .monospacedDigit()
            } else {
                Text(timerInterval: context.state.startedAt...context.state.startedAt.addingTimeInterval(8 * 3600))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            CallButtons(phase: context.state.phase)
        }
        .padding()
    }
}

struct CallArtworkView: View {
    let context: ActivityViewContext<CallActivityAttributes>

    private var initials: String {
        let letters = context.attributes.callerName
            .split(separator: " ")
            .prefix(2)
            .compactMap(\.first)
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }

    var body: some View {
        ZStack {
            if LiveActivityArt.fileName(kind: "call", hash: context.attributes.contactHash ?? "") != nil,
               let dir = LiveActivityArt.directoryInWidgetContainer(),
               let fileName = LiveActivityArt.fileName(kind: "call", hash: context.attributes.contactHash ?? ""),
               let image = NSImage(contentsOf: dir.appendingPathComponent(fileName)) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle().fill(Color.primary.opacity(0.12))
                Text(initials)
                    .font(.title3.weight(.semibold))
            }
        }
        .frame(width: 54, height: 54)
        .clipShape(Circle())
    }
}

struct CallButtons: View {
    let phase: String

    var body: some View {
        HStack(spacing: 40) {
            if phase == "ringing" {
                Button(intent: CallActionIntent(action: "reject")) {
                    Image(systemName: "phone.down.fill")
                }
                .font(.title2)
                .foregroundStyle(Color.red)
                Button(intent: CallActionIntent(action: "accept")) {
                    Image(systemName: "phone.fill")
                }
                .font(.title2)
                .foregroundStyle(Color.green)
            } else {
                Button(intent: CallActionIntent(action: "reject")) {
                    Image(systemName: "phone.down.fill")
                }
                .font(.title2)
                .foregroundStyle(Color.red)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Transfer

struct TransferLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TransferActivityAttributes.self) { context in
            TransferExpandedView(context: context)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    TransferTileView(context: context, size: 44)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(trailingText(context: context))
                        .font(.subheadline.weight(.semibold))
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.displayName)
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    TransferButtons(state: context.state)
                }
            } compactLeading: {
                TransferTileView(context: context, size: 24)
            } compactTrailing: {
                Text(trailingText(context: context))
                    .font(.caption.weight(.semibold))
            } minimal: {
                Image(systemName: context.attributes.isIncoming ? "arrow.down" : "arrow.up")
            }
        }
    }

    private func trailingText(context: ActivityViewContext<TransferActivityAttributes>) -> String {
        switch context.state.phase {
        case "progress": return "\(context.state.percent)%"
        case "succeeded": return "✓"
        case "failed": return "!"
        case "installing": return "…"
        default: return "•"
        }
    }
}

struct TransferTileView: View {
    let context: ActivityViewContext<TransferActivityAttributes>
    var size: CGFloat = 54

    private var symbol: String {
        switch context.state.phase {
        case "succeeded": return "checkmark"
        case "failed": return "exclamationmark"
        case "installing": return "arrow.down.app"
        default: return context.attributes.isFolder ? "folder.fill" : "doc.fill"
        }
    }

    private var tint: Color {
        switch context.state.phase {
        case "succeeded": return .green
        case "failed": return .red
        default: return .primary
        }
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
                .fill(tint.opacity(0.18))
            Image(systemName: symbol)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.18, style: .continuous))
    }
}

struct TransferExpandedView: View {
    let context: ActivityViewContext<TransferActivityAttributes>

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                TransferTileView(context: context)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.attributes.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(context.state.statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            middleRow
            TransferButtons(state: context.state)
        }
        .padding()
    }

    @ViewBuilder
    private var middleRow: some View {
        switch context.state.phase {
        case "progress":
            HStack(spacing: 8) {
                Text(byteText(context.state.completedBytes))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                ProgressView(value: context.state.fraction)
                Text(context.state.totalBytes > 0 ? byteText(context.state.remainingBytes) + " left" : "\(context.state.percent)%")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        case "installing":
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(context.state.detailText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        default:
            HStack(spacing: 8) {
                Text(context.state.detailText)
                    .font(.subheadline)
                    .foregroundStyle(context.state.phase == "failed" ? Color.red : Color.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
        }
    }
}

struct TransferButtons: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 40) {
            switch state.phase {
            case "progress":
                Button(intent: TransferActionIntent(action: "cancel")) {
                    Image(systemName: "xmark")
                }
                .font(.title2)
                .foregroundStyle(Color.red)
            case "awaitingAcceptance":
                Button(intent: TransferActionIntent(action: "reject")) {
                    Image(systemName: "xmark")
                }
                .font(.title2)
                .foregroundStyle(Color.red)
                Button(intent: TransferActionIntent(action: "accept")) {
                    Image(systemName: "checkmark")
                }
                .font(.title2)
                .foregroundStyle(Color.green)
            case "succeeded":
                if state.hasInstall {
                    Button(intent: TransferActionIntent(action: "install")) {
                        Image(systemName: "arrow.down.app")
                    }
                    .font(.title2)
                    .foregroundStyle(Color.green)
                } else {
                    Button(intent: TransferActionIntent(action: "finder")) {
                        Image(systemName: "folder.fill")
                    }
                    .font(.title2)
                }
            case "failed":
                Button(intent: TransferActionIntent(action: "dismiss")) {
                    Image(systemName: "xmark")
                }
                .font(.title2)
                .foregroundStyle(Color.red)
                Button(intent: TransferActionIntent(action: "retry")) {
                    Image(systemName: "arrow.clockwise")
                }
                .font(.title2)
                .foregroundStyle(Color.orange)
            default:
                EmptyView()
            }
        }
        .buttonStyle(.plain)
    }
}
