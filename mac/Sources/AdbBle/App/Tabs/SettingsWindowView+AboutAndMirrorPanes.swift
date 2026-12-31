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
                Text("Notifications, clipboard, files, and screen from your Android phone on your Mac.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)

            SettingCard {
                SettingRow(title: "Version", subtitle: appVersion) {
                    EmptyView()
                }
                SettingDivider()
                SettingRow(
                    title: "Connection",
                    subtitle: "Runs locally over Bluetooth and Wi-Fi with no cloud account."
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
                    SettingDivider()
                    Button {
                        if let url = URL(string: "https://github.com/MrKai77/Loop") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        SettingRow(
                            title: "Loop by MrKai77",
                            subtitle: "Settings layout and visual style adapted from Loop."
                        ) {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    SettingDivider()
                    Button {
                        if let url = URL(string: "https://andromeld.catchingnow.com") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        SettingRow(
                            title: "AndroMeld",
                            subtitle: "Inspiration for bridging Android and macOS."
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
                    isOn: Binding(get: { model.settings.isMirrorHoverFocusEnabled }, set: { model.settings.isMirrorHoverFocusEnabled = $0 })
                )
                SettingDivider()
                SettingToggle(
                    title: "Always on top",
                    isOn: Binding(get: { model.settings.isMirrorAlwaysOnTop }, set: { model.settings.isMirrorAlwaysOnTop = $0 })
                )
                SettingDivider()
                SettingRow(
                    title: "Window size",
                    subtitle: "Mirror panel height"
                ) {
                    Picker("", selection: Binding(get: { model.settings.mirrorSizeRaw }, set: { model.settings.mirrorSizeRaw = $0 })) {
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
                    Picker("", selection: Binding(get: { model.settings.mirrorQualityRaw }, set: { model.settings.mirrorQualityRaw = $0 })) {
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
        let mirroredList = model.appList.topMirroredApps()
        return VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Apps & Spotlight", icon: "magnifyingglass")
            SettingCard {
                SettingToggle(
                    title: "Show top mirrored apps",
                    subtitle: "Lists your most-opened and pinned apps in the mirror picker.",
                    isOn: Binding(get: { model.settings.isMirrorTopAppsEnabled }, set: { model.settings.isMirrorTopAppsEnabled = $0 })
                )
                if model.settings.isMirrorTopAppsEnabled {
                    SettingDivider()
                    SettingRow(
                        title: "Top mirrored apps",
                        subtitle: "Maximum apps shown in picker"
                    ) {
                        Stepper(
                            value: Binding(
                                get: { model.appList.mirrorTopAppLimit },
                                set: { model.appList.setMirrorTopAppLimit($0) }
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
                                    onTogglePin: { model.appList.togglePinMirrorApp(app.package) },
                                    onReset: { model.appList.resetMirrorAppStats(app.package) }
                                )
                            }
                        }
                    }
                }
                SettingDivider()
                SettingToggle(
                    title: "Search phone apps in Spotlight",
                    subtitle: "Type any phone app name in Spotlight to open it in Mirror.",
                    isOn: Binding(get: { model.settings.isSpotlightAppsEnabled }, set: { model.settings.isSpotlightAppsEnabled = $0 })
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
                    isOn: Binding(get: { model.settings.isMirrorScreenOffEnabled }, set: { model.settings.isMirrorScreenOffEnabled = $0 })
                )
                SettingDivider()
                SettingToggle(
                    title: "Auto pocket",
                    subtitle: "When phone sleeps",
                    isOn: Binding(get: { model.settings.isMirrorAutoPocketEnabled }, set: { model.settings.isMirrorAutoPocketEnabled = $0 })
                )
                SettingDivider()
                SettingToggle(
                    title: "Pocket at launch",
                    subtitle: "Open as corner wedge",
                    isOn: Binding(get: { model.settings.isMirrorPocketAlwaysEnabled }, set: { model.settings.isMirrorPocketAlwaysEnabled = $0 })
                )
                SettingDivider()
                SettingToggle(
                    title: "Auto-hide pocket",
                    subtitle: "Hide wedge when idle; reveal near edge",
                    isOn: Binding(get: { model.settings.isMirrorPocketAutoHideEnabled }, set: { model.settings.isMirrorPocketAutoHideEnabled = $0 })
                )
                if model.settings.isMirrorPocketAutoHideEnabled {
                    SettingDivider()
                    SettingRow(
                        title: "Hide pocket after",
                        subtitle: "Idle time before hiding the wedge"
                    ) {
                        Picker("", selection: Binding(get: { model.settings.mirrorPocketAutoHideDelay }, set: { model.settings.mirrorPocketAutoHideDelay = $0 })) {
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
                    isOn: Binding(get: { model.settings.isMirrorCloseAppOnExitEnabled }, set: { model.settings.isMirrorCloseAppOnExitEnabled = $0 })
                )
                SettingDivider()
                SettingToggle(
                    title: "Show app in Dock",
                    subtitle: "Single-app mirror",
                    isOn: Binding(get: { model.settings.isMirrorDockIconEnabled }, set: { model.settings.isMirrorDockIconEnabled = $0 })
                )
                if model.settings.isMirrorAutoPocketEnabled {
                    SettingDivider()
                    SettingRow(
                        title: "Auto pocket after",
                        subtitle: "Time asleep before pocketing"
                    ) {
                        Picker("", selection: Binding(get: { model.settings.mirrorAutoPocketDelay }, set: { model.settings.mirrorAutoPocketDelay = $0 })) {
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
                    isOn: Binding(get: { model.settings.isMirrorMicForwardingEnabled }, set: { model.settings.isMirrorMicForwardingEnabled = $0 })
                )
            }
        }
    }

}
