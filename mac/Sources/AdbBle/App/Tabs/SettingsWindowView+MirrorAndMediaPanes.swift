import AppKit
import SwiftUI

extension SettingsWindowView {
    var mirrorScreenshotCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Screenshot", icon: "camera")
            Text("⌃⌘S saves a PNG of the phone screen while the mirror is focused.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
                .padding(.bottom, 2)
            SettingCard {
                SettingRow(
                    title: "Save to",
                    subtitle: model.device.mirrorScreenshotFolder == .custom
                        ? nil
                        : model.device.mirrorScreenshotDirectory.path
                ) {
                    Picker("", selection: Binding(get: { model.settings.mirrorScreenshotFolderRaw }, set: { model.settings.mirrorScreenshotFolderRaw = $0 })) {
                        ForEach(MirrorScreenshotFolder.allCases) { folder in
                            Text(folder.title).tag(folder.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 150)
                    .accessibilityLabel("Screenshot save location")
                }
                if model.device.mirrorScreenshotFolder == .custom {
                    SettingDivider()
                    SettingRow(
                        title: "Folder",
                        subtitle: model.settings.mirrorScreenshotCustomPath ?? "Not picked yet"
                    ) {
                        Button("Pick") { pickMirrorScreenshotFolder() }
                            .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                            .frame(width: 64)
                    }
                }
                SettingDivider()
                SettingToggle(
                    title: "Reveal in Finder",
                    subtitle: "Show the file after saving",
                    isOn: Binding(get: { model.settings.isMirrorScreenshotRevealEnabled }, set: { model.settings.isMirrorScreenshotRevealEnabled = $0 })
                )
            }
        }
    }

    func pickMirrorScreenshotFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Save here"
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.mirrorScreenshotCustomPath = url.path
            model.settings.mirrorScreenshotFolderRaw = MirrorScreenshotFolder.custom.rawValue
        }
    }

    // MARK: - Notifications

    var notificationForwardingCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Phone Notifications", icon: "bell.badge")
            SettingCard {
                SettingToggle(
                    title: "Notification Forwarding",
                    subtitle: "Send notifications from selected apps",
                    isOn: Binding(
                        get: { model.settings.isNotifForwardEnabled },
                        set: { model.notifications.setNotifForwardEnabled($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Skip when screen on",
                    isOn: Binding(
                        get: { model.settings.isScreenGateEnabled },
                        set: { model.notifications.setScreenGateEnabled($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Respect phone DND",
                    isOn: Binding(
                        get: { model.settings.isDndSyncEnabled },
                        set: { model.notifications.setDndSyncEnabled($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Show DND & Silent indicator",
                    subtitle: "Show badge in notification row and menu bar icon (DND takes precedence)",
                    isOn: Binding(get: { model.settings.showSoundProfileBadge }, set: { model.settings.showSoundProfileBadge = $0 })
                )
                SettingDivider()
                SettingToggle(
                    title: "Quiet hours",
                    subtitle: "Hold non-urgent alerts at night",
                    isOn: Binding(
                        get: { model.settings.isQuietHoursEnabled },
                        set: { model.notifications.setQuietHoursEnabled($0) }
                    )
                )
                if model.settings.isQuietHoursEnabled {
                    SettingDivider()
                    HStack(spacing: 12) {
                        Stepper(value: Binding(get: { model.settings.quietStartHour }, set: { model.settings.quietStartHour = $0 }), in: 0...23) {
                            Text("From \(model.settings.quietStartHour):00")
                                .font(.system(size: 12))
                                .monospacedDigit()
                        }
                        .controlSize(.small)
                        Stepper(value: Binding(get: { model.settings.quietEndHour }, set: { model.settings.quietEndHour = $0 }), in: 0...23) {
                            Text("To \(model.settings.quietEndHour):00")
                                .font(.system(size: 12))
                                .monospacedDigit()
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    var streamMediaIntro: some View {
        SettingCard {
            Text("Pause a local video on Mac and your phone offers to stream it over Wi-Fi. Browser video links aren’t streamed — copy one and its notification includes the timestamp (YouTube opens there; other sites show where to start). Video calls are skipped.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
        }
    }

    var mediaCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Media", icon: "music.note")
            SettingCard {
                SettingToggle(
                    title: "Mirror Android Media",
                    subtitle: model.media.mediaState.map { "Playing: \($0.track)" }
                        ?? "Show phone playback and controls on your Mac",
                    isOn: Binding(get: { model.settings.isPhoneMediaMirrorEnabled }, set: { model.settings.isPhoneMediaMirrorEnabled = $0 })
                )
                if model.settings.isPhoneMediaMirrorEnabled {
                    SettingDivider()
                    SettingToggle(
                        title: "Sync to Mac Now Playing",
                        subtitle: "Control phone playback from Control Center and media keys",
                        isOn: Binding(get: { model.settings.isPhoneNowPlayingBridgeEnabled }, set: { model.settings.isPhoneNowPlayingBridgeEnabled = $0 })
                    )
                }
                SettingDivider()
                SettingToggle(
                    title: "Mirror Mac Media",
                    subtitle: model.media.macMediaState.map { "Playing: \($0.track)" }
                        ?? "Show current track and controls on your phone",
                    isOn: Binding(get: { model.settings.isMacMediaMirrorEnabled }, set: { model.settings.isMacMediaMirrorEnabled = $0 })
                )
            }
        }
    }

    var streamMediaCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Stream", icon: "play.rectangle")
            SettingCard {
                StreamHandoverSettingsRow(model: model)
            }
        }
    }

    var notificationAppsCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Apps & Sounds", icon: "app.badge")
            SettingCard {
                SettingToggle(
                    title: "Forward top apps",
                    subtitle: "Automatically forward your most-used apps. Turn off to forward only pinned apps.",
                    isOn: Binding(
                        get: { model.appList.isTopAppsNotifEnabled },
                        set: { model.appList.setTopAppsNotifEnabled($0) }
                    )
                )

                if model.appList.isTopAppsNotifEnabled {
                    SettingDivider()

                    SettingRow(
                        title: "Top apps",
                        subtitle: "Most-used Android apps included"
                    ) {
                        Stepper(
                            value: Binding(
                                get: { model.appList.topAppLimit },
                                set: { model.appList.setTopAppLimit($0) }
                            ),
                            in: 1...12
                        ) {
                            Text("\(model.appList.topAppLimit)")
                                .font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                        }
                        .controlSize(.regular)
                    }
                }

                SettingDivider()

                PinPhoneAppRow(model: model)

                SettingDivider()

                if !model.appList.topApps.isEmpty {
                    HStack {
                        Text("Forwarded apps")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Refresh") { model.appList.refreshTopApps() }
                            .font(.system(size: 12))
                            .buttonStyle(.plain)
                            .foregroundStyle(.blue)
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 2)

                    ForwardedAppsList(model: model)
                } else {
                    Text(model.link.isGattConnected
                         ? "No Android apps available yet."
                         : "Connect your phone to load its apps.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                }
            }
        }
    }

    // MARK: - Clipboard

    var clipboardSyncCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Sync", icon: "arrow.triangle.2.circlepath")
            SettingCard {
                SettingToggle(
                    title: "Smart Auto Sync",
                    subtitle: "Two-way sync with sleep and wake handover",
                    isOn: Binding(
                        get: { model.settings.isSmartAutoSync },
                        set: { model.link.setSmartAutoSync($0) }
                    )
                )

                SettingDivider()

                SettingToggle(
                    title: "Copy Only When Screen On",
                    subtitle: "Hold Mac clips while the phone screen is off",
                    isOn: Binding(
                        get: { model.settings.isClipScreenGateEnabled },
                        set: { model.clipboard.setClipScreenGate($0) }
                    )
                )

                SettingDivider()

                SettingToggle(
                    title: "Sync Clipboard Images",
                    subtitle: "Send images copied on either side",
                    isOn: Binding(
                        get: { model.settings.isSyncClipboardImagesEnabled },
                        set: { model.clipboard.setSyncClipboardImages($0) }
                    )
                )

                if model.settings.isSyncClipboardImagesEnabled {
                    SettingDivider()

                    SettingToggle(
                        title: "Auto-Sync Screenshots",
                        subtitle: "Import new phone screenshots automatically",
                        isOn: Binding(
                            get: { model.settings.isAutoSyncScreenshotsEnabled },
                            set: { model.clipboard.setAutoSyncScreenshots($0) }
                        )
                    )
                }
            }
        }
    }

    var clipboardAlertsCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Alerts", icon: "bell")
            SettingCard {
                SettingToggle(
                    title: "Notify on Changes",
                    isOn: Binding(
                        get: { model.settings.isClipboardNotifyEnabled },
                        set: { model.clipboard.setClipboardNotify($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Notify on Links",
                    isOn: Binding(
                        get: { model.settings.isLinkNotifyEnabled },
                        set: { model.link.setLinkNotify($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Link Previews",
                    subtitle: "Titles and images",
                    isOn: Binding(
                        get: { model.settings.isLinkPreviewsEnabled },
                        set: { model.link.setLinkPreviews($0) }
                    )
                )
            }
        }
    }

}
