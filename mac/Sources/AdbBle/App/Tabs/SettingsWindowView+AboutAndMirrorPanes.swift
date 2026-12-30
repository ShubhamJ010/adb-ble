import AppKit
import SwiftUI

extension SettingsWindowView {
    var aboutCategory: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 10) {
                if let icon = NSApp.applicationIconImage ?? NSImage(named: NSImage.applicationIconName) {
                    Image(nsImage: icon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 64, height: 64)
                }
                Text(appDisplayName)
                    .font(.system(size: 17, weight: .semibold))
                Text("Phone bridge over Bluetooth and Wi-Fi.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)

            SettingCard {
                SettingRow(title: "Version", subtitle: appVersion) {
                    EmptyView()
                }
                SettingDivider()
                SettingRow(
                    title: "Background process",
                    subtitle: "Menu bar only. Closing Settings frees its memory."
                ) {
                    EmptyView()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                SettingSectionHeader(title: "Acknowledgements", icon: "heart")
                SettingCard {
                    Button {
                        if let url = URL(string: "https://github.com/Aeastr/Portal") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        SettingRow(
                            title: "Portal by Aether",
                            subtitle: "Menu bar reveal and battery flight adapted from Portal (MIT License)."
                        ) {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                SettingSectionHeader(title: "Features", icon: "square.grid.2x2")
                SettingCard {
                    VStack(spacing: 0) {
                        featureTableHeader
                        ForEach(Self.aboutFeatures) { item in
                            SettingDivider()
                            featureTableRow(item)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
        }
    }

    var appDisplayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "ADB BLE"
    }

    var appVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        switch (short, build) {
        case let (short?, build?) where !short.isEmpty && !build.isEmpty:
            return "\(short) (\(build))"
        case let (short?, _) where !short.isEmpty:
            return short
        default:
            return "development"
        }
    }

    // MARK: - Mirror

    var mirrorWindowCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Window", icon: "macwindow")
            SettingCard {
                SettingToggle(
                    title: "Focus on hover",
                    subtitle: "Hover focuses and wakes. Off: click to focus.",
                    isOn: $model.isMirrorHoverFocusEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Always on top",
                    isOn: $model.isMirrorAlwaysOnTop
                )
                SettingDivider()
                SettingRow(
                    title: "Window size",
                    subtitle: "Mirror panel height"
                ) {
                    Picker("", selection: $model.mirrorSizeRaw) {
                        Text("S").tag("s")
                        Text("M").tag("m")
                        Text("L").tag("l")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 112)
                }
                SettingDivider()
                SettingRow(
                    title: "Stream quality",
                    subtitle: "Auto drops to 30 fps on low battery"
                ) {
                    Picker("", selection: $model.mirrorQualityRaw) {
                        Text("Auto").tag("auto")
                        Text("60 fps").tag("high")
                        Text("Saver").tag("saver")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .frame(width: 156)
                }
            }
        }
    }

    var mirrorAppsCategory: some View {
        let mirroredList = model.topMirroredApps()
        return VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Apps & Spotlight", icon: "magnifyingglass")
            SettingCard {
                SettingToggle(
                    title: "Show top mirrored apps",
                    subtitle: "Lists your most-opened and pinned apps in the mirror picker.",
                    isOn: $model.isMirrorTopAppsEnabled
                )
                if model.isMirrorTopAppsEnabled {
                    SettingDivider()
                    SettingRow(
                        title: "Top mirrored apps",
                        subtitle: "Maximum apps shown in picker"
                    ) {
                        Stepper(
                            value: Binding(
                                get: { model.appList.mirrorTopAppLimit },
                                set: { model.setMirrorTopAppLimit($0) }
                            ),
                            in: 1...12
                        ) {
                            Text("\(model.appList.mirrorTopAppLimit)")
                                .font(.system(size: 12, weight: .medium))
                                .monospacedDigit()
                        }
                        .controlSize(.regular)
                    }
                }
                SettingDivider()
                MirrorPinPhoneAppRow(model: model)
                if !mirroredList.isEmpty {
                    SettingDivider()
                    Text("Mirrored apps")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                    GlassGroup(spacing: 12) {
                        VStack(spacing: 0) {
                            ForEach(mirroredList) { app in
                                MirroredAppSettingsRow(
                                    app: app,
                                    epoch: model.appList.iconCacheEpoch,
                                    onTogglePin: { model.togglePinMirrorApp(app.package) },
                                    onReset: { model.resetMirrorAppStats(app.package) }
                                )
                            }
                        }
                    }
                }
                SettingDivider()
                SettingToggle(
                    title: "Search phone apps in Spotlight",
                    subtitle: "Type any phone app name in Spotlight to open it in Mirror.",
                    isOn: $model.isSpotlightAppsEnabled
                )
                Text("Icons load the first time you open an app. Spotlight shows the AdbBle badge on them.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
                    .padding(.bottom, 8)
            }
        }
    }

    var mirrorBehaviorCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Behavior", icon: "slider.horizontal.3")
            SettingCard {
                SettingToggle(
                    title: "Keep screen off",
                    subtitle: "While mirroring",
                    isOn: $model.isMirrorScreenOffEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Auto pocket",
                    subtitle: "When phone sleeps",
                    isOn: $model.isMirrorAutoPocketEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Pocket at launch",
                    subtitle: "Open as corner wedge",
                    isOn: $model.isMirrorPocketAlwaysEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Auto-hide pocket",
                    subtitle: "Hide wedge when idle; reveal near edge",
                    isOn: $model.isMirrorPocketAutoHideEnabled
                )
                if model.isMirrorPocketAutoHideEnabled {
                    SettingDivider()
                    SettingRow(
                        title: "Hide pocket after",
                        subtitle: "Idle time before hiding the wedge"
                    ) {
                        Picker("", selection: $model.mirrorPocketAutoHideDelay) {
                            ForEach(AppModel.mirrorPocketAutoHideDelayOptions, id: \.self) { seconds in
                                Text("\(seconds) s")
                                    .tag(seconds)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 96)
                        .accessibilityLabel("Auto-hide pocket delay")
                    }
                }
                SettingDivider()
                SettingToggle(
                    title: "Close app on exit",
                    subtitle: "Single-app mirror",
                    isOn: $model.isMirrorCloseAppOnExitEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Show app in Dock",
                    subtitle: "Single-app mirror",
                    isOn: $model.isMirrorDockIconEnabled
                )
                if model.isMirrorAutoPocketEnabled {
                    SettingDivider()
                    SettingRow(
                        title: "Auto pocket after",
                        subtitle: "Time asleep before pocketing"
                    ) {
                        Picker("", selection: $model.mirrorAutoPocketDelay) {
                            ForEach(AppModel.mirrorAutoPocketDelayOptions, id: \.self) { seconds in
                                Text(seconds >= 60 ? "\(seconds / 60) min" : "\(seconds) s")
                                    .tag(seconds)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 96)
                        .accessibilityLabel("Auto pocket delay")
                    }
                }
                SettingDivider()
                SettingToggle(
                    title: "Forward Mac microphone",
                    subtitle: "Calls and voice notes. VoIP audio plays on the Mac.",
                    tooltip: "Uses a separate ADB reverse tunnel while the mirror runs. Android 13 or later. Applies when a mirror starts.",
                    isOn: $model.isMirrorMicForwardingEnabled
                )
            }
        }
    }

}
