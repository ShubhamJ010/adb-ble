import AppKit
import SwiftUI

extension MirrorPanelController {
    func popOutCurrentApp() {
        guard let serial = model.settings.endpoint?.address, model.device.isAdbConnected else {
            if let pkg = MirrorTarget.resolve(foreground: model.notifications.phoneForegroundApp, previous: nil) {
                PersistentLogStore.shared.log("mirror · cmd-ctrl-a -> single-app \(pkg)")
                switchMirrorMode(to: pkg)
            } else {
                PersistentLogStore.shared.log("mirror · cmd-ctrl-a skipped (no adb/foreground app)")
            }
            return
        }
        let adb = model.adb
        Task { @MainActor [weak self] in
            let output = try? await adb.shell(
                ["dumpsys activity activities | grep -E 'topResumedActivity|mResumedActivity|ResumedActivity'"],
                serial: serial)
            guard let self, !self.isSingleAppMode, !self.isPocketed, self.panel.isVisible else { return }
            let livePkg = output.flatMap(MirrorTarget.foregroundPackage(fromDumpsys:))
            if let pkg = livePkg ?? MirrorTarget.resolve(
                foreground: self.model.notifications.phoneForegroundApp, previous: nil) {
                PersistentLogStore.shared.log("mirror · cmd-ctrl-a -> single-app \(pkg)")
                self.switchMirrorMode(to: pkg)
            } else {
                PersistentLogStore.shared.log("mirror · cmd-ctrl-a skipped (no foreground app)")
            }
        }
    }

    /// Switch live mirror between normal full-display (`nil`) and single-app mode.
    func switchMirrorMode(to targetPackage: String?) {
        appIconTask?.cancel()
        appIconTask = nil
        if let targetPackage, model.settings.isMirrorDockIconEnabled {
            applySingleAppDockIcon(package: targetPackage)
        } else {
            hideDockIcon()
        }
        let current = session.singleAppPackage ?? session.requestedSingleAppPackage
        guard current != targetPackage else { return }
        if let targetPackage, !targetPackage.isEmpty {
            model.appList.recordMirrorLaunch(targetPackage)
        }
        session.stop()
        startMirrorWhenReady(package: targetPackage)
    }

    /// Starts a full or single-app mirror once ADB is connected and scrcpy
    /// is located. Idle always-on pocket launches reach the first start with
    /// neither, so wait for ADB and let `prepareIfNeeded` locate scrcpy.
    func startMirrorWhenReady(package: String?) {
        guard panel.isVisible else {
            pendingMirrorStart = false
            pendingMirrorStartPackage = nil
            return
        }
        session.requestedSingleAppPackage = package
        guard model.device.isAdbConnected else {
            pendingMirrorStart = true
            pendingMirrorStartPackage = package
            model.device.enableAdb()
            observePendingAdbStart()
            return
        }
        pendingMirrorStart = false
        pendingMirrorStartPackage = nil
        session.startWhenReady = true
        session.prepareIfNeeded()
        switch session.phase {
        case .idle, .failed:
            session.start()
        default:
            break
        }
    }

    func observePendingAdbStart() {
        guard !isObservingPendingAdb else { return }
        isObservingPendingAdb = true
        withObservationTracking {
            _ = model.device.isAdbConnected
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingPendingAdb = false
                guard self.pendingMirrorStart else { return }
                if self.model.device.isAdbConnected {
                    let package = self.pendingMirrorStartPackage
                    self.pendingMirrorStart = false
                    self.pendingMirrorStartPackage = nil
                    self.startMirrorWhenReady(package: package)
                } else {
                    self.observePendingAdbStart()
                }
            }
        }
    }

    /// Edge origin (24pt margin, vertically centered) for a snap side,
    /// clamped inside the visible frame on narrow displays.
    static func snapOrigin(size: NSSize, side: SnapSide, visibleFrame: NSRect) -> NSPoint {
        let margin: CGFloat = 24
        let x: CGFloat
        switch side {
        case .right: x = max(visibleFrame.minX, visibleFrame.maxX - size.width - margin)
        case .left: x = min(visibleFrame.minX + margin, max(visibleFrame.minX, visibleFrame.maxX - size.width))
        }
        return NSPoint(x: x, y: visibleFrame.midY - size.height / 2)
    }

    /// Toggle rule: snapped right -> left, snapped left -> right, anywhere
    /// else (user-moved) -> left. X edge only: a vertical-only shift (e.g.
    /// after resize) keeps toggle state instead of falling through to left.
    static func nextSnapSide(currentOrigin: NSPoint, size: NSSize, visibleFrame: NSRect) -> SnapSide {
        func isAt(_ side: SnapSide) -> Bool {
            let snapped = snapOrigin(size: size, side: side, visibleFrame: visibleFrame)
            return abs(snapped.x - currentOrigin.x) <= 1
        }
        if isAt(.right), !isAt(.left) { return .left }
        if isAt(.left), !isAt(.right) { return .right }
        return .left
    }

    /// ⌘Esc: with "Always on pocket mode" on, immediately hard-releases
    /// scrcpy and returns the panel to the pocket wedge instead of removing it.
    /// Otherwise closes and hides the mirror window.
    func closeMirrorByShortcut() {
        guard model.settings.isMirrorPocketAlwaysEnabled else {
            hide()
            return
        }
        if !isPocketed {
            setPocketed(true)
        }
        cancelPocketReleaseWork()
        isPocketSoftReleased = false
        isPocketHardReleased = true
        session.stop()
        PersistentLogStore.shared.log("mirror · cmd-esc -> pocket + hard-release")
    }

    func hide() {
        hideWithoutStopping()
        session.stop()
    }

    /// Shared teardown for hide, quit, and window close paths.
    func resetPresentationState() {
        cancelHoverState()
        cancelAutoPocketWork()
        cancelPocketAutoHideWork()
        cancelPocketReleaseWork()
        isPocketEdgeHidden = false
        isPocketSoftReleased = false
        isPocketHardReleased = false
        pocketSingleAppPackage = nil
        pendingMirrorStart = false
        pendingMirrorStartPackage = nil
        pendingPocketOnPresent = false
        hidePocketAppsButton()
        removeInputMonitors()
        usagePanel.hide()
        panelState.isQuickSettingsOpen = false
        isPocketed = false
        model.device.isMirrorPocketed = false
        panel.ignoresMouseEvents = false
        resetPocketLayout()
        appIconTask?.cancel()
        appIconTask = nil
        hideDockIcon()
    }

    func hideWithoutStopping() {
        resetPresentationState()
        shadeOpen = false
        quickSettingsOpen = false
        shadeOpenedAt = nil
        panel.orderOut(nil)
    }

    /// Dock icon for single-app mode (opt-in): the mirrored app's icon
    /// only — the AdbBle icon must never appear. Stay accessory (no Dock
    /// icon) until that icon is ready; going regular first, or restoring
    /// the bundle icon, flashes the AdbBle icon, and a failed fetch would
    /// leave it up for the whole session.
    func applySingleAppDockIcon(package: String) {
        appIconTask?.cancel()
        appIconTask = nil
        if let icon = IconCache.shared.cachedAppIconImage(
            for: CborCodec.appHash16(package)) {
            applyDockIcon(icon)
        } else {
            hideDockIcon()
            appIconTask = Task { @MainActor [weak self] in
                guard let self else { return }
                guard let icon = await self.model.appList.loadMirrorAppIcon(package: package)
                else { return }
                guard !Task.isCancelled, self.model.settings.isMirrorDockIconEnabled,
                      self.session.requestedSingleAppPackage == package else { return }
                self.applyDockIcon(icon)
            }
        }
    }

    /// Show `icon` in the Dock. Icon is set before going regular, so the
    /// AdbBle bundle icon is never the visible Dock icon.
    func applyDockIcon(_ icon: NSImage) {
        NSApp.applicationIconImage = icon
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    /// Menu-bar only: drop the Dock icon first, then reset the (now
    /// invisible) application icon so no mirrored-app icon lingers.
    func hideDockIcon() {
        // Do not drop the Dock icon while another titled window (Settings) is open.
        let hasOtherTitledWindow = NSApp.windows.contains {
            $0.isVisible && $0 !== panel && $0.styleMask.contains(.titled)
        }
        if NSApp.activationPolicy() != .accessory, !hasOtherTitledWindow {
            NSApp.setActivationPolicy(.accessory)
        }
        if let defaultAppIcon {
            NSApp.applicationIconImage = defaultAppIcon
        }
    }

    /// App quit: stop the mirror first, then hide (no second stop).
    func shutdown() {
        resetPresentationState()
        session.stop()
        panel.orderOut(nil)
    }

    func handleHover(_ inside: Bool) {
        guard !isPocketed else {
            isHovering = inside
            if inside {
                cancelPocketAutoHideWork()
                revealPocketAppsButton()
            } else {
                schedulePocketAppsHideIfNeeded()
                schedulePocketAutoHideIfNeeded()
            }
            return
        }
        hoverWork?.cancel()
        hoverWork = nil
        if !inside {
            isHovering = false
            if session.singleAppPackage != nil {
                session.detachSingleAppKeyboard()
            }
            guard model.settings.isMirrorHoverFocusEnabled else { return }
            guard hosting?.isDragging != true, NSEvent.pressedMouseButtons == 0 else { return }
            guard panel.isKeyWindow else {
                previousApp = nil
                return
            }
            if let app = previousApp, !app.isTerminated {
                app.activate()
            }
            previousApp = nil
            if session.phase == .live && !isPocketed && session.singleAppPackage == nil
                && model.link.isGattConnected && model.settings.isMirrorScreenOffEnabled {
                session.setDisplayPower(on: false)
            }
            return
        }

        isHovering = true
        guard model.settings.isMirrorHoverFocusEnabled else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isHovering, !self.isPocketed,
                  self.model.settings.isMirrorHoverFocusEnabled, self.panel.isVisible else { return }
            if !self.panel.isKeyWindow,
               let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier != Bundle.main.bundleIdentifier {
                self.previousApp = front
            }
            self.panel.makeKeyAndOrderFront(nil)
            NSApp.activate()
            self.wakePhoneIfAsleep()
        }
        hoverWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14, execute: work)
    }

    func cancelHoverState() {
        hoverWork?.cancel()
        hoverWork = nil
        isHovering = false
        previousApp = nil
    }

    func wakePhoneIfAsleep() {
        guard !isSingleAppMode else { return }
        if model.notifications.phoneScreenStateKnown && !model.notifications.isPhoneScreenOn {
            session.wakeDevice()
            if model.link.isGattConnected && model.settings.isMirrorScreenOffEnabled {
                session.setDisplayPower(on: false, after: 0.30)
            }
        }
    }

    func observeAutoPocket() {
        guard !isObservingAutoPocket else { return }
        isObservingAutoPocket = true
        withObservationTracking {
            _ = model.link.isGattConnected
            _ = model.notifications.phoneScreenStateKnown
            _ = model.notifications.isPhoneScreenOn
            _ = model.settings.isMirrorAutoPocketEnabled
            _ = model.settings.mirrorAutoPocketDelay
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingAutoPocket = false
                self.scheduleAutoPocketIfNeeded()
                self.observeAutoPocket()
            }
        }
    }

    func cancelAutoPocketWork() {
        autoPocketWork?.cancel()
        autoPocketWork = nil
    }

    func cancelPocketAutoHideWork() {
        pocketAutoHideWork?.cancel()
        pocketAutoHideWork = nil
    }

}
