import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Device

    var deviceClipboardCard: some View {
        DeviceClipboardCard(model: model, onShowHistory: onClipboardHistory)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: DeviceClipTopKey.self,
                        value: proxy.frame(in: .named("deviceShade")).minY
                    )
                }
            )
    }


    // MARK: - Device telemetry

    /// Big battery readout on the left, mirror tile on the right,
    /// then a notification count with stream and clear controls beside it.
    @ViewBuilder
    var telemetryCard: some View {
        if model.isGattConnected {
            GlassGroup(spacing: 10) {
                VStack(spacing: 16) {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 1) {
                                Text(model.batteryPct.map(String.init) ?? "—")
                                    .font(.system(size: 58, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .contentTransition(.numericText())
                                    .animation(.snappy(duration: 0.3), value: model.batteryPct)
                                    .foregroundStyle(batteryTextTint)
                                Text("%")
                                    .font(.system(size: 23, weight: .semibold, design: .rounded))
                                    .foregroundStyle(batteryTextTint == .primary ? Color.secondary : batteryTextTint.opacity(0.8))
                            }
                            .opacity(batteryFlightState.isFlightHidden ? 0 : 1)
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: BatteryReadoutRectKey.self,
                                        value: proxy.frame(in: .named("menuRoot"))
                                    )
                                }
                            )
                            .onPreferenceChange(BatteryReadoutRectKey.self) { rect in
                                guard rect.width > 1, rect.height > 1 else { return }
                                batteryFlightState.targetRectInRoot = rect
                            }

                            HStack(spacing: 3) {
                                Image(systemName: batteryStatusLine.leaderSymbol(fallback: batteryIcon))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(batteryStatusTint.opacity(0.75))
                                    .symbolReplaceTransition()
                                    .animation(
                                        reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.72),
                                        value: batteryStatusLine
                                    )
                                Group {
                                    if let charge = batteryStatusLine.chargeText {
                                        Text(charge)
                                            .foregroundStyle(batteryStatusTint.opacity(0.78))
                                        if let state = batteryStatusLine.stateText {
                                            Text("\u{00B7}")
                                                .foregroundStyle(Color.secondary.opacity(0.6))
                                            Text(state)
                                                .foregroundStyle(Color.secondary.opacity(0.78))
                                        }
                                    } else if let state = batteryStatusLine.stateText {
                                        Text(state)
                                            .foregroundStyle(batteryStatusTint.opacity(0.78))
                                    } else {
                                        Text("On battery")
                                            .foregroundStyle(batteryStatusTint.opacity(0.78))
                                    }
                                }
                                .monospacedDigit()
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .contentTransition(.interpolate)
                                .animation(
                                    reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.78),
                                    value: batteryStatusLine
                                )
                            }
                            .font(.system(size: 10.5, weight: .regular))
                            .help(batteryHelpText)
                            .accessibilityLabel(batteryHelpText)
                        }

                        Spacer(minLength: 0)

                        HStack(alignment: .center, spacing: 10) {
                            MirrorAppPickerButton(
                                pinnedPackage: model.mirrorTargetPackage,
                                pinnedLabel: model.mirrorTargetLabel,
                                usedApps: model.phoneTopUsedApps,
                                iconEpoch: model.iconCacheEpoch,
                                isEnabled: model.isAdbConnected,
                                theme: model.phoneTheme,
                                onOpen: { model.refreshTopApps() },
                                onPick: { package in
                                    onMirror?(package)
                                }
                            )
                            ScrcpyLaunchTile(
                                isEnabled: model.isAdbConnected,
                                isLoading: model.isMirrorLaunching,
                                theme: model.phoneTheme,
                                errorText: model.mirrorErrorText,
                                isPocketAlways: model.isMirrorPocketAlwaysEnabled,
                                isPocketVisible: model.isMirrorPocketed || model.isMirrorLive || model.isMirrorLaunching
                            ) {
                                onMirror?(nil)
                            }
                        }
                        .fixedSize()
                    }

                    notificationRow
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 16)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .onAppear {
                model.refreshTopApps()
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

    /// Charge state plus live screen, lock, or foreground-app state for the
    /// line under the big percent. All inputs already arrive over CB07.
    var batteryStatusLine: PhoneStatusLine {
        let minutesToFull = model.batteryPct.map {
            model.batteryTrend.minutesToFull(pct: $0)
        } ?? nil
        let targetPackage = model.mirrorTargetPackage
        let knownLabel = model.mirrorTargetLabel
        return PhoneStatusLine.resolve(
            isCharging: model.isCharging,
            chargeText: model.isCharging
                ? BatteryStatusText.chargeText(
                    pct: model.batteryPct,
                    minutesToFull: minutesToFull
                )
                : nil,
            screenStateKnown: model.phoneScreenStateKnown,
            isScreenOn: model.isPhoneScreenOn,
            lockStateKnown: model.phoneLockStateKnown,
            isLocked: model.isPhoneLocked,
            foregroundApp: targetPackage,
            appDisplayName: knownLabel
        )
    }

    /// Tooltip and accessibility text for the status line. Adds the drain
    /// rate on battery once the trend window trusts it.
    var batteryHelpText: String {
        var parts: [String] = []
        if let name = model.deviceName, !name.isEmpty {
            parts.append(name)
        }
        parts.append(batteryStatusLine.text)
        if let label = model.mirrorTargetLabel {
            parts.append("Use the app picker to open \(label) only — the phone stays usable")
        }
        if !model.isCharging,
           let drain = BatteryStatusText.drainText(
               pctPerHour: model.batteryTrend.drainPctPerHour
           ) {
            parts.append("\(drain) on battery")
        }
        return parts.joined(separator: ". ")
    }


    private var notificationRow: some View {
        HStack(spacing: 8) {
            notificationCountBox
            if model.isLocalStreamActive || model.macMediaState != nil || model.lastMediaInfo != nil {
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

    /// Glass-styled notification counter with stacked marble app icons. Tapping
    /// it morphs the pill into the notifications panel.
    var notificationCountBox: some View {
        let content = HStack(spacing: 7) {
            Text(model.isGattConnected ? "\(model.notificationCount)" : "—")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(
                    reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.78),
                    value: model.notificationCount
                )
                .foregroundStyle(.primary)

            Text(isNotifPillHovered ? "Open notification" : "NOTIFICATIONS")
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(isNotifPillHovered ? .primary : .secondary)
                .contentTransition(.opacity)
                .animation(
                    reduceMotion ? nil : .easeOut(duration: 0.14),
                    value: isNotifPillHovered
                )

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
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 42)

        let pill = Group {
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
        return Button {
            setNotificationsPresented(true)
        } label: {
            pill
                .matchedGeometryEffect(id: "notificationsSurface", in: notificationsMorph)
                .contentShape(notificationPillShape)
        }
        .buttonStyle(.plain)
        .onHover { isNotifPillHovered = $0 }
        .help("Open notifications")
        .accessibilityLabel("Notifications")
        .accessibilityHint("Expands the notifications panel")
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

    /// Contextual red glass clear button: dismisses every notification on the phone.
    var clearNotificationsButton: some View {
        Button { model.clearNotifications() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .symbolEffect(.bounce, value: reduceMotion ? false : model.isClearingNotifications)
                .foregroundStyle(Color.red)
                .frame(width: 38, height: 38)
                .contentShape(notificationPillShape)
                .liquidGlass(
                    tint: .red,
                    tintOpacity: 0.24,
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

    /// Stream the Mac's current video to the phone, next to the sound profile.
    /// Shown while the mirror has sent current Mac media (`macMediaState`),
    /// the helper knows current media (`lastMediaInfo`, auto-handover path —
    /// helper only runs when mirror or auto-handover is on), or a local
    /// stream is active, so Stop stays reachable. Two modes. A local stream is a toggle: Stop
    /// while the Mac server runs. Browser playback is a plain button: each
    /// tap sends the current tab link, and a web offer never turns the
    /// button into Stop because no Mac server is running.
    var streamButton: some View {
        let stoppable = model.isLocalStreamActive
        let enabled = stoppable || model.isGattConnected
        // Tap-driven morph target: every tap flips play ↔ send, even in web
        // mode where no state toggles. An active local stream always wins.
        let symbol = stoppable ? "stop.fill"
            : (streamTapCount.isMultiple(of: 2) ? "play.rectangle.fill" : "square.and.arrow.up")
        return Button {
            streamTapCount += 1
            if stoppable {
                model.stopStream()
            } else {
                model.streamCurrentVideo()
            }
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .streamSymbolTransition()
                .animation(
                    reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.80),
                    value: symbol
                )
                .foregroundStyle(stoppable ? Color.white : Color.blue)
                .frame(width: 38, height: 38)
                .contentShape(notificationPillShape)
                .liquidGlass(
                    tint: stoppable ? .red : .blue,
                    tintOpacity: stoppable ? 0.45 : 0.32,
                    interactive: true,
                    in: notificationPillShape
                )
                .liquidGlassID("notifStream", in: notifRowGlass)
        }
        .buttonStyle(StreamButtonPressStyle())
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .help(stoppable
            ? "Stop streaming \(model.activeStreamName ?? "") to the phone"
            : "Send the Mac's current video to the phone. Browser videos go as a link.")
        .accessibilityLabel(stoppable
            ? "Stop stream to phone"
            : "Send current Mac video to phone")
    }
}

private extension View {
    /// Magic-replace morph for the stream symbol (macOS 15+; plain replace below).
    @ViewBuilder
    func streamSymbolTransition() -> some View {
        if #available(macOS 15.0, *) {
            contentTransition(.symbolEffect(
                .replace.magic(fallback: .downUp.wholeSymbol),
                options: .nonRepeating
            ))
        } else {
            contentTransition(.symbolEffect(.replace))
        }
    }
}

private struct BatteryReadoutRectKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next.width > 1, next.height > 1 {
            value = next
        }
    }
}

/// Press feedback for the stream orb: dips while the pointer is down and
/// springs back on release. Needed because a web-mode tap toggles no state,
/// and the Liquid Glass fallback has no press highlight of its own.
private struct StreamButtonPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.90 : 1)
            .animation(
                reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.58),
                value: configuration.isPressed
            )
    }
}

/// Liquid Glass orb and label for the phone's current sound profile.
