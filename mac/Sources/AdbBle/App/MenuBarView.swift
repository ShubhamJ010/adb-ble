import AppKit
import Observation
import SwiftUI

/// Popover menu bar UI with tabbed layout: [ ⚡ ADB ]  [ 📋 Clipboard ]  [ ⚙ Settings ]
struct MenuBarView: View {
    @Bindable var model: AppModel
    @State private var swipe = SwipeRefreshGate()
    @State private var isOverHistory = false
    @State private var historyScroll: NSScrollView?
    @State private var isOverAlertsHistory = false
    @State private var alertsHistoryScroll: NSScrollView?
    /// One-shot highlight on the auto-sync lane when a clip arrives.
    @State private var syncFlash = false


    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            statusBanner
                .animation(.easeInOut(duration: 0.22), value: showsStatusBanner)
            tabSelector
            tabContent
                .id(model.selectedTab)
                // Fade the incoming tab in; the outgoing one leaves immediately so
                // the popover never flashes the height of both tabs at once.
                .transition(.asymmetric(
                    insertion: .opacity.combined(with: .scale(scale: 0.985, anchor: .top)),
                    removal: .identity
                ))
        }
        .padding(14)
        .frame(width: 360)
        .animation(.easeInOut(duration: 0.18), value: model.selectedTab)
        .onAppear { startSwipeMonitor() }
        .onDisappear { stopSwipeMonitor() }
    }

    // MARK: - Status Banner

    /// Every state that shows or hides the banner, so one animation covers all of them.
    private var showsStatusBanner: Bool {
        !model.bluetoothOK || (model.isSmartAutoSync && !model.isGattConnected)
    }

    @ViewBuilder
    private var statusBanner: some View {
        if !model.bluetoothOK {
            HStack(spacing: 8) {
                Image(systemName: "bluetooth.slash")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Mac Bluetooth is Off")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Turn on to connect phone")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
            }
            .padding(8)
            .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.3), lineWidth: 1))
            .transition(.opacity.combined(with: .move(edge: .top)))
        } else if model.isSmartAutoSync && !model.isGattConnected {
            HStack(spacing: 8) {
                Image(systemName: model.smartLinkPhase == .reconnecting ? "arrow.triangle.2.circlepath" : "antenna.radiowaves.left.and.right.slash")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.smartLinkPhase == .reconnecting ? "Reconnecting…" : "Sync Paused")
                        .font(.system(size: 11, weight: .semibold))
                    Text(model.smartLinkText)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Reconnect") {
                    model.forceReconnectSmartLink()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            .padding(8)
            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.3), lineWidth: 1))
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.deviceName ?? "ADB BLE")
                    .font(.system(size: 16, weight: .bold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(model.statusText)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 6)
            HStack(spacing: 8) {
                if !model.bluetoothOK {
                    Image(systemName: "bluetooth.slash")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.red)
                        .help("Mac Bluetooth is off")
                } else if model.isGattConnected {
                    gattConnectedIcon
                } else if model.isSmartAutoSync {
                    Image(systemName: "antenna.radiowaves.left.and.right.slash")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.orange)
                        .help("Phone Bluetooth disconnected")
                }
                quitButton
            }
        }
        .animation(.easeInOut(duration: 0.45), value: model.isGattConnected)
    }

    /// Successful GATT link: dotted checkmark that draws itself in.
    @ViewBuilder
    private var gattConnectedIcon: some View {
        if #available(macOS 26.0, *) {
            Image(systemName: "checkmark.circle.dotted")
                .transition(.symbolEffect(.drawOn))
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.green)
                .frame(width: 26, height: 26)
                .help("Phone Bluetooth Connected")
        } else {
            Image(systemName: "checkmark.circle.dotted")
                .transition(.opacity)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.green)
                .frame(width: 26, height: 26)
                .help("Phone Bluetooth Connected")
        }
    }

    /// Boxed quit control at the far right of the title row.
    private var quitButton: some View {
        Button { NSApp.terminate(nil) } label: {
            Image(systemName: "power")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("q", modifiers: .command)
        .help("Quit")
    }

    // MARK: - Tabs

    private var tabSelector: some View {
        Picker("Mode", selection: $model.selectedTab) {
            ForEach(AppTab.allCases) { tab in
                Label(tab.rawValue, systemImage: tab.icon).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    @ViewBuilder
    private var tabContent: some View {
        switch model.selectedTab {
        case .device:
            deviceTab
        case .alerts:
            AlertsTabView(
                model: model,
                swipe: swipe,
                isOverHistory: $isOverAlertsHistory,
                historyScroll: $alertsHistoryScroll
            )
        case .clipboard:
            clipboardTab
        case .settings:
            settingsTab
        }
    }

    // MARK: - Tab 1: Device

    private var deviceTab: some View {
        VStack(spacing: 12) {
            // Live telemetry: battery, sound profile, notifications.
            telemetryCard

            // Discovery strip: stands in for the old device card while no
            // device is connected, then collapses away once connected.
            discoveryStrip

            // Action Button: Connect ADB -> Animates to Green Tick
            if model.isAdbConnected {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                        model.adbDisconnect()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12.5, weight: .bold))
                        Text("Connected")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(Color.green, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .transition(.scale.combined(with: .opacity))
                .help("Click to disconnect ADB")
            } else if model.isAdbConnecting {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Connecting…")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
            } else {
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                        if model.endpoint == nil {
                            model.toggleProbe()
                        } else if model.endpoint?.hasAdb == true {
                            model.adbConnect()
                        } else {
                            model.enableAdb()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Connect")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(Color.blue, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("k", modifiers: .command)
                .transition(.scale.combined(with: .opacity))
            }

            if let error = model.errorText {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: error.localizedCaseInsensitiveContains("Shizuku") ? "info.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(error.localizedCaseInsensitiveContains("Shizuku") ? Color.accentColor : Color.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(error)
                            .font(.caption2)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                        if error.localizedCaseInsensitiveContains("Shizuku") {
                            Text("Launch Shizuku on phone to enable wireless ADB")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: model.isAdbConnected)
        .onAppear { model.refreshDeviceMetrics() }
    }

    // MARK: - Discovery strip

    /// Shown only while nothing is connected: reports the scan result so the
    /// device-info space still says whether a phone answered the probe.
    @ViewBuilder
    private var discoveryStrip: some View {
        if !model.isAdbConnected {
            HStack(spacing: 9) {
                Image(systemName: discoveryIcon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(discoveryTint)
                    .frame(width: 30, height: 30)
                    .background(
                        discoveryTint.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 1) {
                    Text(discoveryTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Text(discoverySubtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if model.isProbing {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
            .transition(.opacity)
        }
    }

    private var discoveryIcon: String {
        if model.isProbing { return "dot.radiowaves.left.and.right" }
        return model.endpoint == nil ? "iphone.slash" : "iphone.gen3"
    }

    private var discoveryTint: Color {
        if model.isProbing { return .orange }
        return model.endpoint == nil ? .secondary : .green
    }

    private var discoveryTitle: String {
        if model.isProbing { return "Scanning for phone…" }
        if model.endpoint != nil { return model.deviceName ?? "Device found" }
        return "No device found"
    }

    private var discoverySubtitle: String {
        if let endpoint = model.endpoint {
            let addr = endpoint.hasAdb ? endpoint.address : endpoint.ip
            if let rssi = model.rssi {
                return "\(addr) · \(rssi) dBm"
            }
            return addr
        }
        return model.isProbing
            ? "Searching…"
            : "Tap to connect"
    }

    // MARK: - Device telemetry

    /// Big battery readout on the left, sound-profile symbols on the right,
    /// then a code-styled notification count with the clear button beside it.
    @ViewBuilder
    private var telemetryCard: some View {
        if model.isAdbConnected {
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

                        Label(
                            model.isCharging ? "Charging" : "On battery",
                            systemImage: batteryIcon
                        )
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(batteryStatusTint)
                    }

                    Spacer(minLength: 0)

                    soundProfileSymbol
                }

                HStack(spacing: 8) {
                    notificationCountBox
                    clearNotificationsButton
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        } else {
            HStack(spacing: 8) {
                Image(systemName: "bolt.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Connect to view battery, sound profile, and notifications")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private var batteryTextTint: Color {
        guard let pct = model.batteryPct else { return .secondary }
        if model.isCharging { return .green }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .primary
    }

    private var batteryStatusTint: Color {
        if model.isCharging { return .green }
        guard let pct = model.batteryPct else { return .secondary }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .secondary
    }

    private var batteryIcon: String {
        if model.isCharging { return "bolt.fill" }
        guard let pct = model.batteryPct else { return "battery.100percent" }
        switch pct {
        case ...10: return "battery.0percent"
        case 11...25: return "battery.25percent"
        case 26...50: return "battery.50percent"
        case 51...75: return "battery.75percent"
        default: return "battery.100percent"
        }
    }

    /// SF Symbol for the phone's current sound profile.
    private var soundProfileSymbol: some View {
        VStack(spacing: 3) {
            Image(systemName: soundProfileIcon)
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(soundProfileTint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 34, height: 34)
                .background(soundProfileTint.opacity(0.12), in: Circle())
                .help(soundProfileLabel)

            Text(soundProfileLabel)
                .font(.system(size: 8.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var soundProfileIcon: String {
        switch model.ringerMode {
        case .normal:  return "speaker.wave.2.fill"
        case .vibrate: return "iphone.radiowaves.left.and.right"
        case .silent:  return "speaker.slash.fill"
        case .none:    return "speaker.wave.2"
        }
    }

    private var soundProfileLabel: String {
        switch model.ringerMode {
        case .normal:  return "Ring"
        case .vibrate: return "Vibrate"
        case .silent:  return "Silent"
        case .none:    return "Sound"
        }
    }

    private var soundProfileTint: Color {
        switch model.ringerMode {
        case .normal:  return .green
        case .vibrate: return .indigo
        case .silent:  return .orange
        case .none:    return .secondary
        }
    }

    /// Rectangular, code-styled notification counter.
    private var notificationCountBox: some View {
        HStack(spacing: 7) {
            Image(systemName: model.notificationCount > 0 ? "bell.badge.fill" : "bell")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(model.notificationCount > 0 ? Color.orange : Color.secondary)

            Text(model.isAdbConnected ? "\(model.notificationCount)" : "—")
                .font(.system(size: 15, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.3), value: model.notificationCount)
                .foregroundStyle(.primary)

            Text("NOTIFICATIONS")
                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 34)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    /// Square clear button: dismisses every notification on the phone.
    private var clearNotificationsButton: some View {
        Button { model.clearNotifications() } label: {
            Group {
                if model.isClearingNotifications {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "bell.slash.fill")
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            .foregroundStyle(Color.orange)
            .frame(width: 34, height: 34)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.orange.opacity(0.22))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.isAdbConnected || !model.isGattConnected || model.isClearingNotifications)
        .opacity(model.isAdbConnected && model.isGattConnected ? 1 : 0.45)
        .help("Clear all notifications on the phone")
    }

    // MARK: - Tab 2: Clipboard

    private var clipboardTab: some View {
        VStack(alignment: .leading, spacing: 9) {
            if model.isSmartAutoSync {
                autoSyncDeck
                    .transition(.opacity)
            } else {
                clipActionDeck
                    .transition(.opacity)
            }

            if model.phoneClipboardImageURL != nil && model.phoneClipboardImageThumbnail != nil {
                imageClipDeck
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
            }

            clipEntryList
        }
        .animation(.easeInOut(duration: 0.22), value: model.isSmartAutoSync)
        .animation(.easeInOut(duration: 0.22), value: model.phoneClipboardImageURL != nil)
    }

    private var imageClipDeck: some View {
        ImageClipCard(model: model)
    }

    /// Top section: two minimal glass buttons — Pull (phone → Mac) and Push (Mac → phone).
    private var clipActionDeck: some View {
        HStack(spacing: 10) {
            ClipGlassButton(
                systemImage: "arrow.trianglehead.2.clockwise.rotate.90.page.on.clipboard",
                subtext: "Pull",
                tint: .cyan
            ) {
                model.pullClipboard()
            }
            .help("Pull the newest phone clipboard to this Mac")

            ClipGlassButton(
                systemImage: "arrow.up.page.on.clipboard",
                subtext: "Push",
                tint: .indigo
            ) {
                model.pushClipboard()
            }
            .help("Push this Mac's clipboard to the phone")
        }
        .disabled(!model.bluetoothOK || model.isClipOperating)
        .opacity(model.bluetoothOK ? 1 : 0.5)
        .animation(.easeInOut(duration: 0.2), value: model.bluetoothOK)
    }

    /// Composite auto-sync card: replaces Pull / Push while Smart Auto Sync is on
    /// and carries the live link status. The Mac ⇄ phone lane fills the row and
    /// reacts to the link instead of showing a spinner.
    private var autoSyncDeck: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Auto Sync")
                    .font(.system(size: 12.5, weight: .semibold))
                Text(model.smartLinkText)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.2), value: model.smartLinkText)
            }

            Spacer(minLength: 8)

            HStack(spacing: 7) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("This Mac")

                SyncFlowLane(
                    tint: autoSyncTint,
                    isLive: model.isGattConnected,
                    isFlashing: syncFlash
                )

                Image(systemName: "iphone.gen3")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(autoSyncTint)
                    .help(model.deviceName ?? "Phone")
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity)
        .frame(height: 52)
        .background(
            Color.primary.opacity(0.04),
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8)
        )
        .onChange(of: model.clipSyncCount) { _, _ in
            // A clip just arrived from the phone: flash the lane briefly.
            withAnimation(.easeOut(duration: 0.18)) { syncFlash = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
                withAnimation(.easeOut(duration: 0.35)) { syncFlash = false }
            }
        }
        .help("Auto Sync is on — links and clips move both ways automatically")
    }

    private var autoSyncTint: Color {
        switch model.smartLinkPhase {
        case .connected:    return .green
        case .reconnecting: return .orange
        case .sleeping, .off: return .secondary
        }
    }

    private var clipEntryList: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Clipboard Entries")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !model.clipboardEntries.isEmpty {
                    Text("×\(model.clipboardEntries.count)")
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Label("pull to refresh", systemImage: "arrow.down")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }

            if model.clipboardEntries.isEmpty {
                VStack(spacing: 4) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text("No clipboard entries yet")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Pull from the phone or pull to refresh")
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 12))
            } else {
                let entries = model.clipboardEntries
                let history = Array(entries.dropFirst())
                let entriesKey = entries.map(\.text)

                VStack(spacing: 7) {
                    // The newest entry sits above the scrolling history container.
                    if let latest = entries.first {
                        ClipEntryCard(entry: latest, isTop: true) {
                            model.copyHistoryItem(latest.text)
                        }
                        .transition(.asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.985, anchor: .top)),
                            removal: .opacity
                        ))
                    }

                    if history.isEmpty {
                        Text("Older clips will appear here")
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 10)
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 7) {
                                ForEach(Array(history.enumerated()), id: \.element.text) { offset, entry in
                                    ClipEntryCard(entry: entry, isTop: false) {
                                        model.copyHistoryItem(entry.text)
                                    }
                                    .transition(.opacity)
                                    .animation(
                                        .spring(response: 0.24, dampingFraction: 0.92)
                                            .delay(Double(offset) * 0.012),
                                        value: entriesKey
                                    )
                                }
                            }
                            .padding(.vertical, 3)
                            .background(ScrollViewLocator { historyScroll = $0 })
                        }
                        .frame(height: 164)
                        .scrollIndicators(.never)
                        .onHover { isOverHistory = $0 }
                    }
                }
                .animation(.spring(response: 0.24, dampingFraction: 0.92), value: entriesKey)
            }
        }
        .overlay(alignment: .top) {
            // Floats over the list, so refreshing never shifts the cards.
            refreshBanner
        }
        .overlay(alignment: .bottom) {
            if let error = model.errorText {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .offset(y: 14)
            }
        }
    }

    /// Classic macOS-style pull indicator: the arrow rotates with the pull, then
    /// becomes a spinner while the list reloads and collapses when done.
    private var isPullIndicatorVisible: Bool {
        swipe.pullProgress > 0 || model.isRefreshing
    }

    /// Stage wording while the gesture travels: the ring fills, the arrow turns,
    /// and the instruction changes once the pull is far enough to release.
    private var pullStageText: String {
        if swipe.pullProgress >= 1 { return "Release to refresh" }
        if swipe.pullProgress >= 0.55 { return "Keep pulling…" }
        return "Pull to refresh"
    }

    /// While the pull runs, show what the link is actually doing. A live log
    /// sentence stands in for "Refreshing…" until the GATT link is up.
    private var busyStatusText: String {
        if model.isGattConnected { return "Refreshing…" }
        return model.logs.last?.text ?? "Connecting to phone…"
    }

    private var refreshBanner: some View {
        HStack(spacing: 6) {
            if model.isRefreshing {
                ProgressView()
                    .controlSize(.mini)
                Text(busyStatusText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 240, alignment: .leading)
                    .contentTransition(.opacity)
            } else {
                ZStack {
                    Circle()
                        .stroke(Color.primary.opacity(0.12), lineWidth: 1.4)
                    Circle()
                        .trim(from: 0, to: swipe.pullProgress)
                        .stroke(
                            Color.primary.opacity(0.55),
                            style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
                        )
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "arrow.down")
                        .font(.system(size: 7, weight: .bold))
                        .rotationEffect(.degrees(Double(swipe.pullProgress) * 180))
                }
                .frame(width: 14, height: 14)
                Text(pullStageText)
                    .contentTransition(.opacity)
            }
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08)))
        .opacity(isPullIndicatorVisible ? 1 : 0)
        .scaleEffect(isPullIndicatorVisible ? 1 : 0.9, anchor: .top)
        .offset(y: 4 + swipe.pullProgress * 10)
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.12), value: swipe.pullProgress)
        .animation(.spring(response: 0.26, dampingFraction: 0.9), value: isPullIndicatorVisible)
        .animation(.easeInOut(duration: 0.2), value: model.isRefreshing)
        .animation(.easeInOut(duration: 0.2), value: busyStatusText)
    }

    // MARK: - Two-finger pull down → release to refresh

    private func startSwipeMonitor() {
        guard swipe.monitor == nil else { return }
        swipe.monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            handleScrollEvent(event)
            return event
        }
    }

    private func stopSwipeMonitor() {
        if let monitor = swipe.monitor {
            NSEvent.removeMonitor(monitor)
            swipe.monitor = nil
        }
        swipe.reset()
    }

    private func handleScrollEvent(_ event: NSEvent) {
        guard model.selectedTab == .clipboard || model.selectedTab == .alerts else { return }
        // Inside the scrolling history, the pull only counts once the list is back at
        // its top; anywhere else in the popover it works regardless.
        let isOverActiveHistory = model.selectedTab == .clipboard ? isOverHistory : isOverAlertsHistory
        if isOverActiveHistory, !isAtHistoryTop() {
            swipe.reset()
            return
        }

        let now = Date()
        if now.timeIntervalSince(swipe.lastEvent) > 0.4 {
            swipe.accumulator = 0
            swipe.armed = false
        }
        swipe.lastEvent = now

        // Two fingers moving down resolve to a negative vertical intent in either
        // scrolling mode (AppKit flips the sign for natural scrolling).
        let direction: CGFloat = event.isDirectionInvertedFromDevice ? -1 : 1
        let delta = event.scrollingDeltaY * direction

        // A lift ends the gesture even when the final event carries no delta.
        let released = event.phase == .ended
            || event.phase == .cancelled
            || event.momentumPhase == .began
        if released {
            releasePull()
            return
        }

        if delta < 0 {
            swipe.accumulator += delta
            if swipe.accumulator <= -PullThreshold {
                if !swipe.armed {
                    // Tick once when the pull arms, so the release point is felt.
                    haptic(.alignment)
                }
                swipe.armed = true
            }
            // Legacy wheels report no gesture phases, so silence means the user
            // let go; phased trackpad gestures wait for the real `.ended` event.
            if event.phase.isEmpty {
                scheduleReleaseCheck()
            }
        } else if delta > 0 {
            // Moving back up cancels the pull; refresh only ever happens on release.
            swipe.reset()
        }
    }

    /// Waits for the fingers to lift (or the gesture to go quiet). A pull that never
    /// reached the threshold springs back; an armed one refreshes on release.
    private func scheduleReleaseCheck() {
        swipe.resetWork?.cancel()
        // Views are structs: capture the gate and model by value, not `self` weakly.
        let gate = swipe
        let this = self
        let work = DispatchWorkItem {
            if gate.armed {
                this.releasePull()
            } else {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                    gate.reset()
                }
            }
        }
        swipe.resetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    /// True when the history list cannot scroll (empty or short) or is at its top.
    private func isAtHistoryTop() -> Bool {
        let scroll = model.selectedTab == .clipboard ? historyScroll : alertsHistoryScroll
        guard let scroll, let doc = scroll.documentView else { return true }
        let clip = scroll.contentView
        let scrollable = doc.frame.height > clip.frame.height + 0.5
        return !scrollable || clip.bounds.origin.y <= 0.5
    }

    /// Refreshes on release, provided the pull reached the threshold.
    private func releasePull() {
        guard swipe.armed, Date().timeIntervalSince(swipe.lastFire) > 1.2 else {
            swipe.reset()
            return
        }
        swipe.lastFire = Date()
        swipe.reset()
        haptic(.levelChange)
        withAnimation(.spring(response: 0.34, dampingFraction: 0.8)) {
            if model.selectedTab == .clipboard {
                model.refreshClipboard()
            } else {
                model.refreshTopApps()
            }
        }
    }

    /// Light trackpad tick; the pull gesture feels mechanical without any
    /// visible change to the animation.
    private func haptic(_ pattern: NSHapticFeedbackManager.FeedbackPattern) {
        NSHapticFeedbackManager.defaultPerformer.perform(pattern, performanceTime: .now)
    }

    // MARK: - Tab 3: Settings

    private var settingsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                connectionCategory
                alertsCategory
                clipboardCategory
                systemCategory
                statusCategory
            }
            .toggleStyle(.switch)
        }
        .frame(maxHeight: 1600)
        .scrollIndicators(.never)
    }

    // MARK: - Settings Categories

    private var connectionCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "WIRELESS & ADB", icon: "antenna.radiowaves.left.and.right")
            SettingCard {
                SettingRow(
                    title: "Auto-connect ADB",
                    tooltip: "Automatically run adb connect to pair wirelessly when your phone's Bluetooth beacon is detected."
                ) {
                    Toggle("", isOn: $model.autoConnect)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Probe Timeout",
                    tooltip: "Duration in seconds the Mac broadcasts and listens for the phone's beacon before timing out."
                ) {
                    Stepper(value: $model.timeout, in: 2...15, step: 1) {
                        Text("\(Int(model.timeout))s")
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }
        }
    }

    private var alertsCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "NOTIFICATION FORWARDING", icon: "bell.badge")
            SettingCard {
                SettingRow(
                    title: "Notification Forwarding",
                    tooltip: "Forward notifications from your top \(model.topAppLimit) most-interacted Android apps over BLE CB06 with cached app icons."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isNotifForwardEnabled },
                            set: { model.setNotifForwardEnabled($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                if model.isNotifForwardEnabled {
                    SettingDivider()

                    SettingRow(
                        title: "Forwarded Apps",
                        tooltip: "Number of top-interacted Android apps to forward (default 5)."
                    ) {
                        Stepper(
                            value: Binding(
                                get: { model.topAppLimit },
                                set: { model.setTopAppLimit($0) }
                            ),
                            in: 1...12
                        ) {
                            Text("\(model.topAppLimit)")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                        }
                        .controlSize(.mini)
                    }

                    SettingDivider()

                    SettingRow(
                        title: "Screen-State Gate",
                        tooltip: "Skip forwarding notifications while your phone screen is ON."
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { model.isScreenGateEnabled },
                                set: { model.setScreenGateEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    SettingDivider()

                    SettingRow(
                        title: "Sync Phone DND",
                        tooltip: "Respect Android Do Not Disturb filter before forwarding notifications."
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { model.isDndSyncEnabled },
                                set: { model.setDndSyncEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    SettingDivider()

                    SettingRow(
                        title: "Quiet Hours",
                        tooltip: "Batch non-urgent notifications silently during configured night hours."
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { model.isQuietHoursEnabled },
                                set: { model.setQuietHoursEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    if model.isQuietHoursEnabled {
                        HStack(spacing: 8) {
                            Stepper(value: $model.quietStartHour, in: 0...23) {
                                Text("From \(model.quietStartHour):00")
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                            }
                            .controlSize(.mini)
                            Stepper(value: $model.quietEndHour, in: 0...23) {
                                Text("To \(model.quietEndHour):00")
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                            }
                            .controlSize(.mini)
                        }
                        .padding(.vertical, 3)
                    }

                    if !model.topApps.isEmpty {
                        SettingDivider()

                        HStack {
                            Text("Top \(model.topAppLimit) Apps & Sounds")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh") { model.refreshTopApps() }
                                .font(.system(size: 10))
                                .buttonStyle(.plain)
                                .foregroundStyle(.blue)
                        }
                        .padding(.top, 2)

                        ForEach(model.topApps) { app in
                            HStack(spacing: 6) {
                                AppIconBadge(appHash: app.hash, epoch: model.iconCacheEpoch, size: 18)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(app.label)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                    if let sub = topAppSubtitle(app) {
                                        Text(sub)
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 4)
                                Picker("", selection: Binding(
                                    get: { model.sound(forPkg: app.pkg) },
                                    set: { model.setSound($0, forPkg: app.pkg) }
                                )) {
                                    ForEach(NotifSound.allCases) { s in
                                        Text(s.rawValue).tag(s)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.mini)
                                .frame(width: 78)

                                Toggle("", isOn: Binding(
                                    get: { app.enabled },
                                    set: { _ in model.toggleTopApp(app) }
                                ))
                                .labelsHidden()
                                .controlSize(.mini)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
    }

    private func topAppSubtitle(_ app: TopAppInfo) -> String? {
        let ix = app.interactions > 0 ? "\(app.interactions) interaction\(app.interactions == 1 ? "" : "s")" : nil
        let mins = app.foregroundMinutes > 0 ? "\(app.foregroundMinutes)m" : nil
        switch (ix, mins) {
        case (let i?, let m?): return "\(i) · \(m)"
        case (let i?, nil): return i
        case (nil, let m?): return "\(m) / wk"
        case (nil, nil): return nil
        }
    }

    private var clipboardCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "CLIPBOARD SYNC", icon: "doc.on.clipboard")
            SettingCard {
                SettingRow(
                    title: "Smart Auto Sync",
                    tooltip: "Instant two-way clipboard sync with automatic handover on sleep and wake."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isSmartAutoSync },
                            set: { model.setSmartAutoSync($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Notify on Changes",
                    tooltip: "Show macOS notification banner whenever clipboard contents change on Mac or phone."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isClipboardNotifyEnabled },
                            set: { model.setClipboardNotify($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Notify on Links",
                    tooltip: "Show domain title and Open Link button whenever a link is copied. Replaces previous link notification."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isLinkNotifyEnabled },
                            set: { model.setLinkNotify($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Sync Clipboard Images",
                    tooltip: "Automatically sync images copied to the clipboard between Mac and phone. On by default."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isSyncClipboardImagesEnabled },
                            set: { model.setSyncClipboardImages($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Auto-Sync Screenshots",
                    tooltip: "Automatically sync new phone screenshots to Mac using OEM folder detection (Samsung, OnePlus, Pixel, Xiaomi). Off by default."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isAutoSyncScreenshotsEnabled },
                            set: { model.setAutoSyncScreenshots($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }
            }
        }
    }

    private var systemCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "SYSTEM", icon: "gearshape")
            SettingCard {
                SettingRow(
                    title: "Launch at Login",
                    tooltip: "Automatically start ADB BLE in your menu bar when you log into your Mac."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.launchAtLogin },
                            set: { model.setLaunchAtLogin($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }
            }
        }
    }

    private var statusCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "STATUS", icon: "waveform.path.ecg")
            SettingCard {
                HStack(spacing: 5) {
                    Text("Bluetooth Radio")
                        .font(.system(size: 11.5, weight: .medium))
                    HelpTooltip(tooltip: "State of your Mac's Bluetooth adapter.")
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(model.bluetoothOK ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(model.bluetoothText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 24)
                .padding(.vertical, 2)

                SettingDivider()

                HStack(spacing: 5) {
                    Text("Bluetooth Link")
                        .font(.system(size: 11.5, weight: .medium))
                    HelpTooltip(tooltip: "Direct Bluetooth Low Energy connection state with the phone.")
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(model.isGattConnected ? Color.green : Color.secondary)
                            .frame(width: 6, height: 6)
                        Text(model.isGattConnected ? "Connected" : "Disconnected")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 24)
                .padding(.vertical, 2)

                SettingDivider()

                HStack(spacing: 5) {
                    Text("Last Sync")
                        .font(.system(size: 11.5, weight: .medium))
                    HelpTooltip(tooltip: "Timestamp of the last successful Bluetooth handshake or sync.")
                    Spacer()
                    if let lastSync = model.lastSync {
                        Text(lastSync, format: .dateTime.hour().minute().second())
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Never")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 24)
                .padding(.vertical, 2)
            }
        }
    }

}

// MARK: - Settings Helper Views

private struct SettingSectionHeader: View {
    let title: String
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
            }
            Text(title)
                .font(.system(size: 9.5, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(.secondary)
        .padding(.leading, 3)
    }
}

private struct SettingCard<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(
            Color.primary.opacity(0.035),
            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
    }
}

private struct SettingRow<Control: View>: View {
    let title: String
    var tooltip: String? = nil
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)

            if let tooltip, !tooltip.isEmpty {
                HelpTooltip(tooltip: tooltip)
            }

            Spacer(minLength: 8)

            control
        }
        .frame(minHeight: 27)
        .padding(.vertical, 2)
    }
}

private struct SettingDivider: View {
    var body: some View {
        Divider()
            .opacity(0.4)
            .padding(.vertical, 1)
    }
}

private struct HelpTooltip: View {
    let tooltip: String
    @State private var isHovered = false

    var body: some View {
        Image(systemName: "questionmark.circle")
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(isHovered ? Color.primary : Color.secondary.opacity(0.55))
            .contentShape(Circle())
            .help(tooltip)
            .onHover { isHovered = $0 }
    }
}

// MARK: - Clipboard glass buttons

/// Minimal glass surface: icon + subtext only.
private struct ClipGlassButton: View {
    let systemImage: String
    let subtext: String
    let tint: Color
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: systemImage)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tint)
                    .shadow(color: tint.opacity(0.35), radius: 4)
                Text(subtext)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .modifier(GlassSurface(tint: tint))
    }
}

private struct GlassSurface: ViewModifier {
    let tint: Color

    @ViewBuilder
    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular.tint(tint.opacity(0.16)).interactive(), in: shape)
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(shape.strokeBorder(tint.opacity(0.22), lineWidth: 1))
                .shadow(color: .black.opacity(0.12), radius: 6, y: 3)
        }
    }
}

// MARK: - Auto-sync flow lane

/// Three bobbing dots over a faint rail: a two-way data lane between the two
/// device glyphs. Static and dim when the link is down, brighter on a sync.
private struct SyncFlowLane: View {
    let tint: Color
    let isLive: Bool
    let isFlashing: Bool

    @State private var travel = false

    var body: some View {
        ZStack {
            Capsule()
                .fill(tint.opacity(isFlashing ? 0.5 : 0.18))
                .frame(height: 2)

            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(tint)
                        .frame(width: 3, height: 3)
                        .opacity(isLive ? 1 : 0.35)
                        .offset(y: isLive && travel ? -2 : 2)
                        .animation(
                            isLive
                                ? .easeInOut(duration: 0.9)
                                    .repeatForever(autoreverses: true)
                                    .delay(Double(index) * 0.15)
                                : .default,
                            value: travel
                        )
                }
            }
        }
        .frame(width: 54, height: 10)
        .scaleEffect(x: isFlashing ? 1.06 : 1, y: 1, anchor: .center)
        .animation(.easeOut(duration: 0.3), value: isFlashing)
        .onAppear { travel = true }
    }
}

// MARK: - Clipboard entry cards

/// Square, high-contrast action control shared by every clipboard card so the
/// Safari and copy affordances read as one family at a single 26pt size.
/// Compact card for synced image clips; thumbnail opens Preview, right slots use
/// the same SF-symbol `ClipCardIconButton` style as link cards.
private struct ImageClipCard: View {
    let model: AppModel

    @State private var copied = false
    @State private var saved = false
    @State private var isThumbHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        HStack(alignment: .center, spacing: 9) {
            if let thumb = model.phoneClipboardImageThumbnail {
                let thumbShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
                Button {
                    model.openImageInPreview()
                } label: {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 44, height: 44)
                        .clipShape(thumbShape)
                        .overlay(
                            thumbShape.strokeBorder(
                                Color.primary.opacity(isThumbHovered ? 0.35 : 0.12),
                                lineWidth: 1
                            )
                        )
                        .scaleEffect(isThumbHovered ? 1.03 : 1.0)
                        .contentShape(thumbShape)
                }
                .buttonStyle(.plain)
                .onHover { isThumbHovered = $0 }
                .animation(.easeOut(duration: 0.14), value: isThumbHovered)
                .help("Open image in Preview")
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text("Synced Image")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    if let size = model.phoneClipboardImageSize {
                        Text("• \(size / 1024) KB")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                    }
                }
                if let dim = model.phoneClipboardImageDimensions {
                    Text("\(Int(dim.width)) × \(Int(dim.height))")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                ClipCardIconButton(
                    systemImage: saved ? "checkmark.seal.fill" : "arrow.down.circle",
                    tint: saved ? .green : .blue,
                    help: "Save image to Downloads",
                    action: saveTapped
                )

                ClipCardIconButton(
                    systemImage: copied ? "checkmark.seal.fill" : "doc.on.doc",
                    tint: copied ? .green : Color.primary.opacity(0.8),
                    help: "Copy image to clipboard",
                    action: copyTapped
                )
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(Color.primary.opacity(0.045)))
        .overlay(shape.strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.8))
    }

    private func saveTapped() {
        model.saveImageToDownloads()
        withAnimation(.snappy(duration: 0.25)) { saved = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.snappy(duration: 0.25)) { saved = false }
        }
    }

    private func copyTapped() {
        model.copySyncedImageToPasteboard()
        withAnimation(.snappy(duration: 0.25)) { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.snappy(duration: 0.25)) { copied = false }
        }
    }
}

private struct ClipCardIconButton: View {
    let systemImage: String
    let tint: Color
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 26, height: 26)
                .background(
                    tint.opacity(isHovered ? 0.2 : 0.12),
                    in: shape
                )
                .overlay(shape.strokeBorder(tint.opacity(isHovered ? 0.4 : 0.22), lineWidth: 1))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.14), value: isHovered)
        .help(help)
    }
}

private struct ClipEntryCard: View {
    let entry: ClipEntry
    let isTop: Bool
    let onCopy: () -> Void

    @State private var copied = false

    @ViewBuilder
    var body: some View {
        if isTop {
            cardBody
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .onTapGesture(perform: onCopy)
        } else {
            cardBody
        }
    }

    private var cardBody: some View {
        HStack(alignment: .top, spacing: 8) {
            if !isTop {
                Text("\(entry.index)")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .frame(width: 17, height: 17)
                    .background(Circle().fill(Color.primary.opacity(0.07)))
            }

            if linkURL != nil {
                VStack(alignment: .leading, spacing: 2) {
                    Text(linkTitle)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(entry.text)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text(entry.text)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
                    .padding(.top, isTop ? 1 : 0)
            }

            Spacer(minLength: 0)

            // Every card carries the same 26pt action slots: Safari for links,
            // copy for everything.
            HStack(spacing: 6) {
                if let url = linkURL {
                    ClipCardIconButton(
                        systemImage: "safari",
                        tint: .blue,
                        help: "Open link in Safari"
                    ) {
                        NSWorkspace.shared.open(url)
                    }
                }

                ClipCardIconButton(
                    systemImage: copied ? "checkmark.seal.fill" : "doc.on.doc",
                    tint: copied ? .green : Color.primary.opacity(0.8),
                    help: "Copy to clipboard",
                    action: copyTapped
                )
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
        .overlay(cardBorder)
        .shadow(
            color: isTop ? Color.white.opacity(0.28) : .clear,
            radius: isTop ? 12 : 0,
            y: isTop ? 3 : 0
        )
    }

    // MARK: Link cards

    /// History entries that are plain http(s) URLs render as link cards.
    private var linkURL: URL? { entry.text.singleLinkURL }

    /// Title parsed from the link: the humanised last path segment, else the site name.
    private var linkTitle: String {
        guard let url = linkURL else { return entry.text }
        let host = (url.host ?? "").replacingOccurrences(of: "www.", with: "")
        let site = host.split(separator: ".").first.map(String.init) ?? host

        let segments = url.path.split(separator: "/").map(String.init)
        if let slug = segments.last(where: { segment in
            let decoded = segment.removingPercentEncoding ?? segment
            return !decoded.isEmpty && !decoded.allSatisfy(\.isNumber)
        }) {
            let decoded = slug.removingPercentEncoding ?? slug
            let words = decoded
                .replacingOccurrences(of: "-", with: " ")
                .replacingOccurrences(of: "_", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if words.count > 1, words.count < 60 {
                return words.capitalized
            }
        }
        return site.capitalized
    }

    private func copyTapped() {
        onCopy()
        withAnimation(.snappy(duration: 0.25)) { copied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation(.snappy(duration: 0.25)) { copied = false }
        }
    }

    /// The newest entry floats above the rest: plain surface lifted by a soft white
    /// glow and drop shadow, no colour gradient.
    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(
                isTop
                    ? AnyShapeStyle(Color.white.opacity(0.10))
                    : AnyShapeStyle(Color.primary.opacity(0.045))
            )
    }

    private var cardBorder: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(
                isTop
                    ? AnyShapeStyle(Color.white.opacity(0.5))
                    : AnyShapeStyle(Color.primary.opacity(0.05)),
                lineWidth: isTop ? 1.2 : 0.8
            )
    }
}

/// Resolves the NSScrollView behind the history list so the pull gate can read
/// the real scroll position.
struct ScrollViewLocator: NSViewRepresentable {
    let onResolve: (NSScrollView?) -> Void

    final class Coordinator {
        var resolved: NSScrollView?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        let coordinator = context.coordinator
        DispatchQueue.main.async { resolve(view, coordinator: coordinator) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        DispatchQueue.main.async { resolve(nsView, coordinator: coordinator) }
    }

    /// Publishes only when the enclosing scroll view actually changes, so a
    /// body refresh can't bounce back through @State forever.
    private func resolve(_ view: NSView, coordinator: Coordinator) {
        let scroll = view.enclosingScrollView
        guard coordinator.resolved !== scroll else { return }
        coordinator.resolved = scroll
        onResolve(scroll)
    }
}

// MARK: - Swipe tracking

/// How far the two-finger pull has to travel before a refresh fires. Longer
/// than before so the gesture reads as deliberate rather than accidental.
let PullThreshold: CGFloat = 170

/// Holds the local scroll-event monitor and the gesture accumulator so it
/// survives SwiftUI view re-renders. Observable so the pull indicator can follow
/// the gesture live.
@Observable
final class SwipeRefreshGate {
    var monitor: Any?
    var accumulator: CGFloat = 0
    var lastEvent = Date.distantPast
    var lastFire = Date.distantPast
    var resetWork: DispatchWorkItem?
    /// True once the pull is far enough that releasing should refresh.
    var armed = false

    /// 0 at rest, 1 once the pull is far enough to refresh.
    var pullProgress: CGFloat {
        min(1, max(0, -accumulator / PullThreshold))
    }

    func reset() {
        resetWork?.cancel()
        resetWork = nil
        accumulator = 0
        armed = false
    }
}
