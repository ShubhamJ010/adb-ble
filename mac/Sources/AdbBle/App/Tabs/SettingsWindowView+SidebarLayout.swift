import SwiftUI

extension SettingsWindowView {
    var selection: SettingsPane {
        get { navigation.selection }
        nonmutating set { navigation.selection = newValue }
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

    var sidebar: some View {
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

    var paneArea: some View {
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
    var paneContent: some View {
        switch selection {
        case .general:
            phonesCategory
            systemCategory
            AIAgenticSection(isEnabled: Binding(get: { model.settings.aiAgentControlEnabled }, set: { model.settings.aiAgentControlEnabled = $0 }))
            EventBridgeSection(events: model.events, isGattConnected: model.link.isGattConnected)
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

    func phoneSubtitle(for record: SetupDeviceRecord) -> String {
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
                        get: { model.device.launchAtLogin },
                        set: { model.device.setLaunchAtLogin($0) }
                    )
                )
                #if !NO_LIVE_ACTIVITIES
                if #available(macOS 27.3, *) {
                    SettingDivider()
                    SettingToggle(
                        title: "Live Activities for calls & transfers",
                        subtitle: "Off uses the built-in widgets popover (⌃⌘W)",
                        isOn: Binding(
                            get: { model.settings.useLiveActivitiesForPills },
                            set: { model.settings.useLiveActivitiesForPills = $0 }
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
}
