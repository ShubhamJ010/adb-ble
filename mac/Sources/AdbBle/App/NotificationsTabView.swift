import AppKit
import SwiftUI

/// Notifications panel inside the menu bar popover: media widget, Top-5 app filter chips
/// with cached Android icons, inline reply, and notification history.
struct NotificationsTabView: View {
    @Bindable var model: AppModel
    @Bindable var swipe: SwipeRefreshGate
    @Binding var isOverHistory: Bool
    @Binding var historyScroll: NSScrollView?
    var onCollapse: (() -> Void)? = nil
    @State private var replyingKey: String? = nil
    @State private var replyDraft: String = ""
    @State private var historyFadeState = ScrollEdgeFadeState()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let onCollapse {
                collapseHeader(onCollapse)
            }

            // Forwarding off only stops new notifications arriving; the
            // filters and history stay visible instead of vanishing.
            if !model.settings.isNotifForwardEnabled {
                enableCard
            } else if !model.notifications.phoneNotifPermGranted || !model.notifications.phoneUsagePermGranted {
                permissionStrip
            }
            topAppsStrip
            let items = model.notifications.filteredNotifHistory
            historyHeader(hasItems: !items.isEmpty)
            historyList(items)
        }
        .overlay(alignment: .top) {
            pullRefreshBanner
        }
    }

    private func collapseHeader(_ action: @escaping () -> Void) -> some View {
        HStack(spacing: 7) {
            Button(action: action) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.primary)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
                    .liquidGlass(interactive: true, in: Circle())
            }
            .buttonStyle(.plain)
            .help("Back to device")
            .accessibilityLabel("Back to device")

            Text("Notifications")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))

            Spacer(minLength: 0)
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
                model.notifications.setNotifForwardEnabled(true)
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
                Text(!model.notifications.phoneNotifPermGranted ? "Notification Access needed on phone" : "Usage Access needed for top apps")
                    .font(.system(size: 10.5, weight: .semibold))
                Text("Tap Grant to authorize via Shizuku or open phone settings.")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button("Grant") {
                model.notifications.requestPhonePermissions()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.mini)
        }
        .padding(8)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.8)
        )
    }

    // MARK: - Top 5 Filter Strip

    private var topAppsStrip: some View {
        let enabledApps = model.appList.topApps.filter(\.enabled)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("TOP \(model.appList.topAppLimit) APPS")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                Spacer()
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .help("Pull down to refresh forwarded apps")
                    .accessibilityLabel("Pull to refresh forwarded apps")
            }

            if enabledApps.isEmpty {
                Text("Waiting for forwarded phone apps…")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(enabledApps) { app in
                            let selected = !model.notifications.notifShowAll && model.notifications.notifFilterAppHash == app.hash
                            Button {
                                model.notifications.setNotifShowAll(false)
                                model.notifications.notifFilterAppHash = selected ? nil : app.hash
                            } label: {
                                HStack(spacing: 5) {
                                    AppIconBadge(appHash: app.hash, epoch: model.appList.iconCacheEpoch, size: 16)
                                    if app.pinned {
                                        Image(systemName: "pin.fill")
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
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
                            }
                            .buttonStyle(.plain)
                        }

                        // Last tab: lazily fetches active non-top notifications.
                        Button {
                            model.notifications.setNotifShowAll(!model.notifications.notifShowAll)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "tray")
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("Others")
                                    .font(.system(size: 10, weight: model.notifications.notifShowAll ? .semibold : .medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                model.notifications.notifShowAll ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.05),
                                in: Capsule()
                            )
                            .overlay(
                                Capsule().strokeBorder(
                                    model.notifications.notifShowAll ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.08),
                                    lineWidth: 0.8
                                )
                            )
                        }
                        .buttonStyle(.plain)
                        .help("Show active notifications from other apps")
                    }
                }
            }
        }
        .onDisappear {
            model.notifications.setNotifShowAll(false)
        }
    }

    private var notificationsGateBadge: (icon: String, tint: Color, help: String)? {
        if model.notifications.isPhoneScreenOn && model.settings.isScreenGateEnabled {
            return ("iphone.gen3", .orange, "Notifications are paused while the phone screen is ON.")
        }
        if model.settings.isInQuietHours {
            return ("moon.zzz.fill", .indigo, "Quiet hours")
        }
        return nil
    }

    // MARK: - History

    private func historyHeader(hasItems: Bool) -> some View {
        HStack(spacing: 6) {
            Text("NOTIFICATIONS")
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
            Spacer()
            if model.notifications.isLoadingOtherNotifs {
                ProgressView()
                    .controlSize(.mini)
            }
            if let badge = notificationsGateBadge {
                StatusHelpBadge(
                    systemImage: badge.icon,
                    tint: badge.tint,
                    tooltip: badge.help,
                    size: 20,
                    symbolSize: 9,
                    tintOpacity: 0.36,
                    trigger: badge.icon
                )
            }
            if hasItems {
                ClearAllIconButton {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        model.notifications.clearNotifHistory()
                    }
                }
            }
        }
    }

    private func historyList(_ items: [NotifEntry]) -> some View {
        Group {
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
                    GlassGroup(spacing: 8) {
                        LazyVStack(spacing: 8) {
                            ForEach(items) { entry in
                                NotifHistoryRow(
                                    entry: entry,
                                    epoch: model.appList.iconCacheEpoch,
                                    isReplying: replyingKey == entry.notifKey,
                                    replyDraft: $replyDraft,
                                    onOpen: {
                                        model.notifications.openNotifApp(notifKey: entry.notifKey, pkg: entry.pkg)
                                    },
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
                                        model.notifications.replyToNotif(notifKey: entry.notifKey, text: text)
                                        replyDraft = ""
                                        replyingKey = nil
                                    },
                                    onMarkRead: { model.notifications.markNotifRead(notifKey: entry.notifKey) },
                                    onSwipeRead: { model.notifications.clearNotifFromMac(notifKey: entry.notifKey) },
                                    onDismiss: { model.notifications.dismissNotif(notifKey: entry.notifKey) }
                                )
                            }
                        }
                    }
                    .background(ScrollViewLocator { historyScroll = $0 })
                    .background(
                        ScrollOffsetObserver(maxFade: 28) { next in
                            if abs(historyFadeState.topFade - next.topFade) > 0.5 || abs(historyFadeState.bottomFade - next.bottomFade) > 0.5 {
                                historyFadeState = next
                            }
                        }
                    )
                }
                .frame(height: 175)
                .scrollIndicators(.never)
                .scrollEdgeFade(historyFadeState)
                .onHover { isOverHistory = $0 }
            }
        }
    }

    private var pullRefreshBanner: some View {
        PullRefreshIndicator(progress: swipe.pullProgress, isRefreshing: false)
    }
}
