import AppKit
import SwiftUI

/// Exact-equality on modifier flags is fragile (Caps Lock bit breaks it):
/// classify by relevant bits only, ignoring caps/numericPad/function.
final class MirrorHostingView: NSHostingView<MirrorWindowView> {
    var onRestart: (() -> Void)?
    var onRestartChordMatches: ((NSEvent) -> Bool)?
    var onHoverChanged: ((Bool) -> Void)?
    /// Three-finger tap on the trackpad: toggle pocket mode.
    var onThreeFingerTap: (() -> Void)?
    /// Single click on the top edge: toggle the snapped side.
    var onTopEdgeTap: (() -> Void)?
    /// Two-finger tap-or-hold: Android long-press at this view point.
    var onTwoFingerHold: ((NSPoint) -> Void)?
    /// Two-finger swipe: average normalized travel (dx < 0 = left, dy > 0 = up)
    /// and whether the gesture began in the top glass bezel strip.
    var onTwoFingerSwipe: ((CGFloat, CGFloat, Bool) -> Void)?
    var onDragMoved: (() -> Void)?
    var canAcceptImageDrop: (() -> Bool)?
    var onImageDropped: ((Data, String) -> Void)?
    /// While pocketed, restricts hit-testing to the visible tilted wedge so
    /// transparent space around it passes clicks through to apps behind.
    var pocketWedgeHitTest: ((NSPoint) -> Bool)?
    /// While pocketed, lets the edge-attached Apps tab receive clicks even
    /// though it sits outside the tilted mirror wedge.
    var pocketControlHitTest: ((NSPoint) -> Bool)?
    var hoverTrackingArea: NSTrackingArea?
    var isDragging: Bool { dragStart != nil }


    required init(rootView: MirrorWindowView) {
        super.init(rootView: rootView)
        allowedTouchTypes = [.indirect]
        registerForDraggedTypes([.fileURL, .png, .tiff])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("MirrorHostingView is created in code only")
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }

    // Drag by the frame only, manual tracking: `mouseDownCanMoveWindow` was
    // ignored through the SwiftUI hosting view (verified: frame grab did
    // nothing), so mouse-down records the grab and mouse-dragged moves the
    // panel by the same delta. The grab zone is the outer strip only —
    // `hitTest` claims just that strip for self and passes the interior to
    // SwiftUI subviews, so future phone input (tap/swipe over the video)
    // reaches its views instead of moving the window. A future control
    // placed in the strip needs its own hit-test exception.
    var dragStart: NSPoint?
    var windowStartOrigin: NSPoint?
    var dragMoved = false
    var dragStartedOnTopEdge = false

    func isFrameStripPoint(_ point: NSPoint) -> Bool {
        isFrameStrip(point)
    }

    func isFrameStrip(_ point: NSPoint) -> Bool {
        point.x < 12 || point.y < 12 || point.x > bounds.width - 12 || point.y > bounds.height - 12
    }

    func isTopEdge(_ point: NSPoint) -> Bool {
        isFlipped ? point.y <= 12 : point.y >= bounds.height - 12
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if let pocketControlHitTest, pocketControlHitTest(point) {
            return super.hitTest(point) ?? self
        }
        if let pocketWedgeHitTest {
            return pocketWedgeHitTest(point) ? self : nil
        }
        return isFrameStrip(point) ? self : super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard isFrameStrip(point) else {
            dragStart = nil
            windowStartOrigin = nil
            dragMoved = false
            dragStartedOnTopEdge = false
            return
        }
        dragStart = NSEvent.mouseLocation
        windowStartOrigin = window?.frame.origin
        dragMoved = false
        dragStartedOnTopEdge = isTopEdge(point)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let windowStartOrigin, let window else { return }
        dragMoved = true
        let current = NSEvent.mouseLocation
        window.setFrameOrigin(NSPoint(
            x: windowStartOrigin.x + current.x - dragStart.x,
            y: windowStartOrigin.y + current.y - dragStart.y
        ))
        onDragMoved?()
    }

    override func mouseUp(with event: NSEvent) {
        if dragStart != nil, !dragMoved, dragStartedOnTopEdge {
            onTopEdgeTap?()
        }
        dragStart = nil
        windowStartOrigin = nil
        dragMoved = false
        dragStartedOnTopEdge = false
    }

    // MARK: - Trackpad finger gestures

    // Indirect NSTouch tracking (`allowedTouchTypes = [.indirect]`):
    // NSClickGestureRecognizer defaults to `.direct` (Touch Bar) and left
    // mouse button, so it never saw trackpad 3-finger taps and fired 2-finger
    // handlers on 1-finger clicks. Two-finger taps are also handled via
    // `rightMouseDown` in `MirrorPanelController` (macOS secondary click).
    var touchGestureState = MirrorTouchGestureState()
    var twoFingerHoldTimer: DispatchWorkItem?
    var touchStartedInTopStrip = false

    func cancelTwoFingerHold() {
        twoFingerHoldTimer?.cancel()
        twoFingerHoldTimer = nil
        touchGestureState.cancelHold()
    }

    func cancelTopStripSwipe() {
        touchStartedInTopStrip = false
    }

    override func touchesBegan(with event: NSEvent) {
        if touchGestureState.peakCount == 0, let window {
            let mouse = NSEvent.mouseLocation
            touchStartedInTopStrip = window.frame.contains(mouse)
                && MirrorPanelController.isInTopGestureBand(
                    screenY: mouse.y,
                    panelMaxY: window.frame.maxY
                )
        }
        handleTouchEvent(event)
        super.touchesBegan(with: event)
    }

    override func touchesMoved(with event: NSEvent) {
        handleTouchEvent(event)
        super.touchesMoved(with: event)
    }

    override func touchesEnded(with event: NSEvent) {
        handleTouchEvent(event)
        super.touchesEnded(with: event)
    }

    override func touchesCancelled(with event: NSEvent) {
        cancelTwoFingerHold()
        touchStartedInTopStrip = false
        touchGestureState.reset()
        super.touchesCancelled(with: event)
    }

    func handleTouchEvent(_ event: NSEvent) {
        let touching = event.touches(matching: .touching, in: self).map {
            MirrorTouchGestureState.TouchSample(
                id: ObjectIdentifier($0.identity),
                position: $0.normalizedPosition
            )
        }
        let startedInTopStrip = touchStartedInTopStrip
        let result = touchGestureState.update(touching: touching, at: event.timestamp)
        if touching.isEmpty {
            touchStartedInTopStrip = false
        }
        switch result.hold {
        case .arm:
            armTwoFingerHoldTimer()
        case .cancel:
            twoFingerHoldTimer?.cancel()
            twoFingerHoldTimer = nil
        case .none:
            break
        }
        if let event = result.event {
            switch event {
            case .threeFingerTap:
                onThreeFingerTap?()
            case .twoFingerSwipe(let dx, let dy):
                onTwoFingerSwipe?(dx, dy, startedInTopStrip)
            }
        }
    }

    func armTwoFingerHoldTimer() {
        twoFingerHoldTimer?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let window = self.window else { return }
            self.touchGestureState.markHoldFired()
            self.twoFingerHoldTimer = nil
            let point = self.convert(window.mouseLocationOutsideOfEventStream, from: nil)
            self.onTwoFingerHold?(point)
        }
        twoFingerHoldTimer = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + MirrorTouchGestureState.holdDuration,
            execute: work
        )
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let onRestartChordMatches, onRestartChordMatches(event) {
            onRestart?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canAcceptImageDrop?() == true,
              MirrorSession.pasteboardImage(from: sender.draggingPasteboard) != nil else {
            return []
        }
        return .copy
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard canAcceptImageDrop?() == true,
              let (data, mime) = MirrorSession.pasteboardImage(from: sender.draggingPasteboard) else {
            return false
        }
        onImageDropped?(data, mime)
        return true
    }
}
