import AppKit
import Observation
import SwiftUI

extension MenuBarView {
    var deviceClipboardCard: some View {
        DeviceClipboardCard(model: model, onShowHistory: onClipboardHistory)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: DeviceClipTopKey.self,
                        value: proxy.frame(in: .named("deviceShade")).minY
                    )
                }
            )
    }


    // MARK: - Device telemetry

    /// Big battery readout on the left, mirror tile on the right,
    /// then a notification count with stream and clear controls beside it.
    @ViewBuilder
    var telemetryCard: some View {
        if model.isGattConnected {
            GlassGroup(spacing: 10) {
                VStack(spacing: 16) {
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            BatteryReadoutLabel(
                                pctText: model.batteryPct.map(String.init) ?? "—",
                                tint: batteryTextTint
                            )
                            .animation(.snappy(duration: 0.3), value: model.batteryPct)
                            .opacity(batteryFlightState.isFlightHidden ? 0 : 1)
                            .background(
                                GeometryReader { proxy in
                                    Color.clear.preference(
                                        key: BatteryReadoutRectKey.self,
                                        value: proxy.frame(in: .named("menuRoot"))
                                    )
                                }
                            )
                            .onPreferenceChange(BatteryReadoutRectKey.self) { rect in
                                guard rect.width > 1, rect.height > 1 else { return }
                                batteryFlightState.targetRectInRoot = rect
                            }

                            HStack(spacing: 3) {
                                Image(systemName: batteryStatusLine.leaderSymbol(fallback: batteryIcon))
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundStyle(batteryStatusTint.opacity(0.75))
                                    .symbolReplaceTransition()
                                    .animation(
                                        reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.72),
                                        value: batteryStatusLine
                                    )
                                Group {
                                    if let charge = batteryStatusLine.chargeText {
                                        Text(charge)
                                            .foregroundStyle(batteryStatusTint.opacity(0.78))
                                        if let state = batteryStatusLine.stateText {
                                            Text("\u{00B7}")
                                                .foregroundStyle(Color.secondary.opacity(0.6))
                                            Text(state)
                                                .foregroundStyle(Color.secondary.opacity(0.78))
                                        }
                                    } else if let state = batteryStatusLine.stateText {
                                        Text(state)
                                            .foregroundStyle(batteryStatusTint.opacity(0.78))
                                    } else {
                                        Text("On battery")
                                            .foregroundStyle(batteryStatusTint.opacity(0.78))
                                    }
                                }
                                .monospacedDigit()
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .contentTransition(.interpolate)
                                .animation(
                                    reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.78),
                                    value: batteryStatusLine
                                )
                            }
                            .font(.system(size: 10.5, weight: .regular))
                            .help(batteryHelpText)
                            .accessibilityLabel(batteryHelpText)
                        }

                        Spacer(minLength: 0)

                        HStack(alignment: .center, spacing: 10) {
                            MirrorAppPickerButton(
                                pinnedPackage: model.mirrorTargetPackage,
                                pinnedLabel: model.mirrorTargetLabel,
                                mirroredApps: model.topMirroredApps(),
                                showTopApps: model.isMirrorTopAppsEnabled,
                                iconEpoch: model.iconCacheEpoch,
                                isEnabled: model.isAdbConnected,
                                theme: model.phoneTheme,
                                onOpen: { model.refreshTopApps() },
                                onPick: { package in
                                    onMirror?(package)
                                },
                                onTogglePin: { package in
                                    model.togglePinMirrorApp(package)
                                }
                            )
                            ScrcpyLaunchTile(
                                isEnabled: model.isAdbConnected,
                                isLoading: model.isMirrorLaunching,
                                isAudioOnlyActive: model.isAudioOnlyActive,
                                theme: model.phoneTheme,
                                errorText: model.mirrorErrorText,
                                isPocketAlways: model.isMirrorPocketAlwaysEnabled,
                                isPocketVisible: model.isMirrorPocketed || model.isMirrorLive || model.isMirrorLaunching,
                                onAudioOnly: onAudioOnly
                            ) {
                                onMirror?(nil)
                            }
                        }
                        .fixedSize()
                    }

                    notificationRow
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 16)
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .onAppear {
                model.refreshTopApps()
            }
            .animation(
                reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.78),
                value: model.notificationCount > 0
            )
            .animation(
                reduceMotion ? nil : .spring(response: 0.44, dampingFraction: 0.78),
                value: notifApps.map(\.hash)
            )
        } else {
            linkStateCard
        }
    }


    // MARK: - Link state

    /// Compact trying/error state while Bluetooth is not linked. Clearly names
    /// the phone being retried without surfacing ADB or clipboard internals.
    @ViewBuilder
    var linkStateCard: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 11) {
                LiquidGlassCircleSymbolBadge(
                    systemImage: linkIcon,
                    tint: linkTint,
                    size: 38,
                    symbolSize: 15,
                    tintOpacity: 0.26,
                    isPulsing: linkIsTrying,
                    trigger: linkIcon
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(linkTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(linkDetail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            if linkIsTrying || !model.bluetoothOK || linkActionTitle != nil {
                GlassGroup(spacing: 8) {
                    HStack(spacing: 8) {
                        linkStatusIndicator

                        Spacer(minLength: 4)

                        if !model.bluetoothOK {
                            Button {
                                openBluetoothSettings()
                            } label: {
                                linkButtonLabel("Settings", systemImage: "gearshape")
                            }
                            .buttonStyle(LinkActionButtonStyle(prominent: false))
                            .help("Open Bluetooth settings")
                        }
                        if let title = linkActionTitle {
                            Button {
                                runLinkAction()
                            } label: {
                                linkButtonLabel(title, systemImage: linkActionIcon)
                            }
                            .buttonStyle(LinkActionButtonStyle(prominent: !model.isProbing))
                            .help(title)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: shape)
        .overlay(
            shape.strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    @ViewBuilder
    var linkStatusIndicator: some View {
        if isRetrying {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 6) {
                    if !reduceMotion {
                        LoadingRing(tint: linkTint)
                    }
                    Text(linkProgressText(at: context.date))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
        } else if model.isProbing {
            HStack(spacing: 6) {
                if !reduceMotion {
                    LoadingRing(tint: linkTint)
                }
                Text("Searching nearby…")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        } else if model.smartLinkPhase == .sleeping {
            Label("Retries every 60s", systemImage: "moon.zzz.fill")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    var linkTargetName: String? {
        model.reconnectTargetName
    }

    var linkIsTrying: Bool {
        model.isProbing || isRetrying
    }

    var isRetrying: Bool {
        model.bluetoothOK
            && !model.isGattConnected
            && model.wantsLiveLink
            && model.smartLinkPhase == .reconnecting
    }

    var linkTitle: String {
        if !model.bluetoothOK { return "Bluetooth is off" }
        if model.isProbing {
            return linkTargetName.map { "Looking for \($0)" } ?? "Scanning for phone"
        }
        if isRetrying {
            return linkTargetName.map { "Reconnecting to \($0)" } ?? "Reconnecting"
        }
        if model.smartLinkPhase == .sleeping {
            return linkTargetName.map { "\($0) unreachable" } ?? "Paused"
        }
        return linkTargetName.map { "\($0) disconnected" } ?? "No phone linked"
    }

    var linkDetail: String {
        if !model.bluetoothOK {
            return "Turn on Bluetooth in System Settings to reconnect."
        }
        if model.isProbing {
            return "Keep your phone nearby and unlocked."
        }
        if isRetrying {
            return "Trying to restore the Bluetooth link."
        }
        if model.smartLinkPhase == .sleeping {
            return "Retry when your phone is nearby."
        }
        return "Scan to connect over Bluetooth."
    }

    var linkIcon: String {
        if !model.bluetoothOK { return "bluetooth.slash" }
        if model.errorText != nil { return "exclamationmark.triangle.fill" }
        if model.isProbing { return "dot.radiowaves.left.and.right" }
        if isRetrying { return "arrow.triangle.2.circlepath" }
        if model.smartLinkPhase == .sleeping { return "moon.zzz.fill" }
        if model.isAdbConnected { return "iphone.radiowaves.left.and.right" }
        return "iphone"
    }

    var linkTint: Color {
        if !model.bluetoothOK { return .red }
        if model.errorText != nil { return .orange }
        if linkIsTrying { return .orange }
        if model.smartLinkPhase == .sleeping { return .secondary }
        if model.isAdbConnected { return .blue }
        return .secondary
    }

    var linkActionTitle: String? {
        if !model.bluetoothOK { return nil }
        if model.isProbing { return "Cancel" }
        if isRetrying || model.smartLinkPhase == .sleeping { return "Retry now" }
        if model.errorText != nil { return "Try again" }
        return "Scan"
    }

    var linkActionIcon: String {
        if model.isProbing { return "xmark" }
        if isRetrying || model.smartLinkPhase == .sleeping || model.errorText != nil {
            return "arrow.clockwise"
        }
        return "dot.radiowaves.left.and.right"
    }

}
