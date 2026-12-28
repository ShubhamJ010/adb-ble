import AppKit
import QuartzCore
import SwiftUI

extension MenuBarPanelController {
    func finishOpenAnimation() {
        stopDisplayLink()
        isAnimatingOpen = false
        flightState.isFlightHidden = false
        resetClipLayer()
        if let anchorButton {
            applyArrowShape(for: panel.frame, relativeTo: anchorButton)
        }
        let hadFlight = flightIsActive
        flightIsActive = false
        onRevealProgress(1)
        if hadFlight, flightWindow.isVisible {
            fadeOutFlightWindow()
        } else {
            flightWindow.alphaValue = 1
            flightWindow.orderOut(nil)
        }
    }

    func resize(toHeight height: CGFloat, contentHeight: CGFloat) {
        guard isShownState, !isClosing, height > 0 else { return }
        if contentHeight > 0, abs(contentHeight - self.contentHeight) > 0.5 {
            self.contentHeight = contentHeight
        }
        let targetHeight = ceil(height) + Self.arrowHeight
        let width = panel.frame.width > 0 ? panel.frame.width : 360

        let top = panelTopY > 0
            ? panelTopY
            : (anchorButton.map { computePanelFrame(for: NSSize(width: width, height: targetHeight), relativeTo: $0).maxY } ?? panel.frame.maxY)
        panelTopY = top

        guard abs(panel.frame.height - targetHeight) > 0.5 || abs(panel.frame.maxY - top) > 0.5 else { return }
        let centeredX: CGFloat
        if let anchorButton {
            centeredX = computePanelFrame(for: NSSize(width: width, height: targetHeight), relativeTo: anchorButton).minX
        } else {
            centeredX = panel.frame.minX
        }
        let newFrame = NSRect(x: centeredX, y: top - targetHeight, width: width, height: targetHeight)
        panel.setFrame(newFrame, display: true)
        syncClipSize(newFrame.size)
        layoutHostingView()
        if let anchorButton {
            applyArrowShape(for: newFrame, relativeTo: anchorButton)
        } else {
            applyClipMask(for: newFrame.size, arrowX: currentArrowX)
        }

        if isAnimatingOpen, pendingOpen != nil {
            DispatchQueue.main.async { [weak self] in
                self?.triggerPendingOpen()
            }
        }
    }

    func close(pctText: String? = nil, tint: Color = .primary, allowFlight: Bool = false) {
        guard isShownState, !isClosing else { return }
        isClosing = true
        isAnimatingOpen = false
        pendingShowWork?.cancel()
        pendingShowWork = nil
        pendingOpen = nil
        transitionID += 1
        removeMonitors()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !reduceMotion, let button = anchorButton, let layer = clipView.layer else {
            finishClose()
            return
        }

        let currentFrame = panel.frame
        let buttonScreenRect = buttonScreenFrame(button)
        let titleRect = savedTitleScreenRect.isEmpty
            ? statusTitleScreenRect(for: button, fallback: buttonScreenRect)
            : savedTitleScreenRect
        let readoutRect = targetScreenRect(in: currentFrame)
        let canFly = (allowFlight || flightIsActive)
            && (pctText != nil || flightIsActive)
            && !titleRect.isEmpty
            && !readoutRect.isEmpty

        var flightStarted = false
        if canFly {
            if flightIsActive {
                // Mid-open reversal: keep the live overlay and its endpoints;
                // the glyph spring simply flips toward the menu bar title.
                flightState.isFlightHidden = true
                flightWindow.alphaValue = 1
                flightWindow.orderFrontRegardless()
                flightStarted = true
            } else if let pctText, prepareFlightOverlay(
                pctText: pctText,
                tint: tint,
                from: titleRect,
                to: readoutRect
            ) {
                flightIsActive = true
                flightState.isFlightHidden = true
                updateFlightOverlay(progress: 1)
                flightWindow.orderFrontRegardless()
                flightStarted = true
            }
        }
        if !flightStarted {
            flightState.isFlightHidden = false
        }

        applyArrowShape(for: currentFrame, relativeTo: button)

        let anchorX = min(0.88, max(0.12, currentArrowX / currentFrame.width))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.anchorPoint = CGPoint(x: anchorX, y: 0)
        layer.position = CGPoint(x: currentFrame.width * anchorX, y: 0)
        CATransaction.commit()

        let fromRest = panelMotion.isSettled && panelMotion.value >= 0.999
            && glyphMotion.isSettled && glyphMotion.value >= 0.999
        panelMotion.animate(to: 0)
        glyphMotion.close(fromRest: fromRest)
        if flightStarted {
            updateFlightOverlay(progress: CGFloat(glyphMotion.value))
        }
        renderFrame()
        startDisplayLink()
    }

    func forceCloseImmediate() {
        pendingShowWork?.cancel()
        pendingShowWork = nil
        pendingOpen = nil
        transitionID += 1
        removeMonitors()
        stopDisplayLink()
        flightFadeGeneration &+= 1
        flightWindow.alphaValue = 1
        flightWindow.orderOut(nil)
        flightIsActive = false
        panelMotion.reset(to: 0)
        glyphMotion.reset(to: 0)
        finishClose()
    }

    func finishClose() {
        stopDisplayLink()
        // Hide and order out the window BEFORE resetting clipView.layer back to
        // opacity 1 / identity transform, preventing the 1-frame flash on close.
        panel.alphaValue = 0
        panel.orderOut(nil)
        resetClipLayer()
        // Order out immediately on close so the real menu bar `80%` never shows beside a fading duplicate.
        flightFadeGeneration &+= 1
        flightWindow.alphaValue = 1
        flightWindow.orderOut(nil)
        flightIsActive = false
        flightState.isFlightHidden = false
        onStatusTitleHidden(false)
        onRevealProgress(1)
        isShownState = false
        isClosing = false
        isAnimatingOpen = false
        onDidClose()
    }

    func applyArrowShape(for panelFrame: NSRect, relativeTo button: NSStatusBarButton) {
        let btnRect = buttonScreenFrame(button)
        let minArrowX = Self.cornerRadius + Self.arrowWidth / 2 + 4
        let maxArrowX = max(minArrowX, panelFrame.width - Self.cornerRadius - Self.arrowWidth / 2 - 4)
        let arrowX = min(max(btnRect.midX - panelFrame.minX, minArrowX), maxArrowX)
        currentArrowX = arrowX
        applyClipMask(for: panelFrame.size, arrowX: arrowX)
    }

    func applyClipMask(for size: NSSize, arrowX: CGFloat) {
        let path = MenuBarPanelGeometry.popoverArrowPath(
            size: size,
            arrowX: arrowX,
            arrowWidth: Self.arrowWidth,
            arrowHeight: Self.arrowHeight,
            cornerRadius: Self.cornerRadius
        )
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clipMaskLayer.frame = CGRect(origin: .zero, size: size)
        clipMaskLayer.path = path
        clipView.layer?.mask = clipMaskLayer
        borderLayer.frame = CGRect(origin: .zero, size: size)
        borderLayer.path = path
        CATransaction.commit()
    }

    func resetClipLayer() {
        guard let layer = clipView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        // Keep the unified arrow mask active after animations finish.
        layer.mask = clipMaskLayer
        layer.opacity = 1
        layer.transform = CATransform3DIdentity
        layer.anchorPoint = CGPoint(x: 0, y: 0)
        layer.position = CGPoint(x: 0, y: 0)
        CATransaction.commit()
    }

    // MARK: - Display-link shared flight

    func startDisplayLink() {
        guard displayLink == nil else { return }
        lastFrameTime = nil
        let proxy = MenuBarDisplayLinkProxy()
        proxy.target = self
        let link = panel.displayLink(target: proxy, selector: #selector(MenuBarDisplayLinkProxy.step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        displayLinkProxy = proxy
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil
        lastFrameTime = nil
    }

    func displayStep(_ link: CADisplayLink) {
        let previous = lastFrameTime ?? link.timestamp
        let now = max(previous, link.targetTimestamp)
        let dt = min(0.05, max(0, now - previous))
        lastFrameTime = now
        panelMotion.tick(dt)
        glyphMotion.tick(dt)
        renderFrame()
        guard panelMotion.isSettled, glyphMotion.isSettled else { return }
        stopDisplayLink()
        if isClosing {
            finishClose()
        } else {
            finishOpenAnimation()
        }
    }

    /// Renders one frame of the Portal-style reveal: the panel card grows from
    /// its arrow tip while the same glyph rect interpolates between endpoints.
    func renderFrame() {
        let progress = CGFloat(min(1, max(0, panelMotion.value)))
        if let layer = clipView.layer {
            let scale = Self.closedPanelScale + (1 - Self.closedPanelScale) * progress
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DMakeScale(scale, scale, 1)
            layer.opacity = Float(min(1, progress * 1.35))
            CATransaction.commit()
        }
        if flightIsActive {
            updateFlightOverlay(progress: CGFloat(min(1, max(0, glyphMotion.value))))
        }
        onRevealProgress(progress)
    }

    /// Sets up the click-through flight window covering both endpoints.
    /// `from` is the menu bar title rect (progress 0), `to` the popover readout (progress 1).
    func prepareFlightOverlay(
        pctText: String,
        tint: Color,
        from startRect: CGRect,
        to endRect: CGRect
    ) -> Bool {
        guard !startRect.isEmpty, !endRect.isEmpty else { return false }
        let backingScale = anchorButton?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let margin = max(CGFloat(48), max(startRect.height, endRect.height) * 1.4)
        let minX = min(startRect.minX, endRect.minX) - margin
        let maxX = max(startRect.maxX, endRect.maxX) + margin
        let minY = min(startRect.minY, endRect.minY) - margin
        let maxY = max(startRect.maxY, endRect.maxY) + margin
        let overlayFrame = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)

        guard let sized = flightGlyphs.prepare(
            pctText: pctText,
            tint: tint,
            scale: backingScale,
            appearance: panel.effectiveAppearance,
            startRect: startRect,
            overlayOrigin: overlayFrame.origin
        ) else { return false }

        flightLabelSize = sized.contentSize
        flightStartScreenRect = startRect
        flightEndScreenRect = endRect
        flightFadeGeneration &+= 1
        flightWindow.alphaValue = 1
        flightWindow.setFrame(overlayFrame, display: true)
        flightContainer.frame = NSRect(origin: .zero, size: overlayFrame.size)
        return true
    }

    func updateFlightOverlay(progress: CGFloat) {
        guard flightIsActive, flightLabelSize.width > 0, flightLabelSize.height > 0 else { return }
        let rect = MenuBarPanelGeometry.interpolate(
            from: flightStartScreenRect,
            to: flightEndScreenRect,
            progress: progress
        )
        flightGlyphs.update(rect: rect, overlayOrigin: flightWindow.frame.origin, progress: progress)
    }

    /// Portal handoff: reveal the real destination, then fade the flight copy.
    func fadeOutFlightWindow(completion: @escaping () -> Void = {}) {
        flightFadeGeneration &+= 1
        let generation = flightFadeGeneration
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = Self.flightHandoffFadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            flightWindow.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.flightFadeGeneration == generation else { return }
            self.flightWindow.orderOut(nil)
            self.flightWindow.alphaValue = 1
            completion()
        })
    }

    // MARK: - Geometry helpers

}
