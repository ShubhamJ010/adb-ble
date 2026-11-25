import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Tab 3: Settings

    var settingsTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                connectionCategory
                alertsCategory
                clipboardCategory
                systemCategory
                statusCategory
            }
            .toggleStyle(.switch)
        }
        .frame(maxHeight: 1600)
        .scrollIndicators(.never)
    }


    // MARK: - Settings Categories

    var connectionCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "WIRELESS & ADB", icon: "antenna.radiowaves.left.and.right")
            SettingCard {
                SettingRow(
                    title: "Auto-connect ADB",
                    tooltip: "Automatically run adb connect to pair wirelessly when your phone's Bluetooth beacon is detected."
                ) {
                    Toggle("", isOn: $model.autoConnect)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Probe Timeout",
                    tooltip: "Duration in seconds the Mac broadcasts and listens for the phone's beacon before timing out."
                ) {
                    Stepper(value: $model.timeout, in: 2...15, step: 1) {
                        Text("\(Int(model.timeout))s")
                            .font(.system(size: 11.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .controlSize(.small)
                    .fixedSize()
                }
            }
        }
    }


    var alertsCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "NOTIFICATION FORWARDING", icon: "bell.badge")
            SettingCard {
                SettingRow(
                    title: "Notification Forwarding",
                    tooltip: "Forward notifications from your top \(model.topAppLimit) most-interacted Android apps over BLE CB06 with cached app icons."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isNotifForwardEnabled },
                            set: { model.setNotifForwardEnabled($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                if model.isNotifForwardEnabled {
                    SettingDivider()

                    SettingRow(
                        title: "Forwarded Apps",
                        tooltip: "Number of top-interacted Android apps to forward (default 5)."
                    ) {
                        Stepper(
                            value: Binding(
                                get: { model.topAppLimit },
                                set: { model.setTopAppLimit($0) }
                            ),
                            in: 1...12
                        ) {
                            Text("\(model.topAppLimit)")
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                        }
                        .controlSize(.mini)
                    }

                    SettingDivider()

                    SettingRow(
                        title: "Screen-State Gate",
                        tooltip: "Skip forwarding notifications while your phone screen is ON."
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { model.isScreenGateEnabled },
                                set: { model.setScreenGateEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    SettingDivider()

                    SettingRow(
                        title: "Sync Phone DND",
                        tooltip: "Respect Android Do Not Disturb filter before forwarding notifications."
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { model.isDndSyncEnabled },
                                set: { model.setDndSyncEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    SettingDivider()

                    SettingRow(
                        title: "Quiet Hours",
                        tooltip: "Batch non-urgent notifications silently during configured night hours."
                    ) {
                        Toggle(
                            "",
                            isOn: Binding(
                                get: { model.isQuietHoursEnabled },
                                set: { model.setQuietHoursEnabled($0) }
                            )
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    if model.isQuietHoursEnabled {
                        HStack(spacing: 8) {
                            Stepper(value: $model.quietStartHour, in: 0...23) {
                                Text("From \(model.quietStartHour):00")
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                            }
                            .controlSize(.mini)
                            Stepper(value: $model.quietEndHour, in: 0...23) {
                                Text("To \(model.quietEndHour):00")
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                            }
                            .controlSize(.mini)
                        }
                        .padding(.vertical, 3)
                    }

                    if !model.topApps.isEmpty {
                        SettingDivider()

                        HStack {
                            Text("Top \(model.topAppLimit) Apps & Sounds")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh") { model.refreshTopApps() }
                                .font(.system(size: 10))
                                .buttonStyle(.plain)
                                .foregroundStyle(.blue)
                        }
                        .padding(.top, 2)

                        ForEach(model.topApps) { app in
                            HStack(spacing: 6) {
                                AppIconBadge(appHash: app.hash, epoch: model.iconCacheEpoch, size: 18)
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(app.label)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                    if let sub = topAppSubtitle(app) {
                                        Text(sub)
                                            .font(.system(size: 9.5))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer(minLength: 4)
                                Picker("", selection: Binding(
                                    get: { model.sound(forPkg: app.pkg) },
                                    set: { model.setSound($0, forPkg: app.pkg) }
                                )) {
                                    ForEach(NotifSound.allCases) { s in
                                        Text(s.rawValue).tag(s)
                                    }
                                }
                                .labelsHidden()
                                .controlSize(.mini)
                                .frame(width: 78)

                                Toggle("", isOn: Binding(
                                    get: { app.enabled },
                                    set: { _ in model.toggleTopApp(app) }
                                ))
                                .labelsHidden()
                                .controlSize(.mini)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
        }
    }


    func topAppSubtitle(_ app: TopAppInfo) -> String? {
        let ix = app.interactions > 0 ? "\(app.interactions) interaction\(app.interactions == 1 ? "" : "s")" : nil
        let mins = app.foregroundMinutes > 0 ? "\(app.foregroundMinutes)m" : nil
        switch (ix, mins) {
        case (let i?, let m?): return "\(i) · \(m)"
        case (let i?, nil): return i
        case (nil, let m?): return "\(m) / wk"
        case (nil, nil): return nil
        }
    }


    var clipboardCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "CLIPBOARD SYNC", icon: "doc.on.clipboard")
            SettingCard {
                SettingRow(
                    title: "Smart Auto Sync",
                    tooltip: "Instant two-way clipboard sync with automatic handover on sleep and wake."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isSmartAutoSync },
                            set: { model.setSmartAutoSync($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Notify on Changes",
                    tooltip: "Show macOS notification banner whenever clipboard contents change on Mac or phone."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isClipboardNotifyEnabled },
                            set: { model.setClipboardNotify($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Notify on Links",
                    tooltip: "Show domain title and Open Link button whenever a link is copied. Replaces previous link notification."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isLinkNotifyEnabled },
                            set: { model.setLinkNotify($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Sync Clipboard Images",
                    tooltip: "Automatically sync images copied to the clipboard between Mac and phone. On by default."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isSyncClipboardImagesEnabled },
                            set: { model.setSyncClipboardImages($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Auto-Sync Screenshots",
                    tooltip: "Automatically sync new phone screenshots to Mac using OEM folder detection (Samsung, OnePlus, Pixel, Xiaomi). Off by default."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isAutoSyncScreenshotsEnabled },
                            set: { model.setAutoSyncScreenshots($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }
            }
        }
    }


    var systemCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "SYSTEM", icon: "gearshape")
            SettingCard {
                SettingRow(
                    title: "Launch at Login",
                    tooltip: "Automatically start ADB BLE in your menu bar when you log into your Mac."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.launchAtLogin },
                            set: { model.setLaunchAtLogin($0) }
                        )
                    )
                    .labelsHidden()
                    .controlSize(.small)
                }
            }
        }
    }


    var statusCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "STATUS", icon: "waveform.path.ecg")
            SettingCard {
                HStack(spacing: 5) {
                    Text("Bluetooth Radio")
                        .font(.system(size: 11.5, weight: .medium))
                    HelpTooltip(tooltip: "State of your Mac's Bluetooth adapter.")
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(model.bluetoothOK ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(model.bluetoothText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 24)
                .padding(.vertical, 2)

                SettingDivider()

                HStack(spacing: 5) {
                    Text("Bluetooth Link")
                        .font(.system(size: 11.5, weight: .medium))
                    HelpTooltip(tooltip: "Direct Bluetooth Low Energy connection state with the phone.")
                    Spacer()
                    HStack(spacing: 5) {
                        Circle()
                            .fill(model.isGattConnected ? Color.green : Color.secondary)
                            .frame(width: 6, height: 6)
                        Text(model.isGattConnected ? "Connected" : "Disconnected")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 24)
                .padding(.vertical, 2)

                SettingDivider()

                HStack(spacing: 5) {
                    Text("Last Sync")
                        .font(.system(size: 11.5, weight: .medium))
                    HelpTooltip(tooltip: "Timestamp of the last successful Bluetooth handshake or sync.")
                    Spacer()
                    if let lastSync = model.lastSync {
                        Text(lastSync, format: .dateTime.hour().minute().second())
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Never")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 24)
                .padding(.vertical, 2)
            }
        }
    }
}
