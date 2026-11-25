import SwiftUI

/// Compact 26x26 header button for ADB status & info popover.
struct AdbButton: View {
    @Bindable var model: AppModel
    @State private var showInfo = false

    private var iconColor: Color {
        if model.isAdbConnected { return .green }
        if model.adbState.isSupported { return .accentColor }
        return .secondary.opacity(0.65)
    }

    private var helpText: String {
        if model.isAdbConnected, let ep = model.endpoint, ep.hasAdb {
            return "ADB connected · \(ep.address)"
        }
        return "ADB · \(model.adbState.statusSummary)"
    }

    var body: some View {
        Button {
            showInfo.toggle()
        } label: {
            Group {
                if model.isAdbConnecting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    AdbIconShape()
                        .fill(iconColor, style: FillStyle(eoFill: true))
                        .frame(width: 16, height: 16)
                }
            }
            .frame(width: 26, height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(helpText)
        .popover(isPresented: $showInfo, arrowEdge: .bottom) {
            infoPopover
        }
    }

    private var infoPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("ADB")
                    .font(.system(size: 13, weight: .bold))
                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 7) {
                infoRow(label: "Address", value: model.endpoint?.ip ?? "—")
                infoRow(label: "Transport", value: transportText)
                infoRow(label: "State", value: stateText, valueColor: model.isAdbConnected ? .green : .primary)
            }

            Divider().opacity(0.4)

            actionRow
        }
        .padding(12)
        .frame(width: 220)
    }

    private var subtitleText: String {
        if model.isAdbConnected {
            return "Connected over the wireless network."
        }
        return model.adbState.statusSummary
    }

    private var transportText: String {
        guard let ep = model.endpoint else { return "—" }
        return ep.hasAdb ? ep.address : ep.ip
    }

    private var stateText: String {
        if model.isAdbConnected { return "Device connected" }
        if model.isAdbConnecting { return "Connecting…" }
        if case .active = model.adbState { return "Listening" }
        if case .ready = model.adbState { return "Ready" }
        return "Disconnected"
    }

    private func infoRow(label: String, value: String, valueColor: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var actionRow: some View {
        if model.isAdbConnected {
            HStack(spacing: 6) {
                if model.endpoint?.hasAdb == true {
                    Button("Copy") {
                        model.copyAddress()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer(minLength: 0)
                Button("Disconnect") {
                    model.adbDisconnect()
                    showInfo = false
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .controlSize(.small)
            }
        } else if model.isAdbConnecting {
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Connecting…")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        } else if model.isGattConnected && model.adbState.isSupported {
            HStack {
                Spacer(minLength: 0)
                Button("Connect") {
                    if model.endpoint?.hasAdb == true {
                        model.adbConnect()
                    } else {
                        model.enableAdb()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        } else if model.isGattConnected {
            HStack {
                Spacer(minLength: 0)
                Button("Refresh") {
                    model.refreshAdb()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } else {
            HStack {
                Spacer(minLength: 0)
                Button(model.isProbing ? "Cancel Scan" : "Scan Phone") {
                    model.toggleProbe()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
    }
}
