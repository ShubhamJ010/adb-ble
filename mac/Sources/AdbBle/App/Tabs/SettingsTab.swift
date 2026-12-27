import AppKit
import Observation
import SwiftUI

/// Settings panes shown in the Loop-style sidebar.
enum SettingsPane: String, CaseIterable, Identifiable {
    case general
    case shortcuts
    case about
    case mirror
    case notifications
    case clipboard
    case connections
    case files
    case media

    var id: String { rawValue }

    enum Section: String, CaseIterable, Identifiable {
        case app = "App"
        case phone = "Phone"
        case linkAndFiles = "Link & Files"

        var id: String { rawValue }

        var panes: [SettingsPane] {
            switch self {
            case .app: return [.general, .shortcuts, .about]
            case .phone: return [.mirror, .notifications, .clipboard]
            case .linkAndFiles: return [.connections, .files, .media]
            }
        }
    }

    var title: String {
        switch self {
        case .general: return "General"
        case .shortcuts: return "Shortcuts"
        case .about: return "About"
        case .mirror: return "Mirror"
        case .notifications: return "Notifications & Media"
        case .clipboard: return "Clipboard"
        case .connections: return "Connections"
        case .files: return "Files"
        case .media: return "Stream"
        }
    }

    var icon: String {
        switch self {
        case .general: return "gearshape.fill"
        case .shortcuts: return "keyboard.fill"
        case .about: return "info.circle.fill"
        case .mirror: return "iphone.gen3"
        case .notifications: return "bell.badge.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .connections: return "antenna.radiowaves.left.and.right"
        case .files: return "folder.fill"
        case .media: return "play.rectangle.fill"
        }
    }

    var color: Color {
        switch self {
        case .general: return Color(red: 0.36, green: 0.68, blue: 0.30)
        case .shortcuts: return Color(red: 0.62, green: 0.42, blue: 0.25)
        case .about: return Color(red: 0.48, green: 0.50, blue: 0.54)
        case .mirror: return Color(red: 0.24, green: 0.62, blue: 0.72)
        case .notifications: return Color(red: 0.86, green: 0.34, blue: 0.32)
        case .clipboard: return Color(red: 0.44, green: 0.38, blue: 0.82)
        case .connections: return Color(red: 0.28, green: 0.48, blue: 0.84)
        case .files: return Color(red: 0.20, green: 0.64, blue: 0.60)
        case .media: return Color(red: 0.90, green: 0.44, blue: 0.28)
        }
    }
}

/// Loop-style settings badge: rounded square with a gradient fill and a white
/// SF Symbol.
struct SettingsPaneBadge: View {
    let pane: SettingsPane
    var size: CGFloat = 22

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
            .fill(pane.color.gradient)
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.27, style: .continuous)
                    .strokeBorder(.white.opacity(0.20), lineWidth: 0.5)
            )
            .overlay(
                Image(systemName: pane.icon)
                    .font(.system(size: size * 0.52, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.25), radius: 0.8, y: 0.5)
            )
            .frame(width: size, height: size)
    }
}

/// Settings window: translucent split-view sidebar on the left, grouped card
/// pane on the right. Only the selected pane is built; closing the window
/// releases the whole view tree.
struct SettingsWindowView: View {
    @Bindable var model: AppModel
    @Bindable var navigation: SettingsNavigationState
    @State private var showAddFolderSync = false

    private var selection: SettingsPane {
        get { navigation.selection }
        nonmutating set { navigation.selection = newValue }
    }

    init(model: AppModel, navigation: SettingsNavigationState) {
        self.model = model
        self.navigation = navigation
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            paneArea
        }
        .frame(minWidth: 740, minHeight: 540)
        .ignoresSafeArea()
        .toggleStyle(.switch)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Room for the traffic lights over the translucent sidebar.
            Color.clear.frame(height: 38)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(SettingsPane.Section.allCases) { section in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(section.rawValue)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 10)
                                .padding(.bottom, 2)
                            ForEach(section.panes) { pane in
                                SettingsSidebarRow(
                                    pane: pane,
                                    isSelected: selection == pane,
                                    onSelect: { selection = pane }
                                )
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 18)
            }
            Spacer(minLength: 0)
        }
        .frame(width: 216)
        .background(
            VisualEffectBackdrop(material: .sidebar, blending: .behindWindow)
                .ignoresSafeArea()
        )
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(width: 1)
        }
    }

    // MARK: - Pane

    private var paneArea: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                SettingsPaneBadge(pane: selection, size: 24)
                Text(selection.title)
                    .font(.system(size: 17, weight: .semibold))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 22)
            .frame(height: 54)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color.primary.opacity(0.07))
                    .frame(height: 1)
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 20) {
                    paneContent
                }
                .padding(.horizontal, 22)
                .padding(.top, 16)
                .padding(.bottom, 26)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            VisualEffectBackdrop(material: .underWindowBackground, blending: .behindWindow)
                .ignoresSafeArea()
        )
    }

    @ViewBuilder
    private var paneContent: some View {
        switch selection {
        case .general:
            phonesCategory
            systemCategory
            AIAgenticSection(isEnabled: $model.aiAgentControlEnabled)
        case .shortcuts:
            shortcutsCategory
        case .about:
            aboutCategory
        case .mirror:
            mirrorWindowCategory
            mirrorAppsCategory
            mirrorBehaviorCategory
            mirrorScreenshotCategory
        case .notifications:
            notificationForwardingCategory
            notificationAppsCategory
            mediaCategory
            #if DEBUG
            callPreviewCategory
            #endif
        case .clipboard:
            clipboardSyncCategory
            clipboardAlertsCategory
            clipboardHistoryCategory
        case .connections:
            connectionsCategory
        case .files:
            incomingSharesCategory
            storageCategory
            headlessWebDavCategory
        case .media:
            streamMediaIntro
            streamMediaCategory
        }
    }

    // MARK: - General

    /// Registered phones plus the entry point for adding another one.
    var phonesCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Phones", icon: "iphone.gen3")
            SettingCard {
                if model.setup.registry.isEmpty {
                    Text("No phone set up yet. Setup installs the phone app over ADB and pairs it.")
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
                            HStack(spacing: 6) {
                                Button("Update app") { model.setup.presentUpdate() }
                                    .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                                    .frame(width: 74)
                                Button("Re-set up") { model.setup.presentReinstall() }
                                    .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                                    .frame(width: 74)
                                Button("Forget") { model.setup.forget(record) }
                                    .buttonStyle(FlowActionButtonStyle(tint: Color(red: 0.86, green: 0.34, blue: 0.32)))
                                    .frame(width: 64)
                            }
                            .disabled(model.setup.isPresented)
                        }
                        SettingDivider()
                    }
                }

                SettingRow(
                    title: "Add another phone",
                    subtitle: "Needs an ADB-connected phone"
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

    var systemCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "System", icon: "gearshape")
            SettingCard {
                SettingToggle(
                    title: "Launch at Login",
                    subtitle: "Start in the menu bar when you log in",
                    isOn: Binding(
                        get: { model.launchAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    )
                )
                #if !NO_LIVE_ACTIVITIES
                if #available(macOS 27.3, *) {
                    SettingDivider()
                    SettingToggle(
                        title: "Live Activities for calls & transfers",
                        subtitle: "Off uses the built-in widgets popover (⌃⌘W)",
                        isOn: Binding(
                            get: { model.useLiveActivitiesForPills },
                            set: { model.useLiveActivitiesForPills = $0 }
                        )
                    )
                }
                #endif
            }
        }
    }

    // MARK: - Shortcuts

    /// Shortcut recorder lists: global hotkeys and mirror-window shortcuts.
    var shortcutsCategory: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    SettingSectionHeader(title: "Global Shortcuts", icon: "keyboard")
                    Spacer(minLength: 0)
                    Button("Reset All") {
                        model.shortcuts.resetAll()
                    }
                    .buttonStyle(FlowActionButtonStyle(tint: .secondary))
                    .frame(width: 86)
                    .disabled(ShortcutAction.allCases.allSatisfy { model.shortcuts.isDefault($0) })
                }

                Text("Click a shortcut, then press new keys. Esc cancels.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
                    .padding(.bottom, 2)

                SettingCard {
                    ForEach(Array(ShortcutAction.allCases.enumerated()), id: \.element) { index, action in
                        if index > 0 {
                            SettingDivider()
                        }
                        ShortcutSettingRow(store: model.shortcuts, action: action)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    SettingSectionHeader(title: "Mirror Shortcuts", icon: "iphone.gen3")
                    Spacer(minLength: 0)
                    Button("Reset All") {
                        model.shortcuts.resetAllMirror()
                    }
                    .buttonStyle(FlowActionButtonStyle(tint: .secondary))
                    .frame(width: 86)
                    .disabled(MirrorShortcutAction.allCases.allSatisfy { model.shortcuts.isMirrorDefault($0) })
                }

                Text("Active while Mirror is focused (Close / Pocket works whenever Mirror is visible). Esc sends Back unless Quick Settings is open.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 2)
                    .padding(.bottom, 2)

                SettingCard {
                    ForEach(Array(MirrorShortcutAction.allCases.enumerated()), id: \.element) { index, action in
                        if index > 0 {
                            SettingDivider()
                        }
                        ShortcutSettingRow(store: model.shortcuts, mirrorAction: action)
                    }
                }
            }
        }
    }

    // MARK: - About

    /// About pane: app identity and version, parsed from the bundle.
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

    private struct AboutFeature: Identifiable {
        let id: String
        let name: String
        let transport: String
        let detail: String
    }

    private static let aboutFeatures: [AboutFeature] = [
        .init(id: "adb", name: "ADB Wi-Fi", transport: "BLE",
              detail: "Resolves wireless ADB port and connects. No daemon on launch."),
        .init(id: "mirror", name: "Mirror", transport: "Wi-Fi / USB",
              detail: "Live screen, input, audio, mic, screenshots, and pocket mode via scrcpy."),
        .init(id: "notifs", name: "Notifications", transport: "BLE",
              detail: "Forwards alerts, calls, quick reply, dismiss, and Live Activities."),
        .init(id: "media", name: "Media", transport: "BLE",
              detail: "Two-way track info and controls. Android to Mac Now Playing on by default."),
        .init(id: "clip", name: "Clipboard", transport: "BLE + HTTP",
              detail: "Syncs text, links, and images. Holds Mac copies when phone screen is off."),
        .init(id: "links", name: "Link timestamps", transport: "BLE",
              detail: "Copied browser video links carry time. YouTube seeks; others show Resume m:ss."),
        .init(id: "stream", name: "Stream", transport: "BLE + LAN",
              detail: "Streams local video files (IINA, VLC, mpv, QuickTime) over Wi-Fi with resume time."),
        .init(id: "files", name: "Files & Mount", transport: "LAN HTTP",
              detail: "Mounts phone storage in Finder. Sends and receives batches via share menu."),
        .init(id: "apk", name: "APK Quick Look", transport: "BLE + Local",
              detail: "Renders APK icons and previews in Finder. Installs to phone without ADB."),
        .init(id: "cli", name: "Agent CLI", transport: "Socket",
              detail: "adbble searches and transfers phone files over the local control socket.")
    ]

    private var featureTableHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("Feature")
                .frame(width: 104, alignment: .leading)
            Text("Link")
                .frame(width: 74, alignment: .leading)
            Text("What it does")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(.secondary)
        .padding(.vertical, 6)
    }

    private func featureTableRow(_ item: AboutFeature) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(item.name)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary.opacity(0.95))
                .frame(width: 104, alignment: .leading)
            Text(item.transport)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .frame(width: 74, alignment: .leading)
            Text(item.detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 7)
    }

    private var appDisplayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "ADB BLE"
    }

    private var appVersion: String {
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
                                get: { model.mirrorTopAppLimit },
                                set: { model.setMirrorTopAppLimit($0) }
                            ),
                            in: 1...12
                        ) {
                            Text("\(model.mirrorTopAppLimit)")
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
                                    epoch: model.iconCacheEpoch,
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

    private func pickMirrorScreenshotFolder() {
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
                    subtitle: model.mediaState.map { "Playing: \($0.track)" }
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
                    subtitle: model.macMediaState.map { "Playing: \($0.track)" }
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

    #if DEBUG
    /// Fake call through the real `activeCall` path (pill + Live Activity).
    /// Accept morphs ringing -> ongoing and the red button ends both, locally.
    /// Debug builds only; compiled out of release.
    var callPreviewCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Call UI Preview", icon: "phone.fill")
            SettingCard {
                SettingRow(
                    title: "Incoming call",
                    subtitle: "Ringing pill. Answer turns it into an ongoing call."
                ) {
                    Button("Simulate") { model.simulateCall(state: "ringing") }
                        .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                        .frame(width: 84)
                        .disabled(model.isStubCall)
                }

                SettingDivider()

                SettingRow(
                    title: "Ongoing call",
                    subtitle: "Collapsed pill with the red hang-up button"
                ) {
                    Button("Simulate") { model.simulateCall(state: "active") }
                        .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                        .frame(width: 84)
                        .disabled(model.isStubCall)
                }

                if model.isStubCall {
                    SettingDivider()

                    SettingRow(
                        title: "Previewing a call",
                        subtitle: model.activeCall?.state == "ringing" ? "Ringing now" : "Ongoing now"
                    ) {
                        Button("End preview") { model.endStubCall() }
                            .buttonStyle(FlowActionButtonStyle(tint: .red))
                            .frame(width: 96)
                    }
                }
            }
        }
    }
    #endif

    var notificationAppsCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Apps & Sounds", icon: "app.badge")
            SettingCard {
                SettingToggle(
                    title: "Forward top apps",
                    subtitle: "Automatically forward your most-used apps. Turn off to forward only pinned apps.",
                    isOn: Binding(
                        get: { model.isTopAppsNotifEnabled },
                        set: { model.setTopAppsNotifEnabled($0) }
                    )
                )

                if model.isTopAppsNotifEnabled {
                    SettingDivider()

                    SettingRow(
                        title: "Top apps",
                        subtitle: "Most-used Android apps included"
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
                }

                SettingDivider()

                PinPhoneAppRow(model: model)

                SettingDivider()

                if !model.topApps.isEmpty {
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
                    Text(model.isGattConnected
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
                        set: { model.setSmartAutoSync($0) }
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

    var clipboardHistoryCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "History", icon: "clock.arrow.circlepath")
            SettingCard {
                SettingRow(
                    title: "Retention",
                    subtitle: "Keep items 1 to 7 days. Pinned items stay."
                ) {
                    Picker(
                        "",
                        selection: Binding(
                            get: { min(7, max(1, model.clipRetentionHours / 24)) },
                            set: { model.setClipRetentionHours($0 * 24) }
                        )
                    ) {
                        ForEach(1...7, id: \.self) { day in
                            Text(day == 1 ? "1 day" : "\(day) days").tag(day)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 96)
                    .accessibilityLabel("Clipboard history retention")
                }

                SettingDivider()

                SettingRow(
                    title: "Clear History",
                    subtitle: "Remove all items on this Mac and the phone"
                ) {
                    Button("Clear") { model.clearClipHistory() }
                        .buttonStyle(FlowActionButtonStyle(tint: .red))
                        .frame(width: 64)
                        .disabled(model.clipFeed.isEmpty)
                        .opacity(model.clipFeed.isEmpty ? 0.4 : 1)
                }
            }
        }
    }

    // MARK: - Link & Files

    var connectionsCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Bluetooth & ADB", icon: "antenna.radiowaves.left.and.right")
            SettingCard {
                SettingToggle(
                    title: "Auto-connect Bluetooth",
                    subtitle: "Connect when the phone is discovered",
                    isOn: $model.autoGattConnect
                )

                SettingDivider()

                SettingToggle(
                    title: "Auto-connect ADB",
                    subtitle: "Connect when the phone ADB port is ready",
                    isOn: $model.autoConnect
                )

                SettingDivider()

                SettingToggle(
                    title: "Update Android app",
                    subtitle: "Install this Mac's bundled app over temporary ADB",
                    isOn: $model.autoUpdatePhoneApp
                )
            }
        }
    }

    var incomingSharesCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Incoming Shares", icon: "arrow.down.doc")
            SettingCard {
                SettingToggle(
                    title: "Auto-accept shares",
                    subtitle: "Save without asking",
                    isOn: $model.isAutoAcceptSharesEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Install shared APKs",
                    subtitle: "Offer install after sending",
                    isOn: $model.isInstallSharedApksEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Preview received files",
                    subtitle: "Quick Look after save",
                    isOn: $model.isPreviewReceivedFilesEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Auto-copy shared images",
                    subtitle: "Single image ≤ 12 MB goes to clipboard",
                    isOn: $model.isAutoCopySharedImageEnabled
                )
            }
        }
    }

    var headlessWebDavCategory: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                SettingSectionHeader(title: "Rclone Sync", icon: "arrow.triangle.2.circlepath")
                Spacer(minLength: 0)
                Button {
                    showAddFolderSync = true
                } label: {
                    Label("Add Folder…", systemImage: "plus")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .sheet(isPresented: $showAddFolderSync) {
                    AddFolderSyncSheet(
                        existingIds: showAddFolderSync ? Set(model.folderSyncRules.map(\.id)) : []
                    ) { rule in
                        model.updateFolderSyncRule(rule)
                    }
                }
            }

            SettingCard {
                if model.folderSyncRules.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.secondary.opacity(0.7))
                        Text("No synced folders")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.92))
                        Text("Click Add Folder… or run adbble sync add <mac-path> <phone-path>")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 18)
                } else {
                    ForEach(Array(model.folderSyncRules.enumerated()), id: \.element.id) { index, rule in
                        if index > 0 { SettingDivider() }
                        FolderSyncSettingsRow(
                            rule: rule,
                            isSyncing: model.activeFolderSyncId == rule.id,
                            canSync: model.isGattConnected && model.activeFolderSyncId == nil,
                            onRun: {
                                Task { await model.runFolderSync(id: rule.id, reason: "manual") }
                            },
                            onPreview: {
                                Task { await model.runFolderSync(id: rule.id, dryRun: true, reason: "manual") }
                            },
                            onTogglePause: {
                                _ = model.setFolderSyncPaused(id: rule.id, paused: !rule.paused)
                            },
                            onReveal: {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: rule.macPath)])
                            },
                            onRemove: {
                                _ = model.removeFolderSyncRule(id: rule.id)
                            }
                        )
                    }
                }
            }

            SettingCard {
                SettingToggle(
                    title: "Open menu bar on sync",
                    subtitle: "Show the widgets popup automatically when folder sync starts",
                    isOn: $model.isFolderSyncAutoOpenEnabled
                )
                SettingDivider()
                SettingToggle(
                    title: "Sync notifications",
                    subtitle: "Notify on start, complete, check, and failure",
                    isOn: $model.isHeadlessSyncNotifyEnabled
                )
                SettingDivider()
                SettingRow(
                    title: "Close idle server",
                    subtitle: "Stop the headless loopback server after inactivity"
                ) {
                    Picker("", selection: $model.headlessIdleMinutes) {
                        ForEach(AppModel.headlessIdleOptions, id: \.self) { min in
                            Text("\(min) min").tag(min)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 92)
                }
                SettingDivider()
                SettingRow(
                    title: "Completion delay",
                    subtitle: "Quiet gap before marking a sync finished"
                ) {
                    Picker("", selection: $model.headlessSettleSeconds) {
                        ForEach(AppModel.headlessSettleOptions, id: \.self) { sec in
                            Text("\(sec) s").tag(sec)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 92)
                }
                if !model.headlessSyncHistory.isEmpty {
                    SettingDivider()
                    SettingRow(
                        title: "Sync history",
                        subtitle: "\(model.headlessSyncHistory.count) recent session(s)"
                    ) {
                        Button("Clear") {
                            model.headlessSyncHistory = []
                            HeadlessSyncRecord.save([])
                        }
                        .buttonStyle(FlowActionButtonStyle(tint: Color(red: 0.86, green: 0.34, blue: 0.32)))
                        .frame(width: 64)
                    }
                }
            }
        }
    }

    var storageCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Storage", icon: "externaldrive")
            SettingCard {
                SettingToggle(
                    title: "Auto-mount Phone Storage",
                    subtitle: "Mount /sdcard in Finder when the phone connects",
                    isOn: $model.isAutoMountStorageEnabled
                )

                SettingDivider()

                SettingToggle(
                    title: "Mac WebDAV Server",
                    subtitle: "Share Mac folders with Android file apps",
                    isOn: $model.macShareEnabled
                )

                if model.macShareEnabled {
                    SettingDivider()

                    SettingRow(
                        title: "Folders",
                        subtitle: macShareFoldersSubtitle
                    ) {
                        Picker("", selection: $model.macShareScopeRaw) {
                            Text("Curated").tag(LocalMacFs.Scope.curated.rawValue)
                            Text("Home").tag(LocalMacFs.Scope.home.rawValue)
                            Text("Custom").tag(LocalMacFs.Scope.custom.rawValue)
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(width: 112)
                        .accessibilityLabel("Shared folders")
                    }

                    if model.macShareScopeRaw == LocalMacFs.Scope.custom.rawValue {
                        SettingDivider()

                        SettingRow(
                            title: "Folder",
                            subtitle: model.macShareCustomPath ?? "Not picked yet"
                        ) {
                            Button("Pick") { pickMacShareFolder() }
                                .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                                .frame(width: 64)
                        }
                    }

                    SettingDivider()

                    SettingToggle(
                        title: "Read only",
                        subtitle: "Block uploads, deletes, and renames",
                        isOn: $model.macShareReadOnly
                    )

                    SettingDivider()

                    SettingToggle(
                        title: "Block when Mac is locked",
                        subtitle: "Deny access while the screen is locked",
                        isOn: $model.macShareRequireUnlocked
                    )

                    SettingDivider()

                    MacShareEndpointRow(
                        endpointURL: model.macSharePublicURL,
                        hostIP: model.macShareBindIP,
                        errorText: model.macShareLastError,
                        password: model.macShareToken,
                        isGattConnected: model.isGattConnected,
                        onSendToPhone: { model.sendMacShareToPhone() })
                }
            }
        }
    }

    private var macShareFoldersSubtitle: String {
        switch model.macShareScopeRaw {
        case LocalMacFs.Scope.home.rawValue:
            return "Home folder. Hidden files stay hidden."
        case LocalMacFs.Scope.custom.rawValue:
            return "One folder you pick."
        default:
            return "Downloads, Desktop, Documents, Pictures"
        }
    }

    private func pickMacShareFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Share"
        if panel.runModal() == .OK, let url = panel.url {
            model.macShareCustomPath = url.path
        }
    }
}

/// Sidebar row: color-coded icon badge, title, rounded selection/hover fill.
private struct SettingsSidebarRow: View {
    let pane: SettingsPane
    let isSelected: Bool
    let onSelect: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                SettingsPaneBadge(pane: pane, size: 22)
                Text(pane.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary.opacity(isSelected ? 0.98 : 0.88))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(isSelected ? 0.10 : (isHovered ? 0.055 : 0)))
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Isolated so stream state reads stay in this subtree, not the whole tab.
private struct StreamHandoverSettingsRow: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingToggle(
                title: "Smart Stream",
                subtitle: "Offer local video files to your phone when paused",
                tooltip: "Works with IINA, VLC, mpv, QuickTime, Infuse, and Elmedia. Hit play on Mac to clear an untapped offer. Browser videos use copied-link notifications instead.",
                isOn: $model.isAutoVideoHandoverEnabled
            )
            SettingDivider()
            SettingToggle(
                title: "Send playback timestamp",
                subtitle: "Include your current position in local streams and copied browser links",
                isOn: $model.streamSendResumePos
            )
            SettingDivider()
            SettingToggle(
                title: "Cancel offer on resume",
                subtitle: "Clear an untapped phone offer when you hit play on Mac again",
                isOn: $model.streamCancelOnResume
            )
            SettingDivider()
            SettingRow(
                title: "Close untapped offer",
                subtitle: "Remove the phone notification if you don’t open it"
            ) {
                Picker("", selection: $model.streamOfferTTLMinutes) {
                    ForEach(AppModel.streamOfferTTLOptions, id: \.self) { min in
                        Text("\(min) min").tag(min)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 92)
            }
            SettingDivider()
            SettingRow(
                title: "Close idle stream",
                subtitle: "Stop the Mac stream server after no video data is fetched"
            ) {
                Picker("", selection: $model.streamIdleMinutes) {
                    ForEach(AppModel.streamIdleOptions, id: \.self) { min in
                        Text("\(min) min").tag(min)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 92)
            }
        }
    }
}

/// Address and copy buttons for the Mac share rows in Transfer and Mount.
private struct MacShareEndpointRow: View {
    let endpointURL: String?
    /// Bare LAN IP. File-manager forms take hostname and port in separate
    /// fields (Material Files rejects a full URL there), so Copy host
    /// copies the IP alone; the port stays visible in endpointURL above.
    let hostIP: String?
    let errorText: String?
    let password: String
    let isGattConnected: Bool
    let onSendToPhone: () -> Void

    @State private var copiedHost = false
    @State private var copiedPass = false

    private var canSend: Bool { endpointURL != nil && isGattConnected }

    private var statusText: String {
        endpointURL ?? errorText ?? (isGattConnected ? "Starting server..." : "Phone not connected.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(statusText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                Button("Send to phone") { onSendToPhone() }
                    .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                    .frame(maxWidth: .infinity)
                    .disabled(!canSend)
                    .help("Send the address and password to the phone over Bluetooth")

                Button(copiedHost ? "Copied" : "Copy host") { copy(hostIP, isPass: false) }
                    .buttonStyle(FlowActionButtonStyle(tint: copiedHost ? .green : .secondary))
                    .frame(maxWidth: .infinity)
                    .disabled(hostIP == nil)
                    .help("Bare IP for the Hostname field. Port is in the address above.")

                Button(copiedPass ? "Copied" : "Copy password") { copy(password, isPass: true) }
                    .buttonStyle(FlowActionButtonStyle(tint: copiedPass ? .green : .secondary))
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 8)
    }

    private func copy(_ value: String?, isPass: Bool) {
        guard let value else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        if isPass { copiedPass = true } else { copiedHost = true }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            if isPass { copiedPass = false } else { copiedHost = false }
        }
    }
}

private struct FolderSyncSettingsRow: View {
    let rule: FolderSyncRule
    let isSyncing: Bool
    let canSync: Bool
    let onRun: () -> Void
    let onPreview: () -> Void
    let onTogglePause: () -> Void
    let onReveal: () -> Void
    let onRemove: () -> Void

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    private var effectiveStatus: FolderSyncRule.Status {
        rule.effectiveStatus(isSyncing: isSyncing)
    }

    private var phonePath: String {
        FolderSyncRule.normalizedPhonePath(rule.phonePath)
    }

    private var statusText: String {
        if isSyncing { return "Syncing…" }
        if rule.paused { return "Paused" }
        if effectiveStatus == .waitingPhone { return "Waiting for phone" }
        if effectiveStatus == .error { return rule.lastDetail ?? "Error" }
        if let last = rule.lastRunAt {
            return Self.relativeFormatter.localizedString(for: last, relativeTo: Date())
        }
        return rule.lastDetail ?? "Ready"
    }

    private var triggerIcon: String? {
        rule.intervalMinutes > 0 ? "clock" : "link"
    }

    var body: some View {
        HStack(alignment: .center, spacing: 11) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(effectiveStatus.uiColor.opacity(0.14))
                    .frame(width: 28, height: 28)
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(effectiveStatus.uiColor.opacity(0.24), lineWidth: 0.75)
                    )
                    .overlay {
                        Image(systemName: isSyncing ? "arrow.triangle.2.circlepath" : "folder.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(effectiveStatus.uiColor)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                Image(systemName: effectiveStatus.symbolName)
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(effectiveStatus.uiColor)
                    .padding(1)
                    .background(Color(nsColor: .windowBackgroundColor), in: Circle())
            }
            .frame(width: 30, height: 30)
            .help(effectiveStatus.displayName)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(rule.displayName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.96))
                        .lineLimit(1)
                    Image(systemName: rule.mode.symbolName)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 12)
                }
                HStack(spacing: 4) {
                    Text(phonePath)
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(statusText)
                        .foregroundStyle(effectiveStatus == .error ? Color.red : Color.secondary)
                }
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .help("\(rule.mode.displayName) · \(rule.macPath) ↔ \(phonePath)")

            Spacer(minLength: 8)

            SettingTag(
                icon: triggerIcon,
                text: rule.triggerLabel
            )
            .help(rule.triggerDescription)

            HStack(spacing: 2) {
                SettingIconButton(
                    symbol: "arrow.triangle.2.circlepath",
                    help: "Sync now",
                    isDisabled: !canSync,
                    action: onRun
                )
                SettingIconMenu(symbol: "ellipsis") {
                    Button("Preview (--dry-run)", action: onPreview)
                        .disabled(!canSync)
                    Button(rule.paused ? "Resume schedule" : "Pause schedule", action: onTogglePause)
                    Button("Reveal in Finder", action: onReveal)
                    Divider()
                    Button("Remove rule", role: .destructive, action: onRemove)
                }
            }
        }
        .frame(minHeight: 46)
        .padding(.vertical, 9)
    }
}

private struct AddFolderSyncSheet: View {
    @Environment(\.dismiss) private var dismiss
    let existingIds: Set<String>
    let onSave: (FolderSyncRule) -> Void

    @State private var macPath = ""
    @State private var phonePath = ""
    @State private var mode: FolderSyncRule.Mode = .pull
    @State private var intervalMinutes = 180

    private static let intervals: [(String, Int)] = [
        ("Manual", 0), ("30 min", 30), ("1 hour", 60),
        ("3 hours", 180), ("12 hours", 720), ("24 hours", 1440), ("3 days", 4320)
    ]

    private var canSave: Bool {
        let trimmedPhone = phonePath.trimmingCharacters(in: .whitespacesAndNewlines)
        return !macPath.isEmpty && !trimmedPhone.isEmpty && !trimmedPhone.split(separator: "/").contains("..")
    }

    private var modeSubtitle: String {
        switch mode {
        case .pull: return "Copies new files from the phone to the Mac"
        case .copy: return "Copies new files from the Mac to the phone"
        case .bisync: return "Two-way sync between both folders"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.gradient)
                    )
                VStack(alignment: .leading, spacing: 1) {
                    Text("Add Synced Folder")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Pair a folder on this Mac with a folder on your phone.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            SettingCard {
                SettingRow(
                    title: "Mac folder",
                    subtitle: macPath.isEmpty ? "Choose a folder on this Mac" : macPath
                ) {
                    Button("Choose…") { pickFolder() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                SettingDivider()
                SettingRow(
                    title: "Phone folder",
                    subtitle: "Path on the phone, for example /Pictures/Sync"
                ) {
                    TextField("/Pictures/Folder", text: $phonePath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 168)
                        .accessibilityLabel("Phone folder")
                }
                SettingDivider()
                SettingRow(title: "Mode", subtitle: modeSubtitle) {
                    Picker("Mode", selection: $mode) {
                        Text("Pull (Phone → Mac)").tag(FolderSyncRule.Mode.pull)
                        Text("Copy (Mac → Phone)").tag(FolderSyncRule.Mode.copy)
                        Text("Two-way (Bisync)").tag(FolderSyncRule.Mode.bisync)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 165)
                    .accessibilityLabel("Mode")
                }
                SettingDivider()
                SettingRow(
                    title: "Schedule",
                    subtitle: "Runs on connect and repeats while connected"
                ) {
                    Picker("Schedule", selection: $intervalMinutes) {
                        ForEach(Self.intervals, id: \.1) { label, mins in
                            Text(label).tag(mins)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 100)
                    .accessibilityLabel("Schedule")
                }
            }

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Folder") { save() }
                    .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                    .frame(width: 96)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .opacity(canSave ? 1 : 0.45)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    private func save() {
        let cleanPhone = FolderSyncRule.normalizedPhonePath(
            phonePath.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let rule = FolderSyncRule(
            id: FolderSyncRule.uniqueSlug(from: macPath, existingIds: existingIds),
            macPath: macPath,
            phonePath: cleanPhone,
            mode: mode,
            intervalMinutes: intervalMinutes,
            paused: false,
            readOnly: false,
            applyVisuals: true,
            lastRunAt: nil,
            lastStatus: .waitingPhone,
            lastDetail: "Ready",
            lastFileCount: nil,
            lastBytes: nil
        )
        onSave(rule)
        dismiss()
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            macPath = url.path
            if phonePath.isEmpty {
                phonePath = "/\(url.lastPathComponent)"
            }
        }
    }
}
