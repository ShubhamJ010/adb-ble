import AppKit
import SwiftUI

extension MirrorPanelController {
    func schedulePocketAutoHideIfNeeded() {
        cancelPocketAutoHideWork()
        guard panel.isVisible, isPocketed, !isPocketEdgeHidden,
              model.isMirrorPocketAutoHideEnabled,
              !isHovering, !isHoveringPocketApps, !isPocketAppsPopoverOpen else { return }
        if let screen = panel.screen ?? activeScreen(),
           Self.isCursorNearPocketEdge(
               NSEvent.mouseLocation, side: pocketSide, visibleFrame: screen.visibleFrame) {
            return
        }
        let delay = TimeInterval(model.mirrorPocketAutoHideDelay)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pocketAutoHideWork = nil
            guard self.panel.isVisible, self.isPocketed, !self.isPocketEdgeHidden,
                  self.model.isMirrorPocketAutoHideEnabled,
                  !self.isHovering, !self.isHoveringPocketApps,
                  !self.isPocketAppsPopoverOpen else { return }
            if let screen = self.panel.screen ?? self.activeScreen(),
               Self.isCursorNearPocketEdge(
                   NSEvent.mouseLocation, side: self.pocketSide, visibleFrame: screen.visibleFrame) {
                return
            }
            self.setPocketEdgeHidden(true, animated: true)
            PersistentLogStore.shared.log(
                "mirror · pocket auto-hid after \(Int(delay))s idle")
        }
        pocketAutoHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func cancelPocketReleaseWork() {
        pocketReleaseWork?.cancel()
        pocketReleaseWork = nil
    }

    func schedulePocketReleaseIfNeeded() {
        cancelPocketReleaseWork()
        isPocketSoftReleased = false
        isPocketHardReleased = false
        guard panel.isVisible, isPocketed else { return }
        let singleApp = pocketSingleAppPackage
        // Immediate soft release: phone screen & soft keyboard stay usable right away.
        isPocketSoftReleased = true
        if singleApp == nil {
            session.setDisplayPower(on: true)
            session.setSoftKeyboardVisible(true)
        }
        // Hard release after 15 s: stop scrcpy (and close the single app via
        // `destroyContentOnClose`) while keeping the quiet pocket wedge ready
        // to relaunch the same app or full mirror on unpocket.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pocketReleaseWork = nil
            guard self.panel.isVisible, self.isPocketed else { return }
            self.isPocketHardReleased = true
            self.isPocketSoftReleased = false
            self.session.stop()
            PersistentLogStore.shared.log(
                "mirror · pocket hard-released \(singleApp ?? "mirror") after \(Int(Self.pocketHardReleaseDelay))s")
        }
        pocketReleaseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pocketHardReleaseDelay, execute: work)
    }

    // Flow: asleep for the auto-pocket delay (15 s default) -> pocket (soft
    // release immediate) -> 15 s -> hard release. Wake never pockets.
    func scheduleAutoPocketIfNeeded() {
        cancelAutoPocketWork()
        guard panel.isVisible, !isPocketed, model.isMirrorAutoPocketEnabled,
              model.link.isGattConnected, model.notifications.phoneScreenStateKnown,
              !model.notifications.isPhoneScreenOn else { return }
        let delay = TimeInterval(model.mirrorAutoPocketDelay)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.autoPocketWork = nil
            guard self.panel.isVisible, !self.isPocketed,
                  self.model.isMirrorAutoPocketEnabled, self.model.link.isGattConnected,
                  self.model.notifications.phoneScreenStateKnown, !self.model.notifications.isPhoneScreenOn else { return }
            self.setPocketed(true)
            PersistentLogStore.shared.log(
                "mirror · auto pocket after \(Int(delay))s asleep")
        }
        autoPocketWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func observeMirrorSettings() {
        withObservationTracking {
            _ = model.isMirrorAlwaysOnTop
            _ = model.mirrorSizeRaw
            _ = model.isMirrorDockIconEnabled
            _ = model.isMirrorPocketAutoHideEnabled
            _ = model.mirrorPocketAutoHideDelay
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.panel.level = self.model.isMirrorAlwaysOnTop ? .floating : .normal
                self.pocketAppsPanel?.level = self.panel.level
                if self.panel.isVisible {
                    await self.fitToDevice(animated: !self.isPocketed)
                }
                if self.isPocketed {
                    if self.model.isMirrorPocketAutoHideEnabled {
                        self.schedulePocketAutoHideIfNeeded()
                    } else {
                        self.cancelPocketAutoHideWork()
                        if self.isPocketEdgeHidden {
                            self.setPocketEdgeHidden(false, animated: true)
                        }
                    }
                }
                // Dock icon toggled live: off drops it now; on (re)shows
                // the single-app target's icon, full mirror stays bare.
                if !self.model.isMirrorDockIconEnabled {
                    self.appIconTask?.cancel()
                    self.appIconTask = nil
                    self.hideDockIcon()
                } else if self.panel.isVisible,
                          let package = self.session.singleAppPackage
                              ?? self.session.requestedSingleAppPackage {
                    self.applySingleAppDockIcon(package: package)
                }
                self.observeMirrorSettings()
            }
        }
    }
}
