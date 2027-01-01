import AppKit
import SwiftUI

extension MirrorPanelController {
    static func isInTopGestureBand(
        screenY: CGFloat,
        panelMaxY: CGFloat,
        height: CGFloat = topGestureHeight
    ) -> Bool {
        screenY >= panelMaxY - height
    }

    static func topSwipeAction(dx: CGFloat, dy: CGFloat) -> TopSwipeAction {
        let threshold = MirrorTouchGestureState.swipeThreshold
        if abs(dx) >= abs(dy) {
            guard abs(dx) >= threshold else { return .none }
            return .snap(dx < 0 ? .left : .right)
        }
        guard abs(dy) >= threshold else { return .none }
        return .resize(dy > 0 ? 1 : -1)
    }

    /// Two-finger swipe on the trackpad. Pocketed: only the inward direction
    /// restores the mirror. Upright: only when the gesture started in the 8pt
    /// top glass bezel strip; horizontal swipes snap, vertical swipes resize.
    func handleTwoFingerSwipe(dx: CGFloat, dy: CGFloat, startedInTopStrip: Bool) {
        if isPocketed {
            let towardInside = pocketSide == .right ? dx < 0 : dx > 0
            if abs(dx) > abs(dy), towardInside { setPocketed(false) }
            return
        }
        guard startedInTopStrip else { return }
        switch Self.topSwipeAction(dx: dx, dy: dy) {
        case .none:
            break
        case .snap(let side):
            snapMirror(to: side)
        case .resize(let step):
            resizeMirror(by: step)
        }
    }

    // MARK: - Pocket mode

    /// Enter or leave pocket mode. Pocketed: the phone tilts and slides past
    /// the screen edge, leaving only a `pocketPeekWidth`-deep corner wedge
    /// visible. Restore animates it upright back to the snapped edge. Phone
    /// input is off while pocketed; click the wedge or swipe inward restores.
    func setPocketed(_ pocketed: Bool, animated: Bool = true) {
        guard pocketed != isPocketed, panel.isVisible else { return }
        guard let screen = panel.screen ?? activeScreen() else { return }
        if pocketed {
            enterPocket(screen: screen, animated: animated)
        } else {
            exitPocket(screen: screen, animated: animated)
        }
    }

    private func enterPocket(screen: NSScreen, animated: Bool) {
        let visible = screen.visibleFrame
        let size = panel.frame.size

        let side = Self.pocketSide(
        origin: panel.frame.origin, size: size, visibleFrame: visible)
        pocketSide = side
        snapSide = side
        panelState.snapSide = side
        panelState.isQuickSettingsOpen = false
        hasUserMoved = false
        cancelHoverState()
        hosting?.cancelTwoFingerHold()
        pocketSingleAppPackage = session.singleAppPackage ?? session.requestedSingleAppPackage
        if session.singleAppPackage != nil {
        session.detachSingleAppKeyboard()
}
if isSingleAppMode {
    appIconTask?.cancel()
    appIconTask = nil
    hideDockIcon()
}
pocketPhoneSize = size
isPocketed = true
isPocketEdgeHidden = false
pocketAppsVisible = false
panelState.isPocketAppsRevealed = false
hosting?.pocketWedgeHitTest = { [weak self] point in
    guard let self else { return false }
    let screenPoint = self.panel.convertPoint(toScreen: point)
    return self.isCursorOverPocketWedge(screenPoint)
}
hosting?.pocketControlHitTest = { [weak self] point in
    guard let self else { return false }
    let screenPoint = self.panel.convertPoint(toScreen: point)
    return self.isCursorOverPocketControl(screenPoint)
}
cancelAutoPocketWork()
cancelPocketAutoHideWork()
pendingMirrorStart = false
pendingMirrorStartPackage = nil
if !isPocketHardReleased {
    schedulePocketReleaseIfNeeded()
}
applyPocketLayout(
    phoneSize: size, side: side, visibleFrame: visible, animated: animated)
schedulePocketAutoHideIfNeeded()
PersistentLogStore.shared.log(
    "mirror · pocket in side=\(side == .left ? "left" : "right")")
    }

    private func exitPocket(screen: NSScreen, animated: Bool) {
        let visible = screen.visibleFrame
        let size = pocketPhoneSize ?? panel.frame.size

        let wasSoftReleased = isPocketSoftReleased
        let wasHardReleased = isPocketHardReleased
        let wasAudioOnly = session.isAudioOnly || session.requestedAudioOnly
        let relaunchPackage = pocketSingleAppPackage
        pocketSingleAppPackage = nil
        isPocketSoftReleased = false
        isPocketHardReleased = false
        isPocketEdgeHidden = false
        cancelPocketReleaseWork()
        cancelPocketAutoHideWork()
        isPocketed = false
        pocketPhoneSize = nil
        hosting?.pocketWedgeHitTest = nil
        hosting?.pocketControlHitTest = nil
        hidePocketAppsButton()
        panel.ignoresMouseEvents = false
        let origin = Self.snapOrigin(size: size, side: pocketSide, visibleFrame: visible)
        restoreFromPocket(
        phoneSize: size, origin: origin, animated: animated)
        if wasAudioOnly {
        session.requestedAudioOnly = false
        session.stop()
        startMirrorWhenReady(package: nil)
        } else if wasHardReleased {
        if let relaunchPackage, model.settings.isMirrorDockIconEnabled {
        applySingleAppDockIcon(package: relaunchPackage)
    }
    startMirrorWhenReady(package: relaunchPackage)
} else {
    if wasSoftReleased && relaunchPackage == nil {
        session.setSoftKeyboardVisible(false)
        if model.link.isGattConnected && model.settings.isMirrorScreenOffEnabled {
            session.setDisplayPower(on: false, after: 0.30)
        }
    }
    wakePhoneIfAsleep()
}
if !panel.isKeyWindow,
   let front = NSWorkspace.shared.frontmostApplication,
   front.bundleIdentifier != Bundle.main.bundleIdentifier {
    previousApp = front
}
panel.makeKeyAndOrderFront(nil)
NSApp.activate()
scheduleAutoPocketIfNeeded()
PersistentLogStore.shared.log(
    "mirror · pocket out side=\(pocketSide == .left ? "left" : "right")")
    }

    /// Move the panel into the settled on-screen pocket wedge slice.
    /// Keeping the window strictly inside `visibleFrame` guarantees macOS
    /// Space switching never drags off-screen pixels across desktops, and
    /// keeping `panel.contentView = hosting` leaves touch/scroll untouched.
    func applyPocketLayout(
        phoneSize: NSSize,
        side: SnapSide,
        visibleFrame: NSRect,
        animated: Bool
    ) {
        let layout = Self.pocketLayout(phoneSize: phoneSize, side: side, visibleFrame: visibleFrame)
        let panelFrame = Self.pocketPanelFrame(
            layout: layout, side: side, visibleFrame: visibleFrame)
        pocketPhoneSize = phoneSize
        pocketAnimationGeneration &+= 1
        let generation = pocketAnimationGeneration
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let offEdgeOriginX: CGFloat = side == .right
            ? visibleFrame.maxX
            : visibleFrame.minX - panelFrame.width

        let showWedge = { [weak self] (fadeIn: Bool) in
            guard let self, self.pocketAnimationGeneration == generation, self.isPocketed else { return }
            self.panel.minSize = NSSize(width: 1, height: 1)
            self.panel.maxSize = NSSize(width: 4000, height: 4000)
            self.panel.ignoresMouseEvents = false
            self.isPocketEdgeHidden = false
            self.model.device.isMirrorPocketed = true
            self.hosting?.autoresizingMask = [.width, .height]
            self.hosting?.layer?.masksToBounds = true
            self.hosting?.rootView = self.makeRootView(
                pocketSide: side,
                pocketPhoneSize: phoneSize,
                pocketedPackage: self.pocketSingleAppPackage
            )
            self.panel.hasShadow = false
            let startFrame = fadeIn
                ? NSRect(x: offEdgeOriginX, y: panelFrame.minY,
                         width: panelFrame.width, height: panelFrame.height)
                : panelFrame
            self.panel.setFrame(startFrame, display: true, animate: false)
            self.hosting?.frame = NSRect(origin: .zero, size: panelFrame.size)
            self.panel.minSize = panelFrame.size
            self.panel.maxSize = panelFrame.size
            if fadeIn {
                self.panel.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    context.allowsImplicitAnimation = true
                    self.panel.animator().setFrame(panelFrame, display: true)
                    self.panel.animator().alphaValue = 1
                }
            } else {
                self.panel.alphaValue = 1
            }
        }

        if animated && !reduceMotion {
            let exitShift: CGFloat = side == .right ? 48 : -48
            var exitFrame = panel.frame
            exitFrame.origin.x += exitShift
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(exitFrame, display: false)
                panel.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    showWedge(true)
                }
            }
        } else {
            showWedge(false)
        }
        installPocketMouseMonitor()
    }

    /// Leave the pocket wedge and smoothly slide/fade the upright panel back
    /// to its snap position without resizing `NSHostingView` mid-animation.
    func restoreFromPocket(phoneSize: NSSize, origin: NSPoint, animated: Bool) {
        let targetFrame = NSRect(origin: origin, size: phoneSize)
        let targetContent = NSRect(origin: .zero, size: phoneSize)
        pocketAnimationGeneration &+= 1
        let generation = pocketAnimationGeneration
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let side = pocketSide

        let showUpright = { [weak self] (fadeIn: Bool) in
            guard let self, self.pocketAnimationGeneration == generation, !self.isPocketed else { return }
            self.panel.minSize = NSSize(width: 1, height: 1)
            self.panel.maxSize = NSSize(width: 4000, height: 4000)
            self.panel.hasShadow = true
            self.model.device.isMirrorPocketed = false
            self.hosting?.autoresizingMask = [.width, .height]
            self.hosting?.layer?.masksToBounds = true
            let startShift: CGFloat = fadeIn ? (side == .right ? 44 : -44) : 0
            let startFrame = NSRect(
                x: targetFrame.minX + startShift,
                y: targetFrame.minY,
                width: phoneSize.width,
                height: phoneSize.height
            )
            self.panel.setFrame(startFrame, display: true, animate: false)
            self.hosting?.frame = targetContent
            self.panel.minSize = phoneSize
            self.panel.maxSize = phoneSize
            if fadeIn {
                self.panel.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.20
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                    context.allowsImplicitAnimation = true
                    self.panel.animator().setFrame(targetFrame, display: true)
                    self.panel.animator().alphaValue = 1
                }
            } else {
                self.panel.alphaValue = 1
            }
        }

        if animated && !reduceMotion {
            let exitShift: CGFloat = side == .right ? 40 : -40
            var exitFrame = panel.frame
            exitFrame.origin.x += exitShift
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.10
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(exitFrame, display: false)
                panel.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    showUpright(true)
                }
            }
        } else {
            showUpright(false)
        }
    }

    /// Put the panel and phone view back to normal size/orientation before
    /// hiding, without animation.
    func resetPocketLayout() {
        hosting?.pocketWedgeHitTest = nil
        hosting?.pocketControlHitTest = nil
        guard let phoneSize = pocketPhoneSize else { return }
        pocketPhoneSize = nil
        pocketAnimationGeneration &+= 1
        isPocketEdgeHidden = false
        panel.ignoresMouseEvents = false
        panel.alphaValue = 1
        panel.hasShadow = true
        panel.minSize = NSSize(width: 1, height: 1)
        panel.maxSize = NSSize(width: 4000, height: 4000)
        let origin = activeScreen().map { defaultOrigin(for: phoneSize, on: $0) } ?? panel.frame.origin
        let frame = NSRect(origin: origin, size: phoneSize)
        panel.setFrame(frame, display: false, animate: false)
        hosting?.frame = NSRect(origin: .zero, size: phoneSize)
        hosting?.layer?.setAffineTransform(.identity)
        hosting?.autoresizingMask = [.width, .height]
        hosting?.layer?.masksToBounds = true
        panel.minSize = phoneSize
        panel.maxSize = phoneSize
    }

    /// Which screen edge the panel belongs to: the nearer edge by its center.
    static func pocketSide(origin: NSPoint, size: NSSize, visibleFrame: NSRect) -> SnapSide {
        origin.x + size.width / 2 <= visibleFrame.midX ? .left : .right
    }
}
