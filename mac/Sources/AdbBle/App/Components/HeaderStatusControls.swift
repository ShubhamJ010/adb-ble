import AppKit
import Observation
import SwiftUI

/// The three compact header controls: ADB, GATT/phone connection, and Quit.
struct HeaderStatusControls: View {
    @Bindable var model: AppModel
    @State private var showGattInfo = false
    @State private var showQuitConfirmation = false

    var body: some View {
        HStack(spacing: 7) {
            AdbButton(model: model)
            gattControl
            quitControl
        }
    }

    @ViewBuilder
    private var gattControl: some View {
        Button {
            showGattInfo.toggle()
        } label: {
            ZStack {
                if model.isGattConnected {
                    Image(systemName: "checkmark.circle.fill")
                } else if !model.bluetoothOK {
                    Image(systemName: "bluetooth.slash")
                } else if model.isSmartAutoSync {
                    Image(systemName: "antenna.radiowaves.left.and.right.slash")
                } else {
                    Image(systemName: "antenna.radiowaves.left.and.right")
                        .opacity(0.55)
                }
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(gattIconColor)
            .frame(width: 26, height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(gattIconColor.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(gattIconColor.opacity(0.24))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(gattHelpText)
        .popover(isPresented: $showGattInfo, arrowEdge: .bottom) {
            gattPopover
        }
    }

    /// Blue marks the GATT control whenever the radio is usable; red blocks it.
    private var gattIconColor: Color {
        if !model.bluetoothOK { return .red }
        return .blue
    }

    private var gattHelpText: String {
        if !model.bluetoothOK { return "Mac Bluetooth is off" }
        if model.isGattConnected { return "Phone Bluetooth connected" }
        if model.isSmartAutoSync { return "Phone Bluetooth disconnected" }
        return "Phone Bluetooth"
    }

    private var gattPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(gattIconColor.opacity(model.isGattConnected ? 0.16 : 0.10))
                    Image(systemName: model.isGattConnected
                          ? "antenna.radiowaves.left.and.right"
                          : "antenna.radiowaves.left.and.right.slash")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(gattIconColor)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Phone Bluetooth")
                        .font(.system(size: 13, weight: .bold))
                    Text(model.isGattConnected ? "GATT link connected" : gattStatusText)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 7) {
                gattInfoRow(
                    label: "Device",
                    value: model.deviceName ?? "Unknown phone",
                    valueColor: model.isGattConnected ? .primary : .secondary
                )
                gattInfoRow(
                    label: "Link",
                    value: model.isGattConnected ? "Connected" : "Disconnected",
                    valueColor: model.isGattConnected ? .green : .secondary
                )
                if let battery = model.batteryPct {
                    gattInfoRow(
                        label: "Battery",
                        value: "\(battery)%\(model.isCharging ? " · Charging" : "")",
                        valueColor: battery <= 10 ? .red : (battery <= 20 ? .orange : .primary)
                    )
                }
                gattInfoRow(
                    label: "Radio",
                    value: model.bluetoothText,
                    valueColor: model.bluetoothOK ? .green : .red
                )
                HStack {
                    Text("Last Sync")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    if let lastSync = model.lastSync {
                        Text(lastSync, format: .dateTime.hour().minute().second())
                            .font(.system(size: 11, weight: .semibold))
                            .monospacedDigit()
                    } else {
                        Text("Never")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(10)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07))
            )
        }
        .padding(12)
        .frame(width: 220)
    }

    private var gattStatusText: String {
        if !model.bluetoothOK { return "Bluetooth is off" }
        if model.isProbing { return "Scanning…" }
        if model.smartLinkPhase == .reconnecting { return "Reconnecting…" }
        return "Waiting for phone"
    }

    private func gattInfoRow(label: String, value: String, valueColor: Color) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(valueColor)
                .lineLimit(1)
        }
    }

    private var quitControl: some View {
        Button {
            showQuitConfirmation.toggle()
        } label: {
            Image(systemName: "power")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.red)
                .frame(width: 26, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.red.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.red.opacity(0.24))
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("q", modifiers: .command)
        .help("Quit")
        .popover(isPresented: $showQuitConfirmation, arrowEdge: .bottom) {
            quitPopover
        }
    }

    private var quitPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(Color.red.opacity(0.12))
                    Image(systemName: "power")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.red)
                }
                .frame(width: 34, height: 34)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Quit ADB BLE?")
                        .font(.system(size: 13, weight: .bold))
                    Text("The app and active links will stop.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Button("Cancel") {
                    showQuitConfirmation = false
                }
                .buttonStyle(FlowActionButtonStyle(tint: .secondary, isLarge: true))
                .frame(maxWidth: .infinity)
                .keyboardShortcut(.cancelAction)

                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(FlowActionButtonStyle(tint: .red, isLarge: true))
                .frame(maxWidth: .infinity)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(12)
        .frame(width: 220)
    }
}
