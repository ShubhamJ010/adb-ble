import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Tab 3: Settings

    var settingsTab: some View {
        AdaptiveScrollView(maxHeight: settingsMaxHeight) {
            VStack(alignment: .leading, spacing: 10) {
                connectionCategory
                alertsCategory
                clipboardCategory
                systemCategory
                developerCategory
            }
            .toggleStyle(.switch)
        }
    }

    /// Leave room for the menu bar, header and tab bar so the popover never
    /// runs past the bottom of the display.
    private var settingsMaxHeight: CGFloat {
        let visible = NSScreen.main?.visibleFrame.height ?? 900
        return max(360, visible - 240)
    }


    // MARK: - Settings Categories

    var connectionCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "ADB", icon: "antenna.radiowaves.left.and.right")
            SettingCard {
                SettingRow(
                    title: "Auto-connect ADB",
                    tooltip: "Automatically run adb connect when your phone's ADB endpoint is ready."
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

                        ForwardedAppsList(model: model)
                    }

                    if model.isGattConnected, !model.disabledTopApps.isEmpty {
                        SettingDivider()

                        HiddenAppsSection(
                            apps: model.disabledTopApps,
                            epoch: model.iconCacheEpoch,
                            onToggle: { model.toggleTopApp($0) }
                        )
                    }
                }
            }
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
                    title: "Copy Only When Screen On",
                    tooltip: "Do not send this Mac's clipboard to the phone while its screen is off. The newest clip is sent when the screen wakes, keeping the phone clipboard clean. Off by default."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isClipScreenGateEnabled },
                            set: { model.setClipScreenGate($0) }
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

    // TODO: Remove this whole developer category, and the mock in
    // AppModel.startDemoCall / isDemoCall, once the call pill is verified on a
    // real phone. It exists only to exercise the pill without an incoming call.
    var developerCategory: some View {
        VStack(alignment: .leading, spacing: 4) {
            SettingSectionHeader(title: "DEVELOPER", icon: "hammer")
            SettingCard {
                SettingRow(
                    title: "Test Call Pill",
                    tooltip: "Shows the incoming-call pill without a phone call. Ring, accept, or end it to test every state."
                ) {
                    HStack(spacing: 6) {
                        Button("Ring") {
                            model.startDemoCall()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(model.activeCall?.state == "ringing")

                        Button("Accept") {
                            model.respondToCall("accept")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(model.activeCall?.state != "ringing")

                        Button("End") {
                            model.respondToCall("reject")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(model.activeCall == nil)
                    }
                }
            }
        }
    }

}
