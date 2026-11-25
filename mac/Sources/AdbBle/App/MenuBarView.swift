import AppKit
import Observation
import SwiftUI

/// Popover menu bar UI with tabbed layout: [ ⚡ ADB ]  [ 📋 Clipboard ]  [ ⚙ Settings ]
struct MenuBarView: View {
    @Bindable var model: AppModel
    @State var swipe = SwipeRefreshGate()
    @State var isOverHistory = false
    @State var historyScroll: NSScrollView?
    @State var isOverAlertsHistory = false
    @State var alertsHistoryScroll: NSScrollView?
    /// One-shot highlight on the auto-sync lane when a clip arrives.
    @State var syncFlash = false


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
    var showsStatusBanner: Bool {
        !model.bluetoothOK || (model.isSmartAutoSync && !model.isGattConnected)
    }

    @ViewBuilder
    var statusBanner: some View {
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

    var header: some View {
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
                AdbButton(model: model)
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
    var gattConnectedIcon: some View {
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
    var quitButton: some View {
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

    var tabSelector: some View {
        Picker("Mode", selection: $model.selectedTab) {
            ForEach(AppTab.allCases) { tab in
                Label(tab.rawValue, systemImage: tab.icon).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    @ViewBuilder
    var tabContent: some View {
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
}
