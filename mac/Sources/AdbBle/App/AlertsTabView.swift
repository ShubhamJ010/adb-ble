import AppKit
import SwiftUI

/// Alerts tab inside the menu bar popover: active call banner, media widget,
/// Top-5 app filter chips with cached Android icons, inline reply, and alert history.
struct AlertsTabView: View {
    @Bindable var model: AppModel
    @Bindable var swipe: SwipeRefreshGate
    @Binding var isOverHistory: Bool
    @Binding var historyScroll: NSScrollView?
    @State private var replyingKey: String? = nil
    @State private var replyDraft: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let call = model.activeCall, call.state != "ended" {
                callBanner(call)
            }

            if let media = model.mediaState {
                mediaBar(media)
            }

            if !model.isNotifForwardEnabled {
                enableCard
            } else {
                if !model.phoneNotifPermGranted || !model.phoneUsagePermGranted {
                    permissionStrip
                }
                topAppsStrip
                historyHeader
                historyList
            }
        }
        .overlay(alignment: .top) {
            pullRefreshBanner
        }
    }

    // MARK: - Enable / Permission Banners

    private var enableCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "bell.badge.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Notification Forwarding")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Forward phone notifications over BLE with cached icons, inline reply, media & calls.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button {
                model.setNotifForwardEnabled(true)
            } label: {
                Text("Enable Notification Forwarding")
                    .font(.system(size: 11.5, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(10)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var permissionStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(!model.phoneNotifPermGranted ? "Notification Access needed on phone" : "Usage Access needed for top apps")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("Tap Grant to authorize via Shizuku or open phone settings.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("Grant") {
                model.requestPhonePermissions()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.3), lineWidth: 1))
    }

    // MARK: - Call & Media Widgets

    private func callBanner(_ call: PhoneCallState) -> some View {
        HStack(spacing: 8) {
            if let ch = call.contactHash, let img = IconCache.shared.cachedContactImage(for: ch) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 28, height: 28)
                    .clipShape(Circle())
            } else {
                Image(systemName: "phone.fill.arrow.down.left")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.green)
                    .frame(width: 28, height: 28)
                    .background(Color.green.opacity(0.16), in: Circle())
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(call.name)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                Text(call.state == "ringing" ? "Incoming call" : "Active call")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if call.state == "ringing" {
                Button {
                    model.respondToCall("accept")
                } label: {
                    Image(systemName: "phone.fill")
                }
                .tint(.green)
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
            Button {
                model.respondToCall("reject")
            } label: {
                Image(systemName: "phone.down.fill")
            }
            .tint(.red)
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(8)
        .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.green.opacity(0.28), lineWidth: 1))
    }

    private func mediaBar(_ media: PhoneMediaState) -> some View {
        MediaWidgetView(media: media, model: model)
    }

    // MARK: - Top 5 Filter Strip

    private var topAppsStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("TOP \(model.topAppLimit) APPS")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                if model.isPhoneScreenOn && model.isScreenGateEnabled {
                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(4)
                        .background(Color.orange.opacity(0.12), in: Circle())
                        .help("Notifications paused while the phone screen is on")
                } else if model.isInQuietHours {
                    Image(systemName: "moon.zzz.fill")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.indigo)
                        .help("Quiet hours")
                }
                Spacer()
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .help("Pull down to refresh forwarded apps")
                    .accessibilityLabel("Pull to refresh forwarded apps")
            }

            if model.topApps.filter(\.enabled).isEmpty {
                Text("Waiting for forwarded phone apps…")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(model.topApps.filter(\.enabled)) { app in
                            let selected = model.notifFilterAppHash == app.hash
                            Button {
                                model.notifFilterAppHash = selected ? nil : app.hash
                            } label: {
                                HStack(spacing: 5) {
                                    AppIconBadge(appHash: app.hash, epoch: model.iconCacheEpoch, size: 16)
                                    Text(app.label)
                                        .font(.system(size: 10, weight: selected ? .semibold : .medium))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(
                                    selected ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.05),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule().strokeBorder(
                                        selected ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.08),
                                        lineWidth: 0.8
                                    )
                                )
                                .opacity(app.enabled ? 1.0 : 0.45)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    // MARK: - History

    private var historyHeader: some View {
        HStack(spacing: 6) {
            Text("NOTIFICATIONS")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
            Spacer()
            if !model.notifHistory.isEmpty {
                ClearAllIconButton {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        model.clearNotifHistory()
                    }
                }
            }
        }
    }

    private var historyList: some View {
        let items = model.filteredNotifHistory
        return Group {
            if items.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "bell.slash")
                        .font(.system(size: 18))
                        .foregroundStyle(.secondary.opacity(0.6))
                    Text("No notifications yet")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 130)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(items) { entry in
                            NotifHistoryRow(
                                entry: entry,
                                epoch: model.iconCacheEpoch,
                                isReplying: replyingKey == entry.notifKey,
                                replyDraft: $replyDraft,
                                onToggleReply: {
                                    if replyingKey == entry.notifKey {
                                        replyingKey = nil
                                    } else {
                                        replyingKey = entry.notifKey
                                        replyDraft = ""
                                    }
                                },
                                onSendReply: {
                                    let text = replyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !text.isEmpty else { return }
                                    model.replyToNotif(notifKey: entry.notifKey, text: text)
                                    replyDraft = ""
                                    replyingKey = nil
                                },
                                onMarkRead: { model.markNotifRead(notifKey: entry.notifKey) },
                                onDismiss: { model.dismissNotif(notifKey: entry.notifKey) }
                            )
                        }
                    }
                    .background(ScrollViewLocator { historyScroll = $0 })
                }
                .frame(height: 175)
                .scrollIndicators(.never)
                .onHover { isOverHistory = $0 }
            }
        }
    }

    private var pullRefreshBanner: some View {
        let visible = swipe.pullProgress > 0
        return HStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1.4)
                Circle()
                    .trim(from: 0, to: swipe.pullProgress)
                    .stroke(Color.primary.opacity(0.55), style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: "arrow.down")
                    .font(.system(size: 7, weight: .bold))
                    .rotationEffect(.degrees(Double(swipe.pullProgress) * 180))
            }
            .frame(width: 14, height: 14)
            Text(swipe.pullProgress >= 1 ? "Release to refresh" : "Pull to refresh")
                .contentTransition(.opacity)
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.9, anchor: .top)
        .offset(y: 4 + swipe.pullProgress * 10)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.12), value: swipe.pullProgress)
    }
}

// MARK: - Media Widget

private struct MediaWidgetView: View {
    let media: PhoneMediaState
    @Bindable var model: AppModel
    @State private var prevClickTrigger = 0
    @State private var nextClickTrigger = 0

    var body: some View {
        let _ = model.iconCacheEpoch // subscribe to image cache updates
        HStack(spacing: 10) {
            albumArtView

            VStack(alignment: .leading, spacing: 2.5) {
                Text(media.track.isEmpty ? "Playing" : media.track)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if !media.artist.isEmpty {
                    Text(media.artist)
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                if media.durSec > 0 {
                    let progress = min(1.0, max(0.0, Double(media.posSec) / Double(media.durSec)))
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                                .frame(height: 2)
                            Capsule()
                                .fill(Color.primary.opacity(0.35))
                                .frame(width: geo.size.width * progress, height: 2)
                        }
                    }
                    .frame(height: 2)
                    .padding(.top, 1)
                }
            }

            Spacer(minLength: 6)

            HStack(spacing: 5) {
                Button {
                    prevClickTrigger += 1
                    model.sendMediaCommand("prev")
                } label: {
                    Image(systemName: "backward.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .symbolEffect(.bounce, value: prevClickTrigger)
                }
                .buttonStyle(MediaControlButtonPressStyle())

                Button {
                    model.sendMediaCommand(media.playing ? "pause" : "play")
                } label: {
                    Image(systemName: media.playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 12.5, weight: .bold))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(MediaControlButtonPressStyle(isPlayPause: true))

                Button {
                    nextClickTrigger += 1
                    model.sendMediaCommand("next")
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .symbolEffect(.bounce, value: nextClickTrigger)
                }
                .buttonStyle(MediaControlButtonPressStyle())
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background(
            Color.primary.opacity(0.045),
            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.8)
        )
    }

    @ViewBuilder
    private var albumArtView: some View {
        if let artHash = media.artHash, let artImg = IconCache.shared.cachedAlbumArtImage(for: artHash) {
            Image(nsImage: artImg)
                .resizable()
                .scaledToFill()
                .frame(width: 42, height: 42)
                .clipShape(RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.8)
                )
                .shadow(color: .black.opacity(0.16), radius: 3, x: 0, y: 1.5)
                .overlay(alignment: .bottomTrailing) {
                    if media.appHash != 0 {
                        AppIconBadge(appHash: media.appHash, epoch: model.iconCacheEpoch, size: 13)
                            .background(
                                Circle()
                                    .fill(Color(nsColor: .windowBackgroundColor))
                                    .frame(width: 16, height: 16)
                            )
                            .offset(x: 2, y: 2)
                    }
                }
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color.accentColor.opacity(0.20),
                                Color.accentColor.opacity(0.06)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                if let appIcon = IconCache.shared.cachedAppIconImage(for: media.appHash) {
                    Image(nsImage: appIcon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.accentColor.opacity(0.85))
                }
            }
            .frame(width: 42, height: 42)
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.8)
            )
        }
    }
}

private struct MediaControlButtonPressStyle: ButtonStyle {
    var isPlayPause: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        MediaControlButtonBody(configuration: configuration, isPlayPause: isPlayPause)
    }

    private struct MediaControlButtonBody: View {
        let configuration: Configuration
        let isPlayPause: Bool
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .foregroundStyle(isPlayPause ? .primary : (isHovered ? .primary : .secondary))
                .scaleEffect(configuration.isPressed ? 0.82 : (isHovered ? 1.06 : 1.0))
                .frame(width: isPlayPause ? 32 : 26, height: isPlayPause ? 32 : 26)
                .background(
                    Circle()
                        .fill(
                            isPlayPause
                                ? Color.primary.opacity(configuration.isPressed ? 0.16 : (isHovered ? 0.12 : 0.08))
                                : Color.primary.opacity(configuration.isPressed ? 0.12 : (isHovered ? 0.07 : 0.0))
                        )
                )
                .animation(.spring(response: 0.22, dampingFraction: 0.58), value: configuration.isPressed)
                .animation(.easeInOut(duration: 0.12), value: isHovered)
                .onHover { isHovered = $0 }
        }
    }
}

/// Renders a cached Android app icon (or crisp SF Symbol fallback).
struct AppIconBadge: View {
    let appHash: UInt16
    let epoch: Int
    var size: CGFloat = 22

    var body: some View {
        let _ = epoch // subscribe to cache epoch updates
        if let nsImg = IconCache.shared.cachedAppIconImage(for: appHash) {
            Image(nsImage: nsImg)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else {
            Image(systemName: "app.badge.fill")
                .font(.system(size: size * 0.72))
                .foregroundStyle(.secondary)
                .frame(width: size, height: size)
        }
    }
}

private struct ClearAllIconButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isHovered ? Color.red : Color.secondary)
                .frame(width: 22, height: 22)
                .background(
                    Circle()
                        .fill(isHovered ? Color.red.opacity(0.14) : Color.clear)
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isHovered ? 1.06 : 1.0)
        .animation(.easeInOut(duration: 0.14), value: isHovered)
        .onHover { isHovered = $0 }
        .help("Clear all notifications")
        .accessibilityLabel("Clear all notifications")
    }
}

private struct NotifHistoryRow: View {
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
                Button {
                    onMarkRead()
                } label: {
                    Label("Mark as Read", systemImage: "envelope.open")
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
        if dragOffset <= -triggerThreshold, !entry.dismissed {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            onDismiss()
        } else if dragOffset >= triggerThreshold, !entry.dismissed {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
            onMarkRead()
        }
        armedAction = nil
        trackpadDeltaX = 0
        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
            dragOffset = 0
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
                  let imgURL = IconCache.shared.cachedNotifImageURL(for: ik),
                  let notifImg = NSImage(contentsOf: imgURL) {
            Image(nsImage: notifImg)
                .resizable()
                .scaledToFill()
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.white.opacity(0.08), lineWidth: 0.8))
        }
    }
}

private struct NotifActionPillButton: View {
    let title: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(isHovered ? 1.0 : 0.88))
                .padding(.horizontal, 10)
                .padding(.vertical, 4.5)
                .background(
                    Color.primary.opacity(isHovered ? 0.13 : 0.08),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
