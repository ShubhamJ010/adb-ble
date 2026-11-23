import SwiftUI

/// Popover menu bar UI with tabbed layout: [ ⚡ ADB ]  [ 📋 Clipboard ]  [ ⚙ Settings ]
struct MenuBarView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            tabSelector
            Divider()
            tabContent
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text("ADB BLE").font(.headline)
                Text(model.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            HStack(spacing: 6) {
                if model.isGattConnected {
                    Image(systemName: "link")
                        .foregroundStyle(Color.green)
                        .help("Phone GATT Connected")
                }
                Image(systemName: model.bluetoothOK ? "bluetooth" : "bluetooth.slash")
                    .foregroundStyle(model.bluetoothOK ? Color.accentColor : .secondary)
            }
        }
    }

    private var statusColor: Color {
        if model.isProbing { return .orange }
        return model.endpoint == nil ? .secondary : .green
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
        case .clipboard:
            clipboardTab
        case .settings:
            settingsTab
        }
    }

    // MARK: - Tab 1: Device

    private var deviceTab: some View {
        VStack(spacing: 12) {
            // Device Card
            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(model.isAdbConnected ? Color.green.opacity(0.12) : Color.accentColor.opacity(0.12))
                        .frame(width: 48, height: 48)

                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 24))
                        .foregroundStyle(model.isAdbConnected ? Color.green : Color.accentColor)
                }
                .padding(.top, 2)

                // Device Name
                Text(model.deviceName ?? (model.endpoint != nil ? "Android Device" : (model.isProbing ? "Searching for phone…" : "No Device Discovered")))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                // Status Subtext
                Text(model.isAdbConnected ? "Wireless ADB Connected" : "Wireless Debugging")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Discovered Endpoint Badge
                if let endpoint = model.endpoint {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(model.isAdbConnected ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(endpoint.address)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                        if let rssi = model.rssi {
                            Text("· \(rssi) dBm")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.primary.opacity(0.05), in: Capsule())
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))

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
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Color.green, in: RoundedRectangle(cornerRadius: 7))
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
                        } else {
                            model.adbConnect()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 12))
                        Text("Connect ADB")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .keyboardShortcut("k", modifiers: .command)
                .transition(.scale.combined(with: .opacity))
            }

            if let error = model.errorText {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: model.isAdbConnected)
    }

    // MARK: - Tab 2: Clipboard

    private var clipboardTab: some View {
        VStack(alignment: .leading, spacing: 9) {
            // Latest Phone Clip Display
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Phone Clipboard").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if model.isClipOperating {
                        ProgressView()
                            .controlSize(.mini)
                    }
                }
                ScrollView {
                    Text(model.phoneClipboard.isEmpty ? "(Empty or not fetched yet)" : model.phoneClipboard)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(model.phoneClipboard.isEmpty ? .secondary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(5)
                }
                .frame(height: 48)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            }

            // Action Buttons: Pull & Push
            HStack(spacing: 8) {
                Button {
                    model.pullClipboard()
                } label: {
                    Label("Pull to Mac", systemImage: "arrow.down.doc.fill")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    model.pushClipboard()
                } label: {
                    Label("Push to Phone", systemImage: "arrow.up.doc.fill")
                        .frame(maxWidth: .infinity)
                }
            }
            .controlSize(.small)
            .disabled(!model.bluetoothOK || model.isClipOperating)

            // Live Sync Toggle
            Toggle(isOn: Binding(
                get: { model.isClipWatching },
                set: { _ in model.toggleClipWatch() }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Live Auto-Sync (2-Way)")
                        .font(.callout)
                    Text(model.isClipWatching ? "Active · \(model.clipSyncCount) synced" : "Background pasteboard bridge")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .disabled(!model.bluetoothOK)

            // History Section
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("History (Top 10)").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Refresh") { model.fetchClipboardHistory() }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .disabled(!model.bluetoothOK || model.isClipOperating)
                }

                if model.clipboardHistory.isEmpty {
                    Text("No history loaded. Click Refresh to query phone.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 8)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(zip(model.clipboardHistory.indices, model.clipboardHistory)), id: \.0) { index, item in
                                HStack {
                                    Text("\(index + 1). \(item)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Button("Copy") {
                                        model.copyHistoryItem(item)
                                    }
                                    .buttonStyle(.borderless)
                                    .font(.caption2)
                                }
                                .padding(.horizontal, 4)
                            }
                        }
                        .padding(4)
                    }
                    .frame(height: 64)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    // MARK: - Tab 3: Settings

    private var settingsTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Auto-connect when found", isOn: $model.autoConnect)
            HStack {
                Text("Probe Timeout")
                Spacer()
                Stepper(value: $model.timeout, in: 2...15, step: 1) {
                    Text("\(Int(model.timeout))s")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .fixedSize()
            }
            Toggle(
                "Launch at login",
                isOn: Binding(
                    get: { model.launchAtLogin },
                    set: { model.setLaunchAtLogin($0) }
                )
            )

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Bluetooth Radio")
                    Spacer()
                    Circle()
                        .fill(model.bluetoothOK ? Color.green : Color.orange)
                        .frame(width: 6, height: 6)
                    Text(model.bluetoothText)
                }
                HStack {
                    Text("GATT Connection")
                    Spacer()
                    Circle()
                        .fill(model.isGattConnected ? Color.green : Color.secondary)
                        .frame(width: 6, height: 6)
                    Text(model.isGattConnected ? "connected" : "idle")
                }
                if let lastSync = model.lastSync {
                    HStack {
                        Text("Last Sync")
                        Spacer()
                        Text(lastSync, format: .dateTime.hour().minute().second())
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .font(.callout)
        .toggleStyle(.switch)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Button("About") {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.orderFrontStandardAboutPanel(nil)
            }
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .keyboardShortcut("q", modifiers: .command)
        }
        .controlSize(.small)
    }
}
