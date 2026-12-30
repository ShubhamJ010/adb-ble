import AppKit
import Observation
import SwiftUI

/// Paired phones list used by the GATT popover Switch button and the menu bar
/// right-click switcher.
struct DeviceSwitcherView: View {
    let model: AppModel
    var showsHeader = true
    let onSelect: (SetupDeviceRecord) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showsHeader {
                HStack(spacing: 6) {
                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.blue)
                    Text("Switch phone")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 4)
                    Text(pairedCountLabel)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }

            if model.setup.registry.isEmpty {
                Text("No paired phones yet. Set up a phone first.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
            } else {
                VStack(spacing: 5) {
                    ForEach(model.setup.registry) { record in
                        DeviceSwitcherRow(
                            record: record,
                            isCurrent: model.deviceSwitch.isCurrentPhone(record),
                            isSwitching: model.deviceSwitch.switchingIdentity == record.identity,
                            onSelect: { onSelect(record) }
                        )
                    }
                }
            }

            if let notice = model.deviceSwitch.notice {
                Text(notice)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var pairedCountLabel: String {
        let count = model.setup.registry.count
        return count == 1 ? "1 paired" : "\(count) paired"
    }
}

private struct DeviceSwitcherRow: View {
    let record: SetupDeviceRecord
    let isCurrent: Bool
    let isSwitching: Bool
    let onSelect: () -> Void
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let fillOpacity: Double = isCurrent ? (isHovered ? 0.11 : 0.075) : (isHovered ? 0.085 : 0.045)
        let strokeColor = isCurrent
            ? Color.green.opacity(isHovered ? 0.40 : 0.28)
            : Color.primary.opacity(isHovered ? 0.14 : 0.07)

        Button(action: onSelect) {
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill((isCurrent ? Color.green : Color.blue).opacity(0.14))
                        .frame(width: 26, height: 26)
                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isCurrent ? .green : .blue)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(record.name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let subtitle = rowSubtitle {
                        Text(subtitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(isCurrent ? .green : .secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 6)

                if isSwitching {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 14, height: 14)
                } else if isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.green)
                        .accessibilityLabel("Connected")
                } else {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(shape.fill(Color.primary.opacity(fillOpacity)))
            .overlay(shape.strokeBorder(strokeColor, lineWidth: 0.7))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(isSwitching)
        .onHover { isHovered = $0 }
        .help(isCurrent ? "\(record.name) is connected" : "Switch to \(record.name)")
        .accessibilityLabel("\(record.name), \(isCurrent ? "connected" : (rowSubtitle ?? "paired"))")
    }

    private var rowSubtitle: String? {
        if isSwitching { return "Connecting…" }
        if isCurrent { return "Connected" }
        let trimmedModel = record.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedModel.isEmpty,
              trimmedModel.caseInsensitiveCompare(record.name) != .orderedSame else {
            return nil
        }
        return trimmedModel
    }
}

/// Right-click menu bar popover wrapper. NSPopover supplies native vibrancy.
struct DeviceSwitcherPanel: View {
    let model: AppModel
    let onSelect: (SetupDeviceRecord) -> Void

    var body: some View {
        DeviceSwitcherView(model: model, showsHeader: true, onSelect: onSelect)
            .padding(12)
            .frame(width: 268)
    }
}

/// GATT/phone status popover. The Switch button expands the paired phones list.
struct GattInfoPopover: View {
    let model: AppModel
    @State private var showDeviceSwitcher: Bool
    @State private var isSwitchHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, startsWithSwitcher: Bool = false) {
        self.model = model
        _showDeviceSwitcher = State(initialValue: startsWithSwitcher)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            infoCard
            switchButton

            if showDeviceSwitcher {
                DeviceSwitcherView(model: model, showsHeader: false) { record in
                    select(record)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else if let notice = model.deviceSwitch.notice {
                Text(notice)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            phoneAppSection
        }
        .padding(12)
        .frame(width: 244)
        .animation(
            reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86),
            value: showDeviceSwitcher
        )
    }

    private var gattIconColor: Color {
        model.link.bluetoothOK ? .blue : .red
    }

    private var header: some View {
        HStack(spacing: 9) {
            let popoverIcon = model.link.isGattConnected
                ? "antenna.radiowaves.left.and.right"
                : "antenna.radiowaves.left.and.right.slash"
            LiquidGlassCircleSymbolBadge(
                systemImage: popoverIcon,
                tint: gattIconColor,
                size: 34,
                symbolSize: 14,
                tintOpacity: model.link.isGattConnected ? 0.28 : 0.18,
                trigger: popoverIcon
            )

            VStack(alignment: .leading, spacing: 2) {
                Text("Phone Bluetooth")
                    .font(.system(size: 13, weight: .bold))
                Text(statusText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
    }

    private var statusText: String {
        if let target = model.deviceSwitch.switchingRecord {
            return "Switching to \(target.name)…"
        }
        if model.link.isGattConnected { return "GATT link connected" }
        if !model.link.bluetoothOK { return "Bluetooth is off" }
        if model.link.isProbing { return "Scanning…" }
        if model.link.smartLinkPhase == .reconnecting { return "Reconnecting…" }
        return "Waiting for phone"
    }

    private var infoCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            infoRow(
                label: "Device",
                value: model.deviceSwitch.reconnectTargetName ?? "Unknown phone",
                valueColor: model.link.isGattConnected ? .primary : .secondary
            )
            HStack {
                Text("Last Sync")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if let lastSync = model.device.lastSync {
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

    private var switchButton: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Button {
            showDeviceSwitcher.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.blue)
                Text("Switch phone")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 6)
                Text(switchSummary)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: showDeviceSwitcher ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Color.primary.opacity(isSwitchHovered ? 0.085 : 0.045), in: shape)
            .overlay(
                shape.strokeBorder(Color.primary.opacity(isSwitchHovered ? 0.14 : 0.07))
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isSwitchHovered = $0 }
        .help("Switch to another phone paired with this Mac")
        .accessibilityLabel("Switch phone")
        .accessibilityValue(switchSummary)
    }

    private var switchSummary: String {
        if model.deviceSwitch.switchingRecord != nil { return "Looking…" }
        let count = model.setup.registry.count
        if count == 0 { return "No paired phones" }
        return count == 1 ? "1 paired" : "\(count) paired"
    }

    private func select(_ record: SetupDeviceRecord) {
        if !model.deviceSwitch.isCurrentPhone(record) {
            model.deviceSwitch.switchToDevice(record)
        }
        withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.86)) {
            showDeviceSwitcher = false
        }
    }

    @ViewBuilder
    private var phoneAppSection: some View {
        if model.link.isGattConnected || model.device.phoneAppVersionCode != nil {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)

                    Text("Android app")
                        .font(.system(size: 10.5, weight: .semibold))
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    if let name = model.device.phoneAppVersionName, let code = model.device.phoneAppVersionCode {
                        Text("\(name) (\(code))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                            .help(model.device.phoneAppBuild.map { "Build \($0)" } ?? "Android app version")
                    } else {
                        Text("—")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }

                Divider().opacity(0.35)

                HStack(spacing: 8) {
                    phoneAppStatusLine

                    if !model.onDemand.phoneUpdateState.isBusy {
                        if model.onDemand.isPhoneUpdateAvailable {
                            Button("Update") {
                                Task { await model.onDemand.updatePhoneApp() }
                            }
                            .font(.system(size: 10, weight: .semibold))
                            .buttonStyle(.borderedProminent)
                            .controlSize(.mini)
                            .fixedSize()
                            .disabled(model.onDemand.isOnDemandAdbBusy || !model.link.isGattConnected)
                            .help("Install Android app version \(SetupConfig.bundledAppVersionName) from this Mac")
                        } else if model.device.phoneAppVersionCode != nil {
                            Button("Reinstall") {
                                Task { await model.onDemand.updatePhoneApp() }
                            }
                            .font(.system(size: 10, weight: .medium))
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            .fixedSize()
                            .disabled(model.onDemand.isOnDemandAdbBusy || !model.link.isGattConnected)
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
            if model.onDemand.phoneUpdateState.isBusy {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.7)
                Text(model.onDemand.phoneUpdateState.message ?? "Updating…")
                    .foregroundStyle(.secondary)
            } else if case .failed(let message) = model.onDemand.phoneUpdateState {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            } else if model.onDemand.missingPhonePermissions.isEmpty {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("All access granted")
                    .foregroundStyle(.secondary)
            } else {
                if model.device.phonePermissions["shizuku"] == false {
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
                    Text("Missing: \(model.onDemand.missingPhonePermissions.joined(separator: ", "))")
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 9.5))
    }

    private var otherMissingPhonePermissions: [String] {
        model.onDemand.missingPhonePermissions.filter { $0 != "Shizuku" }
    }

    private func infoRow(label: String, value: String, valueColor: Color) -> some View {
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
}
