import AppKit
import Carbon.HIToolbox
import CoreServices
import SwiftUI

@MainActor
extension AppDelegate {
    func showPopover(mode: PopoverMode = .full, openNotifications: Bool = false) {
        guard let button = statusItem?.button else { return }

        spotlightClipboard?.hide()
        popoverMode = mode
        menuBarPanel?.forceCloseImmediate()

        let screen = button.window?.screen
            ?? button.window.flatMap { win in NSScreen.screens.first { $0.frame.intersects(win.frame) } }
            ?? NSScreen.main

        if openNotifications {
            model.isNotificationsPresented = true
        } else if model.isNotificationsPresented {
            model.clearMenuBarNotifications()
        }
        if !model.isAdbConnected && !model.isAdbAutoConnectBlocked {
            Task { @MainActor [model] in
                _ = await model.syncExternalAdbConnection(startDaemonIfNeeded: false)
            }
        }

        let shadeState = ShadeAnimationState()
        let flightState = MenuBarBatteryFlightState()
        let rootView = MenuBarView(
            model: model,
            screenHeight: screen?.visibleFrame.height,
            shadeState: shadeState,
            batteryFlightState: flightState,
            mode: mode,
            widgetFocus: widgetFocus,
            onMirror: { [weak self] target in self?.handleMirrorAction(targetPackage: target) },
            onAudioOnly: { [weak self] in self?.handleAudioOnlyAction() },
            onClipboardHistory: { [weak self] in self?.openSpotlightClipboard() },
            onHeightChange: { [weak self] height, contentHeight in
                guard let self else { return }
                if Thread.isMainThread {
                    self.resizePopover(toHeight: height, contentHeight: contentHeight)
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.resizePopover(toHeight: height, contentHeight: contentHeight)
                    }
                }
            }
        )

        let controller = MenuBarPanelController(
            rootView: rootView,
            shadeState: shadeState,
            flightState: flightState,
            anchorButton: button,
            onStatusTitleHidden: { [weak self] hidden in
                guard let self else { return }
                self.isStatusTitleHiddenForFlight = hidden
                self.applyStatusItem()
            },
            onRevealProgress: { [weak self] progress in
                guard let self else { return }
                self.statusFlightRevealProgress = progress
                self.statusActivePillView?.alphaValue = progress
                self.statusActiveChevronView?.alphaValue = progress
            },
            onDidClose: { [weak self] in
                guard let self else { return }
                self.lastCloseTime = Date()
                self.menuBarPanel = nil
                self.popoverMode = .full
                self.wasAutoOpenedPopover = false
                self.model.isNotificationsPresented = false
            }
        )
        menuBarPanel = controller
        controller.show(
            pctText: model.batteryPct.map(String.init),
            tint: flightBatteryTint,
            allowFlight: canFlyBatteryPct
        )
    }

    func resizePopover(toHeight height: CGFloat, contentHeight: CGFloat) {
        guard height > 0 else { return }
        menuBarPanel?.resize(toHeight: height, contentHeight: contentHeight)
    }

    func closePopover() {
        // Debounce from close start, not didClose: rapid reopen must not race
        // the pending close callback.
        lastCloseTime = Date()
        if let menuBarPanel {
            menuBarPanel.close(
                pctText: model.batteryPct.map(String.init),
                tint: flightBatteryTint,
                allowFlight: canFlyBatteryPct
            )
        }
    }

    /// Opens the same Spotlight clipboard panel as the global clipboard hotkey.
    func openSpotlightClipboard() {
        let controller = spotlightClipboard ?? SpotlightClipboardController(model: model)
        spotlightClipboard = controller
        closePopover()
        controller.show()
    }

    func toggleSpotlightClipboard() {
        let controller = spotlightClipboard ?? SpotlightClipboardController(model: model)
        spotlightClipboard = controller
        if controller.isVisible {
            controller.hide()
        } else {
            closePopoverIfShown()
            controller.show()
        }
    }

    func closePopoverIfShown() {
        guard isMenuBarPanelShown else { return }
        closePopover()
    }

    // MARK: - Global hotkeys (configurable in Settings → Shortcuts)

    func toggleNotificationsPopover() {
        wasAutoOpenedPopover = false
        if isMenuBarPanelShown {
            if popoverMode == .full {
                if model.isNotificationsPresented {
                    closePopover()
                } else {
                    model.isNotificationsPresented = true
                }
                return
            }
        }
        showPopover(openNotifications: true)
    }

    func toggleMountPopover() {
        wasAutoOpenedPopover = false
        model.toggleStorageMount()
        if isMenuBarPanelShown && popoverMode == .mount {
            // Keep open so the user sees the card morph between mount/eject.
            return
        }
        showPopover(mode: .mount)
    }

    func toggleWidgetsPopover() {
        wasAutoOpenedPopover = false
        if isMenuBarPanelShown && popoverMode == .widgets {
            closePopover()
            return
        }
        showPopover(mode: .widgets)
    }

    func masterHotKeyID(from event: EventRef) -> EventHotKeyID? {
        var fired = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &fired
        )
        return status == noErr ? fired : nil
    }

    func registerMasterHotKeys() {
        guard masterHotKeyHandler == nil else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else { return noErr }
                let delegate = Unmanaged<AppDelegate>
                    .fromOpaque(userData).takeUnretainedValue()
                guard let firedID = delegate.masterHotKeyID(from: event),
                      firedID.signature == masterHotKeySignature else {
                    return OSStatus(eventNotHandledErr)
                }
                DispatchQueue.main.async { [weak delegate] in
                    guard let delegate, !delegate.model.shortcuts.isRecording else { return }
                    if let action = ShortcutAction.allCases.first(where: { hotKeyNumber(for: $0) == firedID.id }) {
                        delegate.handleHotKey(action)
                    }
                }
                return noErr
            },
            1,
            &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &masterHotKeyHandler
        )
        if handlerStatus != noErr {
            PersistentLogStore.shared.log("master hotkey handler failed \(handlerStatus)")
        }
        refreshMasterHotKeys()
        observeShortcuts()
    }

    /// (Re)registers every configured shortcut. Called at launch and whenever
    /// the shared ShortcutStore changes; paused while a recorder captures keys.
    func refreshMasterHotKeys() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        guard !model.shortcuts.isRecording else { return }
        var used = Set<ShortcutChord>()
        for action in ShortcutAction.allCases {
            let chord = model.shortcuts.chord(for: action)
            // Duplicate chords: only the first action registers; Settings shows a warning.
            guard used.insert(chord).inserted else { continue }
            let id = hotKeyNumber(for: action)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                chord.keyCode,
                chord.modifiers,
                EventHotKeyID(signature: masterHotKeySignature, id: id),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs[id] = ref
            } else {
                PersistentLogStore.shared.log(
                    "hotkey \(action.rawValue) failed register=\(status) chord=\(chord.display)"
                )
            }
        }
    }

    /// Immediate, event-driven sync: any ShortcutStore change re-registers
    /// Carbon hotkeys on the next main-actor turn (no polling).
    func observeShortcuts() {
        guard !shortcutsObserved else { return }
        shortcutsObserved = true
        withObservationTracking {
            _ = model.shortcuts.revision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.shortcutsObserved = false
                self.refreshMasterHotKeys()
                self.observeShortcuts()
            }
        }
    }

    func handleHotKey(_ action: ShortcutAction) {
        switch action {
        case .menuBarPane:
            toggleMenuBarPane()
        case .notifications:
            toggleNotificationsPopover()
        case .mount:
            toggleMountPopover()
        case .widgets:
            toggleWidgetsPopover()
        case .mirror:
            // Same as the Device tab mirror tile: opens the mirror, or toggles
            // the pocket (Mirror / Remove) when Always on pocket mode is on.
            handleMirrorAction(targetPackage: nil)
        case .stream:
            toggleStreamHotkey()
        case .clipboard:
            toggleSpotlightClipboard()
        }
    }

    /// Same as the Device tab stream button: Stop while a local stream runs,
    /// else offer the Mac's current video. While the mirror window is key,
    /// ⌃⌘S stays the mirror's phone-screenshot shortcut.
    func toggleStreamHotkey() {
        if mirrorPanel?.isPanelKeyWindow == true { return }
        if model.isLocalStreamActive {
            model.stopStream()
        } else {
            model.streamCurrentVideo()
        }
    }

    func unregisterMasterHotKeys() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let masterHotKeyHandler {
            RemoveEventHandler(masterHotKeyHandler)
            self.masterHotKeyHandler = nil
        }
    }

    /// Right-click / Control-click on the menu bar icon: native paired-phone
    /// switcher. Selecting a row tries to link that phone over BLE; a failed
    /// lookup falls back to the normal reconnect path.
}
