import AppKit
import SwiftUI

/// Pill action for a ringing or active call. Both actions share one shape so
/// the pair reads as a unit: filled capsule, hairline rim, tinted glow on
/// hover and a short press dip.
private struct CallActionButton: View {
    enum Kind { case accept, decline }

    let kind: Kind
    let title: String
    let systemImage: String
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tint: Color { kind == .accept ? .green : .red }

    var body: some View {
        let shape = Capsule(style: .continuous)

        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .bold))
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .frame(height: 24)
            .background(shape.fill(tint.gradient))
            .overlay(shape.strokeBorder(.white.opacity(isHovered ? 0.4 : 0.18), lineWidth: 0.8))
            .shadow(
                color: tint.opacity(isHovered ? 0.45 : 0.22),
                radius: isHovered ? 5 : 2,
                y: isHovered ? 2 : 1
            )
            .contentShape(shape)
        }
        .buttonStyle(CallActionButtonStyle())
        .scaleEffect(isHovered && !reduceMotion ? 1.04 : 1)
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.72), value: isHovered)
        .onHover { isHovered = $0 }
        .help(kind == .accept ? "Answer this call on the phone" : "\(title) this call on the phone")
        .accessibilityLabel(title)
    }
}

/// Press feel for the call actions: a small dip instead of the default fade.
private struct CallActionButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .brightness(configuration.isPressed ? -0.06 : 0)
            .animation(.spring(response: 0.2, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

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
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.8)
        )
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
            Spacer(minLength: 6)
            HStack(spacing: 6) {
                if call.state == "ringing" {
                    CallActionButton(kind: .accept, title: "Accept", systemImage: "phone.fill") {
                        model.respondToCall("accept")
                    }
                }
                CallActionButton(
                    kind: .decline,
                    title: call.state == "ringing" ? "Decline" : "End",
                    systemImage: "phone.down.fill"
                ) {
                    model.respondToCall("reject")
                }
            }
            .fixedSize()
        }
        .padding(8)
        .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.green.opacity(0.28), lineWidth: 0.8)
        )
    }

    private func mediaBar(_ media: PhoneMediaState) -> some View {
        MediaWidgetView(media: media, model: model)
    }

    // MARK: - Top 5 Filter Strip

    private var topAppsStrip: some View {
        let enabledApps = model.topApps.filter(\.enabled)
        return VStack(alignment: .leading, spacing: 4) {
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

            if enabledApps.isEmpty {
                Text("Waiting for forwarded phone apps…")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(enabledApps) { app in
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
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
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
                                onSwipeRead: { model.clearNotifFromMac(notifKey: entry.notifKey) },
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
        PullRefreshIndicator(progress: swipe.pullProgress, isRefreshing: false)
    }
}
