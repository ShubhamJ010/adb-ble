import AppKit
import Observation
import SwiftUI

/// The four compact header controls: Settings, ADB, GATT/phone connection, and Quit.
struct HeaderStatusControls: View {
    @Bindable var model: AppModel
    @State private var showGattInfo = false
    @State private var showQuitConfirmation = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let settingsTint = Color(red: 0.76, green: 0.78, blue: 0.82)

    var body: some View {
        GlassGroup(spacing: 7) {
            HStack(spacing: 7) {
                settingsControl
                AdbButton(model: model)
                gattControl
                quitControl
            }
        }
    }

    private var settingsControl: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            model.isSettingsPresented.toggle()
        } label: {
            Image(systemName: "gearshape.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(settingsTint)
                .frame(width: 26, height: 26)
                .contentShape(shape)
                .liquidGlass(tint: settingsTint, tintOpacity: 0.30, interactive: true, in: shape)
        }
        .buttonStyle(.plain)
        .help("Settings")
        .accessibilityLabel("Settings")
        .popover(isPresented: $model.isSettingsPresented, arrowEdge: .bottom) {
            SettingsView(model: model)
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
            GattInfoPopover(model: model)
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
