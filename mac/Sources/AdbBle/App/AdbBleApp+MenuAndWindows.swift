import AppKit
import CoreServices
import SwiftUI

@MainActor
extension AppDelegate {
    static func main() {
        #if DEBUG
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot"), idx + 1 < CommandLine.arguments.count {
            let outPath = CommandLine.arguments[idx + 1]
            let basicPath = outPath.replacingOccurrences(of: ".png", with: "_basic.png")
            takeSnapshot(to: basicPath, hasAdb: false)
            takeSnapshot(to: outPath, hasAdb: true)
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-devices"), idx + 1 < CommandLine.arguments.count {
            let switcherPath = CommandLine.arguments[idx + 1]
            let gattPath = switcherPath.replacingOccurrences(of: ".png", with: "_gatt.png")
            takeDeviceSwitcherSnapshot(to: switcherPath, gatt: false)
            takeDeviceSwitcherSnapshot(to: gattPath, gatt: true)
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-clip"), idx + 1 < CommandLine.arguments.count {
            takeClipSnapshot(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-spotlight"), idx + 1 < CommandLine.arguments.count {
            takeSpotlightSnapshot(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-settings"), idx + 1 < CommandLine.arguments.count {
            let basePath = CommandLine.arguments[idx + 1]
            for pane in SettingsPane.allCases {
                let panePath = basePath.replacingOccurrences(of: ".png", with: "_\(pane.rawValue).png")
                takeSettingsSnapshot(to: panePath, pane: pane)
            }
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-setup"), idx + 1 < CommandLine.arguments.count {
            takeSetupSnapshots(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-whats-new"), idx + 1 < CommandLine.arguments.count {
            takeWhatsNewSnapshot(to: CommandLine.arguments[idx + 1])
            return
        }
        if let idx = CommandLine.arguments.firstIndex(of: "--snapshot-live-activity"), idx + 1 < CommandLine.arguments.count {
            #if !NO_LIVE_ACTIVITIES
            if #available(macOS 27.3, *) {
                takeLiveActivitySnapshot(to: CommandLine.arguments[idx + 1])
            }
            #endif
            return
        }
        #endif
        let app = NSApplication.shared
        let delegate = AppDelegate()
        AppDelegate.instance = delegate
        app.delegate = delegate
        app.run()
    }

    static func makeMainMenu() -> NSMenu {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "AdbBle"
        let appMenu = NSMenu(title: appName)
        appMenu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettingsTab), keyEquivalent: ","))
        appMenu.addItem(NSMenuItem(title: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        let appMenuItem = NSMenuItem()
        appMenuItem.submenu = appMenu
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        let editMenuItem = NSMenuItem()
        editMenuItem.submenu = editMenu
        let mainMenu = NSMenu()
        mainMenu.addItem(appMenuItem)
        mainMenu.addItem(editMenuItem)
        return mainMenu
    }

    @objc func openSettingsTab() {
        showSettingsWindow()
    }

    /// Opens the on-demand Settings window. The window and its SwiftUI tree
    /// are built only on first open; closing it frees them (`settingsWindow`
    /// returns to nil and the app goes back to menu-bar-only).
    func showSettingsWindow(initialPane: SettingsPane = .general) {
        if isMenuBarPanelShown {
            closePopover()
        }
        spotlightClipboard?.hide()
        let controller = settingsWindow ?? SettingsWindowController(model: model) { [weak self] closed in
            self?.settingsWindowDidClose(closed)
        }
        settingsWindow = controller
        controller.show(initialPane: initialPane)
    }

    func settingsWindowDidClose(_ controller: SettingsWindowController) {
        // Ignore a stale close callback: Settings may have been reopened first.
        guard settingsWindow === controller, !controller.isVisible else { return }
        settingsWindow = nil
        if mirrorPanel?.keepsRegularActivation != true {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    /// Opens the borderless floating setup wizard. The window and its SwiftUI
    /// tree are built only when setup is presented (first launch with no phone,
    /// or a Settings action) and freed when it closes.
    func showSetupWindow() {
        if isMenuBarPanelShown {
            closePopover()
        }
        spotlightClipboard?.hide()
        let controller = setupWindow ?? SetupWindowController(model: model) { [weak self] closed in
            self?.setupWindowDidClose(closed)
        }
        setupWindow = controller
        controller.show()
    }

    func hideSetupWindow() {
        setupWindow?.hide()
    }

    func setupWindowDidClose(_ controller: SetupWindowController) {
        // Ignore a stale close callback: setup may have been reopened first.
        guard setupWindow === controller, !controller.isVisible else { return }
        setupWindow = nil
    }

    /// Shows the bundled release notes once per update. Fresh installs with the
    /// setup wizard presented mark the notes seen so onboarding does not trigger
    /// them after it closes; README promises What's New only after an update.
    func showWhatsNewIfNeeded() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        guard let release = WhatsNewStore.currentRelease(version: version),
              WhatsNewStore.shouldShow(release: release, version: version) else { return }
        if setupWindow?.isVisible == true || model.setup.isPresented {
            WhatsNewStore.markSeen(release: release, version: version)
            return
        }
        presentWhatsNew(release, version: version)
    }

    func presentWhatsNew(_ release: WhatsNewRelease, version: String) {
        if whatsNewWindow?.isVisible == true { return }
        WhatsNewStore.markSeen(release: release, version: version)
        let controller = WhatsNewWindowController(release: release, version: version) { [weak self] closed in
            self?.whatsNewWindowDidClose(closed)
        }
        whatsNewWindow = controller
        controller.show()
    }

    func whatsNewWindowDidClose(_ controller: WhatsNewWindowController) {
        guard whatsNewWindow === controller else { return }
        whatsNewWindow = nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = Self.makeMainMenu()

        configureStatusItem()

        configureLaunchCallbacks()

        observeMenuIcon()
        previousActiveWidgetIDs = Set(ActivityWidget.activeIDs(in: model))
        observeWidgets()
        observeMirrorState()
        #if !NO_LIVE_ACTIVITIES
        if #available(macOS 27.3, *) {
            let manager = LiveActivityManager(model: model)
            liveActivities = manager
            manager.start()
        }
        #endif
        #if DEBUG
        // Manual stub trigger (`scripts/simulate-call.sh`, debug builds only):
        // launch with `--simulate-call ringing|active` to drive the real call UI.
        if let idx = CommandLine.arguments.firstIndex(of: "--simulate-call"),
           idx + 1 < CommandLine.arguments.count {
            let state = CommandLine.arguments[idx + 1]
            if state == "ringing" || state == "active" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                    self?.model.notifications.simulateCall(state: state)
                }
            }
        }
        #endif
        if mirrorSession.hasPendingDeviceRestore {
            if model.device.isAdbConnected {
                mirrorSession.restorePendingDeviceState()
            } else {
                observeMirrorAdb()
            }
        }
        setupDistributedNotifications()
        registerMasterHotKeys()
        // Register UNUserNotificationCenter delegate and categories on launch so
        // native banner actions work even before any clipboard notification fires.
        _ = MacNotificationHub.shared
        apkIcons.start()
        claimAPKDefaultHandler()
        // First launch with no registered phone opens onboarding in the floating wizard.
        model.setup.startIfNeeded()
        showWhatsNewIfNeeded()
        observeMirrorPocketAlways()
        if model.settings.isMirrorPocketAlwaysEnabled {
            DispatchQueue.main.async { [weak self] in
                self?.showMirrorWindow(targetPackage: nil, pocketed: true, idlePocket: true)
            }
        }
    }
    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
            let drop = StatusDropView(frame: button.bounds)
            drop.autoresizingMask = [.width, .height]
            drop.onOpen = { [weak self] in self?.togglePopover(nil) }
            drop.onSecondaryClick = { [weak self] in self?.showDeviceSwitcher() }
            drop.onFiles = { [weak self] urls in
                guard let self else { return }
                self.model.transferStore.shareToPhone(urls)
            }
            button.addSubview(drop)
            statusDropView = drop
        }
        self.statusItem = item
    }

    private func configureLaunchCallbacks() {
        // CLI `adbble mirror` and the dock tile open/close the window; the window lives here.
        model.onOpenSettings = { [weak self] in
            self?.showSettingsWindow()
        }
        model.setup.onPresent = { [weak self] in
            self?.showSetupWindow()
        }
        model.setup.onDismiss = { [weak self] in
            self?.hideSetupWindow()
        }
        model.device.mirrorWindowRequest = { [weak self] request in
            guard let self else { return }
            if request.open {
                self.showMirrorWindow(targetPackage: request.targetPackage)
            } else {
                self.mirrorPanel?.hide()
            }
        }
        IconCache.shared.onAppIconStored = { [weak model] pkg in
            guard let model, model.settings.isSpotlightAppsEnabled,
                  let installed = model.appList.phoneInstalledApps.first(where: { $0.pkg == pkg })
            else { return }
            SpotlightAppIndexer.shared.updateIcon(for: installed, deviceName: model.device.deviceName ?? "Android")
        }
        model.device.onMirrorDisplayPower = { [weak self] on, delay in
            self?.mirrorSession.setDisplayPower(on: on, after: delay)
        }
        // Mac copies while mirror-live route native (ADR-0014).
        model.device.onMirrorMacClip = { [weak self] text in
            self?.mirrorSession.sendMacClipboard(text)
        }
    }


    /// Once per install: make AdbBle the default opener for `.apk` files
    /// (double-click installs on the phone) instead of an archive app.
    /// One-time only, so a later user choice in Get Info is respected.
    func claimAPKDefaultHandler() {
        let key = "didClaimAPKDefaultHandler"
        guard !UserDefaults.standard.bool(forKey: key),
              let bundleID = Bundle.main.bundleIdentifier else { return }
        // Persist only on success, so a failed first-launch claim retries next launch.
        let statuses = ["com.android.package-archive", "public.archive.apk"].map {
            LSSetDefaultRoleHandlerForContentType($0 as CFString, .all, bundleID as CFString)
        }
        if statuses.contains(noErr) { UserDefaults.standard.set(true, forKey: key) }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        model.control.ensureControlServer()
        model.folderSyncSession.startFolderSyncScheduler()
    }

    func applicationWillTerminate(_ notification: Notification) {
        unregisterMasterHotKeys()
        // Stop scrcpy first: a mirror process must not outlive the app.
        mirrorPanel?.shutdown()
        // Drop the GATT link so the Android stops believing the Mac is still
        // attached and resumes advertising for the next launch.
        model.ble.disconnectGatt()
    }

    func setupDistributedNotifications() {
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: NSNotification.Name("in.sj010.adbble.pull"), object: nil, queue: .main) { [weak self] _ in
            self?.model.clipboard.pullClipboard()
        }
        center.addObserver(forName: NSNotification.Name("in.sj010.adbble.push"), object: nil, queue: .main) { [weak self] _ in
            self?.model.clipboard.pushClipboard()
        }
        center.addObserver(forName: NSNotification.Name("in.sj010.adbble.refresh"), object: nil, queue: .main) { [weak self] _ in
            self?.model.clipboard.refreshClipboard()
        }
        center.addObserver(forName: NSNotification.Name("in.sj010.adbble.mount"), object: nil, queue: .main) { [weak self] _ in
            self?.model.storage.toggleStorageMount()
        }
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        if let pkg = SpotlightAppIndexer.package(from: userActivity) {
            showMirrorWindow(targetPackage: pkg)
            return true
        }
        return false
    }

}
