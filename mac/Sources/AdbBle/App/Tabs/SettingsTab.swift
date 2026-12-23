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
    case adb

    var id: String { rawValue }

    enum Section: String, CaseIterable, Identifiable {
        case app = "App"
        case phone = "Phone"
        case connection = "Connection"

        var id: String { rawValue }

        var panes: [SettingsPane] {
            switch self {
            case .app: return [.general, .shortcuts, .about]
            case .phone: return [.mirror, .notifications, .clipboard]
            case .connection: return [.adb]
            }
        }
    }

    var title: String {
        switch self {
        case .general: return "General"
        case .shortcuts: return "Shortcuts"
        case .about: return "About"
        case .mirror: return "Mirror"
        case .notifications: return "Notifications"
        case .clipboard: return "Clipboard"
        case .adb: return "ADB & Transfer"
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
        case .adb: return "arrow.up.arrow.down"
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
        case .adb: return Color(red: 0.28, green: 0.48, blue: 0.84)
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
    @State private var selection: SettingsPane

    init(model: AppModel, initialPane: SettingsPane = .general) {
        self.model = model
        _selection = State(initialValue: initialPane)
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
            AIAgenticSection(isEnabled: $model.aiAgentControlEnabled)
            phonesCategory
            systemCategory
        case .shortcuts:
            shortcutsCategory
        case .about:
            aboutCategory
        case .mirror:
            mirrorCategory
        case .notifications:
            notificationsCategory
            notificationAppsCategory
            #if DEBUG
            callPreviewCategory
            #endif
        case .clipboard:
            clipboardCategory
        case .adb:
            connectionCategory
            transfersCategory
        }
    }

    // MARK: - Settings Categories

    /// Shortcut recorder list: every global hotkey the menu bar process owns.
    var shortcutsCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Global Shortcuts", icon: "keyboard")
            Text("Click a shortcut, then press a key combination with ⌃ ⌥ ⇧ or ⌘. Esc cancels. Changes apply immediately.")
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
                SettingDivider()
                SettingRow(
                    title: "Reset All",
                    subtitle: "Restore every shortcut to its default"
                ) {
                    Button("Reset") {
                        model.shortcuts.resetAll()
                    }
                    .buttonStyle(FlowActionButtonStyle(tint: .secondary))
                    .frame(width: 68)
                    .disabled(ShortcutAction.allCases.allSatisfy { model.shortcuts.isDefault($0) })
                }
            }
        }
    }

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
                Text("Phone bridge over Bluetooth and Wi-Fi ADB.")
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
                    subtitle: "Runs in the menu bar. Settings opens only when you ask and frees its memory when closed."
                ) {
                    EmptyView()
                }
            }
        }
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
                    tooltip: "When off, every incoming share waits for Accept or Reject in the transfer indicator before saving to Downloads."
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
                    tooltip: "A sent .apk ends with an Install button in the transfer indicator. The install runs over one temporary ADB session."
                ) {
                    Toggle("", isOn: $model.isInstallSharedApksEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Preview Received Images & PDFs",
                    subtitle: "Open a shared image or PDF in Quick Look",
                    tooltip: "A single image or PDF shared from the phone opens in Quick Look as soon as it lands. The file still lands in Downloads."
                ) {
                    Toggle("", isOn: $model.isPreviewReceivedFilesEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Mac WebDAV Server",
                    subtitle: "Expose Mac folders to Android file apps over WebDAV",
                    tooltip: "Runs a local WebDAV server while Android is connected. Stops on disconnect or Mac sleep."
                ) {
                    Toggle("", isOn: $model.macShareEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel("Mac WebDAV Server")
                }

                if model.macShareEnabled {
                    SettingDivider()

                    SettingRow(
                        title: "Folders",
                        subtitle: macShareFoldersSubtitle,
                        tooltip: "Home shares everything in your home folder except hidden dotfiles. Custom shares one folder you pick."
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
                        SettingRow(title: "Folder", subtitle: model.macShareCustomPath ?? "Not picked yet") {
                            Button("Pick") { pickMacShareFolder() }
                                .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                                .frame(width: 64)
                        }
                    }

                    SettingDivider()

                    SettingRow(
                        title: "Read only",
                        subtitle: "Allow browsing and streaming, block writes",
                        tooltip: "Rejects uploads, deletes, and renames from Android."
                    ) {
                        Toggle("", isOn: $model.macShareReadOnly)
                            .labelsHidden()
                            .controlSize(.small)
                    }

                    SettingDivider()

                    SettingRow(
                        title: "Block when Mac is locked",
                        tooltip: "Denies all WebDAV access while the Mac screen is locked."
                    ) {
                        Toggle("", isOn: $model.macShareRequireUnlocked)
                            .labelsHidden()
                            .controlSize(.small)
                    }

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
            return "Everything in your home folder. Hidden files stay hidden."
        case LocalMacFs.Scope.custom.rawValue:
            return "One folder you pick."
        default:
            return "Downloads, Desktop, Documents and Pictures"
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

    var notificationsCategory: some View {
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

                SettingDivider()

                StreamHandoverSettingsRow(model: model)
            }
        }
    }

    #if DEBUG
    /// Fake call through the real `activeCall` path (pill + Live Activity).
    /// Accept morphs ringing → ongoing and the red button ends both, locally.
    /// Debug builds only; compiled out of release.
    var callPreviewCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Call UI Preview", icon: "phone.fill")
            SettingCard {
                SettingRow(
                    title: "Incoming call",
                    subtitle: "Ringing pill — answer to morph to the ongoing call",
                    tooltip: "Shows the real call pill (or Live Activity on macOS 27.3+) exactly as a phone call does. Green answers, red declines. Nothing is sent to your phone."
                ) {
                    Button("Simulate") { model.simulateCall(state: "ringing") }
                        .buttonStyle(FlowActionButtonStyle(tint: .accentColor))
                        .frame(width: 84)
                        .disabled(model.isStubCall)
                }

                SettingDivider()

                SettingRow(
                    title: "Ongoing call",
                    subtitle: "Collapsed pill with the red hang-up button",
                    tooltip: "Shows the in-call pill directly, as after answering. Red ends the preview."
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
            SettingSectionHeader(title: "Notification Apps & Sounds", icon: "app.badge")
            Text("Choose which Android apps can send notifications and set each app’s sound.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .padding(.leading, 2)
                .padding(.bottom, 2)

            SettingCard {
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

    var mirrorCategory: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingSectionHeader(title: "Mirror", icon: "iphone")
            SettingCard {
                SettingRow(
                    title: "Focus mirror on hover",
                    subtitle: "Hover to focus and wake; move away to unfocus. Off = click to focus."
                ) {
                    Toggle("", isOn: $model.isMirrorHoverFocusEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Keep phone screen off",
                    subtitle: "Turns off the physical display while mirroring."
                ) {
                    Toggle("", isOn: $model.isMirrorScreenOffEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Always on top",
                    subtitle: "Keep the mirror window above other apps."
                ) {
                    Toggle("", isOn: $model.isMirrorAlwaysOnTop)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Auto pocket when phone sleeps",
                    subtitle: "Pocket after 15 s asleep; unpocketing wakes it."
                ) {
                    Toggle("", isOn: $model.isMirrorAutoPocketEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Always on pocket mode",
                    subtitle: "Open the mirror pocketed at launch. Click Remove to close it."
                ) {
                    Toggle("", isOn: $model.isMirrorPocketAlwaysEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Forward Mac microphone",
                    subtitle: "Send Mac mic to phone for calls and voice notes, and hear VoIP call audio (e.g. WhatsApp) from the phone on the Mac too. Android 13+, applies when a mirror starts.",
                    tooltip: "Runs a shell-run microphone injector on the phone over a separate ADB reverse tunnel while the mirror is live. The phone's microphone input receives your Mac microphone."
                ) {
                    Toggle("", isOn: $model.isMirrorMicForwardingEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Close app when mirror closes",
                    subtitle: "Single-app mirror closes the app instead of moving it back to the phone screen."
                ) {
                    Toggle("", isOn: $model.isMirrorCloseAppOnExitEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Show mirrored app in Dock",
                    subtitle: "Single-app mirror shows the phone app's icon in the Dock. Off = menu-bar only, no Dock icon."
                ) {
                    Toggle("", isOn: $model.isMirrorDockIconEnabled)
                        .labelsHidden()
                        .controlSize(.small)
                }

                SettingDivider()

                SettingRow(
                    title: "Stream quality",
                    subtitle: "Auto drops to 30 fps on low phone battery."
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

                SettingDivider()

                SettingRow(
                    title: "Window size",
                    subtitle: "Mirror panel height in points."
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
            }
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
