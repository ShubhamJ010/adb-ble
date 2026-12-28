import AppKit
import Carbon
import SwiftUI

extension MirrorPanelController {
    static func mediaKeyAction(code: Int, stateByte: Int) -> MediaKeyAction? {
        guard isMediaKeyDown(stateByte: stateByte) else { return nil }
        switch code {
        case 0: return .volumeUp
        case 1: return .volumeDown
        case 2: return .brightnessUp
        case 3: return .brightnessDown
        case 6: return .power
        case 7: return .mute
        default: return nil
        }
    }

    /// State byte: 0x0A = down, 0x0C = repeat (Chromium form); some sources
    /// report the phase in the high nibble (0xA0/0xC0) — accept both.
    static func isMediaKeyDown(stateByte: Int) -> Bool {
        stateByte == 0x0A || stateByte == 0x0C
            || (stateByte >> 4) == 0x0A || (stateByte >> 4) == 0x0C
    }

    func removeInputMonitors() {
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
        }
        scrollMonitor = nil
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
        }
        mouseMonitor = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
        if let mediaKeyMonitor {
            NSEvent.removeMonitor(mediaKeyMonitor)
        }
        mediaKeyMonitor = nil
        if powerDown {
            powerDown = false
            session.releasePowerHold()
        }
        unregisterQuitHotKey()
        dragUnitPoint = nil
    }

    func handleScroll(_ event: NSEvent) {
        guard session.phase == .live, !isPocketed else { return }
        let screenPoint = panel.convertPoint(toScreen: event.locationInWindow)
        if Self.isInTopGestureBand(screenY: screenPoint.y, panelMaxY: panel.frame.maxY) {
            return
        }
        // Any scroll starting inside the video cancels top-bezel swipe state so
        // video scrolls can never trigger window snap/resize.
        hosting?.cancelTopStripSwipe()
        // Inertia after lift would keep dragging with no finger; the phone
        // gets the real gesture only.
        guard event.momentumPhase == [] else { return }
        let phase = event.phase
        guard phase != .mayBegin else { return }
        let gesture: MirrorSession.TrackpadGesture
        if !event.hasPreciseScrollingDeltas || phase == [] {
            // Classic wheel (or a device without gesture phases): wheel scroll.
            gesture = .wheel
        } else if phase.contains(.began) {
            gesture = .began
        } else if phase.contains(.ended) || phase.contains(.cancelled) {
            gesture = .ended
        } else {
            gesture = .changed
        }
        session.handleTrackpadGesture(
            gesture,
            deltaX: Double(event.scrollingDeltaX),
            deltaY: Double(event.scrollingDeltaY),
            inverted: event.isDirectionInvertedFromDevice,
            precise: event.hasPreciseScrollingDeltas,
            unitPoint: videoUnitPoint(for: event)
        )
    }

    var activeTopInset: CGFloat {
        (session.singleAppPackage ?? session.requestedSingleAppPackage) != nil
            ? Self.singleAppStatusBarHeight
            : 0
    }

    /// The aspect-fitted video inside the 8pt glass padding (plus the
    /// synthetic status bar strip in single-app mode). Uses the device
    /// aspect (same as the stream's), so no layout plumbing is needed.
    func videoRect(in view: NSView) -> NSRect {
        let topInset = activeTopInset
        let inner = NSRect(
            x: view.bounds.minX + 8,
            y: view.bounds.minY + 8 + (view.isFlipped ? topInset : 0),
            width: view.bounds.width - 16,
            height: view.bounds.height - 16 - topInset
        )
        guard inner.width > 0, inner.height > 0 else { return inner }
        guard let device = session.displaySize, device.width > 0, device.height > 0 else { return inner }
        let aspect = device.width / device.height
        if inner.width / inner.height > aspect {
            let width = inner.height * aspect
            return NSRect(x: inner.midX - width / 2, y: inner.minY, width: width, height: inner.height)
        }
        let height = inner.width / aspect
        return NSRect(x: inner.minX, y: inner.midY - height / 2, width: inner.width, height: height)
    }

    /// Normalized video pixel position (0...1, top-left origin) for a view
    /// point, nil when the point is outside the video.
    func unitPoint(for point: NSPoint, in rect: NSRect) -> CGPoint? {
        guard rect.width > 0, rect.height > 0, rect.contains(point) else { return nil }
        let x = (point.x - rect.minX) / rect.width
        // The video layer's origin is bottom-left in this view, which is
        // already the phone's top-left after the aspect fit (verified on
        // device: a half-flip put taps on the opposite half).
        let y = (point.y - rect.minY) / rect.height
        return CGPoint(x: x, y: y)
    }

    func clampedPoint(_ point: NSPoint, to rect: NSRect) -> NSPoint {
        NSPoint(
            x: min(max(point.x, rect.minX), rect.maxX),
            y: min(max(point.y, rect.minY), rect.maxY)
        )
    }

    /// Pointer position inside the video for a scroll event; a pointer in
    /// the glass padding scrolls from the middle.
    func videoUnitPoint(for event: NSEvent) -> CGPoint {
        let center = CGPoint(x: 0.5, y: 0.5)
        guard let view = panel.contentView else { return center }
        let point = view.convert(event.locationInWindow, from: nil)
        return unitPoint(for: point, in: videoRect(in: view)) ?? center
    }

    /// Panel size (8pt glass padding included) for an aspect: the long
    /// side is `preferredLongSide` in both orientations (540 portrait =
    /// 540 tall; 540 landscape = 540 wide, same footprint rotated),
    /// shrunk to fit the screen.
    /// ⌘Q classification for monitor passthrough: plain ⌘ only (⇧⌘Q stays
    /// phone input), Caps Lock bit ignored via `isOnlyCommand`.
    static func isPassthroughQuitKey(flags: NSEvent.ModifierFlags, keyCode: UInt16) -> Bool {
        flags.isOnlyCommand && keyCode == 12
    }

    static func fittedSize(
        aspect: CGFloat,
        preferredLongSide: CGFloat,
        available: NSSize,
        topInset: CGFloat = 0
    ) -> NSSize {
        let padding: CGFloat = 8
        guard aspect > 0 else { return NSSize(width: 300, height: 540 + topInset) }
        let maxWidth = max(100, available.width - 2 * padding)
        let maxHeight = max(100, available.height - 2 * padding - topInset)
        var innerWidth: CGFloat
        var innerHeight: CGFloat
        if aspect >= 1 {
            innerWidth = min(preferredLongSide - 2 * padding, maxWidth)
            innerHeight = innerWidth / aspect
            if innerHeight > maxHeight {
                innerHeight = maxHeight
                innerWidth = innerHeight * aspect
            }
        } else {
            innerHeight = min(preferredLongSide - 2 * padding, maxHeight)
            innerWidth = innerHeight * aspect
            if innerWidth > maxWidth {
                innerWidth = maxWidth
                innerHeight = innerWidth / aspect
            }
        }
        return NSSize(
            width: (innerWidth + 2 * padding).rounded(),
            height: (innerHeight + 2 * padding + topInset).rounded())
    }

    /// Size the panel so the video area inside the 8pt glass padding
    /// exactly matches the current video aspect: no letterbox bars, glass
    /// frame intact. When `animated` is true, morphs the window smoothly
    /// while `session.isRotating` holds the video blurred.
    @MainActor
    func fitToDevice(animated: Bool = false) async {
        // Keep the idle pocket wedge off ADB: it only fits once a mirror
        // run has started (or from cached size, without a shell call).
        if session.videoSize == nil, session.phase != .idle {
            await session.refreshDeviceSize()
        }
        guard let video = session.displaySize, video.width > 0, video.height > 0 else {
            session.setRotating(false)
            return
        }
        let screen = panel.screen ?? activeScreen()
        let available = screen?.visibleFrame.size ?? NSSize(width: 1440, height: 900)
        let newSize = Self.fittedSize(
            aspect: video.width / video.height,
            preferredLongSide: model.mirrorWindowHeight,
            available: available,
            topInset: activeTopInset)
        if isPocketed {
            guard pocketPhoneSize != newSize else {
                session.setRotating(false)
                return
            }
            if let screen {
                applyPocketLayout(
                    phoneSize: newSize, side: pocketSide,
                    visibleFrame: screen.visibleFrame, animated: false)
            }
            session.setRotating(false)
            PersistentLogStore.shared.log(
                "mirror · fitToDevice pocketed new=\(newSize) side=\(pocketSide == .left ? "left" : "right")")
            return
        }
        guard panel.frame.size != newSize else {
            session.setRotating(false)
            return
        }
        let origin: NSPoint
        if !hasUserMoved, let screen {
            origin = defaultOrigin(for: newSize, on: screen)
        } else {
            let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
            var next = NSPoint(x: center.x - newSize.width / 2, y: center.y - newSize.height / 2)
            if let visible = screen?.visibleFrame {
                next.x = min(max(next.x, visible.minX), visible.maxX - newSize.width)
                next.y = min(max(next.y, visible.minY), visible.maxY - newSize.height)
            }
            origin = next
        }
        let targetFrame = NSRect(origin: origin, size: newSize)
        if animated {
            panel.minSize = NSSize(width: 120, height: 120)
            panel.maxSize = NSSize(width: 4000, height: 4000)
            rotateGeneration &+= 1
            let gen = rotateGeneration
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.motionDuration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(targetFrame, display: true)
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.rotateGeneration == gen else { return }
                    self.panel.minSize = newSize
                    self.panel.maxSize = newSize
                    self.session.setRotating(false)
                }
            }
        } else {
            panel.minSize = newSize
            panel.maxSize = newSize
            panel.setFrame(targetFrame, display: true, animate: false)
            session.setRotating(false)
        }
        PersistentLogStore.shared.log(
            "mirror · fitToDevice new=\(newSize) origin=\(origin) animated=\(animated) screen=\(String(describing: screen?.frame)) visibleFrame=\(String(describing: screen?.visibleFrame))")
    }

    func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    func defaultOrigin(for size: NSSize, on screen: NSScreen) -> NSPoint {
        Self.snapOrigin(size: size, side: snapSide, visibleFrame: screen.visibleFrame)
    }

    /// Two-finger tap-or-hold over the video: Android long-press at the
    /// pointer (see `MirrorSession.handleLongPress`). Tap and press
    /// recognizers can both fire for one gesture — debounce to one.
    func handleTwoFingerHold(at point: NSPoint) {
        guard !isPocketed, session.phase == .live, let view = panel.contentView else { return }
        let now = Date()
        guard now.timeIntervalSince(lastLongPressAt) > 0.8 else { return }
        lastLongPressAt = now
        guard let unit = unitPoint(for: point, in: videoRect(in: view)) else { return }
        PersistentLogStore.shared.log("mirror · two-finger hold -> long-press")
        session.handleLongPress(atUnitPoint: unit)
    }

    /// Top-edge click: toggle snapped side. A panel the user dragged
    /// elsewhere snaps back to the left (see `nextSnapSide`).
    func toggleSnapSide() {
        guard !isPocketed, let screen = panel.screen ?? activeScreen() else { return }
        let next = Self.nextSnapSide(
            currentOrigin: panel.frame.origin, size: panel.frame.size,
            visibleFrame: screen.visibleFrame)
        snapMirror(to: next)
    }

    /// Move the upright mirror to a snap edge with the shared smooth motion.
    func snapMirror(to side: SnapSide, animated: Bool = true) {
        guard !isPocketed, let screen = panel.screen ?? activeScreen() else { return }
        snapSide = side
        panelState.snapSide = side
        hasUserMoved = false
        let origin = Self.snapOrigin(
            size: panel.frame.size, side: side, visibleFrame: screen.visibleFrame)
        let target = NSRect(origin: origin, size: panel.frame.size)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animated && !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.motionDuration
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                context.allowsImplicitAnimation = true
                panel.animator().setFrame(target, display: true)
            }
        } else {
            panel.setFrame(target, display: true, animate: false)
        }
        PersistentLogStore.shared.log("mirror · snap \(side == .left ? "left" : "right")")
    }

    /// Change the window size preset one step (-1 smaller, +1 larger).
    func resizeMirror(by step: Int) {
        let next = AppModel.resizedMirrorSizeRaw(model.mirrorSizeRaw, direction: step)
        guard next != model.mirrorSizeRaw else { return }
        model.mirrorSizeRaw = next
        PersistentLogStore.shared.log("mirror · resize \(next) (top swipe)")
    }

    // MARK: - Trackpad gestures

}
