import AppKit
import Observation
import SwiftUI

extension MenuBarView {

    // MARK: - Tab 3: Settings

    var settingsTab: some View {
        AdaptiveScrollView(maxHeight: settingsMaxHeight) {
            VStack(alignment: .leading, spacing: 16) {
                AIAgenticSection(isEnabled: $model.aiAgentControlEnabled)
                phonesCategory
                connectionCategory
                transfersCategory
                alertsCategory
                notificationAppsCategory
                clipboardCategory
                systemCategory
            }
            .toggleStyle(.switch)
        }
    }

    /// Leave room for the menu bar, header and tab bar so the popover never
    /// runs past the bottom of the display.
    private var settingsMaxHeight: CGFloat {
        let visible = screenHeight ?? NSScreen.main?.visibleFrame.height ?? 900
        return min(540, max(300, visible - 220))
    }


    // MARK: - Settings Categories

    /// Registered phones plus the entry point for adding another one.
    var phonesCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Phones", icon: "iphone.gen3")
            SettingCard {
                if model.setup.registry.isEmpty {
                    Text("No phone set up yet. The wizard installs the phone app over ADB and pairs it with this Mac.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                } else {
                    ForEach(model.setup.registry) { record in
                        SettingRow(
                            title: record.name,
                            subtitle: phoneSubtitle(for: record)
                        ) {
                            Menu {
                                Button("Update app") { model.setup.presentUpdate() }
                                Button("Re-set up") { model.setup.presentReinstall() }
                                Divider()
                                Button("Forget", role: .destructive) { model.setup.forget(record) }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .disabled(model.setup.isPresented)
                            .help("Update, re-set up, or forget this phone")
                        }
                        SettingDivider()
                    }
                }

                SettingRow(
                    title: "Add another phone",
                    subtitle: "Needs a phone attached over ADB that is not registered"
                ) {
                    Button("Set up") {
                        model.setup.presentAddPhone()
                    }
                    .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                    .frame(width: 64)
                }
            }
        }
    }

    private func phoneSubtitle(for record: SetupDeviceRecord) -> String {
        let relative = record.pairedAt.formatted(.relative(presentation: .named))
        return "\(record.identity) · set up \(relative)"
    }

    var connectionCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "ADB", icon: "antenna.radiowaves.left.and.right")
            SettingCard {
                SettingRow(
                    title: "Auto-connect ADB",
                    subtitle: "Connect automatically when your phone is ready",
                    tooltip: "Automatically run adb connect when your phone's ADB endpoint is ready."
                ) {
                    Toggle("", isOn: $model.autoConnect)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Automatically update Android app",
                    subtitle: "Install this Mac’s bundled version over a temporary ADB connection",
                    tooltip: "When your phone reports an older Android app version, install the version bundled with this Mac over On-Demand ADB, then close the temporary ADB connection."
                ) {
                    Toggle("", isOn: $model.autoUpdatePhoneApp)
                        .labelsHidden()
                        .controlSize(.small)
                }
            }
        }
    }


    /// Receive, send, and mount choices for the phone's file bridge.
    var transfersCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Transfer and Mount", icon: "arrow.up.arrow.down")
            SettingCard {
                SettingRow(
                    title: "Auto-accept Incoming Shares",
                    subtitle: "Download files shared while connected without asking first",
                    tooltip: "When off, every incoming share waits for Accept or Reject in the transfer pill before saving to Downloads."
                ) {
                    Toggle("", isOn: $model.isAutoAcceptSharesEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Auto-mount Phone Storage",
                    subtitle: "Mount /sdcard in Finder automatically when your phone connects",
                    tooltip: "Opens the WebDAV mount on GATT connect so your phone appears in Finder right away."
                ) {
                    Toggle("", isOn: $model.isAutoMountStorageEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Install Shared APKs",
                    subtitle: "Offer a one-tap install after sending an .apk",
                    tooltip: "A sent .apk ends with an Install button in the transfer pill. The install runs over one temporary ADB session."
                ) {
                    Toggle("", isOn: $model.isInstallSharedApksEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Copy Received Images",
                    subtitle: "Put a shared image on this Mac’s clipboard",
                    tooltip: "A single image shared from the phone also goes to the Mac clipboard, ready to paste. The file still lands in Downloads."
                ) {
                    Toggle("", isOn: $model.isCopyReceivedImagesEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Preview Received PDFs",
                    subtitle: "Open a shared PDF in Quick Look",
                    tooltip: "A single PDF shared from the phone opens in Quick Look as soon as it lands. The file still lands in Downloads."
                ) {
                    Toggle("", isOn: $model.isPreviewReceivedPDFsEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }
            }
        }
    }

    var alertsCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Notification and Media", icon: "bell.badge")
            SettingCard {
                SettingRow(
                    title: "Notification Forwarding",
                    subtitle: "Send notifications from selected Android apps",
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
                        HStack(spacing: 12) {
                            Stepper(value: $model.quietStartHour, in: 0...23) {
                                Text("From \(model.quietStartHour):00")
                                    .font(.system(size: 12))
                                    .monospacedDigit()
                            }
                            .controlSize(.small)
                            Stepper(value: $model.quietEndHour, in: 0...23) {
                                Text("To \(model.quietEndHour):00")
                                    .font(.system(size: 12))
                                    .monospacedDigit()
                            }
                            .controlSize(.small)
                        }
                        .padding(.vertical, 8)
                        .padding(.horizontal, 2)
                    }

                }

                SettingDivider()

                StreamHandoverSettingsRow(model: model)
            }
        }
    }

    var notificationAppsCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Notification Apps & Sounds", icon: "app.badge")
            Text("Choose which Android apps can send notifications and set each app’s sound.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
                .padding(.bottom, 2)

            SettingCard {
                if model.isNotifForwardEnabled {
                    SettingRow(
                        title: "Apps to forward",
                        subtitle: "Ranked by phone activity",
                        tooltip: "Choose how many of your most-used Android apps are included."
                    ) {
                        Stepper(
                            value: Binding(
                                get: { model.topAppLimit },
                                set: { model.setTopAppLimit($0) }
                            ),
                            in: 1...12
                        ) {
                            Text("\(model.topAppLimit)")
                                .font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                        }
                        .controlSize(.regular)
                    }

                    SettingDivider()

                    if !model.topApps.isEmpty {
                        HStack {
                            Text("Top \(model.topAppLimit) apps")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Refresh") { model.refreshTopApps() }
                                .font(.system(size: 12))
                                .buttonStyle(.plain)
                                .foregroundStyle(.blue)
                        }
                        .padding(.top, 4)

                        ForwardedAppsList(model: model)
                    } else {
                        Text(model.isGattConnected
                             ? "No Android apps available yet."
                             : "Connect your phone to load its apps.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 12)
                    }

                    if model.isGattConnected, !model.disabledTopApps.isEmpty {
                        SettingDivider()
                        HiddenAppsSection(
                            apps: model.disabledTopApps,
                            epoch: model.iconCacheEpoch,
                            onToggle: { model.toggleTopApp($0) }
                        )
                    }
                } else {
                    Text("Turn on Notification Forwarding above to manage app alerts.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                }
            }
        }
    }


    var clipboardCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Clipboard Sync", icon: "doc.on.clipboard")
            SettingCard {
                SettingRow(
                    title: "Smart Auto Sync",
                    subtitle: "Keep Mac and phone clipboards in sync",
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
                    title: "Link Previews",
                    subtitle: "Show page details and images in clipboard cards and link notifications",
                    tooltip: "Fetches and caches link titles, descriptions, icons, and preview images on this Mac. Used in clipboard cards and link notifications. Turn off to avoid preview network requests."
                ) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { model.isLinkPreviewsEnabled },
                            set: { model.setLinkPreviews($0) }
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

                if model.isSyncClipboardImagesEnabled {
                    SettingDivider()

                    SettingRow(
                        title: "Auto-Sync Screenshots",
                        tooltip: "Automatically sync new phone screenshots to Mac using OEM folder detection (Samsung, OnePlus, Pixel, Xiaomi). Requires Sync Clipboard Images."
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

                SettingDivider()

                SettingRow(
                    title: "History Size",
                    subtitle: "Cards kept on the phone and in the feed",
                    tooltip: "The phone keeps this many clipboard items even while the Mac is disconnected. The Clip feed shows the same number of cards."
                ) {
                    HStack(spacing: 6) {
                        Text("\(model.clipHistoryLimit)")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .frame(minWidth: 18, alignment: .trailing)

                        Stepper(
                            "",
                            value: Binding(
                                get: { model.clipHistoryLimit },
                                set: { model.setClipHistoryLimit($0) }
                            ),
                            in: 5...50
                        )
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }
            }
        }
    }


    var systemCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "System", icon: "gearshape")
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

                // Phone storage lives on the Device tab now, next to its capacity.
            }
        }
    }

}

/// Isolated so stream state reads stay in this subtree, not the whole tab.
private struct StreamHandoverSettingsRow: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingRow(
                title: "Smart Stream",
                subtitle: "Pause a video on Mac — continue watching on your phone",
                tooltip: "How it works: pause a video on your Mac and your phone will ask if you want to watch it there instead. Press play on the Mac again and the phone notification goes away on its own. Nothing runs in the background while you watch — your Mac only checks at the moment playback pauses."
            ) {
                Toggle("", isOn: $model.isAutoVideoHandoverEnabled)
                    .labelsHidden()
                    .controlSize(.small)
            }
            SettingRow(
                title: "Mirror Mac Media",
                subtitle: model.macMediaState.map { "Now: \($0.track)" } ?? "Show what's playing on your Mac, on your phone",
                tooltip: "What's playing on your Mac shows up on your phone, with play, pause and skip buttons that control the Mac. The sound stays on your Mac — only the controls move."
            ) {
                Toggle("", isOn: $model.isMacMediaMirrorEnabled)
                    .labelsHidden()
                    .controlSize(.small)
            }
        }
    }
}
