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
            diagnosticsBlock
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
        case .adb:
            adbTab
        case .clipboard:
            clipboardTab
        case .settings:
            settingsTab
        }
    }

    // MARK: - Tab 1: ADB

    private var adbTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Connect Button
            Button {
                model.toggleProbe()
            } label: {
                Label(
                    model.isProbing ? "Cancel" : "Connect Phone",
                    systemImage: model.isProbing ? "xmark" : "bolt.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut("k", modifiers: .command)

            // Probe Progress
            if let started = model.probeStarted {
                TimelineView(.periodic(from: started, by: 0.2)) { context in
                    let elapsed = min(context.date.timeIntervalSince(started), model.timeout)
                    VStack(alignment: .leading, spacing: 3) {
                        ProgressView(value: elapsed, total: model.timeout)
                        Text("probing… \(elapsed, specifier: "%.1f")s of \(Int(model.timeout))s")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let error = model.errorText {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Endpoint details
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Endpoint").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Text(model.endpoint?.address ?? "—")
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                HStack(spacing: 5) {
                    Button("Copy") { model.copyAddress() }
                    Button("IP") { model.copyIP() }
                    Button("Port") { model.copyPort() }
                    Spacer()
                    if let rssi = model.rssi {
                        Text("\(rssi) dBm")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .controlSize(.small)
                .disabled(model.endpoint == nil)
            }

            // ADB Connect / Disconnect Actions
            HStack(spacing: 8) {
                Button {
                    model.adbConnect()
                } label: {
                    Label("adb connect", systemImage: "cable.connector")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    model.adbDisconnect()
                } label: {
                    Label("Disconnect", systemImage: "cable.connector.slash")
                        .frame(maxWidth: .infinity)
                }
            }
            .controlSize(.small)
            .disabled(model.endpoint == nil)
        }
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

    // MARK: - Common Diagnostics & Log

    private var diagnosticsBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Log").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Clear") { model.clearLog() }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .disabled(model.logs.isEmpty)
            }
            logList
        }
    }

    private var logList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(model.logs.reversed()) { entry in
                    HStack(alignment: .top, spacing: 6) {
                        Text(entry.timeText)
                            .foregroundStyle(.secondary)
                        Text(entry.text)
                    }
                    .font(.system(size: 9.5, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(5)
        }
        .frame(height: 52)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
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
