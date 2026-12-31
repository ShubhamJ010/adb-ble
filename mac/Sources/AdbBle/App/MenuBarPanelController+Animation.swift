import AppKit
import QuartzCore
import SwiftUI

extension MenuBarPanelController {
    func finishOpenAnimation() {
        stopDisplayLink()
        isAnimatingOpen = false
        flightState.isFlightHidden = false
        panel.alphaValue = 1
        resetClipLayer()
        if let anchorButton {
            applyArrowShape(for: panel.frame, relativeTo: anchorButton)
        }
        flightIsActive = false
        onRevealProgress(1)
        // Hide via CoreAnimation layer opacity (same commit as SwiftUI/AppKit draw)
        // before ordering out the window, eliminating the 1-frame double-exposure flash.
        flightFadeGeneration &+= 1
        let gen = flightFadeGeneration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flightGlyphs.containerLayer.opacity = 0
        CATransaction.commit()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.flightFadeGeneration == gen else { return }
            self.flightWindow.alphaValue = 1
            self.flightWindow.orderOut(nil)
        }
    }

    func resize(toHeight height: CGFloat, contentHeight: CGFloat) {
        guard isShownState, !isClosing, height > 0 else { return }
        if contentHeight > 0, abs(contentHeight - self.contentHeight) > 0.5 {
            self.contentHeight = contentHeight
        }
        let visibleHeight = ceil(height) + Self.arrowHeight
        let targetHeight = visibleHeight + Self.bottomBleed
        let width = panel.frame.width > 0 ? panel.frame.width : 334

        let top = panelTopY > 0
            ? panelTopY
            : (anchorButton.map { computePanelFrame(for: NSSize(width: width, height: visibleHeight), relativeTo: $0).maxY } ?? panel.frame.maxY)
        panelTopY = top

        guard abs(panel.frame.height - targetHeight) > 0.5 || abs(panel.frame.maxY - top) > 0.5 else { return }
        let centeredX: CGFloat
        if let anchorButton {
            centeredX = computePanelFrame(for: NSSize(width: width, height: visibleHeight), relativeTo: anchorButton).minX
        } else {
            centeredX = panel.frame.minX
        }
        let newFrame = NSRect(x: centeredX, y: top - targetHeight, width: width, height: targetHeight)
        let sizeChanged = abs(panel.frame.width - newFrame.width) > 0.25
            || abs(panel.frame.height - newFrame.height) > 0.25
        let minXChanged = abs(panel.frame.minX - newFrame.minX) > 0.25
        panel.setFrame(newFrame, display: false)
        syncClipSize(NSSize(width: width, height: visibleHeight))
        layoutHostingView()
        if sizeChanged || minXChanged {
            if let anchorButton {
                applyArrowShape(for: newFrame, relativeTo: anchorButton)
            } else {
                applyClipMask(for: NSSize(width: width, height: visibleHeight), arrowX: currentArrowX)
            }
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
                updateFlightOverlay(progress: 1, panelScale: 1)
                // Wait until the first displayLink tick so SwiftUI commits isFlightHidden = true
                // before the overlay window appears (prevents a 1-frame double-% flash on close).
                flightNeedsOrderFront = true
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
            let p = CGFloat(min(1, max(0, panelMotion.value)))
            let s = Self.closedPanelScale + (1 - Self.closedPanelScale) * p
            updateFlightOverlay(progress: CGFloat(glyphMotion.value), panelScale: s)
        }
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
        flightNeedsOrderFront = false
        panelMotion.reset(to: 0)
        glyphMotion.reset(to: 0)
        stretchMotion.reset()
        rawOverscroll = 0
        scrollResetWork?.cancel()
        scrollResetWork = nil
        finishClose()
    }

    func finishClose() {
        stopDisplayLink()
        // Hide and order out the window BEFORE resetting clipView.layer back to
        // opacity 1 / identity transform, preventing the 1-frame flash on close.
        panel.alphaValue = 0
        panel.orderOut(nil)
        stretchMotion.reset()
        rawOverscroll = 0
        resetClipLayer()
        // Hide via CoreAnimation layer opacity on the same commit as restoring the
        // menu bar title, then order out next turn so WindowServer never stacks both.
        flightFadeGeneration &+= 1
        let gen = flightFadeGeneration
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flightGlyphs.containerLayer.opacity = 0
        CATransaction.commit()
        flightIsActive = false
        flightNeedsOrderFront = false
        flightState.isFlightHidden = false
        onStatusTitleHidden(false)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.flightFadeGeneration == gen else { return }
            self.flightWindow.alphaValue = 1
            self.flightWindow.orderOut(nil)
        }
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
        applyClipMask(for: clipView.bounds.size, arrowX: arrowX)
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
        guard let previous = lastFrameTime else {
            lastFrameTime = link.targetTimestamp
            renderFrame()
            return
        }
        let now = max(previous, link.targetTimestamp)
        let dt = min(0.05, max(0, now - previous))
        lastFrameTime = now
        panelMotion.tick(dt)
        glyphMotion.tick(dt)
        stretchMotion.tick(dt)
        renderFrame()
        guard panelMotion.isSettled, glyphMotion.isSettled, stretchMotion.isSettled else { return }
        stopDisplayLink()
        if isClosing {
            finishClose()
        } else {
            finishOpenAnimation()
        }
    }

    func setClipAnchor(width: CGFloat) {
        guard width > 0, let layer = clipView.layer else { return }
        let anchorX = min(0.88, max(0.12, currentArrowX / width))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.anchorPoint = CGPoint(x: anchorX, y: 0)
        layer.position = CGPoint(x: width * anchorX, y: 0)
        CATransaction.commit()
    }

    /// Renders one frame of the Portal-style reveal with bounce and top-anchored
    /// squash-and-stretch expanding smoothly into `bottomBleed` (no clipped corners).
    func renderFrame() {
        let rawProgress = CGFloat(max(0, panelMotion.value))
        let clampedProgress = min(1, rawProgress)
        let baseScale = Self.closedPanelScale + (1 - Self.closedPanelScale) * clampedProgress
        let overshoot = max(0, rawProgress - 1)
        let stretch = min(0.06, max(-0.07, overshoot * 0.85 + CGFloat(stretchMotion.value)))
        let scaleY = max(0.12, baseScale * (1 + stretch))
        let scaleX = max(0.12, baseScale * (1 - stretch * 0.32))
        let alpha = min(1, max(0, rawProgress * 1.45))
        if let layer = clipView.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DMakeScale(scaleX, scaleY, 1)
            layer.opacity = Float(alpha)
            CATransaction.commit()
        }
        // Keep window alpha in sync so WindowServer never draws a dark shadow box at scale 0.22.
        if abs(panel.alphaValue - alpha) > 0.01 {
            panel.alphaValue = alpha
        }
        if flightIsActive {
            let glyphScale = min(1.06, scaleY)
            updateFlightOverlay(
                progress: CGFloat(min(1, max(0, glyphMotion.value))),
                panelScale: glyphScale
            )
            if flightNeedsOrderFront {
                flightNeedsOrderFront = false
                flightWindow.orderFrontRegardless()
            }
        }
        onRevealProgress(clampedProgress)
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

    func updateFlightOverlay(progress: CGFloat, panelScale: CGFloat) {
        guard flightIsActive, flightLabelSize.width > 0, flightLabelSize.height > 0 else { return }
        let anchor = CGPoint(x: panel.frame.minX + currentArrowX, y: panelTopY)
        let rect = MenuBarPanelGeometry.cardLockedFlightRect(
            start: flightStartScreenRect,
            end: flightEndScreenRect,
            anchor: anchor,
            panelScale: panelScale,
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
}
