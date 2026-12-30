import AppKit
import SwiftUI

extension MenuBarView {
    func linkProgressText(at now: Date) -> String {
        if model.link.isProbing { return "Searching for nearby devices…" }
        guard isRetrying else { return "" }
        guard let next = model.link.nextReconnectAt else { return "Trying to reconnect…" }
        let seconds = Int(next.timeIntervalSince(now).rounded())
        return seconds > 0 ? "Next attempt in \(seconds)s" : "Trying to reconnect…"
    }

    func runLinkAction() {
        if model.link.isProbing {
            model.device.cancelProbe()
        } else if isRetrying || model.link.smartLinkPhase == .sleeping {
            model.link.forceReconnectSmartLink()
        } else {
            model.device.startProbe()
        }
    }

    func linkButtonLabel(_ title: String, systemImage: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: systemImage)
                .font(.system(size: 10, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: .semibold))
        }
    }

    func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
            NSWorkspace.shared.open(url)
        }
    }


    var batteryTextTint: Color {
        guard let pct = model.device.batteryPct else { return .secondary }
        if model.device.isCharging { return .green }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .primary
    }


    var batteryStatusTint: Color {
        if model.device.isCharging { return .green }
        guard let pct = model.device.batteryPct else { return .secondary }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .secondary
    }


    var batteryIcon: String {
        if model.device.isCharging { return "bolt.fill" }
        guard let pct = model.device.batteryPct else { return "battery.100percent" }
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
        let minutesToFull = model.device.batteryPct.map {
            model.device.batteryTrend.minutesToFull(pct: $0)
        } ?? nil
        let targetPackage = model.appList.mirrorTargetPackage
        let knownLabel = model.appList.mirrorTargetLabel
        return PhoneStatusLine.resolve(PhoneStatusLine.ResolveInput(
            isCharging: model.device.isCharging,
            chargeText: model.device.isCharging
                ? BatteryStatusText.chargeText(
                    pct: model.device.batteryPct,
                    minutesToFull: minutesToFull
                )
                : nil,
            screenStateKnown: model.notifications.phoneScreenStateKnown,
            isScreenOn: model.notifications.isPhoneScreenOn,
            lockStateKnown: model.notifications.phoneLockStateKnown,
            isLocked: model.notifications.isPhoneLocked,
            foregroundApp: targetPackage,
            appDisplayName: knownLabel
        ))
    }

    /// Tooltip and accessibility text for the status line. Adds the drain
    /// rate on battery once the trend window trusts it.
    var batteryHelpText: String {
        var parts: [String] = []
        if let name = model.device.deviceName, !name.isEmpty {
            parts.append(name)
        }
        parts.append(batteryStatusLine.text)
        if let label = model.appList.mirrorTargetLabel {
            parts.append("Use the app picker to open \(label) only — the phone stays usable")
        }
        if !model.device.isCharging,
           let drain = BatteryStatusText.drainText(
               pctPerHour: model.device.batteryTrend.drainPctPerHour
           ) {
            parts.append("\(drain) on battery")
        }
        return parts.joined(separator: ". ")
    }


    var notificationRow: some View {
        HStack(spacing: 8) {
            notificationCountBox
            if model.settings.showSoundProfileBadge && (model.notifications.isPhoneDndOn || model.device.ringerMode == .silent) {
                SoundProfileBadge(ringerMode: model.device.ringerMode, isDnd: model.notifications.isPhoneDndOn)
                    .liquidGlassMatchedTransition()
            }
            if model.stream.isLocalStreamActive || model.stream.isLocalMediaPlaying {
                streamButton
                    .liquidGlassMatchedTransition()
            }
            if model.device.notificationCount > 0 {
                clearNotificationsButton
                    .liquidGlassMatchedTransition()
            }
        }
    }

    var notificationPillShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
    }

    /// Glass-styled notification counter with stacked marble app icons. Tapping
    /// it morphs the pill into the notifications panel.
    var notificationCountBox: some View {
        let content = HStack(spacing: 7) {
            Text(model.link.isGattConnected ? "\(model.device.notificationCount)" : "—")
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(
                    reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.78),
                    value: model.device.notificationCount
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
                            epoch: model.appList.iconCacheEpoch,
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
    var notifApps: [(hash: UInt16, label: String)] {
        var seen = Set<UInt16>()
        var result: [(hash: UInt16, label: String)] = []
        for entry in model.notifications.notifHistory.sorted(by: { $0.timestamp > $1.timestamp }) {
            guard seen.insert(entry.appHash).inserted else { continue }
            result.append((entry.appHash, entry.appLabel))
        }
        return result
    }

    /// Apps beyond the five shown icons collapse into one `+N` circle.
    var notifOverflow: Int {
        max(0, notifApps.count - 5)
    }

    var notifIconSize: CGFloat {
        notifOverflow > 0 ? 18 : 20
    }

    /// Contextual red glass clear button: dismisses every notification on the phone.
    var clearNotificationsButton: some View {
        Button { model.device.clearNotifications() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .symbolEffect(.bounce, value: reduceMotion ? false : model.notifications.isClearingNotifications)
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
        .disabled(!model.link.isGattConnected || model.notifications.isClearingNotifications)
        .opacity(model.link.isGattConnected ? 1 : 0.45)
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
        let stoppable = model.stream.isLocalStreamActive
        let enabled = stoppable || model.link.isGattConnected
        // Tap-driven morph target: every tap flips play ↔ send, even in web
        // mode where no state toggles. An active local stream always wins.
        let symbol = stoppable ? "stop.fill"
            : (streamTapCount.isMultiple(of: 2) ? "play.rectangle.fill" : "square.and.arrow.up")
        return Button {
            streamTapCount += 1
            if stoppable {
                model.stream.stopStream()
            } else {
                model.stream.streamCurrentVideo()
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
            ? "Stop streaming \(model.stream.activeStreamName ?? "") to the phone"
            : "Send the Mac's current video to the phone. Browser videos go as a link.")
        .accessibilityLabel(stoppable
            ? "Stop stream to phone"
            : "Send current Mac video to phone")
    }
}
