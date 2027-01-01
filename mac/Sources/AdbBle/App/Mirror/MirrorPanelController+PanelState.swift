import AppKit
import SwiftUI

extension MirrorPanelController {
    var isSingleAppMode: Bool {
        session.singleAppPackage != nil || session.requestedSingleAppPackage != nil
    }

    enum TopSwipeAction: Equatable {
        case none
        case snap(SnapSide)
        case resize(Int)
    }

    /// Pocketed window frame (rotated bounding box), content frame inside
    /// that window, and content rotation in degrees (positive = CCW).
    struct PocketLayout: Equatable {
        let frame: NSRect
        let contentFrame: NSRect
        let rotation: CGFloat
    }
    /// ⌥E shade toggle state: true while shade/quick-tiles opened by ⌥E.
    var isVisible: Bool { panel.isVisible }
    /// True while the mirror panel itself is the key window (its ⌃⌘S is the
    /// phone screenshot shortcut, not the global stream hotkey).
    var isPanelKeyWindow: Bool { panel.isKeyWindow }
    /// True while the settings window must not drop the app back to accessory:
    /// single-app mirror with its Dock icon enabled owns the regular policy.
    var keepsRegularActivation: Bool {
        panel.isVisible && session.singleAppPackage != nil && model.settings.isMirrorDockIconEnabled
    }

    enum SnapSide: Equatable {
        case left
        case right
    }

    /// Mac media key (NX_KEYTYPE_*, ev_keymap.h) mapped to a phone action.
    enum MediaKeyAction: Equatable {
        case volumeUp
        case volumeDown
        case brightnessUp
        case brightnessDown
        case mute
        case power
    }
    /// System-wide ⌘Esc hotkey, registered only while the panel shows:
    /// a local monitor never fires while another app is frontmost, and
    /// watching a video means the mouse (and focus) is usually elsewhere.
    func makeRootView(
        pocketSide: SnapSide = .right,
        pocketPhoneSize: CGSize? = nil,
        pocketedPackage: String? = nil
    ) -> MirrorWindowView {
        MirrorWindowView(
            session: session,
            model: model,
            panelState: panelState,
            pocketSide: pocketSide,
            pocketPhoneSize: pocketPhoneSize,
            pocketedPackage: pocketedPackage,
            onExitSingleApp: { [weak self] in
                self?.switchMirrorMode(to: nil)
            },
            quickSettingsActions: MirrorQuickSettingsActions(
                onSetSnapSide: { [weak self] side in
                    self?.snapMirror(to: side)
                },
                onClose: { [weak self] in
                    self?.setQuickSettingsOpen(false)
                },
                onPocket: { [weak self] in
                    self?.setQuickSettingsOpen(false)
                    self?.setPocketed(true)
                },
                onRotate: { [weak self] in
                    self?.session.rotateDevice()
                },
                onScreenshot: { [weak self] in
                    self?.session.takeScreenshot()
                },
                onOpenAllSettings: { [weak self] in
                    self?.setQuickSettingsOpen(false)
                    self?.onOpenMirrorSettings?()
                }
            ),
            pocketActions: MirrorPocketActions(
                onTabHoverChanged: { [weak self] hovering in
                    guard let self else { return }
                    self.isHoveringPocketApps = hovering
                    if hovering {
                        self.cancelPocketAutoHideWork()
                        self.revealPocketAppsButton()
                    } else {
                        self.schedulePocketAppsHideIfNeeded()
                        self.schedulePocketAutoHideIfNeeded()
                    }
                },
                onPopoverChanged: { [weak self] open in
                    guard let self else { return }
                    self.isPocketAppsPopoverOpen = open
                    if open {
                        self.cancelPocketAutoHideWork()
                    } else {
                        self.schedulePocketAppsHideIfNeeded()
                        self.schedulePocketAutoHideIfNeeded()
                    }
                },
                onPick: { [weak self] package in
                    self?.openAppFromPocket(package)
                }
            )
        )
    }

    func setQuickSettingsOpen(_ open: Bool) {
        let next = open && !isPocketed
        guard panelState.isQuickSettingsOpen != next else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            panelState.isQuickSettingsOpen = next
        } else {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                panelState.isQuickSettingsOpen = next
            }
        }
    }

    func show(
        targetPackage: String? = nil,
        pocketOnPresent: Bool = false,
        idleOnPresent: Bool = false
    ) {
        pendingPocketOnPresent = pocketOnPresent
        session.requestedSingleAppPackage = targetPackage
        appIconTask?.cancel()
        appIconTask = nil
        if let targetPackage, model.settings.isMirrorDockIconEnabled {
            applySingleAppDockIcon(package: targetPackage)
        } else {
            // Dock icon is opt-in (Settings → Mirror, default off); full
            // mirror never gets one. Menu-bar only — no Dock icon at all.
            hideDockIcon()
        }
        if idleOnPresent && pocketOnPresent && targetPackage == nil
            && !session.isMirroring && !session.startWhenReady {
            // Attach the pocket wedge idle: never start ADB/scrcpy on launch.
            // Opening the pocket (or picking an app) starts the mirror.
            cancelPocketReleaseWork()
            isPocketSoftReleased = false
            isPocketHardReleased = true
            pocketSingleAppPackage = nil
            pendingMirrorStart = false
            pendingMirrorStartPackage = nil
            session.markPocketIdle()
            presentPanel()
            observeSessionVisibility()
            observeVideoSize()
            return
        }
        if !pocketOnPresent, panel.isVisible, isPocketed {
            // CLI / notification / tile opened a live mirror from a pocketed
            // wedge: bring the panel out instead of keeping it pocketed.
            cancelPocketReleaseWork()
            isPocketSoftReleased = false
            isPocketHardReleased = false
            setPocketed(false)
        }
        session.startWhenReady = true
        session.prepareIfNeeded()
        if session.phase == .idle || {
            if case .failed = session.phase { return true }
            return false
        }() {
            session.start()
        }
        if (session.phase == .live && session.latestFrame != nil)
            || (!pocketOnPresent && !panel.isVisible) {
            presentPanel()
        }
        observeSessionVisibility()
        observeVideoSize()
        scheduleAutoPocketIfNeeded()
    }

    /// Device rotation arrives as a new encoder config, flipping
    /// `session.videoSize`. On an orientation flip, animate the panel to
    /// the new aspect; SwiftUI inside just fills the panel.
    func observeVideoSize() {
        guard !isObservingVideoSize else { return }
        isObservingVideoSize = true
        withObservationTracking {
            _ = session.videoSize
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingVideoSize = false
                let landscape = self.session.videoSize.map { $0.width > $0.height }
                if landscape != self.lastLandscape {
                    self.lastLandscape = landscape
                    PersistentLogStore.shared.log(
                        "mirror · videoSize flip landscape=\(String(describing: landscape)) size=\(String(describing: self.session.videoSize)) frame=\(self.panel.frame) visible=\(self.panel.isVisible)")
                    if self.panel.isVisible {
                        self.rotateResizeTask?.cancel()
                        self.rotateGeneration &+= 1
                        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                        if reduceMotion {
                            self.rotateResizeTask = Task { @MainActor [weak self] in
                                await self?.fitToDevice(animated: false)
                            }
                        } else {
                            self.session.setRotating(true)
                            self.rotateResizeTask = Task { @MainActor [weak self] in
                                try? await Task.sleep(for: .milliseconds(50))
                                guard !Task.isCancelled else { return }
                                await self?.fitToDevice(animated: true)
                            }
                        }
                    }
                }
                self.observeVideoSize()
            }
        }
    }

    func presentPanel() {
        panel.level = model.settings.isMirrorAlwaysOnTop ? .floating : .normal
        if !panel.isVisible && !hasUserMoved, let screen = activeScreen() {
            panel.setFrameOrigin(defaultOrigin(for: panel.frame.size, on: screen))
        }
        onReadyToShow?()
        let pocketOnPresent = pendingPocketOnPresent
        pendingPocketOnPresent = false
        if pocketOnPresent {
            // orderFrontRegardless: an accessory app is not active at launch,
            // and a plain orderFront can leave the pocket wedge unseen until
            // the user removes and reopens it.
            panel.orderFrontRegardless()
        } else {
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        installScrollMonitor()
        installMouseMonitor()
        installKeyMonitor()
        installMediaKeyMonitor()
        if pocketOnPresent {
            setPocketed(true, animated: false)
            // Re-assert once the run loop has settled: the launch-time wedge
            // must be on screen without a Remove → Mirror round trip.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isPocketed, self.panel.isVisible else { return }
                self.panel.orderFrontRegardless()
            }
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.fitToDevice()
        }
        scheduleAutoPocketIfNeeded()
        usagePanel.showIfFirstRun(on: activeScreen())
    }

    func observeSessionVisibility() {
        guard !isObservingSession else { return }
        isObservingSession = true
        withObservationTracking {
            _ = session.phase
            _ = session.latestFrame
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isObservingSession = false
                if self.session.isAudioOnly || self.session.requestedAudioOnly {
                    self.observeSessionVisibility()
                    return
                }
                switch self.session.phase {
                case .live:
                    if self.session.latestFrame != nil, !self.panel.isVisible {
                        self.presentPanel()
                    }
                    self.observeSessionVisibility()
                case .checking, .starting:
                    if !self.pendingPocketOnPresent, !self.panel.isVisible {
                        self.presentPanel()
                    }
                    self.observeSessionVisibility()
                case .idle, .needsScrcpy, .failed:
                    if self.isPocketed,
                       self.isPocketHardReleased || self.model.settings.isMirrorPocketAlwaysEnabled,
                       self.session.phase == .idle {
                        self.observeSessionVisibility()
                        return
                    }
                    PersistentLogStore.shared.log("mirror · session \(self.session.phase) -> hide panel")
                    self.hideWithoutStopping()
                }
            }
        }
    }

    // MARK: - Trackpad input

    /// A local monitor catches scroll events regardless of which SwiftUI
    /// view is under the pointer (the video view never hit-tests), and
    /// consuming the event keeps the panel from scrolling anything itself.
    func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            if self.panelState.isQuickSettingsOpen { return event }
            self.hosting?.cancelTwoFingerHold()
            self.handleScroll(event)
            return nil
        }
    }

    func installMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]
        ) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            if event.type == .rightMouseDown {
                // Pocketed: no phone input; ignore secondary click inside wedge, pass through outside.
                if self.isPocketed {
                    let screenPoint = event.window?.convertPoint(toScreen: event.locationInWindow)
                        ?? NSEvent.mouseLocation
                    if self.isCursorOverPocketControl(screenPoint) { return event }
                    return self.isCursorOverPocketWedge(screenPoint) ? nil : event
                }
                // Two-finger tap/click (synthetic secondary click) triggers
                // Android long-press at the pointer.
                if let view = self.panel.contentView {
                    let point = view.convert(event.locationInWindow, from: nil)
                    self.handleTwoFingerHold(at: point)
                }
                return nil
            }
            if self.isPocketed {
                // Click on the visible peek wedge brings the mirror back (no phone tap).
                // Clicks on the edge-attached Apps tab go to SwiftUI instead.
                let screenPoint = event.window?.convertPoint(toScreen: event.locationInWindow)
                    ?? NSEvent.mouseLocation
                if self.isCursorOverPocketControl(screenPoint) {
                    return event
                }
                let overWedge = self.isCursorOverPocketWedge(screenPoint)
                if event.type == .leftMouseDown, overWedge {
                    self.setPocketed(false)
                    return nil
                }
                return overWedge ? nil : event
            }
            if self.panelState.isQuickSettingsOpen {
                // Let SwiftUI handle quick settings controls and backdrop dismissal.
                return event
            }
            self.handleMouse(event)
            // Not consumed: AppKit still makes the panel key on click, and
            // the video area has no other mouse targets.
            return event
        }
    }
}
