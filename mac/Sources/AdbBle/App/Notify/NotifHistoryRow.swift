import SwiftUI

struct NotifHistoryRow: View {
    let entry: NotifEntry
    let epoch: Int
    var viewOnly: Bool = false
    let isReplying: Bool
    @Binding var replyDraft: String
    let onToggleReply: () -> Void
    let onSendReply: () -> Void
    let onMarkRead: () -> Void
    let onSwipeRead: () -> Void
    let onDismiss: () -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var armedAction: SwipeAction? = nil
    @State private var isHovered = false
    @State private var scrollMonitor: Any? = nil
    @State private var trackpadDeltaX: CGFloat = 0
    @State private var appPrimaryColor: Color = .accentColor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum SwipeAction {
        case dismiss
        case markRead
    }

    private let triggerThreshold: CGFloat = 60
    private let maxSwipe: CGFloat = 96
    private let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)

    var body: some View {
        ZStack {
            if abs(dragOffset) > 2 {
                NotifSwipeBackdrop(
                    dragOffset: dragOffset,
                    triggerThreshold: triggerThreshold,
                    cornerRadius: 14
                )
            }

            NotifCardSurface(
                entry: entry,
                epoch: epoch,
                viewOnly: viewOnly,
                isReplying: !viewOnly && isReplying,
                isHovered: isHovered,
                primaryColor: appPrimaryColor,
                cardShape: cardShape,
                replyDraft: $replyDraft,
                onToggleReply: onToggleReply,
                onSendReply: onSendReply,
                onMarkRead: onMarkRead
            )
            .offset(x: dragOffset)
        }
        .clipShape(cardShape)
        .opacity(entry.dismissed ? 0.60 : (viewOnly ? 0.80 : 1.0))
        .contentShape(cardShape)
        .contextMenu {
            if !viewOnly, !entry.dismissed {
                if entry.canMarkRead {
                    Button {
                        onMarkRead()
                    } label: {
                        Label("Mark as Read", systemImage: "envelope.open")
                    }
                }
                Button {
                    onSwipeRead()
                } label: {
                    Label("Clear from Mac", systemImage: "checkmark.circle")
                }
                Button(role: .destructive) {
                    onDismiss()
                } label: {
                    Label("Dismiss", systemImage: "xmark")
                }
            }
        }
        .onChange(of: epoch, initial: true) { _, _ in
            refreshPrimaryColor()
        }
        .onChange(of: entry.appHash) { _, _ in
            refreshPrimaryColor()
        }
        .onHover { hovering in
            if reduceMotion {
                isHovered = hovering
            } else {
                withAnimation(.easeOut(duration: 0.20)) {
                    isHovered = hovering
                }
            }
            if hovering {
                startScrollSwipeMonitor()
            } else {
                stopScrollSwipeMonitor()
            }
        }
        .onDisappear {
            stopScrollSwipeMonitor()
        }
        .gesture(
            DragGesture(minimumDistance: 14)
                .onChanged { value in
                    guard !viewOnly, !entry.dismissed, abs(value.translation.width) > abs(value.translation.height) else { return }
                    updateSwipeOffset(value.translation.width)
                }
                .onEnded { _ in
                    finishSwipe()
                }
        )
    }

    private func refreshPrimaryColor() {
        if let nsColor = IconCache.shared.cachedAppPrimaryColor(for: entry.appHash) {
            appPrimaryColor = Color(nsColor: nsColor)
        } else {
            let palette: [Color] = [.blue, .green, .orange, .pink, .indigo, .teal]
            appPrimaryColor = palette[Int(entry.appHash) % palette.count]
        }
    }

    private func updateSwipeOffset(_ rawWidth: CGFloat) {
        dragOffset = min(maxSwipe, max(-maxSwipe, rawWidth))
        let nextArmed: SwipeAction?
        if dragOffset <= -triggerThreshold {
            nextArmed = .dismiss
        } else if dragOffset >= triggerThreshold {
            nextArmed = .markRead
        } else {
            nextArmed = nil
        }
        if nextArmed != nil && nextArmed != armedAction {
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        }
        armedAction = nextArmed
    }

    private func finishSwipe() {
        let action: SwipeAction?
        if dragOffset <= -triggerThreshold, !entry.dismissed {
            action = .dismiss
        } else if dragOffset >= triggerThreshold, !entry.dismissed {
            action = .markRead
        } else {
            action = nil
        }

        armedAction = nil
        trackpadDeltaX = 0

        if let action {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            dragOffset = 0
            switch action {
            case .dismiss:
                onDismiss()
            case .markRead:
                onSwipeRead()
            }
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                dragOffset = 0
            }
        }
    }

    private func startScrollSwipeMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            guard isHovered, !viewOnly, !entry.dismissed, event.momentumPhase == [] else { return event }
            if event.phase == .began {
                trackpadDeltaX = 0
            } else if event.phase == .changed {
                let dx = event.scrollingDeltaX
                let dy = event.scrollingDeltaY
                if abs(dx) > abs(dy) && (abs(dx) > 0.5 || trackpadDeltaX != 0) {
                    trackpadDeltaX += dx * (event.hasPreciseScrollingDeltas ? 0.85 : 6.0)
                    updateSwipeOffset(trackpadDeltaX)
                    return nil
                }
            } else if event.phase == .ended || event.phase == .cancelled {
                if trackpadDeltaX != 0 || dragOffset != 0 {
                    finishSwipe()
                }
            }
            return event
        }
    }

    private func stopScrollSwipeMonitor() {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
        if trackpadDeltaX != 0 || dragOffset != 0 {
            finishSwipe()
        }
    }
}

private struct NotifSwipeBackdrop: View {
    let dragOffset: CGFloat
    let triggerThreshold: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        if dragOffset < -2 {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                let width = max(0, -dragOffset - 6)
                let armed = dragOffset <= -triggerThreshold
                VStack(spacing: 3) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                    if width >= 46 {
                        Text("Dismiss")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white)
                .frame(width: width)
                .frame(maxHeight: .infinity)
                .background(
                    Color(nsColor: NSColor(calibratedRed: 0.96, green: 0.27, blue: 0.31, alpha: armed ? 1.0 : 0.85)),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .opacity(min(1.0, Double(-dragOffset) / 24.0))
            }
        } else if dragOffset > 2 {
            HStack(spacing: 0) {
                let width = max(0, dragOffset - 6)
                let armed = dragOffset >= triggerThreshold
                VStack(spacing: 3) {
                    Image(systemName: "envelope.open.fill")
                        .font(.system(size: 11, weight: .semibold))
                    if width >= 46 {
                        Text("Read")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(.white)
                .frame(width: width)
                .frame(maxHeight: .infinity)
                .background(
                    Color.accentColor.opacity(armed ? 1.0 : 0.85),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
                .opacity(min(1.0, Double(dragOffset) / 24.0))
                Spacer(minLength: 0)
            }
        }
    }
}

private struct NotifCardSurface: View {
    let entry: NotifEntry
    let epoch: Int
    let viewOnly: Bool
    let isReplying: Bool
    let isHovered: Bool
    let primaryColor: Color
    let cardShape: RoundedRectangle
    @Binding var replyDraft: String
    let onToggleReply: () -> Void
    let onSendReply: () -> Void
    let onMarkRead: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            NotifCardHeader(
                appHash: entry.appHash,
                epoch: epoch,
                appLabel: entry.appLabel,
                title: entry.title,
                senderName: entry.senderName,
                replied: entry.replied,
                viewOnly: viewOnly,
                timestamp: entry.timestamp
            )

            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2.5) {
                    if !entry.title.isEmpty {
                        Text(entry.title)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    if !entry.body.isEmpty {
                        Text(entry.body)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if entry.contactHash != nil || entry.imageKey != nil {
                    NotifTrailingMedia(
                        contactHash: entry.contactHash,
                        imageKey: entry.imageKey,
                        epoch: epoch
                    )
                }
            }

            if !viewOnly, !entry.dismissed && (entry.canMarkRead || entry.canReply) {
                NotifActionRow(
                    canMarkRead: entry.canMarkRead,
                    canReply: entry.canReply,
                    primaryColor: primaryColor,
                    onMarkRead: onMarkRead,
                    onToggleReply: onToggleReply
                )
                .padding(.top, 3)
            }

            if isReplying {
                NotifReplyBar(
                    replyDraft: $replyDraft,
                    primaryColor: primaryColor,
                    onSendReply: onSendReply
                )
                .padding(.top, 3)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            SurfaceRadialGlow(
                color: primaryColor,
                isActive: isHovered && !entry.dismissed
            )
        }
        .clipShape(cardShape)
        .modifier(SurfaceGlassModifier(dismissed: entry.dismissed, isHovered: isHovered, primaryColor: primaryColor, shape: cardShape))
    }
}

private struct NotifCardHeader: View {
    let appHash: UInt16
    let epoch: Int
    let appLabel: String
    let title: String
    let senderName: String
    let replied: Bool
    let viewOnly: Bool
    let timestamp: Date

    private var relativeTimeText: String {
        let elapsed = max(0, Int(Date().timeIntervalSince(timestamp)))
        if elapsed < 60 { return "now" }
        let mins = elapsed / 60
        if mins < 60 { return "\(mins) min ago" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)h ago" }
        return timestamp.formatted(.dateTime.month(.abbreviated).day())
    }

    var body: some View {
        HStack(spacing: 5) {
            AppIconBadge(appHash: appHash, epoch: epoch, size: 14)

            Text(appLabel)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.92))
                .lineLimit(1)

            if !senderName.isEmpty,
               senderName != title,
               senderName != appLabel {
                Text("· \(senderName)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            if replied {
                Text("· Replied")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.green)
            } else if viewOnly {
                Image(systemName: "eye")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("Muted · View only")
            }

            Spacer(minLength: 6)

            Text(relativeTimeText)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }
}

private struct NotifTrailingMedia: View {
    let contactHash: String?
    let imageKey: String?
    let epoch: Int

    var body: some View {
        let _ = epoch
        if let ch = contactHash, let contactImg = IconCache.shared.cachedContactImage(for: ch) {
            Spacer(minLength: 4)
            Image(nsImage: contactImg)
                .resizable()
                .scaledToFill()
                .frame(width: 34, height: 34)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.8))
        } else if let ik = imageKey,
                  let notifImg = IconCache.shared.cachedNotifImage(for: ik) {
            Spacer(minLength: 4)
            Image(nsImage: notifImg)
                .resizable()
                .scaledToFill()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8))
        }
    }
}

private struct NotifActionRow: View {
    let canMarkRead: Bool
    let canReply: Bool
    let primaryColor: Color
    let onMarkRead: () -> Void
    let onToggleReply: () -> Void

    var body: some View {
        GlassGroup(spacing: 6) {
            HStack(spacing: 6) {
                Spacer(minLength: 0)
                if canMarkRead {
                    NotifActionPillButton(title: "Mark as read", tint: primaryColor, action: onMarkRead)
                }
                if canReply {
                    NotifActionPillButton(title: "Reply", tint: primaryColor, action: onToggleReply)
                }
            }
        }
    }
}

private struct NotifReplyBar: View {
    @Binding var replyDraft: String
    let primaryColor: Color
    let onSendReply: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            TextField("Type reply…", text: $replyDraft)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 10.5))
                .onSubmit(onSendReply)
            NotifActionPillButton(title: "Send", tint: primaryColor, action: onSendReply)
        }
    }
}
