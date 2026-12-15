import AppKit
import SwiftUI

/// Live Activity surfaces shared by the widget extension and the app's
/// design-review board (`AdbBle --snapshot-live-activity`).
///
/// Both cards use the system's own look: SF Symbols without containers,
/// `ProgressView`, standard push buttons and semantic text styles, so the
/// menu bar card reads like a built-in Mac app. The system draws the card
/// background. Sizes follow the macOS live activity dimensions (iOS card
/// widths, 84–160 pt tall; compact 62×37, minimal 37–45×37).
@available(macOS 27.3, *)
enum LiveCardMetrics {
    static let padding: CGFloat = 14
    static let avatar: CGFloat = 40
    static let green = Color(nsColor: .systemGreen)
    static let red = Color(nsColor: .systemRed)
}

// MARK: - Call views (native macOS look)

/// Contact photo when one is cached for the caller, else caller initials
/// on a subtle disc (the person glyph renders as a flat grey disc here).
@available(macOS 27.3, *)
struct LiveCallAvatar: View {
    let hash: String?
    var name: String = ""
    var size: CGFloat

    private var initials: String {
        String(name.split(separator: " ").prefix(2).compactMap(\.first)).uppercased()
    }

    var body: some View {
        Group {
            if let image = Self.photo(hash: hash) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else {
                ZStack {
                    Circle().fill(Color.white.opacity(0.28))
                    Text(initials.isEmpty ? "?" : initials)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }

    private static func photo(hash: String?) -> NSImage? {
        guard let hash, let fileName = LiveActivityArt.fileName(kind: "call", hash: hash),
              let directory = LiveActivityArt.directoryInWidgetContainer() else { return nil }
        return NSImage(contentsOf: directory.appendingPathComponent(fileName))
    }
}

/// Second line of a call: the number, or "Incoming call"; the live timer once
/// the call is answered.
@available(macOS 27.3, *)
struct LiveCallStatusText: View {
    let attributes: CallActivityAttributes
    let state: CallActivityAttributes.ContentState

    var body: some View {
        if state.phase == CallActivityPhase.ringing {
            Text(attributes.callerNumber.isEmpty ? "Incoming call" : attributes.callerNumber)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
        } else {
            HStack(spacing: 5) {
                Text(liveCallElapsed(state.tick))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))
                    .fixedSize()
                if !attributes.callerNumber.isEmpty {
                    Text("·")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.4))
                    Text(attributes.callerNumber)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }
        }
    }
}

/// Card buttons are `adbble://` links, not App Intents: this app ships
/// ad-hoc/self-signed (no teamId), and linkd rejects AppIntents
/// registration from unvalidated bundles, so intent buttons never reach
/// the app process. A URL tap goes through LaunchServices instead and
/// `AppDelegate`'s existing open-url handler dispatches it.
enum LiveActivityURL {
    static func call(action: String) -> URL { URL(string: "adbble://call?action=\(action)")! }
    static func transfer(action: String) -> URL { URL(string: "adbble://transfer?action=\(action)")! }
}

/// Icon-only circular push button wired to a call link.
@available(macOS 27.3, *)
struct LiveCallButton: View {
    let action: String
    let symbol: String
    let label: String
    let tint: Color

    var body: some View {
        Link(destination: LiveActivityURL.call(action: action)) {
            ZStack {
                Circle().fill(tint)
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

@available(macOS 27.3, *)
struct LiveCallActions: View {
    let isRinging: Bool

    var body: some View {
        HStack(spacing: 8) {
            if isRinging {
                LiveCallButton(action: "accept", symbol: "phone.fill", label: "Answer call", tint: LiveCardMetrics.green)
                LiveCallButton(action: "reject", symbol: "phone.down.fill", label: "Decline call", tint: LiveCardMetrics.red)
            } else {
                LiveCallButton(action: "reject", symbol: "phone.down.fill", label: "End call", tint: LiveCardMetrics.red)
            }
        }
        .fixedSize()
    }
}

@available(macOS 27.3, *)
struct LiveCallCard: View {
    let attributes: CallActivityAttributes
    let state: CallActivityAttributes.ContentState

    private var isRinging: Bool { state.phase == CallActivityPhase.ringing }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            LiveCallAvatar(hash: state.contactHash, name: attributes.callerName, size: LiveCardMetrics.avatar)

            VStack(alignment: .leading, spacing: 2) {
                Text(attributes.callerName)
                    .font(.headline)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                LiveCallStatusText(attributes: attributes, state: state)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            LiveCallActions(isRinging: isRinging)
        }
        .padding(.horizontal, LiveCardMetrics.padding)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Elapsed format matching system timers: `0:07`, `12:34`, `1:02:03`.
@available(macOS 27.3, *)
func liveCallElapsed(_ tick: Int) -> String {
    let t = max(0, tick)
    let h = t / 3600, m = (t % 3600) / 60, s = t % 60
    return h > 0
        ? "\(h):\(String(format: "%02d", m)):\(String(format: "%02d", s))"
        : "\(m):\(String(format: "%02d", s))"
}

/// Green waveform bars rotating with the 1 Hz state tick. Indefinite
/// symbol effects render as one static frame in Mac activity snapshots,
/// so the bars themselves carry the motion (system re-renders per update).
@available(macOS 27.3, *)
struct LiveCallWaveform: View {
    var tick: Int = 0

    private static let pattern: [CGFloat] = [5, 11, 16, 9, 13]

    var body: some View {
        HStack(alignment: .center, spacing: 2.5) {
            ForEach(0..<Self.pattern.count, id: \.self) { i in
                RoundedRectangle(cornerRadius: 1.25)
                    .fill(LiveCardMetrics.green)
                    .frame(width: 2.5, height: Self.pattern[(i + tick) % Self.pattern.count])
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }
}

@available(macOS 27.3, *)
struct LiveCallCompactLeading: View {
    let attributes: CallActivityAttributes
    let state: CallActivityAttributes.ContentState

    var body: some View {
        LiveCallAvatar(hash: state.contactHash, name: attributes.callerName, size: 20)
            .fixedSize()
    }
}

@available(macOS 27.3, *)
struct LiveCallCompactTrailing: View {
    let state: CallActivityAttributes.ContentState

    var body: some View {
        if state.phase == CallActivityPhase.ringing {
            // Ringing collapsed: answer/decline without expanding, like
            // the pill's gems (was a passive glyph only).
            HStack(spacing: 6) {
                LiveCallButton(action: "accept", symbol: "phone.fill", label: "Answer call", tint: LiveCardMetrics.green)
                LiveCallButton(action: "reject", symbol: "phone.down.fill", label: "Decline call", tint: LiveCardMetrics.red)
            }
            .fixedSize()
        } else {
            HStack(spacing: 5) {
                LiveCallWaveform(tick: state.tick)
                Text(liveCallElapsed(state.tick))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize()
                LiveCallButton(action: "reject", symbol: "phone.down.fill", label: "End call", tint: LiveCardMetrics.red)
            }
            .fixedSize()
        }
    }
}

@available(macOS 27.3, *)
struct LiveCallMinimal: View {
    let attributes: CallActivityAttributes
    let state: CallActivityAttributes.ContentState

    var body: some View {
        LiveCallAvatar(hash: state.contactHash, name: attributes.callerName, size: 20)
            .fixedSize()
    }
}

// MARK: - Transfer views (native macOS look)

/// Tint and SF Symbol per transfer phase. The system draws the menu bar card;
/// this view supplies plain content with system controls only.
@available(macOS 27.3, *)
enum LiveTransferTint {
    static func color(for phase: String) -> Color? {
        switch phase {
        case TransferActivityPhase.succeeded: return Color(nsColor: .systemGreen)
        case TransferActivityPhase.failed: return Color(nsColor: .systemRed)
        case TransferActivityPhase.installing, TransferActivityPhase.awaitingAcceptance: return Color.accentColor
        default: return nil
        }
    }

    static func symbol(for phase: String, isFolder: Bool) -> String {
        switch phase {
        case TransferActivityPhase.succeeded: return "checkmark.circle.fill"
        case TransferActivityPhase.failed: return "exclamationmark.triangle.fill"
        case TransferActivityPhase.installing: return "arrow.down.app.fill"
        case TransferActivityPhase.awaitingAcceptance: return "arrow.down.circle.fill"
        default: return isFolder ? "folder.fill" : "doc.fill"
        }
    }
}

/// Leading SF Symbol for a transfer: plain glyph, no container.
@available(macOS 27.3, *)
struct LiveTransferGlyph: View {
    let attributes: TransferActivityAttributes
    let state: TransferActivityAttributes.ContentState
    var font: Font = .title2

    var body: some View {
        Image(systemName: LiveTransferTint.symbol(for: state.phase, isFolder: attributes.isFolder))
            .symbolRenderingMode(.hierarchical)
            .font(font)
            .foregroundStyle(LiveTransferTint.color(for: state.phase) ?? Color.secondary)
            .accessibilityHidden(true)
    }
}

@available(macOS 27.3, *)
struct LiveTransferStatusText: View {
    let attributes: TransferActivityAttributes
    let state: TransferActivityAttributes.ContentState

    private var isFailed: Bool { state.phase == TransferActivityPhase.failed }

    private var text: String {
        switch state.phase {
        case TransferActivityPhase.failed:
            return state.detailText
        case TransferActivityPhase.succeeded:
            return state.detailText.isEmpty ? state.statusText : state.detailText
        default:
            return state.statusText
        }
    }

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(isFailed ? Color(nsColor: .systemRed) : Color.secondary)
            .lineLimit(isFailed ? 2 : 1)
            .truncationMode(.tail)
    }
}

/// System progress bar while bytes move; system bar while the phone
/// installs; nothing for the result states.
@available(macOS 27.3, *)
struct LiveTransferProgress: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        switch state.phase {
        case TransferActivityPhase.progress:
            ProgressView(value: min(1, max(0, state.fraction)))
                .progressViewStyle(.linear)
        case TransferActivityPhase.installing:
            ProgressView()
                .progressViewStyle(.linear)
        default:
            EmptyView()
        }
    }
}

/// Standard push button wired to a transfer link.
@available(macOS 27.3, *)
struct LiveTransferButton: View {
    let action: String
    let title: String
    var prominent = false
    var tint: Color? = nil
    /// When set, renders like the call buttons: filled circle + glyph.
    var symbol: String? = nil

    var body: some View {
        if prominent, let symbol {
            Link(destination: LiveActivityURL.transfer(action: action)) {
                HStack(spacing: 5) {
                    Image(systemName: symbol)
                    Text(title)
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
            .controlSize(.small)
        } else if let symbol {
            Link(destination: LiveActivityURL.transfer(action: action)) {
                ZStack {
                    Circle().fill(tint ?? Color(nsColor: .systemRed))
                    Image(systemName: symbol)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
        } else if prominent {
            Link(destination: LiveActivityURL.transfer(action: action)) {
                Text(title)
            }
            .buttonStyle(.borderedProminent)
            .tint(tint)
            .controlSize(.small)
        } else {
            Link(destination: LiveActivityURL.transfer(action: action)) {
                Text(title)
            }
            .buttonStyle(.bordered)
            .tint(tint)
            .controlSize(.small)
        }
    }
}

@available(macOS 27.3, *)
struct LiveTransferActions: View {
    let attributes: TransferActivityAttributes
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 8) {
            switch state.phase {
            case TransferActivityPhase.progress:
                LiveTransferButton(action: "cancel", title: "Cancel", tint: Color(nsColor: .systemRed), symbol: "xmark")
                    .accessibilityLabel("Cancel transfer")
            case TransferActivityPhase.installing:
                // Dismiss only: pm install keeps running on the phone.
                LiveTransferButton(action: "dismiss", title: "Dismiss", tint: Color(nsColor: .systemRed), symbol: "xmark")
                    .accessibilityLabel("Dismiss install")
            case TransferActivityPhase.awaitingAcceptance:
                LiveTransferButton(action: "accept", title: "Accept", prominent: true)
                LiveTransferButton(action: "reject", title: "Reject")
            case TransferActivityPhase.succeeded:
                if attributes.isIncoming {
                    LiveTransferButton(action: "finder", title: "Show in Finder")
                } else if state.hasInstall {
                    LiveTransferButton(action: "install", title: "Install", prominent: true,
                                       tint: Color(nsColor: .systemGreen), symbol: "arrow.down.app")
                        .accessibilityLabel("Install on Android")
                }
            case TransferActivityPhase.failed:
                LiveTransferButton(action: "retry", title: "Retry", prominent: true)
                LiveTransferButton(action: "dismiss", title: "Dismiss")
            default:
                EmptyView()
            }
        }
        .fixedSize()
    }
}

/// Trailing status in the Dynamic Island expanded presentation.
@available(macOS 27.3, *)
struct LiveTransferPercentText: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        switch state.phase {
        case TransferActivityPhase.progress:
            Text(state.totalBytes > 0 ? "\(state.percent)%" : "\u{2026}")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        case TransferActivityPhase.installing:
            ProgressView()
                .controlSize(.small)
        default:
            EmptyView()
        }
    }
}

@available(macOS 27.3, *)
struct LiveTransferCard: View {
    let attributes: TransferActivityAttributes
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            LiveTransferGlyph(attributes: attributes, state: state)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 3) {
                Text(attributes.displayName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                LiveTransferStatusText(attributes: attributes, state: state)
                LiveTransferProgress(state: state)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            LiveTransferActions(attributes: attributes, state: state)
        }
        .padding(.horizontal, LiveCardMetrics.padding)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@available(macOS 27.3, *)
struct LiveTransferCompactLeading: View {
    let attributes: TransferActivityAttributes
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        LiveTransferGlyph(attributes: attributes, state: state, font: .body.weight(.medium))
    }
}

@available(macOS 27.3, *)
struct LiveTransferCompactTrailing: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        switch state.phase {
        case TransferActivityPhase.progress:
            Text(state.totalBytes > 0 ? "\(state.percent)%" : "\u{2026}")
                .font(.subheadline.weight(.medium))
                .monospacedDigit()
        case TransferActivityPhase.installing:
            ProgressView()
                .controlSize(.small)
        case TransferActivityPhase.succeeded where state.hasInstall:
            // Compact must advertise the install offer, not just done.
            Image(systemName: "arrow.down.app.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(nsColor: .systemGreen))
                .accessibilityHidden(true)
        default:
            EmptyView()
        }
    }
}

@available(macOS 27.3, *)
struct LiveTransferMinimal: View {
    let attributes: TransferActivityAttributes
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        LiveTransferGlyph(attributes: attributes, state: state, font: .body.weight(.medium))
    }
}
