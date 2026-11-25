import SwiftUI

struct NotifHistoryRow: View {
    let entry: NotifEntry
    let epoch: Int
    let isReplying: Bool
    @Binding var replyDraft: String
    @State private var dragOffset: CGFloat = 0
    @State private var armedAction: SwipeAction? = nil
    @State private var isHovered = false
    @State private var scrollMonitor: Any? = nil
    @State private var trackpadDeltaX: CGFloat = 0
    let onToggleReply: () -> Void
    let onSendReply: () -> Void
    let onMarkRead: () -> Void
    let onSwipeRead: () -> Void
    let onDismiss: () -> Void

    private enum SwipeAction {
        case dismiss
        case markRead
    }

    private let triggerThreshold: CGFloat = 60
    private let maxSwipe: CGFloat = 96

    private var relativeTimeText: String {
        let elapsed = max(0, Int(Date().timeIntervalSince(entry.timestamp)))
        if elapsed < 60 { return "now" }
        let mins = elapsed / 60
        if mins < 60 { return "\(mins) min ago" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)h ago" }
        return entry.timestamp.formatted(.dateTime.month(.abbreviated).day())
    }

    var body: some View {
        ZStack {
            // Swipe actions revealed behind the opaque card only while dragging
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
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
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
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .opacity(min(1.0, Double(dragOffset) / 24.0))
                    Spacer(minLength: 0)
                }
            }

            // Foreground opaque notification card
            VStack(alignment: .leading, spacing: 5) {
                // Header: App icon + App label (+ sender) + relative time
                HStack(spacing: 5) {
                    AppIconBadge(appHash: entry.appHash, epoch: epoch, size: 14)

                    Text(entry.appLabel)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(1)

                    if !entry.senderName.isEmpty,
                       entry.senderName != entry.title,
                       entry.senderName != entry.appLabel {
                        Text("· \(entry.senderName)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    if entry.replied {
                        Text("· Replied")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.green)
                    }

                    Spacer(minLength: 6)

                    Text(relativeTimeText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary.opacity(0.85))
                }

                // Content + optional right-aligned contact avatar / picture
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

                    if hasTrailingMedia {
                        Spacer(minLength: 4)
                        trailingAvatarView
                    }
                }

                // Subtle right-aligned action pills
                if !entry.dismissed && (entry.canMarkRead || entry.canReply) {
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        if entry.canMarkRead {
                            NotifActionPillButton(title: "Mark as read", action: onMarkRead)
                        }
                        if entry.canReply {
                            NotifActionPillButton(title: "Reply", action: onToggleReply)
                        }
                    }
                    .padding(.top, 3)
                }

                if isReplying {
                    HStack(spacing: 5) {
                        TextField("Type reply…", text: $replyDraft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10.5))
                            .onSubmit(onSendReply)
                        Button("Send", action: onSendReply)
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                    }
                    .padding(.top, 3)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        entry.dismissed
                            ? Color(nsColor: NSColor(calibratedRed: 0.165, green: 0.165, blue: 0.175, alpha: 1.0))
                            : Color(nsColor: NSColor(calibratedRed: 0.195, green: 0.195, blue: 0.21, alpha: 1.0))
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(entry.dismissed ? 0.04 : 0.08), lineWidth: 0.8)
            )
            .offset(x: dragOffset)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .opacity(entry.dismissed ? 0.60 : 1.0)
        .contentShape(Rectangle())
        .contextMenu {
            if !entry.dismissed {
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
        .onHover { hovering in
            isHovered = hovering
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
                    guard !entry.dismissed, abs(value.translation.width) > abs(value.translation.height) else { return }
                    updateSwipeOffset(value.translation.width)
                }
                .onEnded { _ in
                    finishSwipe()
                }
        )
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
            guard isHovered, !entry.dismissed, event.momentumPhase == [] else { return event }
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

    private var hasTrailingMedia: Bool {
        let _ = epoch
        if let ch = entry.contactHash, IconCache.shared.cachedContactImage(for: ch) != nil {
            return true
        }
        if let ik = entry.imageKey, IconCache.shared.cachedNotifImageURL(for: ik) != nil {
            return true
        }
        return false
    }

    @ViewBuilder
    private var trailingAvatarView: some View {
        let _ = epoch
        if let ch = entry.contactHash, let contactImg = IconCache.shared.cachedContactImage(for: ch) {
            Image(nsImage: contactImg)
                .resizable()
                .scaledToFill()
                .frame(width: 34, height: 34)
                .clipShape(Circle())
                .overlay(Circle().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8))
        } else if let ik = entry.imageKey,
                  let notifImg = IconCache.shared.cachedNotifImage(for: ik) {
            Image(nsImage: notifImg)
                .resizable()
                .scaledToFill()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8))
        }
    }
}
