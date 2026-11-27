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
/// morphing animation across `ringing` → `active`.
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
    @State private var sampledAvatarColor: Color?
    @State private var hoveredTarget: HoverTarget?

    private enum HoverTarget: Equatable {
        case avatar, accept, decline
    }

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
        pillShell
            .frame(width: CallPillMetrics.ringingWidth, height: CallPillMetrics.height, alignment: .center)
            .scaleEffect(model.isPresented ? 1.0 : 0.86, anchor: .top)
            .offset(y: model.isPresented ? 0 : -10)
            .opacity(model.isPresented ? 1.0 : 0.0)
            .animation(.spring(duration: 0.32, bounce: 0.08), value: model.isPresented)
            .animation(.spring(duration: 0.34, bounce: 0.05), value: isRinging)
            .task(id: call.contactHash) { await loadAvatarIfNeeded() }
            .onChange(of: displayedAvatar, initial: true) { _, newImage in
                sampledAvatarColor = newImage?.dominantBleedColor
            }
            .onChange(of: isRinging) { _, ringing in
                if !ringing && hoveredTarget == .accept {
                    hoveredTarget = nil
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(isRinging ? "Incoming call from \(call.name)" : "Call with \(call.name)")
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

    /// Soft ambient color bleed inside the capsule when hovering the avatar or
    /// action buttons; each radial gradient's diameter (64pt) matches its frame
    /// and sits inside `clipShape(shape)` so it never clips harshly.
    private var colorBleedLayer: some View {
        ZStack {
            HStack(spacing: 0) {
                RadialGradient(
                    colors: [avatarBleedColor.opacity(0.28), .clear],
                    center: .center,
                    startRadius: 0,
                    endRadius: 32
                )
                .frame(width: 64, height: 64)
                .offset(x: -8)
                .opacity(hoveredTarget == .avatar ? 1 : 0)

                Spacer(minLength: 0)
            }

            HStack(spacing: 0) {
                Spacer(minLength: 0)

                ZStack(alignment: .trailing) {
                    RadialGradient(
                        colors: [Color(nsColor: .systemGreen).opacity(0.32), .clear],
                        center: .center,
                        startRadius: 0,
                        endRadius: 32
                    )
                    .frame(width: 64, height: 64)
                    .offset(x: -(CallPillMetrics.button + CallPillMetrics.buttonGap - 8))
                    .opacity(isRinging && hoveredTarget == .accept ? 1 : 0)

                    RadialGradient(
                        colors: [Color(nsColor: .systemRed).opacity(0.32), .clear],
                        center: .center,
                        startRadius: 0,
                        endRadius: 32
                    )
                    .frame(width: 64, height: 64)
                    .offset(x: 8)
                    .opacity(hoveredTarget == .decline ? 1 : 0)
                }
            }
        }
        .animation(.easeOut(duration: 0.18), value: hoveredTarget)
        .allowsHitTesting(false)
    }

    private var avatarBleedColor: Color {
        sampledAvatarColor ?? .white
    }

    private var pillRow: some View {
        HStack(spacing: 0) {
            avatarView

            VStack(alignment: .leading, spacing: 1) {
                Text(call.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(call.number ?? "Incoming call")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: CallPillMetrics.textWidth, alignment: .leading)
            .padding(.leading, CallPillMetrics.gap)
            .frame(width: isRinging ? CallPillMetrics.textWidth + CallPillMetrics.gap : 0, alignment: .leading)
            .clipped()
            .opacity(isRinging ? 1 : 0)

            Spacer(minLength: 0)

            // Keep the green button at its true 32x32 size so its circular
            // shape never squishes; slide/fade it out as the pill narrows.
            ZStack(alignment: .trailing) {
                CallPillAction(
                    kind: .accept,
                    action: model.onAccept,
                    onHoverChanged: { updateHover(.accept, $0) }
                )
                .opacity(isRinging ? 1 : 0)
                .allowsHitTesting(isRinging)
                .padding(.trailing, CallPillMetrics.buttonGap)
            }
            .frame(width: isRinging ? CallPillMetrics.button + CallPillMetrics.buttonGap : 0, alignment: .trailing)
            .clipped()

            CallPillAction(
                kind: isRinging ? .decline : .end,
                action: model.onDecline,
                onHoverChanged: { updateHover(.decline, $0) }
            )
        }
    }

    private func updateHover(_ target: HoverTarget, _ isHovered: Bool) {
        if isHovered {
            hoveredTarget = target
        } else if hoveredTarget == target {
            hoveredTarget = nil
        }
    }

    // MARK: - Avatar

    private var avatarView: some View {
        CallPillAvatarGem(
            image: displayedAvatar,
            initials: initials,
            onHoverChanged: { updateHover(.avatar, $0) }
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
        guard avatar == nil else { return }
        guard let hash = call.contactHash, !hash.isEmpty else {
            loadedAvatar = nil
            return
        }
        if let cached = IconCache.shared.cachedContactImage(for: hash) {
            loadedAvatar = cached
            return
        }
        loadedAvatar = nil
        let fetched = await model.loadAvatar?(hash)
        guard !Task.isCancelled, call.contactHash == hash else { return }
        loadedAvatar = fetched
    }
}

// MARK: - Avatar Gem

private struct CallPillAvatarGem: View {
    let image: NSImage?
    let initials: String
    var onHoverChanged: (Bool) -> Void = { _ in }

    @State private var isHovered = false

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(isHovered ? 0.22 : 0.15),
                                Color.white.opacity(isHovered ? 0.08 : 0.04)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )

                if initials.isEmpty {
                    Image(systemName: "person.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                } else {
                    Text(initials)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                }
            }
        }
        .frame(width: CallPillMetrics.avatar, height: CallPillMetrics.avatar)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isHovered ? 0.42 : 0.28),
                        Color.white.opacity(0.04),
                        Color.white.opacity(isHovered ? 0.18 : 0.10)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.5
            )
        )
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
            onHoverChanged(hovering)
        }
    }
}

// MARK: - Glass shell

private struct CallPillGlass: ViewModifier {
    let shape: Capsule

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.clear, in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
        }
    }
}

// MARK: - Actions

private struct CallPillAction: View {
    enum Kind { case accept, decline, end }

    let kind: Kind
    let action: () -> Void
    var onHoverChanged: (Bool) -> Void = { _ in }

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
        Button(action: action) {
            gemBody
        }
        .buttonStyle(CallPillPressStyle())
        .animation(.easeOut(duration: 0.16), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
            onHoverChanged(hovering)
        }
        .help(label)
        .accessibilityLabel(label)
    }

    private var gemBody: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(0.84))

            // Subtle top specular glass catchlight without shifting the button's color shade
            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(isHovered ? 0.22 : 0.14),
                            Color.white.opacity(0.02),
                            .clear
                        ],
                        startPoint: .top,
                        endPoint: .center
                    )
                )

            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.16), radius: 1.5, y: 0.5)
        }
        .frame(width: CallPillMetrics.button, height: CallPillMetrics.button)
        .clipShape(Circle())
        .overlay(
            Circle().strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(isHovered ? 0.48 : 0.32),
                        Color.white.opacity(0.08),
                        Color.white.opacity(isHovered ? 0.24 : 0.14)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                ),
                lineWidth: 0.5
            )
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

private extension NSImage {
    /// Samples an average color from the avatar for hover color bleed.
    var dominantBleedColor: Color? {
        guard let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let alpha = CGFloat(pixel[3]) / 255.0
        guard alpha > 0.05 else { return nil }
        let r = min(1.0, CGFloat(pixel[0]) / 255.0 / alpha)
        let g = min(1.0, CGFloat(pixel[1]) / 255.0 / alpha)
        let b = min(1.0, CGFloat(pixel[2]) / 255.0 / alpha)
        // Lift dark avatars slightly so the glass bleed stays visible without muddying.
        let peak = max(r, g, b)
        let lift = peak > 0.05 && peak < 0.55 ? (0.55 / peak) : 1.0
        return Color(
            nsColor: NSColor(
                srgbRed: min(1.0, r * lift),
                green: min(1.0, g * lift),
                blue: min(1.0, b * lift),
                alpha: 1.0
            )
        )
    }
}
