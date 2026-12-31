import AppKit
import QuartzCore
import SwiftUI

extension MenuBarPanelController {
    var isVisible: Bool { isShownState && !isClosing }
    var window: NSWindow { panel }

    func configurePanel() {
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.onCancel = { [weak self] in
            self?.close()
        }

        rootContainer.wantsLayer = true
        rootContainer.layer?.masksToBounds = false

        clipView.wantsLayer = true
        clipView.layer?.masksToBounds = true
        clipView.clipsToBounds = true

        materialView.material = .popover
        materialView.blendingMode = .behindWindow
        materialView.state = .active
        materialView.translatesAutoresizingMaskIntoConstraints = true
        materialView.autoresizingMask = [.width, .height]
        materialView.frame = clipView.bounds
        clipView.addSubview(materialView)

        clipMaskLayer.fillColor = NSColor.black.cgColor
        clipView.layer?.mask = clipMaskLayer

        borderLayer.fillColor = nil
        borderLayer.strokeColor = NSColor.white.withAlphaComponent(0.16).cgColor
        // Outer half is clipped by clipMaskLayer, leaving a crisp ~0.5pt inner hairline.
        borderLayer.lineWidth = 1.0
        borderLayer.lineJoin = .round
        borderLayer.zPosition = 100

        hosting.view.translatesAutoresizingMaskIntoConstraints = true
        hosting.view.autoresizingMask = []
        clipView.addSubview(hosting.view)

        edgeHosting.translatesAutoresizingMaskIntoConstraints = false
        clipView.addSubview(edgeHosting)
        NSLayoutConstraint.activate([
            edgeHosting.leadingAnchor.constraint(
                equalTo: clipView.leadingAnchor,
                constant: -ShadeEdgeMetrics.horizontalBleed
            ),
            edgeHosting.trailingAnchor.constraint(
                equalTo: clipView.trailingAnchor,
                constant: ShadeEdgeMetrics.horizontalBleed
            ),
            edgeHosting.bottomAnchor.constraint(equalTo: clipView.bottomAnchor),
            edgeHosting.heightAnchor.constraint(equalToConstant: ShadeEdgeMetrics.overlayHeight),
        ])

        clipView.layer?.addSublayer(borderLayer)
        clipView.translatesAutoresizingMaskIntoConstraints = true
        clipView.autoresizingMask = []
        rootContainer.addSubview(clipView)
        panel.contentView = rootContainer
    }

    func configureFlightWindow() {
        flightWindow.isFloatingPanel = true
        // One level above the menu bar so the flying text crosses the boundary cleanly.
        flightWindow.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        flightWindow.isOpaque = false
        flightWindow.backgroundColor = .clear
        flightWindow.hasShadow = false
        flightWindow.ignoresMouseEvents = true
        flightWindow.hidesOnDeactivate = false
        flightWindow.animationBehavior = .none
        flightWindow.isReleasedWhenClosed = false
        flightWindow.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        flightContainer.wantsLayer = true
        flightContainer.layer?.masksToBounds = false
        flightContainer.layer?.addSublayer(flightGlyphs.containerLayer)
        flightWindow.contentView = flightContainer
    }

    func installObservers() {
        let center = NotificationCenter.default
        menuObservers.append(
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                self?.menuTrackingCount += 1
            }
        )
        menuObservers.append(
            center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.menuTrackingCount = max(0, self.menuTrackingCount - 1)
            }
        )
    }

    func installMonitors() {
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                guard let self, self.isShownState, !self.isClosing, self.menuTrackingCount == 0 else { return }
                let mouse = NSEvent.mouseLocation
                let visibleFrame = NSRect(
                    x: self.panel.frame.minX,
                    y: self.panel.frame.minY + Self.bottomBleed,
                    width: self.panel.frame.width,
                    height: max(0, self.panel.frame.height - Self.bottomBleed)
                )
                if visibleFrame.contains(mouse) { return }
                if let button = self.anchorButton,
                   let btnWin = button.window,
                   btnWin.convertToScreen(button.convert(button.bounds, to: nil)).contains(mouse) {
                    return
                }
                self.close()
            }
        }
        if localKeyMonitor == nil {
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.isShownState, !self.isClosing, event.keyCode == 53 else { return event }
                self.close()
                return nil
            }
        }
    }

    func removeMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        scrollResetWork?.cancel()
        scrollResetWork = nil
        rawOverscroll = 0
    }

    func handleShadeOverscroll(_ delta: Double?) {
        guard isShownState, !isClosing, !isAnimatingOpen,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        guard let delta else {
            releaseOverscroll()
            return
        }
        if displayLink == nil {
            setClipAnchor(width: panel.frame.width)
        }
        rawOverscroll = max(-420, min(420, rawOverscroll + delta * 1.4))
        stretchMotion.setTarget(MenuBarStretchMotion.rubberBand(delta: rawOverscroll))
        startDisplayLink()
        scheduleOverscrollRelease()
    }

    private func scheduleOverscrollRelease() {
        scrollResetWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.releaseOverscroll()
        }
        scrollResetWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func releaseOverscroll() {
        scrollResetWork?.cancel()
        scrollResetWork = nil
        rawOverscroll = 0
        guard stretchMotion.target != 0 || !stretchMotion.isSettled else { return }
        stretchMotion.setTarget(0)
        startDisplayLink()
    }

    // MARK: - Open / Resize / Close

    func show(
        pctText: String?,
        tint: Color,
        allowFlight: Bool
    ) {
        transitionID += 1
        let myID = transitionID
        isClosing = false
        isShownState = true
        isAnimatingOpen = true
        pendingShowWork?.cancel()
        stopDisplayLink()
        flightFadeGeneration &+= 1
        flightWindow.alphaValue = 1
        flightWindow.orderOut(nil)
        flightIsActive = false
        flightNeedsOrderFront = false
        flightState.isFlightHidden = false
        panelMotion.reset(to: 0)
        glyphMotion.reset(to: 0)
        stretchMotion.reset()
        rawOverscroll = 0

        guard let button = anchorButton else { return }

        // Keep panel invisible until SwiftUI reports its initial collapsed height
        // AND the battery readout rect so the entrance starts at the exact final size.
        panel.alphaValue = 0
        clipView.isHidden = false
        clipView.layer?.removeAllAnimations()

        // Capture original `32%` rect while the menu bar title is still visible.
        // Do NOT hide the title or flash the overlay during the 45ms invisible
        // layout wait; swap atomically right when frame 0 of the reveal starts.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let preFlightButtonRect = buttonScreenFrame(button)
        if allowFlight && !reduceMotion, let pctText, !pctText.isEmpty {
            savedTitleScreenRect = statusTitleScreenRect(for: button, fallback: preFlightButtonRect)
        } else {
            savedTitleScreenRect = .zero
            onStatusTitleHidden(false)
        }

        rootContainer.layoutSubtreeIfNeeded()
        let fallbackSize = preferredHostingSize()
        let provisionalFrame = computePanelFrame(for: fallbackSize, relativeTo: button)
        panel.setFrame(provisionalFrame, display: false)
        syncClipSize(fallbackSize)
        layoutHostingView()
        applyArrowShape(for: provisionalFrame, relativeTo: button)
        panel.orderFrontRegardless()

        NSApp.activate(ignoringOtherApps: true)
        installMonitors()

        pendingOpen = (myID, pctText, tint, allowFlight)
        let work = DispatchWorkItem { [weak self] in
            self?.triggerPendingOpen()
        }
        pendingShowWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045, execute: work)
    }

    func triggerPendingOpen() {
        guard let pending = pendingOpen else { return }
        pendingOpen = nil
        pendingShowWork?.cancel()
        pendingShowWork = nil
        guard transitionID == pending.id, !isClosing else { return }
        beginOpenAnimation(
            pctText: pending.pctText,
            tint: pending.tint,
            allowFlight: pending.allowFlight
        )
    }

    func beginOpenAnimation(
        pctText: String?,
        tint: Color,
        allowFlight: Bool
    ) {
        guard let button = anchorButton else { return }

        rootContainer.layoutSubtreeIfNeeded()
        let visibleHeight = max(0, panel.frame.height - Self.bottomBleed)
        let targetHeight = visibleHeight > 0 ? visibleHeight : preferredHostingSize().height
        let width = panel.frame.width > 0 ? panel.frame.width : 334
        let visibleSize = NSSize(width: width, height: ceil(targetHeight))
        let finalFrame = computePanelFrame(for: visibleSize, relativeTo: button)
        panelTopY = finalFrame.maxY

        panel.setFrame(finalFrame, display: true)
        syncClipSize(visibleSize)
        layoutHostingView()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let canFly = allowFlight && !reduceMotion && pctText != nil && !flightState.targetRectInRoot.isEmpty

        flightState.isFlightHidden = canFly
        if !canFly {
            // If we hid the title optimistically in show() but target rect wasn't ready, restore it.
            onStatusTitleHidden(false)
        }

        if reduceMotion || clipView.layer == nil {
            flightIsActive = false
            flightWindow.alphaValue = 1
            flightWindow.orderOut(nil)
            flightState.isFlightHidden = false
            onStatusTitleHidden(false)
            onRevealProgress(1)
            isAnimatingOpen = false
            panel.alphaValue = 1
            panel.makeKey()
            return
        }

        guard let layer = clipView.layer else { return }

        // Apply the unified rounded-rect + popover-arrow shape clipped to exact height.
        // Pill frame already settled during show()'s invisible layout window.
        applyArrowShape(for: finalFrame, relativeTo: button)

        // Start invisible and fade window + layer together so WindowServer never
        // flashes a dark shadow rectangle before the rounded arrow scales up.
        setClipAnchor(width: finalFrame.width)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeScale(Self.closedPanelScale, Self.closedPanelScale, 1)
        layer.opacity = 0
        CATransaction.commit()

        panel.alphaValue = 0
        panel.makeKey()

        var flightReady = false
        if canFly, let pctText {
            let startRect = savedTitleScreenRect.isEmpty
                ? statusTitleScreenRect(for: button, fallback: buttonScreenFrame(button))
                : savedTitleScreenRect
            let endRect = targetScreenRect(in: finalFrame)
            if prepareFlightOverlay(pctText: pctText, tint: tint, from: startRect, to: endRect) {
                flightIsActive = true
                updateFlightOverlay(progress: 0, panelScale: Self.closedPanelScale)
                flightWindow.orderFrontRegardless()
                // Hide the real menu bar title only after the overlay is on screen
                // so there is never a blank or dimmed frame before motion starts.
                onStatusTitleHidden(true)
                onRevealProgress(0)
                flightReady = true
            }
        }
        if !flightReady {
            flightIsActive = false
            flightWindow.orderOut(nil)
            flightState.isFlightHidden = false
            onStatusTitleHidden(false)
            onRevealProgress(1)
        }

        panelMotion.reset(to: 0)
        glyphMotion.reset(to: 0)
        stretchMotion.reset()
        rawOverscroll = 0
        renderFrame()
        panelMotion.animate(to: 1)
        glyphMotion.open()
        startDisplayLink()
    }

}
