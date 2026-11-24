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
                    Text("Top-5 App Alerts Bridge")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Forward phone alerts over BLE with cached icons, inline reply, media & calls.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Button {
                model.setNotifForwardEnabled(true)
            } label: {
                Text("Enable Alerts Bridge")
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
                Text(!model.phoneNotifPermGranted ? "Notification Access needed on phone" : "Usage Access needed for Top-5")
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
        HStack(spacing: 8) {
            AppIconBadge(appHash: media.appHash, epoch: model.iconCacheEpoch, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(media.track.isEmpty ? "Playing" : media.track)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                if !media.artist.isEmpty {
                    Text(media.artist)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            HStack(spacing: 4) {
                Button { model.sendMediaCommand("prev") } label: {
                    Image(systemName: "backward.fill").font(.system(size: 10))
                }
                .buttonStyle(.plain)
                Button { model.sendMediaCommand(media.playing ? "pause" : "play") } label: {
                    Image(systemName: media.playing ? "pause.fill" : "play.fill").font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                .frame(width: 22, height: 22)
                .background(Color.primary.opacity(0.08), in: Circle())
                Button { model.sendMediaCommand("next") } label: {
                    Image(systemName: "forward.fill").font(.system(size: 10))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
    }

    // MARK: - Top 5 Filter Strip

    private var topAppsStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("TOP 5 APPS")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                if model.isPhoneScreenOn && model.isScreenGateEnabled {
                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.orange)
                        .padding(4)
                        .background(Color.orange.opacity(0.12), in: Circle())
                        .help("Alerts paused while the phone screen is on")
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
                    .help("Pull down to refresh Top-5 apps")
                    .accessibilityLabel("Pull to refresh Top-5 apps")
            }

            if model.topApps.filter(\.enabled).isEmpty {
                Text("Waiting for phone Top-5 apps…")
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
            Text("ALERT HISTORY")
                .font(.system(size: 9, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
            Spacer()
            if !model.notifHistory.isEmpty {
                Button {
                    model.clearNotifHistory()
                } label: {
                    Label("Clear All", systemImage: "trash")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .tint(.red)
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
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
                    Text("No alerts yet")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 130)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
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

private struct NotifHistoryRow: View {
    let entry: NotifEntry
    let epoch: Int
    let isReplying: Bool
    @Binding var replyDraft: String
    @State private var dragOffset: CGFloat = 0
    @State private var dismissArmed = false
    let onToggleReply: () -> Void
    let onSendReply: () -> Void
    let onMarkRead: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        ZStack(alignment: .trailing) {
            HStack {
                Spacer()
                Label("Dismiss", systemImage: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.trailing, 13)
            }
            .frame(maxWidth: .infinity)
            .background(Color.red.opacity(0.82), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    if let ch = entry.contactHash, let contactImg = IconCache.shared.cachedContactImage(for: ch) {
                        ZStack(alignment: .bottomTrailing) {
                            Image(nsImage: contactImg)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 28, height: 28)
                                .clipShape(Circle())
                            AppIconBadge(appHash: entry.appHash, epoch: epoch, size: 11)
                                .offset(x: 2, y: 2)
                        }
                    } else {
                        AppIconBadge(appHash: entry.appHash, epoch: epoch, size: 28)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(entry.appLabel)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            if entry.replied {
                                Text("· Replied")
                                    .font(.system(size: 9, weight: .medium))
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            Text(entry.timestamp, format: .dateTime.hour().minute())
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                        }
                        if !entry.title.isEmpty {
                            Text(entry.title)
                                .font(.system(size: 11, weight: .semibold))
                                .lineLimit(1)
                        }
                        if !entry.body.isEmpty {
                            Text(entry.body)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }

                if !entry.dismissed {
                    HStack(spacing: 6) {
                        if entry.canReply {
                            Button("Reply", action: onToggleReply)
                                .font(.system(size: 9.5, weight: .medium))
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                        if entry.canMarkRead {
                            Button("Mark Read", action: onMarkRead)
                                .font(.system(size: 9.5, weight: .medium))
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                        Spacer()
                        Button {
                            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                            onDismiss()
                        } label: {
                            Label("Dismiss", systemImage: "xmark")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.red)
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss on phone")
                    }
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
                }
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color.primary.opacity(entry.dismissed ? 0.025 : 0.065),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(entry.dismissed ? 0.04 : 0.09), lineWidth: 0.8)
            )
            .offset(x: dragOffset)
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .opacity(entry.dismissed ? 0.65 : 1.0)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 16)
                .onChanged { value in
                    guard !entry.dismissed, abs(value.translation.width) > abs(value.translation.height) else { return }
                    dragOffset = min(0, max(-88, value.translation.width))
                    let nowArmed = dragOffset <= -58
                    if nowArmed && !dismissArmed {
                        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                    }
                    dismissArmed = nowArmed
                }
                .onEnded { _ in
                    if dragOffset <= -70, !entry.dismissed {
                        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
                        onDismiss()
                    }
                    dismissArmed = false
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) {
                        dragOffset = 0
                    }
                }
        )
    }
}
