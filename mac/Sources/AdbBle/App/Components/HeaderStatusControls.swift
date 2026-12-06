import AppKit
import Observation
import SwiftUI

/// The three compact header controls: ADB, GATT/phone connection, and Quit.
struct HeaderStatusControls: View {
    @Bindable var model: AppModel
    @State private var showGattInfo = false
    @State private var showQuitConfirmation = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GlassGroup(spacing: 7) {
            HStack(spacing: 7) {
                AdbButton(model: model)
                gattControl
                quitControl
            }
        }
    }

    private var gattIcon: String {
        if model.isGattConnected { return "checkmark.circle.fill" }
        if !model.bluetoothOK { return "bluetooth.slash" }
        if model.isSmartAutoSync { return "antenna.radiowaves.left.and.right.slash" }
        return "antenna.radiowaves.left.and.right"
    }

    private var gattIconOpacity: Double {
        (!model.isGattConnected && model.bluetoothOK && !model.isSmartAutoSync) ? 0.55 : 1.0
    }

    @ViewBuilder
    private var gattControl: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        Button {
            showGattInfo.toggle()
        } label: {
            Image(systemName: gattIcon)
                .opacity(gattIconOpacity)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(gattIconColor)
                .symbolReplaceTransition()
                .frame(width: 26, height: 26)
                .contentShape(shape)
                .liquidGlass(tint: gattIconColor, tintOpacity: 0.32, interactive: true, in: shape)
                .animation(
                    reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.70),
                    value: gattIcon
                )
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
                let popoverIcon = model.isGattConnected
                    ? "antenna.radiowaves.left.and.right"
                    : "antenna.radiowaves.left.and.right.slash"
                LiquidGlassCircleSymbolBadge(
                    systemImage: popoverIcon,
                    tint: gattIconColor,
                    size: 34,
                    symbolSize: 14,
                    tintOpacity: model.isGattConnected ? 0.28 : 0.18,
                    trigger: popoverIcon
                )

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

            phoneAppSection
        }
        .padding(12)
        .frame(width: 244)
    }

    @ViewBuilder
    private var phoneAppSection: some View {
        if model.isGattConnected || model.phoneAppVersionCode != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Text("Android app")
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if let name = model.phoneAppVersionName, let code = model.phoneAppVersionCode {
                        Text("\(name) (\(code))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                            .help(model.phoneAppBuild.map { "Build \($0)" } ?? "Android app version")
                    } else {
                        Text("—")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Divider().opacity(0.35)

                HStack(spacing: 8) {
                    phoneAppStatusLine

                    if !model.phoneUpdateState.isBusy {
                        if model.isPhoneUpdateAvailable {
                            Button("Update") {
                                Task { await model.updatePhoneApp() }
                            }
                            .font(.system(size: 10, weight: .semibold))
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .fixedSize()
                            .disabled(model.isOnDemandAdbBusy || !model.isGattConnected)
                            .help("Install Android app version \(SetupConfig.bundledAppVersionName) from this Mac")
                        } else if model.phoneAppVersionCode != nil {
                            Button("Reinstall") {
                                Task { await model.updatePhoneApp() }
                            }
                            .font(.system(size: 10, weight: .medium))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .fixedSize()
                            .disabled(model.isOnDemandAdbBusy || !model.isGattConnected)
                            .help("Push bundled Android app \(SetupConfig.bundledAppVersionName) over On-Demand ADB")
                        }
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07))
            )
        }
    }

    private var phoneAppStatusLine: some View {
        HStack(spacing: 6) {
            if model.phoneUpdateState.isBusy {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
                Text(model.phoneUpdateState.message ?? "Updating…")
                    .foregroundStyle(.secondary)
            } else if case .failed(let message) = model.phoneUpdateState {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if model.missingPhonePermissions.isEmpty {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("All access granted")
                    .foregroundStyle(.secondary)
            } else {
                if model.phonePermissions["shizuku"] == false {
                    HelpTooltip(
                        tooltip: ShizukuHelpContent.availability,
                        title: "Shizuku unavailable",
                        tint: .red
                    )
                    Text("Shizuku missing")
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if !otherMissingPhonePermissions.isEmpty {
                        Text("Missing: \(otherMissingPhonePermissions.joined(separator: ", "))")
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                } else {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text("Missing: \(model.missingPhonePermissions.joined(separator: ", "))")
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 9.5))
    }

    private var otherMissingPhonePermissions: [String] {
        model.missingPhonePermissions.filter { $0 != "Shizuku" }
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
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            showQuitConfirmation.toggle()
        } label: {
            Image(systemName: "power")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.red)
                .frame(width: 26, height: 26)
                .contentShape(shape)
                .liquidGlass(tint: .red, tintOpacity: 0.32, interactive: true, in: shape)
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
                LiquidGlassCircleSymbolBadge(
                    systemImage: "power",
                    tint: .red,
                    size: 34,
                    symbolSize: 14,
                    symbolWeight: .bold,
                    tintOpacity: 0.24,
                    trigger: true
                )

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
