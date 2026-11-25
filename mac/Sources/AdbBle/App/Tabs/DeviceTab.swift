import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Tab 1: Device

    var deviceTab: some View {
        VStack(spacing: 12) {
            // Live GATT telemetry: battery, sound profile, notifications.
            telemetryCard

            // Discovery strip: shown while neither GATT nor Enhanced ADB is linked.
            discoveryStrip

            // Enhanced ADB: capability-gated wireless ADB control & monitoring.
            enhancedAdbSection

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
                            Text("Launch Shizuku on phone to enable Enhanced ADB")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.7), value: model.isAdbConnected)
        .animation(.easeInOut(duration: 0.25), value: model.isGattConnected)
    }


    // MARK: - Enhanced ADB Section

    @ViewBuilder
    var enhancedAdbSection: some View {
        if model.isAdbConnected {
            HStack(spacing: 8) {
                Image(systemName: "bolt.horizontal.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.green)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Enhanced ADB")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(model.endpoint?.address ?? "Connected")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                if model.endpoint != nil {
                    Button {
                        model.copyAddress()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .buttonStyle(.plain)
                    .help("Copy ADB address")
                }

                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                        model.adbDisconnect()
                    }
                } label: {
                    Text("Disconnect")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(Color.green, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("Disconnect Enhanced ADB (keeps Bluetooth link alive)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.green.opacity(0.22)))
        } else if model.isAdbConnecting {
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.small)
                Text("Connecting Enhanced ADB…")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        } else if !model.isGattConnected {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                    model.toggleProbe()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: model.isProbing ? "xmark" : "dot.radiowaves.left.and.right")
                        .font(.system(size: 12, weight: .semibold))
                    Text(model.isProbing ? "Cancel Scan" : "Connect Phone")
                        .font(.system(size: 13, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(model.isProbing ? Color.orange : Color.blue, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("k", modifiers: .command)
        } else if model.enhancedAdbState.isSupported {
            HStack(spacing: 8) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.blue)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Enhanced ADB")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(model.enhancedAdbState.statusSummary)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) {
                        if model.endpoint?.hasAdb == true {
                            model.adbConnect()
                        } else {
                            model.enableAdb()
                        }
                    }
                } label: {
                    Text("Connect")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 26)
                        .background(Color.blue, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("k", modifiers: .command)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        } else {
            HStack(spacing: 8) {
                Image(systemName: "bolt.slash")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Enhanced ADB")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(model.enhancedAdbState.statusSummary)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Button {
                    model.ble.refreshEnhancedAdbState()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .help("Re-check Enhanced ADB availability")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
    }


    // MARK: - Discovery strip

    /// Shown only while nothing is connected: reports the scan result so the
    /// device-info space still says whether a phone answered the probe.
    @ViewBuilder
    var discoveryStrip: some View {
        if !model.isGattConnected && !model.isAdbConnected {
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


    var discoveryIcon: String {
        if model.isProbing { return "dot.radiowaves.left.and.right" }
        return model.endpoint == nil ? "iphone.slash" : "iphone.gen3"
    }


    var discoveryTint: Color {
        if model.isProbing { return .orange }
        return model.endpoint == nil ? .secondary : .green
    }


    var discoveryTitle: String {
        if model.isProbing { return "Scanning for phone…" }
        if model.endpoint != nil { return model.deviceName ?? "Device found" }
        return "No device found"
    }


    var discoverySubtitle: String {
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
    var telemetryCard: some View {
        if model.isGattConnected {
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
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Connect via Bluetooth to view battery, sound profile, and notifications")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(Color.primary.opacity(0.02), in: RoundedRectangle(cornerRadius: 8))
        }
    }


    var batteryTextTint: Color {
        guard let pct = model.batteryPct else { return .secondary }
        if model.isCharging { return .green }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .primary
    }


    var batteryStatusTint: Color {
        if model.isCharging { return .green }
        guard let pct = model.batteryPct else { return .secondary }
        if pct <= 10 { return .red }
        if pct <= 20 { return .orange }
        return .secondary
    }


    var batteryIcon: String {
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
    var soundProfileSymbol: some View {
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


    var soundProfileIcon: String {
        switch model.ringerMode {
        case .normal:  return "speaker.wave.2.fill"
        case .vibrate: return "iphone.radiowaves.left.and.right"
        case .silent:  return "speaker.slash.fill"
        case .none:    return "speaker.wave.2"
        }
    }


    var soundProfileLabel: String {
        switch model.ringerMode {
        case .normal:  return "Ring"
        case .vibrate: return "Vibrate"
        case .silent:  return "Silent"
        case .none:    return "Sound"
        }
    }


    var soundProfileTint: Color {
        switch model.ringerMode {
        case .normal:  return .green
        case .vibrate: return .indigo
        case .silent:  return .orange
        case .none:    return .secondary
        }
    }


    /// Rectangular, code-styled notification counter.
    var notificationCountBox: some View {
        HStack(spacing: 7) {
            Image(systemName: model.notificationCount > 0 ? "bell.badge.fill" : "bell")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(model.notificationCount > 0 ? Color.orange : Color.secondary)

            Text(model.isGattConnected ? "\(model.notificationCount)" : "—")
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
    var clearNotificationsButton: some View {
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
        .disabled(!model.isGattConnected || model.isClearingNotifications)
        .opacity(model.isGattConnected ? 1 : 0.45)
        .help("Clear all notifications on the phone")
    }
}
