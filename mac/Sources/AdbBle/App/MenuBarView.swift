import SwiftUI

/// The entire UI: one menu bar panel with every option visible at once.
struct MenuBarView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            connectBlock
            Divider()
            endpointBlock
            Divider()
            adbActions
            Divider()
            settingsBlock
            Divider()
            diagnosticsBlock
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 330)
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
            Image(systemName: model.bluetoothOK ? "bluetooth" : "bluetooth.slash")
                .foregroundStyle(model.bluetoothOK ? Color.accentColor : .secondary)
        }
    }

    private var statusColor: Color {
        if model.isProbing { return .orange }
        return model.endpoint == nil ? .secondary : .green
    }

    // MARK: - Connect

    private var connectBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                model.toggleProbe()
            } label: {
                Label(
                    model.isProbing ? "Cancel" : "Connect phone",
                    systemImage: model.isProbing ? "xmark" : "bolt.fill"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut("k", modifiers: .command)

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
        }
    }

    // MARK: - Endpoint

    private var endpointBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Endpoint").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text(model.endpoint?.address ?? "—")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
            }
            HStack(spacing: 6) {
                Button("Copy address") { model.copyAddress() }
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
    }

    // MARK: - ADB actions

    private var adbActions: some View {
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

    // MARK: - Settings

    private var settingsBlock: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle("Auto-connect when found", isOn: $model.autoConnect)
            HStack {
                Text("Timeout")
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
        }
        .font(.callout)
        .toggleStyle(.switch)
    }

    // MARK: - Diagnostics

    private var diagnosticsBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("Bluetooth")
                Spacer()
                Circle()
                    .fill(model.bluetoothOK ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text(model.bluetoothText)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if let lastSync = model.lastSync {
                HStack {
                    Text("Last sync")
                    Spacer()
                    Text(lastSync, format: .dateTime.hour().minute().second())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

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
                    .font(.system(size: 10, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(6)
        }
        .frame(height: 78)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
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
