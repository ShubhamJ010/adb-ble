import AppKit
import Carbon
import SwiftUI

extension MirrorPanelController {
    func handleMouse(_ event: NSEvent) -> Bool {
        guard session.phase == .live, let view = panel.contentView else { return false }
        let point = view.convert(event.locationInWindow, from: nil)
        // The glass frame strip is for drag/top-edge tap, never a phone tap.
        if hosting?.isFrameStripPoint(point) == true { return false }
        let rect = videoRect(in: view)
        switch event.type {
        case .leftMouseDown:
            guard let unit = unitPoint(for: point, in: rect) else { return false }
            dragUnitPoint = unit
            session.handleDragBegan(atUnitPoint: unit)
            return true
        case .leftMouseDragged:
            guard dragUnitPoint != nil else { return false }
            let clamped = clampedPoint(point, to: rect)
            let unit = unitPoint(for: clamped, in: rect) ?? CGPoint(x: 0.5, y: 0.5)
            dragUnitPoint = unit
            session.handleDragMoved(atUnitPoint: unit)
            return true
        case .leftMouseUp:
            guard let unit = dragUnitPoint else { return false }
            dragUnitPoint = nil
            session.handleDragEnded(atUnitPoint: unit)
            return true
        default:
            return false
        }
    }

    /// System keys handled here (both edges consumed, no HID leak, unless
    /// noted): Esc = close Quick Settings or Android Back, Q/⌘Q passthrough
    /// for app quit, and remaining chords come from `ShortcutStore` (with
    /// `⌘,` Quick Settings and `⌘/`/`⌘?` Guide fixed). Everything else → UHID.
    /// Modifier-only changes arrive as flagsChanged (never keyDown).
    /// ⌘Esc as a Carbon system hotkey (no Accessibility permission, fires
    /// whether or not AdbBle is active). Registered while shown, removed
    /// in removeInputMonitors. The local monitor's ⌘Esc pre-guard stays
    /// as a second path; hide() is idempotent if both ever fire.
    func registerQuitHotKey() {
        let closeChord = model.shortcuts.mirrorChord(for: .close)
        let recording = model.shortcuts.isRecording
        if lastRegisteredCloseChord == closeChord, lastRegisteredRecordingState == recording {
            return
        }
        unregisterQuitHotKey()
        lastRegisteredCloseChord = closeChord
        lastRegisteredRecordingState = recording
        guard !recording else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed))
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData, let event else { return noErr }
                // Only react to our own close hotkey; another Carbon hotkey
                // (e.g. ⌃⌘V clipboard) also lands on the app event target.
                var fired = EventHotKeyID()
                let paramStatus = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &fired
                )
                guard paramStatus == noErr, fired.signature == 0x4144_424C, fired.id == 1 else {
                    return OSStatus(eventNotHandledErr)
                }
                let controller = Unmanaged<MirrorPanelController>
                    .fromOpaque(userData).takeUnretainedValue()
                DispatchQueue.main.async { [weak controller] in
                    guard let controller, controller.panel.isVisible,
                          !controller.model.shortcuts.isRecording else { return }
                    PersistentLogStore.shared.log("mirror · close shortcut (hotkey)")
                    controller.closeMirrorByShortcut()
                }
                return noErr
            },
            1, &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &quitHotKeyHandler)
        let hotKeyID = EventHotKeyID(signature: 0x4144_424C, id: 1) // "ADBL"
        let registerStatus = RegisterEventHotKey(
            closeChord.keyCode, closeChord.modifiers, hotKeyID, GetApplicationEventTarget(), 0, &quitHotKey)
        if handlerStatus != noErr || registerStatus != noErr {
            PersistentLogStore.shared.log(
                "mirror · close hotkey failed handler=\(handlerStatus) register=\(registerStatus)")
        }
    }

    func observeMirrorShortcuts() {
        guard !isObservingShortcuts else { return }
        isObservingShortcuts = true
        withObservationTracking {
            _ = model.shortcuts.revision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingShortcuts = false
                if self.panel.isVisible {
                    self.registerQuitHotKey()
                }
                self.observeMirrorShortcuts()
            }
        }
    }

    func unregisterQuitHotKey() {
        lastRegisteredCloseChord = nil
        lastRegisteredRecordingState = nil
        if let quitHotKey {
            UnregisterEventHotKey(quitHotKey)
            self.quitHotKey = nil
        }
        if let quitHotKeyHandler {
            RemoveEventHandler(quitHotKeyHandler)
            self.quitHotKeyHandler = nil
        }
    }

    func installKeyMonitor() {
        registerQuitHotKey()
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged]
        ) { [weak self] event in
            self?.handleMonitoredKeyEvent(event) ?? event
        }
    }

    private func handleMonitoredKeyEvent(_ event: NSEvent) -> NSEvent? {
        let shortcuts = model.shortcuts
        // Close shortcut first, any AdbBle window while mirror visible.
        if event.type != .flagsChanged, !shortcuts.isRecording,
           shortcuts.mirrorChord(for: .close).matches(event), panel.isVisible {
            if event.type == .keyDown {
                PersistentLogStore.shared.log("mirror · close shortcut (local monitor)")
                closeMirrorByShortcut()
            }
            return nil
        }
        guard event.window === panel else { return event }
        if event.type == .flagsChanged {
            session.handleModifierFlags(event.modifierFlags)
            return nil
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isDown = event.type == .keyDown
        if let result = handleFixedMirrorKey(event, flags: flags, isDown: isDown) { return result }
        if shortcuts.mirrorChord(for: .restart).matches(event) { return isDown ? event : nil }
        if handleMirrorShortcutKey(event, shortcuts: shortcuts, flags: flags, isDown: isDown) { return nil }
        if flags.isPlain, event.keyCode == 0x61 || event.keyCode == 0x71 {
            // F6 (DND/moon) / F15 (power) in F-key mode: phone power toggle.
            if isDown, !event.isARepeat { session.pressPowerToggle() }
            return nil
        }
        if event.type == .keyDown || event.type == .keyUp {
            session.handleKey(
                isDown: isDown, macKeyCode: event.keyCode,
                modifiers: event.modifierFlags, isRepeat: event.isARepeat
            )
        }
        return nil
    }

    private func handleFixedMirrorKey(_ event: NSEvent, flags: NSEvent.ModifierFlags, isDown: Bool) -> NSEvent?? {
        if flags.isPlain, event.keyCode == 53 { // Esc -> close Quick Settings, else Android Back
            if panelState.isQuickSettingsOpen {
                if isDown { setQuickSettingsOpen(false) }
            } else if session.phase == .live {
                session.pressBack(isDown: isDown)
            } else if isDown {
                hide()
            }
            return .some(nil)
        }
        if flags.isOnlyCommand, event.keyCode == 43 { // ⌘, toggle Quick Settings (fixed)
            if isDown, !event.isARepeat, !isPocketed {
                setQuickSettingsOpen(!panelState.isQuickSettingsOpen)
            }
            return .some(nil)
        }
        if panelState.isQuickSettingsOpen { return .some(event) }
        if flags.contains(.command), !flags.contains(.control), !flags.contains(.option), event.keyCode == 44 {
            if isDown, !event.isARepeat { usagePanel.show(on: panel.screen ?? activeScreen()) }
            return .some(nil)
        }
        if Self.isPassthroughQuitKey(flags: flags, keyCode: event.keyCode) {
            return .some(isDown ? event : nil)
        }
        return nil
    }

    private func handleMirrorShortcutKey(
        _ event: NSEvent, shortcuts: ShortcutStore, flags: NSEvent.ModifierFlags, isDown: Bool
    ) -> Bool {
        if shortcuts.mirrorChord(for: .home).matches(event) { session.pressHome(isDown: isDown); return true }
        if shortcuts.mirrorChord(for: .pocket).matches(event) {
            if isDown, !event.isARepeat { setPocketed(!isPocketed) }
            return true
        }
        if shortcuts.mirrorChord(for: .rotate).matches(event) {
            if isDown, !event.isARepeat { session.rotateDevice() }
            return true
        }
        if handlePowerOrSingleAppShortcut(event, shortcuts: shortcuts, isDown: isDown) { return true }
        if shortcuts.mirrorChord(for: .screenshot).matches(event) {
            if isDown, !event.isARepeat { session.takeScreenshot() }
            return true
        }
        if handleMediaOrRecentsShortcut(event, shortcuts: shortcuts, isDown: isDown) { return true }
        return handleShadeShortcut(event, shortcuts: shortcuts, flags: flags, isDown: isDown)
    }

    private func handleMediaOrRecentsShortcut(_ event: NSEvent, shortcuts: ShortcutStore, isDown: Bool) -> Bool {
        if shortcuts.mirrorChord(for: .volumeUp).matches(event) { if isDown { session.pressVolumeUp() }; return true }
        if shortcuts.mirrorChord(for: .volumeDown).matches(event) { if isDown { session.pressVolumeDown() }; return true }
        if shortcuts.mirrorChord(for: .mute).matches(event) { if isDown { session.pressMute() }; return true }
        if shortcuts.mirrorChord(for: .recents).matches(event) {
            if !event.isARepeat { session.pressRecents(isDown: isDown) }
            return true
        }
        return false
    }

    private func handlePowerOrSingleAppShortcut(_ event: NSEvent, shortcuts: ShortcutStore, isDown: Bool) -> Bool {
        let powerChord = shortcuts.mirrorChord(for: .power)
        if event.keyCode == UInt16(powerChord.keyCode),
           isDown ? powerChord.matches(event) : (powerChord.matches(event) || powerDown) {
            if isDown {
                if !event.isARepeat, !powerDown { powerDown = true; session.pressPowerHold() }
            } else if powerDown {
                powerDown = false
                session.releasePowerHold()
            }
            return true
        }
        if shortcuts.mirrorChord(for: .toggleSingleApp).matches(event) {
            if isDown, !event.isARepeat {
                if isSingleAppMode {
                    PersistentLogStore.shared.log("mirror · toggle-app -> full mirror")
                    switchMirrorMode(to: nil)
                } else {
                    popOutCurrentApp()
                }
            }
            return true
        }
        return false
    }

    private func handleShadeShortcut(
        _ event: NSEvent, shortcuts: ShortcutStore, flags: NSEvent.ModifierFlags, isDown: Bool
    ) -> Bool {
        let shadeChord = shortcuts.mirrorChord(for: .shade)
        let isShadeFollowUp = shadeChord.matches(event)
            || ((flags.isPlain || flags.isOnlyOption) && event.keyCode == UInt16(shadeChord.keyCode))
        if isShadeFollowUp, shadeOpen, !quickSettingsOpen,
           let openedAt = shadeOpenedAt, Date().timeIntervalSince(openedAt) <= 1.0 {
            if isDown, !event.isARepeat {
                session.expandQuickSettings()
                quickSettingsOpen = true
                shadeOpenedAt = nil
            }
            return true
        }
        if shadeChord.matches(event) {
            if isDown, !event.isARepeat { toggleShade() }
            return true
        }
        return false
    }

    /// ⌥E: open shade when closed, collapse both panels when open.
    func toggleShade() {
        if shadeOpen {
            session.collapsePanels()
            shadeOpen = false
            quickSettingsOpen = false
            shadeOpenedAt = nil
        } else {
            session.expandNotifications()
            shadeOpen = true
            quickSettingsOpen = false
            shadeOpenedAt = Date()
        }
    }

    /// Mac media keys arrive as system-defined events (subtype 8, NX
    /// aux-control buttons). Only while the panel is hovered or key does a
    /// mapped key drive the phone (consumed); otherwise it passes through
    /// untouched so Mac volume/brightness behave normally. Note: consuming
    /// here stops app dispatch only — the system still acts on the key, so
    /// Mac volume moves too while focused (no-Accessibility limit).
    /// Unmapped codes pass through and are logged once per press so an
    /// undocumented key (e.g. Focus) is seen.
    func installMediaKeyMonitor() {
        guard mediaKeyMonitor == nil else { return }
        mediaKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .systemDefined) { [weak self] event in
            guard let self, self.panel.isVisible,
                  self.isHovering || self.panel.isKeyWindow else { return event }
            guard event.subtype.rawValue == 8 else { return event }
            let code = Int((event.data1 >> 16) & 0xFF)
            let stateByte = Int((event.data1 >> 8) & 0xFF)
            guard let action = Self.mediaKeyAction(code: code, stateByte: stateByte) else {
                if Self.isMediaKeyDown(stateByte: stateByte) {
                    PersistentLogStore.shared.log("mirror · media key unmapped code=\(code)")
                }
                return event
            }
            switch action {
            case .volumeUp: self.session.pressVolumeUp()
            case .volumeDown: self.session.pressVolumeDown()
            case .brightnessUp: self.session.pressBrightnessUp()
            case .brightnessDown: self.session.pressBrightnessDown()
            case .mute: self.session.pressMute()
            case .power: self.session.pressPowerToggle()
            }
            return nil
        }
    }

    /// NX_KEYTYPE decode (ev_keymap.h: sound 0/1, brightness 2/3, power 6,
    /// mute 7). Down and auto-repeat act; key-up returns nil like unmapped.
}
