import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Tab 1: Device

    var deviceTab: some View {
        VStack(spacing: 10) {
            telemetryCard
            MacMediaCard(model: model)
            DeviceStorageCard(model: model)
        }
    }


    // MARK: - Device telemetry

    /// Big battery readout on the left, sound-profile symbols on the right,
    /// then a notification count with inbox and clear controls beside it.
    @ViewBuilder
    var telemetryCard: some View {
        if model.isGattConnected {
            GlassGroup(spacing: 10) {
                VStack(spacing: 10) {
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(alignment: .firstTextBaseline, spacing: 1) {
                                Text(model.batteryPct.map(String.init) ?? "—")
                                    .font(.system(size: 46, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                                    .animation(.snappy(duration: 0.3), value: model.batteryPct)
                                    .foregroundStyle(batteryTextTint)
                                Text("%")
                                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                                    .foregroundStyle(batteryTextTint == .primary ? Color.secondary : batteryTextTint.opacity(0.8))
                            }

                            HStack(spacing: 4) {
                                Image(systemName: batteryIcon)
                                    .symbolReplaceTransition()
                                    .animation(
                                        reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.72),
                                        value: batteryIcon
                                    )
                                Text(model.isCharging ? "Charging" : "On battery")
                                    .contentTransition(.interpolate)
                                    .animation(
                                        reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.78),
                                        value: model.isCharging
                                    )
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(batteryStatusTint)
                        }

                        Spacer(minLength: 0)

                        SoundProfileBadge(ringerMode: model.ringerMode)
                    }

                    notificationRow
                }
                .padding(12)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .animation(
                reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.78),
                value: model.notificationCount > 0
            )
            .animation(
                reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.78),
                value: notifApps.map(\.hash)
            )
        } else {
            linkStateCard
        }
    }


    // MARK: - Link state

    /// Full trying/error state while Bluetooth is not linked. The menu bar
    /// strip stays compact; this card owns the action on the Device tab.
    @ViewBuilder
    private var linkStateCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                LiquidGlassCircleSymbolBadge(
                    systemImage: linkIcon,
                    tint: linkTint,
                    size: 36,
                    symbolSize: 15,
                    tintOpacity: 0.26,
                    isPulsing: linkIsTrying,
                    trigger: linkIcon
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(linkTitle)
                        .font(.system(size: 12.5, weight: .semibold))
                    Text(linkDetail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            stageFlow

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if !model.bluetoothOK {
                    Button {
                        openBluetoothSettings()
                    } label: {
                        linkButtonLabel("Settings", systemImage: "gearshape")
                    }
                    .buttonStyle(LinkActionButtonStyle(prominent: false))
                }
                if let title = linkActionTitle {
                    if title == "Retry now" || title == "Try again" {
                        LinkRetryButton(title: title, action: runLinkAction)
                    } else {
                        Button {
                            runLinkAction()
                        } label: {
                            linkButtonLabel(title, systemImage: linkActionIcon)
                        }
                        .buttonStyle(LinkActionButtonStyle(prominent: !model.isProbing))
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Link stages

    /// How each link in the chain is doing. ADB can stay up while Bluetooth is
    /// down, so the card shows both instead of one vague status line.
    private enum StageState {
        case done
        case active
        case waiting
        case blocked
        case paused

        var symbol: String {
            switch self {
            case .done: return "checkmark.circle.fill"
            case .active: return "arrow.triangle.2.circlepath"
            case .waiting: return "circle"
            case .blocked: return "exclamationmark.circle.fill"
            case .paused: return "moon.zzz.fill"
            }
        }

        var tint: Color {
            switch self {
            case .done: return .green
            case .active: return .orange
            case .waiting: return .secondary
            case .blocked: return .red
            case .paused: return .secondary
            }
        }
    }

    @ViewBuilder
    private var stageFlow: some View {
        if isRetrying {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                stageList(at: context.date)
            }
        } else {
            stageList(at: Date())
        }
    }

    private func stageList(at now: Date) -> some View {
        VStack(spacing: 7) {
            stageRow(
                title: "Bluetooth",
                detail: bluetoothStageDetail(at: now),
                state: bluetoothStageState,
                isWorking: model.isProbing || isRetrying,
                workingTint: linkTint
            )
            stageRow(
                title: "ADB over Wi-Fi",
                detail: adbStageDetail,
                state: adbStageState,
                isWorking: false,
                workingTint: .blue
            )
            stageRow(
                title: "Clipboard",
                detail: syncStageDetail,
                state: syncStageState,
                isWorking: false,
                workingTint: .green
            )
        }
        .padding(9)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func stageRow(
        title: String,
        detail: String,
        state: StageState,
        isWorking: Bool,
        workingTint: Color
    ) -> some View {
        HStack(spacing: 7) {
            Group {
                if isWorking && !reduceMotion {
                    LoadingRing(tint: workingTint)
                } else {
                    Image(systemName: state.symbol)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(state.tint)
                }
            }
            .frame(width: 13, height: 13)

            Text(title)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.9))
                .frame(width: 92, alignment: .leading)

            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title): \(detail)")
    }

    private var bluetoothStageState: StageState {
        if !model.bluetoothOK { return .blocked }
        if model.isGattConnected { return .done }
        if model.isProbing || isRetrying { return .active }
        if model.smartLinkPhase == .sleeping { return .paused }
        return .waiting
    }

    private func bluetoothStageDetail(at now: Date) -> String {
        if !model.bluetoothOK { return "Turn on Bluetooth in System Settings" }
        if model.isGattConnected {
            return model.deviceName.map { "Linked to \($0)" } ?? "Linked"
        }
        if model.isProbing { return "Scanning for the phone" }
        if isRetrying { return linkProgressText(at: now) }
        if model.smartLinkPhase == .sleeping { return "Paused, slow retry every 60s" }
        return "Not linked"
    }

    private var adbStageState: StageState {
        model.isAdbConnected ? .done : .waiting
    }

    private var adbStageDetail: String {
        if model.isAdbConnected {
            if let endpoint = model.endpoint, endpoint.hasAdb {
                return "Connected · \(endpoint.address)"
            }
            return "Connected"
        }
        if model.isGattConnected { return "Waiting for the phone port" }
        return "Needs the Bluetooth link"
    }

    private var syncStageState: StageState {
        guard model.isGattConnected else { return .waiting }
        return (model.isClipboardNotifyEnabled || model.isNotifForwardEnabled) ? .done : .paused
    }

    private var syncStageDetail: String {
        guard model.isGattConnected else { return "Starts with the link" }
        if model.isClipboardNotifyEnabled && model.isNotifForwardEnabled { return "Both live" }
        if model.isClipboardNotifyEnabled { return "Clipboard live" }
        if model.isNotifForwardEnabled { return "Notifications live" }
        return "Off in Settings"
    }

    private var linkIsTrying: Bool {
        model.isProbing || isRetrying
    }

    private var isRetrying: Bool {
        model.bluetoothOK
            && !model.isGattConnected
            && model.wantsLiveLink
            && model.smartLinkPhase == .reconnecting
    }

    private var linkTitle: String {
        if !model.bluetoothOK { return "Bluetooth is off" }
        if let presentation = model.errorPresentation { return presentation.title }
        if model.isProbing { return "Scanning for phone" }
        if isRetrying { return "Reconnecting" }
        if model.smartLinkPhase == .sleeping {
            if model.isAdbConnected { return "Bluetooth paused" }
            return model.isSmartAutoSync ? "Sync paused" : "Auto-connect paused"
        }
        if model.isAdbConnected { return "Bluetooth link needed" }
        return "No phone linked"
    }

    private var linkDetail: String {
        if !model.bluetoothOK {
            return "Turn on Bluetooth in System Settings, then scan again."
        }
        if let presentation = model.errorPresentation { return presentation.detail }
        if model.isProbing {
            return "Keep the phone nearby and unlocked."
        }
        if isRetrying {
            return model.isAdbConnected
                ? "ADB still works over Wi-Fi. Retrying Bluetooth."
                : "Trying to restore the link automatically."
        }
        if model.smartLinkPhase == .sleeping {
            return model.isAdbConnected
                ? "ADB still works over Wi-Fi. Retry when Bluetooth is nearby."
                : "Phone not reachable yet. Retry when it is nearby."
        }
        if model.isAdbConnected {
            return "ADB is connected. Link over Bluetooth for battery and notifications."
        }
        return "Scan to find your phone over Bluetooth."
    }

    private var linkIcon: String {
        if !model.bluetoothOK { return "bluetooth.slash" }
        if model.errorText != nil { return "exclamationmark.triangle.fill" }
        if model.isProbing { return "dot.radiowaves.left.and.right" }
        if isRetrying { return "arrow.triangle.2.circlepath" }
        if model.smartLinkPhase == .sleeping { return "moon.zzz.fill" }
        if model.isAdbConnected { return "iphone.radiowaves.left.and.right" }
        return "iphone"
    }

    private var linkTint: Color {
        if !model.bluetoothOK { return .red }
        if model.errorText != nil { return .orange }
        if linkIsTrying { return .orange }
        if model.smartLinkPhase == .sleeping { return .secondary }
        if model.isAdbConnected { return .blue }
        return .secondary
    }

    private var linkActionTitle: String? {
        if !model.bluetoothOK { return nil }
        if model.isProbing { return "Cancel" }
        if isRetrying || model.smartLinkPhase == .sleeping { return "Retry now" }
        if model.errorText != nil { return "Try again" }
        return "Scan"
    }

    private var linkActionIcon: String {
        if model.isProbing { return "xmark" }
        if isRetrying || model.smartLinkPhase == .sleeping || model.errorText != nil {
            return "arrow.clockwise"
        }
        return "dot.radiowaves.left.and.right"
    }

    private func linkProgressText(at now: Date) -> String {
        if model.isProbing { return "Searching for nearby devices…" }
        guard isRetrying else { return "" }
        guard let next = model.nextReconnectAt else { return "Trying to reconnect…" }
        let seconds = Int(next.timeIntervalSince(now).rounded())
        return seconds > 0 ? "Next attempt in \(seconds)s" : "Trying to reconnect…"
    }

    private func runLinkAction() {
        if model.isProbing {
            model.cancelProbe()
        } else if isRetrying || model.smartLinkPhase == .sleeping {
            model.forceReconnectSmartLink()
        } else {
            model.startProbe()
        }
    }

    private func linkButtonLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .semibold))
        }
    }

    private func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }


    var batteryTextTint: Color {
        guard let pct = model.batteryPct else { return .secondary }
        if model.isCharging { return .green }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .primary
    }


    var batteryStatusTint: Color {
        if model.isCharging { return .green }
        guard let pct = model.batteryPct else { return .secondary }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .secondary
    }


    var batteryIcon: String {
        if model.isCharging { return "bolt.fill" }
        guard let pct = model.batteryPct else { return "battery.100percent" }
        // Matches the menu bar glyph thresholds so both read the same level.
        switch pct {
        case ...12: return "battery.0percent"
        case 13...37: return "battery.25percent"
        case 38...62: return "battery.50percent"
        case 63...87: return "battery.75percent"
        default: return "battery.100percent"
        }
    }


    private var notificationRow: some View {
        HStack(spacing: 7) {
            notificationCountBox
            notificationForwardingButton
            if hasMedia {
                streamButton
                    .liquidGlassMatchedTransition()
            }
            if model.notificationCount > 0 {
                clearNotificationsButton
                    .liquidGlassMatchedTransition()
            }
        }
    }

    private var notificationPillShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    /// Glass-styled notification counter with stacked marble app icons.
    var notificationCountBox: some View {
        let content = HStack(spacing: 7) {
            Text(model.isGattConnected ? "\(model.notificationCount)" : "—")
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(
                    reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.78),
                    value: model.notificationCount
                )
                .foregroundStyle(.primary)

            Text("NOTIFICATIONS")
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)

            Spacer(minLength: 4)

            if !notifApps.isEmpty {
                HStack(spacing: notifOverflow > 0 ? -4 : -5) {
                    ForEach(Array(notifApps.prefix(5).enumerated()), id: \.element.hash) { index, app in
                        NotifAppIcon(
                            hash: app.hash,
                            label: app.label,
                            epoch: model.iconCacheEpoch,
                            size: notifIconSize
                        )
                        .zIndex(Double(notifApps.count - index))
                    }
                    if notifOverflow > 0 {
                        NotifOverflowIcon(count: notifOverflow, size: notifIconSize)
                            .zIndex(Double(notifApps.count + 1))
                    }
                }
                .fixedSize()
                .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 36)

        return Group {
            if #available(macOS 26.0, *) {
                content
                    .glassEffect(.regular, in: notificationPillShape)
                    .glassEffectID("notifCount", in: notifRowGlass)
            } else {
                content
                    .background(.ultraThinMaterial, in: notificationPillShape)
                    .overlay(
                        notificationPillShape.strokeBorder(
                            LinearGradient(
                                colors: [Color.white.opacity(0.18), Color.white.opacity(0.04)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.8
                        )
                    )
                    .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
            }
        }
    }

    /// One entry per app with a live notification, newest first. Top-app icons
    /// stay in this stack so the notification box says who is talking.
    private var notifApps: [(hash: UInt16, label: String)] {
        var seen = Set<UInt16>()
        var result: [(hash: UInt16, label: String)] = []
        for entry in model.notifHistory.sorted(by: { $0.timestamp > $1.timestamp }) {
            guard seen.insert(entry.appHash).inserted else { continue }
            result.append((entry.appHash, entry.appLabel))
        }
        return result
    }

    /// Apps beyond the five shown icons collapse into one `+N` circle.
    private var notifOverflow: Int {
        max(0, notifApps.count - 5)
    }

    private var notifIconSize: CGFloat {
        notifOverflow > 0 ? 18 : 20
    }

    /// Toggles the phone-side notification stream; CB06 unsubscribes when disabled.
    var notificationForwardingButton: some View {
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.80)) {
                model.setNotifForwardEnabled(!model.isNotifForwardEnabled)
            }
        } label: {
            Image(systemName: notificationForwardingBellSymbol)
                .font(.system(size: 13, weight: .semibold))
                .symbolReplaceTransition()
                .symbolEffect(
                    .bounce,
                    value: reduceMotion || !model.isNotifForwardEnabled ? 0 : model.notificationCount
                )
                .foregroundStyle(notificationForwardingBellTint)
                .frame(width: 32, height: 32)
                .contentShape(notificationPillShape)
                .liquidGlass(
                    tint: .orange,
                    tintOpacity: model.isNotifForwardEnabled
                        ? (model.notificationCount > 0 ? 0.42 : 0.32)
                        : 0.0,
                    interactive: true,
                    in: notificationPillShape
                )
                .liquidGlassID("notifBell", in: notifRowGlass)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.80),
                    value: model.isNotifForwardEnabled
                )
        }
        .buttonStyle(.plain)
        .help(model.isNotifForwardEnabled
            ? "Pause notification forwarding on the phone"
            : "Enable notification forwarding on the phone")
        .accessibilityLabel(model.isNotifForwardEnabled
            ? "Pause notification forwarding on the phone"
            : "Enable notification forwarding on the phone")
    }

    private var notificationForwardingBellSymbol: String {
        guard model.isNotifForwardEnabled else { return "bell.slash.fill" }
        return model.notificationCount > 0 ? "bell.badge.fill" : "bell.fill"
    }

    private var notificationForwardingBellTint: Color {
        model.isNotifForwardEnabled ? .orange : .secondary
    }


    /// Red glass clear button: dismisses every notification on the phone.
    var clearNotificationsButton: some View {
        Button { model.clearNotifications() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .symbolEffect(.bounce, value: reduceMotion ? false : model.isClearingNotifications)
                .foregroundStyle(Color.red)
                .frame(width: 32, height: 32)
                .contentShape(notificationPillShape)
                .liquidGlass(
                    tint: .red,
                    tintOpacity: 0.36,
                    interactive: true,
                    in: notificationPillShape
                )
                .liquidGlassID("notifClear", in: notifRowGlass)
        }
        .buttonStyle(.plain)
        .disabled(!model.isGattConnected || model.isClearingNotifications)
        .opacity(model.isGattConnected ? 1 : 0.45)
        .help("Clear all notifications on the phone")
        .accessibilityLabel("Clear all notifications on the phone")
    }

    /// Any Mac media exists (playing **or paused**), as reported by the
    /// helper that only runs while a Mac-media toggle below is on. An
    /// active stream stays shown/stoppable even after the source goes away.
    private var hasMedia: Bool {
        if model.activeStreamName != nil { return true }
        let title = model.lastMediaInfo?.title ?? model.macMediaState?.track
        guard let title, !title.isEmpty, !AppModel.isCallTitle(title) else { return false }
        return true
    }

    /// Stream the Mac's current video to the phone, next to the bell.
    /// Shown only when `hasMedia`. While any offer is up the button stops
    /// it, for web offers too: re-offering would reset the opened flag and
    /// let Mac resume cancel a stream the phone already opened.
    var streamButton: some View {
        let streaming = model.activeStreamName != nil
        let enabled = streaming || model.isGattConnected
        return Button {
            if streaming {
                model.stopStream()
            } else {
                model.streamCurrentVideo()
            }
        } label: {
            Image(systemName: streaming ? "stop.fill" : "play.rectangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(streaming ? Color.white : Color.blue)
                .frame(width: 32, height: 32)
                .contentShape(notificationPillShape)
                .liquidGlass(
                    tint: streaming ? .red : .blue,
                    tintOpacity: streaming ? 0.45 : 0.32,
                    interactive: true,
                    in: notificationPillShape
                )
                .liquidGlassID("notifStream", in: notifRowGlass)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .help(streaming
            ? "Stop streaming \(model.activeStreamName ?? "") to the phone"
            : "Stream the Mac's current video to the phone")
        .accessibilityLabel(streaming ? "Stop stream to phone" : "Stream current Mac video to phone")
    }
}

/// Mac media on the Device tab, under the stream button it feeds. Isolated
/// so state reads stay in this subtree, not the whole tab.
private struct MacMediaCard: View {
    @Bindable var model: AppModel

    var body: some View {
        SettingCard {
            SettingRow(
                title: "Auto Stream Handover",
                subtitle: autoSubtitle,
                tooltip: "Posts a phone notification when Mac playback pauses. Resuming on the Mac withdraws an untapped offer. Runs on events only, no polling."
            ) {
                Toggle("", isOn: $model.isAutoVideoHandoverEnabled)
                    .labelsHidden()
                    .controlSize(.small)
            }
            SettingDivider()
            SettingRow(
                title: "Mirror Mac Media",
                subtitle: mirrorSubtitle,
                tooltip: "Shows Mac playback on the phone with play, pause, and skip controls. Audio stays on the Mac."
            ) {
                Toggle("", isOn: $model.isMacMediaMirrorEnabled)
                    .labelsHidden()
                    .controlSize(.small)
            }
        }
        .toggleStyle(.switch)
    }

    private var autoSubtitle: String {
        if !model.isGattConnected { return "Connect the phone to offer paused video" }
        if let name = model.activeStreamName { return "Streaming: \(name)" }
        if let info = model.lastMediaInfo, !info.title.isEmpty, !info.playing {
            return "Paused: \(info.title)"
        }
        return "Offer the paused Mac video on the phone"
    }

    private var mirrorSubtitle: String {
        if !model.isGattConnected { return "Connect the phone to mirror Mac playback" }
        if let state = model.macMediaState, !state.track.isEmpty {
            return "\(state.playing ? "Playing" : "Paused"): \(state.track)"
        }
        if let info = model.lastMediaInfo, !info.title.isEmpty {
            let suffix = model.isMacMediaMirrorEnabled ? "" : " · mirror off"
            return "\(info.playing ? "Playing" : "Paused"): \(info.title)\(suffix)"
        }
        return "Nothing playing on this Mac"
    }
}

/// Liquid Glass orb and label for the phone's current sound profile.
private struct SoundProfileBadge: View {
    let ringerMode: RingerMode?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var icon: String {
        switch ringerMode {
        case .normal:  return "speaker.wave.2.fill"
        case .vibrate: return "iphone.radiowaves.left.and.right"
        case .silent:  return "speaker.slash.fill"
        case .none:    return "speaker.wave.2"
        }
    }

    private var label: String {
        switch ringerMode {
        case .normal:  return "Ring"
        case .vibrate: return "Vibrate"
        case .silent:  return "Silent"
        case .none:    return "Sound"
        }
    }

    private var tint: Color {
        switch ringerMode {
        case .normal:  return .green
        case .vibrate: return .indigo
        case .silent:  return .orange
        case .none:    return .secondary
        }
    }

    var body: some View {
        VStack(spacing: 3) {
            LiquidGlassCircleSymbolBadge(
                systemImage: icon,
                tint: tint,
                size: 38,
                symbolSize: 18.5,
                tintOpacity: 0.46,
                trigger: ringerMode
            )
            .help(label)

            Text(label)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .contentTransition(.interpolate)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.45, dampingFraction: 0.65),
                    value: ringerMode
                )
        }
    }
}

/// Smooth capsule button used in the disconnected/reconnecting link card.
private struct LinkActionButtonStyle: ButtonStyle {
    var prominent: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, prominent: prominent)
    }

    private struct BodyView: View {
        let configuration: Configuration
        let prominent: Bool
        @State private var isHovered = false
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(prominent ? Color.white : Color.primary)
                .padding(.horizontal, 11)
                .frame(height: 25)
                .background(background)
                .overlay(border)
                .clipShape(Capsule())
                .contentShape(Capsule())
                .shadow(
                    color: prominent
                        ? Color.accentColor.opacity(configuration.isPressed ? 0.12 : (isHovered ? 0.30 : 0.18))
                        : .clear,
                    radius: configuration.isPressed ? 2 : 5,
                    y: configuration.isPressed ? 1 : 2
                )
                .scaleEffect((configuration.isPressed && !reduceMotion) ? 0.96 : 1.0)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.72),
                    value: configuration.isPressed
                )
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.14),
                    value: isHovered
                )
                .onHover { isHovered = $0 }
        }

        @ViewBuilder
        private var background: some View {
            if prominent {
                Capsule().fill(
                    LinearGradient(
                        colors: [
                            Color.accentColor.opacity(configuration.isPressed ? 0.85 : (isHovered ? 1.0 : 0.94)),
                            Color.accentColor.opacity(configuration.isPressed ? 0.72 : (isHovered ? 0.88 : 0.80))
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            } else {
                Capsule().fill(
                    Color.primary.opacity(
                        configuration.isPressed ? 0.14 : (isHovered ? 0.11 : 0.07)
                    )
                )
            }
        }

        private var border: some View {
            Capsule().strokeBorder(
                LinearGradient(
                    colors: prominent
                        ? [Color.white.opacity(isHovered ? 0.34 : 0.24), Color.white.opacity(0.05)]
                        : [Color.primary.opacity(isHovered ? 0.18 : 0.11), Color.primary.opacity(0.05)],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.75
            )
        }
    }
}

private struct LinkRetryButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: "arrow.clockwise")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 16)
                .frame(height: 36)
                .liquidGlass(tint: .blue, tintOpacity: 0.24, interactive: true, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

/// Small ring spinner tinted to the link state.
private struct LoadingRing: View {
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { timeline in
            let angle = reduceMotion
                ? 0
                : (timeline.date.timeIntervalSinceReferenceDate / 0.85)
                    .truncatingRemainder(dividingBy: 1.0) * 360.0
            ZStack {
                Circle()
                    .stroke(tint.opacity(0.16), lineWidth: 1.6)
                Circle()
                    .trim(from: 0, to: 0.3)
                    .stroke(tint, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    .rotationEffect(.degrees(angle))
            }
            .frame(width: 12, height: 12)
        }
    }
}

/// Shared glass-marble shading & blended rim for circular notification badges.
private struct MarbleCircleOverlay: View {
    var body: some View {
        ZStack {
            // Subtle spherical depth: soft shadow along the lower-right limb
            Circle()
                .fill(
                    RadialGradient(
                        colors: [.clear, .clear, Color.black.opacity(0.24)],
                        center: UnitPoint(x: 0.35, y: 0.3),
                        startRadius: 2,
                        endRadius: 14
                    )
                )

            // Top-left glossy marble specular highlight
            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color.white.opacity(0.52), Color.white.opacity(0.12), .clear],
                        center: UnitPoint(x: 0.30, y: 0.24),
                        startRadius: 0,
                        endRadius: 9
                    )
                )

            // Blended translucent rim so edges melt smoothly into the glass pill
            Circle()
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(0.50),
                            Color.white.opacity(0.10),
                            Color.white.opacity(0.24),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.75
                )
        }
        .allowsHitTesting(false)
    }
}

/// `+N` marble circle shown when more than five apps have notifications.
private struct NotifOverflowIcon: View {
    let count: Int
    var size: CGFloat = 20

    var body: some View {
        Text("+\(count)")
            .font(.system(size: 8.5, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .background(.ultraThinMaterial, in: Circle())
            .overlay(MarbleCircleOverlay())
            .clipShape(Circle())
            .shadow(color: .black.opacity(0.22), radius: 2.5, y: 1)
            .help(count == 1 ? "1 more app with notifications" : "\(count) more apps with notifications")
            .accessibilityLabel("\(count) more apps with notifications")
    }
}

/// Small circular app icon styled as a blended glass marble in the notification stack.
private struct NotifAppIcon: View {
    let hash: UInt16
    let label: String
    let epoch: Int
    var size: CGFloat = 20

    var body: some View {
        let _ = epoch // subscribe to icon downloads
        let marble = IconCache.shared.cachedMarbleAppIcon(for: hash)
        let baseColor = marble.map { Color(nsColor: $0.mainColor) } ?? fallbackColor

        ZStack {
            Circle()
                .fill(.ultraThinMaterial)

            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            baseColor.opacity(0.38),
                            baseColor.opacity(0.78),
                        ],
                        center: UnitPoint(x: 0.35, y: 0.3),
                        startRadius: 1,
                        endRadius: size * 0.65
                    )
                )

            if let marble {
                Image(nsImage: marble.image)
                    .resizable()
                    .scaledToFill()
                    .scaleEffect(marble.strippedBackground ? 0.92 : 1.06)
            } else if let initial = label.first {
                Text(String(initial))
                    .font(.system(size: size * 0.52, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: size * 0.48))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        // Softly feather the outer edge so the marble blends smoothly into the glass pill
        .mask(
            RadialGradient(
                stops: [
                    .init(color: .white, location: 0.0),
                    .init(color: .white, location: 0.84),
                    .init(color: .white.opacity(0.75), location: 0.96),
                    .init(color: .clear, location: 1.0),
                ],
                center: .center,
                startRadius: 0,
                endRadius: size * 0.5
            )
        )
        .overlay(MarbleCircleOverlay())
        .clipShape(Circle())
        .shadow(color: .black.opacity(0.24), radius: 2.5, y: 1)
        .help(label)
        .accessibilityLabel(label)
    }

    private var fallbackColor: Color {
        let palette: [Color] = [.blue, .green, .orange, .pink, .indigo, .teal]
        return palette[Int(hash) % palette.count]
    }
}
