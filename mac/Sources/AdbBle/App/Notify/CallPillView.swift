import AppKit
import SwiftUI

/// Every horizontal value is derived from the pill width, so the content never
/// overflows the capsule.
private enum CallPillMetrics {
    static let height: CGFloat = 48
    static let horizontalPadding: CGFloat = 8
    static let avatar: CGFloat = 32
    static let gap: CGFloat = 10
    static let buttonGap: CGFloat = 6
    static let button: CGFloat = 32
    static let ringingWidth: CGFloat = 244
    static let activeWidth: CGFloat = 86
    static let textWidth: CGFloat = ringingWidth - horizontalPadding * 2 - avatar - gap * 2 - button * 2 - buttonGap
}

/// Observable wrapper so `CallPillPanelController` can update the call state
/// in place without recreating `NSHostingView.rootView`, preserving SwiftUI's
/// `@Namespace` and morphing animation across `ringing` → `active`.
@Observable
final class CallPillModel {
    var call: PhoneCallState
    var isPresented: Bool
    var loadAvatar: ((String) async -> NSImage?)?
    var onAccept: () -> Void
    var onDecline: () -> Void

    init(
        call: PhoneCallState,
        isPresented: Bool = true,
        loadAvatar: ((String) async -> NSImage?)? = nil,
        onAccept: @escaping () -> Void = {},
        onDecline: @escaping () -> Void = {}
    ) {
        self.call = call
        self.isPresented = isPresented
        self.loadAvatar = loadAvatar
        self.onAccept = onAccept
        self.onDecline = onDecline
    }
}

/// Compact call surface. Ringing shows the caller with answer and decline; an
/// answered call collapses to the avatar plus one red hang-up control. The pill
/// is the only call UI — it floats under the menu bar item with no popover
/// chrome behind it.
struct CallPillView: View {
    var model: CallPillModel
    /// Preloaded photo for previews and snapshots.
    var avatar: NSImage? = nil

    @State private var loadedAvatar: NSImage?

    private var call: PhoneCallState { model.call }
    private var isRinging: Bool { call.state == "ringing" }
    private var displayedAvatar: NSImage? { avatar ?? loadedAvatar }
    private let shape = Capsule(style: .continuous)

    init(
        model: CallPillModel,
        avatar: NSImage? = nil
    ) {
        self.model = model
        self.avatar = avatar
    }

    init(
        call: PhoneCallState,
        avatar: NSImage? = nil,
        loadAvatar: ((String) async -> NSImage?)? = nil,
        onAccept: @escaping () -> Void,
        onDecline: @escaping () -> Void
    ) {
        self.model = CallPillModel(
            call: call,
            loadAvatar: loadAvatar,
            onAccept: onAccept,
            onDecline: onDecline
        )
        self.avatar = avatar
    }

    static func size(isRinging: Bool) -> CGSize {
        CGSize(
            width: isRinging ? CallPillMetrics.ringingWidth : CallPillMetrics.activeWidth,
            height: CallPillMetrics.height
        )
    }

    var body: some View {
        pillBody
            .frame(width: CallPillMetrics.ringingWidth, height: CallPillMetrics.height, alignment: .center)
            .scaleEffect(model.isPresented ? 1.0 : 0.86, anchor: .top)
            .offset(y: model.isPresented ? 0 : -10)
            .opacity(model.isPresented ? 1.0 : 0.0)
            .animation(.spring(duration: 0.32, bounce: 0.08), value: model.isPresented)
            .animation(.spring(duration: 0.34, bounce: 0.05), value: isRinging)
            .task(id: call.contactHash) { await loadAvatarIfNeeded() }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(isRinging ? "Incoming call from \(call.name)" : "Call with \(call.name)")
    }

    @ViewBuilder
    private var pillBody: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: CallPillMetrics.buttonGap) {
                pillShell
            }
        } else {
            pillShell
        }
    }

    private var pillShell: some View {
        pillRow
            .padding(.horizontal, CallPillMetrics.horizontalPadding)
            .frame(
                width: Self.size(isRinging: isRinging).width,
                height: CallPillMetrics.height
            )
            .background {
                colorBleedLayer
            }
            .clipShape(shape)
            .modifier(CallPillGlass(shape: shape))
            .contentShape(shape)
    }

    /// Soft ambient color bleed inside the capsule; each radial gradient's
    /// diameter (64pt) is larger than 2 * endRadius (32pt) so it never clips
    /// against its own frame.
    private var colorBleedLayer: some View {
        HStack(spacing: 0) {
            RadialGradient(
                colors: [Color.white.opacity(0.08), .clear],
                center: .center,
                startRadius: 0,
                endRadius: 32
            )
            .frame(width: 64, height: 64)
            .offset(x: -8)

            Spacer(minLength: 0)

            RadialGradient(
                colors: [Color(nsColor: .systemGreen).opacity(0.16), .clear],
                center: .center,
                startRadius: 0,
                endRadius: 28
            )
            .frame(width: 56, height: 56)
            .opacity(isRinging ? 1 : 0)

            RadialGradient(
                colors: [Color(nsColor: .systemRed).opacity(0.16), .clear],
                center: .center,
                startRadius: 0,
                endRadius: 28
            )
            .frame(width: 56, height: 56)
            .offset(x: 4)
        }
        .allowsHitTesting(false)
    }

    private var pillRow: some View {
        HStack(spacing: 0) {
            avatarView

            VStack(alignment: .leading, spacing: 1) {
                Text(call.name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(call.number ?? "Incoming call")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(width: CallPillMetrics.textWidth, alignment: .leading)
            .padding(.leading, CallPillMetrics.gap)
            .frame(width: isRinging ? CallPillMetrics.textWidth + CallPillMetrics.gap : 0, alignment: .leading)
            .clipped()
            .opacity(isRinging ? 1 : 0)

            Spacer(minLength: 0)

            // Keep the green button at its true 32x32 size so its circular
            // glassEffect never squishes; slide/fade it out as the pill narrows.
            ZStack(alignment: .trailing) {
                CallPillAction(kind: .accept, action: model.onAccept)
                    .opacity(isRinging ? 1 : 0)
                    .allowsHitTesting(isRinging)
                    .padding(.trailing, CallPillMetrics.buttonGap)
            }
            .frame(width: isRinging ? CallPillMetrics.button + CallPillMetrics.buttonGap : 0, alignment: .trailing)
            .clipped()

            CallPillAction(kind: isRinging ? .decline : .end, action: model.onDecline)
        }
    }

    // MARK: - Avatar

    private var avatarView: some View {
        CallPillAvatarGem(
            image: displayedAvatar,
            initials: initials
        )
    }

    /// First letters of the first two words, shown when no contact photo exists.
    private var initials: String {
        let letters = call.name
            .split(separator: " ")
            .prefix(2)
            .compactMap(\.first)
        return String(letters).uppercased()
    }

    // MARK: - Avatar loading

    private func loadAvatarIfNeeded() async {
        guard avatar == nil, let hash = call.contactHash else { return }
        if let cached = IconCache.shared.cachedContactImage(for: hash) {
            loadedAvatar = cached
            return
        }
        loadedAvatar = await model.loadAvatar?(hash)
    }
}

// MARK: - Avatar Gem

private struct CallPillAvatarGem: View {
    let image: NSImage?
    let initials: String

    @State private var isHovered = false

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .opacity(0.76)
            } else {
                Circle()
                    .fill(Color.white.opacity(isHovered ? 0.18 : 0.14))

                if initials.isEmpty {
                    Image(systemName: "person.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                } else {
                    Text(initials)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: CallPillMetrics.avatar, height: CallPillMetrics.avatar)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(Color.white.opacity(isHovered ? 0.42 : 0.28), lineWidth: 0.5)
        )
        .modifier(CallPillAvatarGlass())
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Glass shell

private struct CallPillGlass: ViewModifier {
    let shape: Capsule

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
        }
    }
}

private struct CallPillAvatarGlass: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.clear, in: .circle)
        } else {
            content
                .background(.ultraThinMaterial, in: Circle())
        }
    }
}

// MARK: - Actions

private struct CallPillAction: View {
    enum Kind { case accept, decline, end }

    let kind: Kind
    let action: () -> Void

    @State private var isHovered = false

    private var tint: Color {
        switch kind {
        case .accept: return Color(nsColor: .systemGreen)
        case .decline, .end: return Color(nsColor: .systemRed)
        }
    }

    private var symbol: String {
        kind == .accept ? "phone.fill" : "phone.down.fill"
    }

    private var label: String {
        switch kind {
        case .accept: return "Answer call"
        case .decline: return "Decline call"
        case .end: return "End call"
        }
    }

    var body: some View {
        if #available(macOS 26.0, *) {
            Button(action: action) {
                gemBody
            }
            .buttonStyle(.plain)
            .animation(.easeOut(duration: 0.16), value: isHovered)
            .onHover { isHovered = $0 }
            .glassEffect(.clear.interactive(), in: .circle)
            .help(label)
            .accessibilityLabel(label)
        } else {
            Button(action: action) {
                gemBody
            }
            .buttonStyle(CallPillPressStyle())
            .animation(.easeOut(duration: 0.16), value: isHovered)
            .onHover { isHovered = $0 }
            .help(label)
            .accessibilityLabel(label)
        }
    }

    private var gemBody: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(isHovered ? 0.92 : 0.85))

            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: CallPillMetrics.button, height: CallPillMetrics.button)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(Color.white.opacity(isHovered ? 0.42 : 0.26), lineWidth: 0.5)
        )
        .contentShape(Circle())
    }
}

/// Instant press feedback with no animation.
private struct CallPillPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}
