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
                    subtitle: model.mirrorScreenshotFolder == .custom
                        ? nil
                        : model.mirrorScreenshotDirectory.path
                ) {
                    Picker("", selection: $model.mirrorScreenshotFolderRaw) {
                        ForEach(AppModel.MirrorScreenshotFolder.allCases) { folder in
                            Text(folder.title).tag(folder.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 150)
                    .accessibilityLabel("Screenshot save location")
                }
                if model.mirrorScreenshotFolder == .custom {
                    SettingDivider()
                    SettingRow(
                        title: "Folder",
                        subtitle: model.mirrorScreenshotCustomPath ?? "Not picked yet"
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
                    isOn: $model.isMirrorScreenshotRevealEnabled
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
            model.mirrorScreenshotCustomPath = url.path
            model.mirrorScreenshotFolderRaw = AppModel.MirrorScreenshotFolder.custom.rawValue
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
                        get: { model.isNotifForwardEnabled },
                        set: { model.setNotifForwardEnabled($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Skip when screen on",
                    isOn: Binding(
                        get: { model.isScreenGateEnabled },
                        set: { model.setScreenGateEnabled($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Respect phone DND",
                    isOn: Binding(
                        get: { model.isDndSyncEnabled },
                        set: { model.setDndSyncEnabled($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Show DND & Silent indicator",
                    subtitle: "Show badge in notification row and menu bar icon (DND takes precedence)",
                    isOn: $model.showSoundProfileBadge
                )
                SettingDivider()
                SettingToggle(
                    title: "Quiet hours",
                    subtitle: "Hold non-urgent alerts at night",
                    isOn: Binding(
                        get: { model.isQuietHoursEnabled },
                        set: { model.setQuietHoursEnabled($0) }
                    )
                )
                if model.isQuietHoursEnabled {
                    SettingDivider()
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
                    isOn: $model.isPhoneMediaMirrorEnabled
                )
                if model.isPhoneMediaMirrorEnabled {
                    SettingDivider()
                    SettingToggle(
                        title: "Sync to Mac Now Playing",
                        subtitle: "Control phone playback from Control Center and media keys",
                        isOn: $model.isPhoneNowPlayingBridgeEnabled
                    )
                }
                SettingDivider()
                SettingToggle(
                    title: "Mirror Mac Media",
                    subtitle: model.media.macMediaState.map { "Playing: \($0.track)" }
                        ?? "Show current track and controls on your phone",
                    isOn: $model.isMacMediaMirrorEnabled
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
                        set: { model.setTopAppsNotifEnabled($0) }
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
                                set: { model.setTopAppLimit($0) }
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
                        Button("Refresh") { model.refreshTopApps() }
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
                        get: { model.isSmartAutoSync },
                        set: { model.link.setSmartAutoSync($0) }
                    )
                )

                SettingDivider()

                SettingToggle(
                    title: "Copy Only When Screen On",
                    subtitle: "Hold Mac clips while the phone screen is off",
                    isOn: Binding(
                        get: { model.isClipScreenGateEnabled },
                        set: { model.setClipScreenGate($0) }
                    )
                )

                SettingDivider()

                SettingToggle(
                    title: "Sync Clipboard Images",
                    subtitle: "Send images copied on either side",
                    isOn: Binding(
                        get: { model.isSyncClipboardImagesEnabled },
                        set: { model.setSyncClipboardImages($0) }
                    )
                )

                if model.isSyncClipboardImagesEnabled {
                    SettingDivider()

                    SettingToggle(
                        title: "Auto-Sync Screenshots",
                        subtitle: "Import new phone screenshots automatically",
                        isOn: Binding(
                            get: { model.isAutoSyncScreenshotsEnabled },
                            set: { model.setAutoSyncScreenshots($0) }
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
                        get: { model.isClipboardNotifyEnabled },
                        set: { model.setClipboardNotify($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Notify on Links",
                    isOn: Binding(
                        get: { model.isLinkNotifyEnabled },
                        set: { model.setLinkNotify($0) }
                    )
                )
                SettingDivider()
                SettingToggle(
                    title: "Link Previews",
                    subtitle: "Titles and images",
                    isOn: Binding(
                        get: { model.isLinkPreviewsEnabled },
                        set: { model.setLinkPreviews($0) }
                    )
                )
            }
        }
    }

}
