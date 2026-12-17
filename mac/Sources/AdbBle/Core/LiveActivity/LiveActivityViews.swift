import AppKit
import SwiftUI

// shortcut: NO_LIVE_ACTIVITIES builds pills-only on pre-27.3 SDKs (CI runners without SDK 27.3); drop guards when hosted runners ship Xcode 27.3.
#if !NO_LIVE_ACTIVITIES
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

    private var initials: String { callInitials(from: name) }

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
                    Circle().fill(Color.primary.opacity(0.12))
                    if initials.isEmpty {
                        Image(systemName: "person.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Text(initials)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
                .frame(width: size, height: size)
            }
        }
        .accessibilityHidden(true)
    }

    private static func photo(hash: String?) -> NSImage? {
        guard let hash, let fileName = LiveActivityArt.fileName(hash: hash),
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
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            HStack(spacing: 5) {
                Text(liveCallElapsed(state.tick))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                if !attributes.callerNumber.isEmpty {
                    Text("·")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                    Text(attributes.callerNumber)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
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

/// Icon-only circular push button shared by the call and transfer cards.
@available(macOS 27.3, *)
struct LiveCircleLinkButton: View {
    let url: URL
    let symbol: String
    let label: String
    let tint: Color

    var body: some View {
        Link(destination: url) {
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

/// Icon-only circular push button wired to a call link.
@available(macOS 27.3, *)
struct LiveCallButton: View {
    let action: String
    let symbol: String
    let label: String
    let tint: Color

    var body: some View {
        LiveCircleLinkButton(url: LiveActivityURL.call(action: action), symbol: symbol, label: label, tint: tint)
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
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                LiveCallStatusText(attributes: attributes, state: state)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            LiveCallActions(isRinging: isRinging)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(attributes.callerName), \(isRinging ? "incoming call" : "active call")")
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
            Image(systemName: "phone.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(LiveCardMetrics.green)
                .accessibilityLabel("Incoming call")
        } else {
            // Collapsed active call: waveform + timer only, no end-call
            // button (it lives in the expanded card).
            HStack(spacing: 5) {
                LiveCallWaveform(tick: state.tick)
                Text(liveCallElapsed(state.tick))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.primary)
                    .fixedSize()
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
    static func color(for phase: TransferActivityPhase) -> Color? {
        switch phase {
        case .succeeded: return LiveCardMetrics.green
        case .failed: return LiveCardMetrics.red
        case .installing, .awaitingAcceptance: return Color.accentColor
        case .progress: return nil
        }
    }

    static func symbol(for phase: TransferActivityPhase, isFolder: Bool) -> String {
        switch phase {
        case .succeeded: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        case .installing: return "arrow.down.app.fill"
        case .awaitingAcceptance: return "arrow.down.circle.fill"
        case .progress: return isFolder ? "folder.fill" : "doc.fill"
        }
    }
}

/// Leading disc for a transfer: circular glyph tile whose radius matches
/// the 32pt circular action buttons, wrapped in a thick progress ring
/// while bytes move. Ring tint + corner badge carry direction: accent
/// up-arrow sending, green down-arrow receiving.
@available(macOS 27.3, *)
struct LiveTransferDisc: View {
    let attributes: TransferActivityAttributes
    let state: TransferActivityAttributes.ContentState
    var discSize: CGFloat = 32
    var ringSize: CGFloat = 40
    var lineWidth: CGFloat = 5
    /// Compact/minimal: plain disc only — icon + trailing percent, no ring/badge.
    var showsProgressRing = true

    private var ringColor: Color {
        attributes.isIncoming ? LiveCardMetrics.green : Color.accentColor
    }

    /// Disc fill/glyph tint per phase (progress uses the direction color).
    private var discTint: Color {
        switch state.phase {
        case .progress, .installing, .awaitingAcceptance: return ringColor
        case .succeeded: return LiveCardMetrics.green
        case .failed: return LiveCardMetrics.red
        }
    }

    private var glyphTint: Color {
        LiveTransferTint.color(for: state.phase) ?? Color.primary
    }

    private var ringFraction: Double? {
        switch state.phase {
        case .progress: return min(1, max(0, state.fraction))
        case .installing: return 0.25
        default: return nil
        }
    }

    var body: some View {
        ZStack {
            // Tinted fill + white glyph: grey-on-grey vanished on dark glass.
            Circle()
                .fill(showsProgressRing ? discTint.opacity(0.22) : Color.primary.opacity(0.10))
                .frame(width: discSize, height: discSize)
            Image(systemName: LiveTransferTint.symbol(for: state.phase, isFolder: attributes.isFolder))
                .font(.system(size: discSize * 0.5, weight: .semibold))
                .foregroundStyle(showsProgressRing ? Color.white : glyphTint)
            if showsProgressRing, let fraction = ringFraction {
                Circle()
                    .strokeBorder(Color.white.opacity(0.30), lineWidth: lineWidth)
                    .frame(width: ringSize, height: ringSize)
                // Inset by lineWidth so the centered stroke stays inside the
                // ring box (outer diameter unchanged: path + lineWidth).
                Circle()
                    .trim(from: 0, to: fraction)
                    .stroke(ringColor, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .frame(width: ringSize - lineWidth, height: ringSize - lineWidth)
                    .rotationEffect(.degrees(-90))
            }
            if showsProgressRing, state.phase == .progress {
                // Badge outside the ring with a dark keyline, so it reads as
                // its own piece instead of a second arc fragment.
                Image(systemName: attributes.isIncoming ? "arrow.down" : "arrow.up")
                    .font(.system(size: ringSize * 0.21, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: ringSize * 0.40, height: ringSize * 0.40)
                    .background(ringColor, in: Circle())
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.55), lineWidth: 1.5))
                    // 0.36 keeps badge + keyline inside the container frame
                    // (was exactly on the edge at 0.40, keyline clipped).
                    .offset(x: ringSize * 0.36, y: ringSize * 0.36)
            }
        }
        .frame(width: ringSize + ringSize * 0.2, height: ringSize + ringSize * 0.2)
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
        case .failed:
            return state.detailText
        case .succeeded:
            return state.detailText.isEmpty ? state.statusText : state.detailText
        case .progress, .installing:
            // Percent lives in the ring/trailing slot; the status line
            // stays a verb ("Sending"), not "Sending · 62%".
            let parts = state.statusText.components(separatedBy: "·")
            guard parts.count > 1 else { return state.statusText }
            let head = parts.dropLast().joined(separator: "·").trimmingCharacters(in: .whitespaces)
            return head.isEmpty ? state.statusText : head
        default:
            return state.statusText
        }
    }

    var body: some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(isFailed ? LiveCardMetrics.red : Color.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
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
            LiveCircleLinkButton(
                url: LiveActivityURL.transfer(action: action), symbol: symbol,
                label: title, tint: tint ?? LiveCardMetrics.red)
                .accessibilityLabel(title)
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
            case .progress:
                LiveTransferButton(action: "cancel", title: "Cancel", tint: LiveCardMetrics.red, symbol: "xmark")
                    .accessibilityLabel("Cancel transfer")
            case .installing:
                // Dismiss only: pm install keeps running on the phone.
                LiveTransferButton(action: "dismiss", title: "Dismiss", tint: LiveCardMetrics.red, symbol: "xmark")
                    .accessibilityLabel("Dismiss install")
            case .awaitingAcceptance:
                LiveTransferButton(action: "accept", title: "Accept", prominent: true)
                LiveTransferButton(action: "reject", title: "Reject")
            case .succeeded:
                if attributes.isIncoming {
                    LiveTransferButton(action: "finder", title: "Show in Finder",
                                       tint: Color.secondary, symbol: "folder")
                } else if state.hasInstall {
                    LiveTransferButton(action: "install", title: "Install on Android",
                                       tint: LiveCardMetrics.green, symbol: "arrow.down.app")
                }
            case .failed:
                LiveTransferButton(action: "retry", title: "Retry transfer",
                                   tint: Color(nsColor: .systemOrange), symbol: "arrow.clockwise")
                LiveTransferButton(action: "dismiss", title: "Dismiss transfer",
                                   tint: LiveCardMetrics.red, symbol: "xmark")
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
        case .progress:
            Text(state.totalBytes > 0 ? "\(state.percent)%" : "\u{2026}")
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
        case .installing:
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
        HStack(alignment: .center, spacing: 10) {
            LiveTransferDisc(attributes: attributes, state: state)

            VStack(alignment: .leading, spacing: 1) {
                Text(attributes.displayName)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .minimumScaleFactor(0.6)
                    .allowsTightening(true)
                LiveTransferStatusText(attributes: attributes, state: state)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            LiveTransferActions(attributes: attributes, state: state)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(attributes.displayName), \(state.statusText)")
        .padding(.horizontal, 10)
        // 10pt clears ring + badge from the card edges (was 6pt: ring top
        // clipped where the system container insets the expanded card).
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

@available(macOS 27.3, *)
struct LiveTransferCompactLeading: View {
    let attributes: TransferActivityAttributes
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        LiveTransferDisc(
            attributes: attributes, state: state,
            discSize: 20, ringSize: 26, lineWidth: 3, showsProgressRing: false
        )
    }
}

@available(macOS 27.3, *)
struct LiveTransferCompactTrailing: View {
    let state: TransferActivityAttributes.ContentState

    var body: some View {
        switch state.phase {
        case .progress, .installing:
            LiveTransferPercentText(state: state)
        case .succeeded where state.hasInstall:
            // Compact must advertise the install offer, not just done.
            Image(systemName: "arrow.down.app.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(LiveCardMetrics.green)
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
        LiveTransferDisc(
            attributes: attributes, state: state,
            discSize: 20, ringSize: 26, lineWidth: 3, showsProgressRing: false
        )
    }
}
#endif
