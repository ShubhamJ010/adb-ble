import AppKit
import QuartzCore
import SwiftUI

/// Shared state between `MenuBarPanelController` and `DeviceTab` for the
/// experimental Dots-style menu-bar → popover battery percentage flight.
@Observable
final class MenuBarBatteryFlightState {
    /// Measured rect of the big `33%` readout inside `menuRoot` (flipped, top-left origin).
    var targetRectInRoot: CGRect = .zero
    /// True while the flying overlay owns the battery readout so no double text appears.
    var isFlightHidden: Bool = false
}

/// Borderless non-activating panel used instead of `NSPopover` so the battery
/// percentage can fly across the window boundary from the menu bar into the card.
private final class MenuBarFloatingPanel: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// Flipped clip view so the full SwiftUI layout stays pinned to the top while
/// the panel height animates or tracks the pull-down Device shade.
private final class MenuBarPanelClipView: NSView {
    override var isFlipped: Bool { true }
}

/// Pass-through hosting view used for the bottom glass edge overlay.
private final class PanelPassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Owns the experimental borderless menu bar panel and the transient overlay
/// window that flies the battery percentage across the menu bar boundary.
///
/// Animates the live `clipView` layer directly (never hiding it behind a blank
/// `cacheDisplay` snapshot) while keeping a unified rounded-rect + popover-arrow
/// `CAShapeLayer` mask and hairline border at every frame.
final class MenuBarPanelController: NSObject {
    private let panel: MenuBarFloatingPanel
    /// Plain flipped content view owned by AppKit; its layer is never transformed.
    private let rootContainer: MenuBarPanelClipView
    /// Live interactive content clipped and transformed for open/close.
    private let clipView: MenuBarPanelClipView
    /// Unified behind-window material filling both the card and the top arrow.
    private let materialView = NSVisualEffectView()
    /// Unified rounded-rect + popover-arrow mask (always active).
    private let clipMaskLayer = CAShapeLayer()
    /// Crisp hairline stroke following the exact same arrow + card path.
    private let borderLayer = CAShapeLayer()
    private let hosting: NSHostingController<MenuBarView>
    private let edgeHosting: PanelPassThroughHostingView<DeviceShadeEdgeOverlay>
    private let flightWindow: NSPanel
    private let flightContainer: NSView
    private let flightTextHost: NSHostingView<FlightBatteryLabel>
    private let flightState: MenuBarBatteryFlightState

    private let onStatusTitleHidden: (Bool) -> Void
    private let onDidClose: () -> Void
    private weak var anchorButton: NSStatusBarButton?

    private var contentHeight: CGFloat = 0
    private var panelTopY: CGFloat = 0
    private var currentArrowX: CGFloat = 180
    /// Captured before `32%` is removed so close lands back in the exact original slot.
    private var savedTitleScreenRect: NSRect = .zero
    private var pendingShowWork: DispatchWorkItem?
    private var pendingOpen: (id: Int, pctText: String?, tint: Color, allowFlight: Bool)?
    private var transitionID = 0
    private var isClosing = false
    private var isShownState = false
    private var isAnimatingOpen = false
    private var menuTrackingCount = 0
    private var menuObservers: [NSObjectProtocol] = []
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?

    private static let arrowHeight: CGFloat = 8
    private static let arrowWidth: CGFloat = 22
    /// Distance from the menu bar bottom to the tip of the popover arrow.
    private static let panelGap: CGFloat = 2
    private static let screenMargin: CGFloat = 8
    private static let cornerRadius: CGFloat = 18
    // Tuned so the percentage visibly floats out of the menu bar and settles with a soft 2% bounce.
    private static let panelOpenSpringStiffness: CGFloat = 260
    private static let panelOpenSpringDamping: CGFloat = 26
    private static let flightOpenSpringStiffness: CGFloat = 220
    private static let flightOpenSpringDamping: CGFloat = 22
    private static let closeDuration: CFTimeInterval = 0.34

    var isVisible: Bool { isShownState && !isClosing }
    var window: NSWindow { panel }

    init(
        rootView: MenuBarView,
        shadeState: ShadeAnimationState,
        flightState: MenuBarBatteryFlightState,
        anchorButton: NSStatusBarButton,
        onStatusTitleHidden: @escaping (Bool) -> Void,
        onDidClose: @escaping () -> Void
    ) {
        self.hosting = NSHostingController(rootView: rootView)
        self.hosting.sizingOptions = .preferredContentSize
        self.edgeHosting = PanelPassThroughHostingView(
            rootView: DeviceShadeEdgeOverlay(state: shadeState)
        )
        self.rootContainer = MenuBarPanelClipView(frame: NSRect(x: 0, y: 0, width: 360, height: 460))
        self.clipView = MenuBarPanelClipView(frame: NSRect(x: 0, y: 0, width: 360, height: 460))
        self.flightState = flightState
        self.anchorButton = anchorButton
        self.onStatusTitleHidden = onStatusTitleHidden
        self.onDidClose = onDidClose

        self.panel = MenuBarFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 460),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        self.flightWindow = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        self.flightContainer = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 120))
        self.flightTextHost = NSHostingView(
            rootView: FlightBatteryLabel(pctText: "—", tint: .primary)
        )

        super.init()
        configurePanel()
        configureFlightWindow()
        installObservers()
    }

    deinit {
        pendingShowWork?.cancel()
        removeMonitors()
        flightWindow.orderOut(nil)
        panel.orderOut(nil)
        for observer in menuObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func configurePanel() {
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

    private func configureFlightWindow() {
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
        flightTextHost.wantsLayer = true
        flightTextHost.layer?.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        flightContainer.addSubview(flightTextHost)
        flightWindow.contentView = flightContainer
    }

    private func installObservers() {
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

    private func installMonitors() {
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                guard let self, self.isShownState, !self.isClosing, self.menuTrackingCount == 0 else { return }
                let mouse = NSEvent.mouseLocation
                if self.panel.frame.contains(mouse) { return }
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

    private func removeMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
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

        guard let button = anchorButton else { return }

        // Keep panel invisible until SwiftUI reports its initial collapsed height
        // AND the battery readout rect so the entrance starts at the exact final size.
        panel.alphaValue = 0
        clipView.isHidden = false
        clipView.layer?.removeAllAnimations()

        // Capture original `32%` rect and switch the menu bar item to the locked
        // `[battery] ^` pill NOW while the panel is still invisible (alpha = 0).
        // That way AppKit settles the pill's final screen frame BEFORE we compute
        // the panel origin, arrow tip, and spring anchor — zero post-open snap.
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let preFlightButtonRect = buttonScreenFrame(button)
        if allowFlight && !reduceMotion && pctText != nil {
            savedTitleScreenRect = statusTitleScreenRect(for: button, fallback: preFlightButtonRect)
            onStatusTitleHidden(true)
        } else {
            savedTitleScreenRect = .zero
            onStatusTitleHidden(false)
        }

        rootContainer.layoutSubtreeIfNeeded()
        let fallbackSize = preferredHostingSize()
        let provisionalFrame = computePanelFrame(for: fallbackSize, relativeTo: button)
        panel.setFrame(provisionalFrame, display: false)
        syncClipSize(provisionalFrame.size)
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

    private func triggerPendingOpen() {
        guard let pending = pendingOpen else { return }
        pendingOpen = nil
        pendingShowWork?.cancel()
        pendingShowWork = nil
        guard transitionID == pending.id, !isClosing else { return }
        beginOpenAnimation(
            myID: pending.id,
            pctText: pending.pctText,
            tint: pending.tint,
            allowFlight: pending.allowFlight
        )
    }

    private func beginOpenAnimation(
        myID: Int,
        pctText: String?,
        tint: Color,
        allowFlight: Bool
    ) {
        guard let button = anchorButton else { return }

        rootContainer.layoutSubtreeIfNeeded()
        let targetHeight = panel.frame.height > 0 ? panel.frame.height : preferredHostingSize().height
        let width = panel.frame.width > 0 ? panel.frame.width : 360
        let finalFrame = computePanelFrame(for: NSSize(width: width, height: ceil(targetHeight)), relativeTo: button)
        panelTopY = finalFrame.maxY

        panel.setFrame(finalFrame, display: true)
        syncClipSize(finalFrame.size)
        layoutHostingView()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let canFly = allowFlight && !reduceMotion && pctText != nil && !flightState.targetRectInRoot.isEmpty

        flightState.isFlightHidden = canFly
        if !canFly {
            // If we hid the title optimistically in show() but target rect wasn't ready, restore it.
            onStatusTitleHidden(false)
        }

        if reduceMotion || clipView.layer == nil {
            flightState.isFlightHidden = false
            onStatusTitleHidden(false)
            isAnimatingOpen = false
            panel.alphaValue = 1
            panel.makeKey()
            return
        }

        guard let layer = clipView.layer else { return }

        // Apply the unified rounded-rect + popover-arrow shape clipped to exact height.
        // Pill frame already settled during show()'s invisible layout window.
        applyArrowShape(for: finalFrame, relativeTo: button)

        let buttonScreenRect = buttonScreenFrame(button)
        let anchorX = min(0.88, max(0.12, currentArrowX / finalFrame.width))
        let startTransform = CATransform3DConcat(
            CATransform3DMakeScale(0.36, 0.26, 1),
            CATransform3DMakeTranslation(0, -12, 0)
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.anchorPoint = CGPoint(x: anchorX, y: 0)
        layer.position = CGPoint(x: finalFrame.width * anchorX, y: 0)
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        CATransaction.commit()

        panel.alphaValue = 1
        panel.makeKey()

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.transitionID == myID, !self.isClosing else { return }
            self.finishOpenAnimation()
        }

        let transformAnim = CASpringAnimation(keyPath: "transform")
        transformAnim.fromValue = NSValue(caTransform3D: startTransform)
        transformAnim.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        transformAnim.mass = 1.0
        transformAnim.stiffness = Self.panelOpenSpringStiffness
        transformAnim.damping = Self.panelOpenSpringDamping
        transformAnim.initialVelocity = 0
        transformAnim.duration = transformAnim.settlingDuration

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.0
        opacityAnim.toValue = 1.0
        opacityAnim.duration = 0.22
        opacityAnim.timingFunction = CAMediaTimingFunction(name: .easeOut)

        layer.add(transformAnim, forKey: "dotsOpenTransform")
        layer.add(opacityAnim, forKey: "dotsOpenOpacity")

        if canFly, let pctText {
            let startRect = savedTitleScreenRect.isEmpty
                ? statusTitleScreenRect(for: button, fallback: buttonScreenRect)
                : savedTitleScreenRect
            let endRect = targetScreenRect(in: finalFrame)
            if !endRect.isEmpty {
                startBatteryFlight(
                    pctText: pctText,
                    tint: tint,
                    from: startRect,
                    to: endRect,
                    opening: true
                )
            } else {
                flightState.isFlightHidden = false
                onStatusTitleHidden(false)
            }
        }

        CATransaction.commit()
    }

    private func finishOpenAnimation() {
        isAnimatingOpen = false
        flightState.isFlightHidden = false
        resetClipLayer()
        if let anchorButton {
            applyArrowShape(for: panel.frame, relativeTo: anchorButton)
        }
        flightWindow.orderOut(nil)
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
        let myID = transitionID
        removeMonitors()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard !reduceMotion, let button = anchorButton, let layer = clipView.layer else {
            finishClose()
            return
        }

        let currentFrame = panel.frame
        let buttonScreenRect = buttonScreenFrame(button)
        let canFly = allowFlight && pctText != nil && !flightState.targetRectInRoot.isEmpty

        if canFly {
            flightState.isFlightHidden = true
        }

        applyArrowShape(for: currentFrame, relativeTo: button)

        let anchorX = min(0.88, max(0.12, currentArrowX / currentFrame.width))
        let endTransform = CATransform3DConcat(
            CATransform3DMakeScale(0.30, 0.22, 1),
            CATransform3DMakeTranslation(0, -12, 0)
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.anchorPoint = CGPoint(x: anchorX, y: 0)
        layer.position = CGPoint(x: currentFrame.width * anchorX, y: 0)
        CATransaction.commit()

        if canFly, let pctText {
            let startRect = targetScreenRect(in: currentFrame)
            let endRect = savedTitleScreenRect.isEmpty
                ? statusTitleScreenRect(for: button, fallback: buttonScreenRect)
                : savedTitleScreenRect
            if !startRect.isEmpty {
                startBatteryFlight(
                    pctText: pctText,
                    tint: tint,
                    from: startRect,
                    to: endRect,
                    opening: false
                )
            }
        }

        let timing = CAMediaTimingFunction(controlPoints: 0.38, 0.0, 0.12, 1.0)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self, self.transitionID == myID else { return }
            self.finishClose()
        }

        let transformAnim = CABasicAnimation(keyPath: "transform")
        transformAnim.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
        transformAnim.toValue = NSValue(caTransform3D: endTransform)
        transformAnim.duration = Self.closeDuration
        transformAnim.timingFunction = timing

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 1.0
        opacityAnim.toValue = 0.0
        opacityAnim.duration = Self.closeDuration * 0.85
        opacityAnim.timingFunction = timing

        layer.transform = endTransform
        layer.opacity = 0
        layer.add(transformAnim, forKey: "dotsCloseTransform")
        layer.add(opacityAnim, forKey: "dotsCloseOpacity")

        CATransaction.commit()

        // Crossfade into the real menu bar digits right before landing so the
        // rounded bold flight copy never hard-snaps into the 11pt menu bar font.
        if canFly {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeDuration * 0.74) { [weak self] in
                guard let self, self.transitionID == myID else { return }
                self.onStatusTitleHidden(false)
            }
        }
    }

    func forceCloseImmediate() {
        pendingShowWork?.cancel()
        pendingShowWork = nil
        pendingOpen = nil
        transitionID += 1
        removeMonitors()
        finishClose()
    }

    private func finishClose() {
        isShownState = false
        isClosing = false
        isAnimatingOpen = false
        // Hide and order out the window BEFORE resetting clipView.layer back to
        // opacity 1 / identity transform, preventing the 1-frame flash on close.
        panel.alphaValue = 0
        panel.orderOut(nil)
        flightWindow.orderOut(nil)
        resetClipLayer()
        flightState.isFlightHidden = false
        onStatusTitleHidden(false)
        onDidClose()
    }

    private func applyArrowShape(for panelFrame: NSRect, relativeTo button: NSStatusBarButton) {
        let btnRect = buttonScreenFrame(button)
        let minArrowX = Self.cornerRadius + Self.arrowWidth / 2 + 4
        let maxArrowX = max(minArrowX, panelFrame.width - Self.cornerRadius - Self.arrowWidth / 2 - 4)
        let arrowX = min(max(btnRect.midX - panelFrame.minX, minArrowX), maxArrowX)
        currentArrowX = arrowX
        applyClipMask(for: panelFrame.size, arrowX: arrowX)
    }

    private func applyClipMask(for size: NSSize, arrowX: CGFloat) {
        let path = Self.popoverArrowPath(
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

    /// Unified rounded-rectangle + curved top popover arrow path in flipped coordinates
    /// (origin top-left, arrow tip at `(arrowX, 0)`, card top edge at `y = arrowHeight`).
    private static func popoverArrowPath(
        size: NSSize,
        arrowX: CGFloat,
        arrowWidth: CGFloat,
        arrowHeight: CGFloat,
        cornerRadius: CGFloat
    ) -> CGPath {
        let w = size.width
        let h = size.height
        let top = arrowHeight
        let r = min(cornerRadius, min(w / 2, max(0, (h - top) / 2)))
        let half = arrowWidth / 2
        let tipX = min(max(arrowX, r + half), w - r - half)
        let leftBaseX = tipX - half
        let rightBaseX = tipX + half
        let tipRadius: CGFloat = 2.0

        let path = CGMutablePath()
        // Start right after top-left corner curve.
        path.move(to: CGPoint(x: r, y: top))
        // Flat top edge to arrow left shoulder.
        path.addLine(to: CGPoint(x: leftBaseX, y: top))
        // Smooth concave left curve rising to the rounded arrow tip.
        path.addCurve(
            to: CGPoint(x: tipX - tipRadius, y: tipRadius * 0.6),
            control1: CGPoint(x: leftBaseX + half * 0.42, y: top),
            control2: CGPoint(x: tipX - half * 0.36, y: top * 0.28)
        )
        path.addQuadCurve(
            to: CGPoint(x: tipX + tipRadius, y: tipRadius * 0.6),
            control: CGPoint(x: tipX, y: 0)
        )
        // Mirror right side back down to top edge.
        path.addCurve(
            to: CGPoint(x: rightBaseX, y: top),
            control1: CGPoint(x: tipX + half * 0.36, y: top * 0.28),
            control2: CGPoint(x: rightBaseX - half * 0.42, y: top)
        )
        // Top-right corner.
        path.addLine(to: CGPoint(x: w - r, y: top))
        path.addArc(
            center: CGPoint(x: w - r, y: top + r),
            radius: r,
            startAngle: -.pi / 2,
            endAngle: 0,
            clockwise: false
        )
        // Bottom-right corner.
        path.addLine(to: CGPoint(x: w, y: h - r))
        path.addArc(
            center: CGPoint(x: w - r, y: h - r),
            radius: r,
            startAngle: 0,
            endAngle: .pi / 2,
            clockwise: false
        )
        // Bottom-left corner.
        path.addLine(to: CGPoint(x: r, y: h))
        path.addArc(
            center: CGPoint(x: r, y: h - r),
            radius: r,
            startAngle: .pi / 2,
            endAngle: .pi,
            clockwise: false
        )
        // Back to top-left corner.
        path.addLine(to: CGPoint(x: 0, y: top + r))
        path.addArc(
            center: CGPoint(x: r, y: top + r),
            radius: r,
            startAngle: .pi,
            endAngle: -.pi / 2,
            clockwise: false
        )
        path.closeSubpath()
        return path
    }

    private func resetClipLayer() {
        guard let layer = clipView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "dotsOpenTransform")
        layer.removeAnimation(forKey: "dotsOpenOpacity")
        layer.removeAnimation(forKey: "dotsCloseTransform")
        layer.removeAnimation(forKey: "dotsCloseOpacity")
        // Keep the unified arrow mask active after animations finish.
        layer.mask = clipMaskLayer
        layer.opacity = 1
        layer.transform = CATransform3DIdentity
        layer.anchorPoint = CGPoint(x: 0, y: 0)
        layer.position = CGPoint(x: 0, y: 0)
        CATransaction.commit()
    }

    // MARK: - Flying 33% overlay

    private func startBatteryFlight(
        pctText: String,
        tint: Color,
        from startRect: CGRect,
        to endRect: CGRect,
        opening: Bool
    ) {
        flightTextHost.rootView = FlightBatteryLabel(pctText: pctText, tint: tint)
        flightTextHost.layoutSubtreeIfNeeded()
        let fullSize = flightTextHost.fittingSize
        let pad: CGFloat = 18

        let minX = min(startRect.minX, endRect.minX) - max(pad, fullSize.width * 0.55)
        let maxX = max(startRect.maxX, endRect.maxX) + max(pad, fullSize.width * 0.55)
        let minY = min(startRect.minY, endRect.minY) - max(pad, fullSize.height * 0.55)
        let maxY = max(startRect.maxY, endRect.maxY) + max(pad, fullSize.height * 0.55)
        let overlayFrame = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)

        flightWindow.setFrame(overlayFrame, display: true)
        flightContainer.frame = NSRect(origin: .zero, size: overlayFrame.size)

        flightTextHost.bounds = NSRect(origin: .zero, size: fullSize)
        guard let layer = flightTextHost.layer else { return }

        // Match the visual cap height of the 11pt menu bar digits (~11 / 58 ≈ 0.19).
        let menuScale: CGFloat = 0.19
        let startScale: CGFloat = opening ? menuScale : 1.0
        let endScale: CGFloat = opening ? 1.0 : menuScale

        let startCenter = CGPoint(
            x: startRect.midX - overlayFrame.minX,
            y: startRect.midY - overlayFrame.minY
        )
        let endCenter = CGPoint(
            x: endRect.midX - overlayFrame.minX,
            y: endRect.midY - overlayFrame.minY + (opening ? 0 : 1.5)
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAllAnimations()
        layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        layer.position = startCenter
        layer.opacity = 1
        layer.transform = CATransform3DMakeScale(startScale, startScale, 1)
        // Soft elevation shadow only while in flight so the digits pop above the card.
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.32
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: -2)
        CATransaction.commit()

        flightWindow.orderFrontRegardless()

        if opening {
            let posAnim = CASpringAnimation(keyPath: "position")
            posAnim.fromValue = NSValue(point: startCenter)
            posAnim.toValue = NSValue(point: endCenter)
            posAnim.mass = 1.0
            posAnim.stiffness = Self.flightOpenSpringStiffness
            posAnim.damping = Self.flightOpenSpringDamping
            posAnim.duration = posAnim.settlingDuration

            let scaleAnim = CASpringAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = startScale
            scaleAnim.toValue = endScale
            scaleAnim.mass = 1.0
            scaleAnim.stiffness = Self.flightOpenSpringStiffness
            scaleAnim.damping = Self.flightOpenSpringDamping
            scaleAnim.duration = scaleAnim.settlingDuration

            let fadeIn = CAKeyframeAnimation(keyPath: "opacity")
            fadeIn.values = [0.0, 1.0, 1.0]
            fadeIn.keyTimes = [0.0, 0.14, 1.0]
            fadeIn.duration = posAnim.settlingDuration

            let shadowFade = CABasicAnimation(keyPath: "shadowOpacity")
            shadowFade.fromValue = 0.35
            shadowFade.toValue = 0.0
            shadowFade.duration = posAnim.settlingDuration
            shadowFade.timingFunction = CAMediaTimingFunction(name: .easeOut)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.position = endCenter
            layer.transform = CATransform3DMakeScale(endScale, endScale, 1)
            layer.opacity = 1
            layer.shadowOpacity = 0
            CATransaction.commit()

            layer.add(posAnim, forKey: "flightPos")
            layer.add(scaleAnim, forKey: "flightScale")
            layer.add(fadeIn, forKey: "flightFadeIn")
            layer.add(shadowFade, forKey: "flightShadowFade")
        } else {
            let timing = CAMediaTimingFunction(controlPoints: 0.38, 0.0, 0.12, 1.0)
            let posAnim = CABasicAnimation(keyPath: "position")
            posAnim.fromValue = NSValue(point: startCenter)
            posAnim.toValue = NSValue(point: endCenter)
            posAnim.timingFunction = timing
            posAnim.duration = Self.closeDuration

            let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
            scaleAnim.fromValue = startScale
            scaleAnim.toValue = endScale
            scaleAnim.timingFunction = timing
            scaleAnim.duration = Self.closeDuration

            // Fade only in the final quarter so the landing crossfades seamlessly.
            let fadeOut = CAKeyframeAnimation(keyPath: "opacity")
            fadeOut.values = [1.0, 1.0, 0.0]
            fadeOut.keyTimes = [0.0, 0.72, 1.0]
            fadeOut.duration = Self.closeDuration
            fadeOut.timingFunction = CAMediaTimingFunction(name: .easeOut)

            let shadowLift = CAKeyframeAnimation(keyPath: "shadowOpacity")
            shadowLift.values = [0.0, 0.32, 0.0]
            shadowLift.keyTimes = [0.0, 0.35, 1.0]
            shadowLift.duration = Self.closeDuration

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.position = endCenter
            layer.transform = CATransform3DMakeScale(endScale, endScale, 1)
            layer.opacity = 0
            layer.shadowOpacity = 0
            CATransaction.commit()

            layer.add(posAnim, forKey: "flightPos")
            layer.add(scaleAnim, forKey: "flightScale")
            layer.add(fadeOut, forKey: "flightFade")
            layer.add(shadowLift, forKey: "flightShadowLift")
        }
    }

    // MARK: - Geometry helpers

    private func preferredHostingSize() -> NSSize {
        let preferred = hosting.preferredContentSize
        let fitting = hosting.view.fittingSize
        let width = preferred.width > 0 ? preferred.width : (fitting.width > 0 ? fitting.width : 360)
        let height = preferred.height > 0 ? preferred.height : (fitting.height > 0 ? fitting.height : 460)
        return NSSize(width: width, height: ceil(height) + Self.arrowHeight)
    }

    private func computePanelFrame(for size: NSSize, relativeTo button: NSStatusBarButton) -> NSRect {
        let btnRect = buttonScreenFrame(button)
        let screen = button.window?.screen
            ?? NSScreen.screens.first { $0.frame.intersects(btnRect) }
            ?? NSScreen.main
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let x = min(
            max((btnRect.midX - size.width / 2).rounded(), visible.minX + Self.screenMargin),
            visible.maxX - size.width - Self.screenMargin
        )
        let top = min(btnRect.minY - Self.panelGap, visible.maxY - Self.panelGap).rounded()
        let y = max(top - size.height, visible.minY + Self.screenMargin)
        return NSRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func buttonScreenFrame(_ button: NSStatusBarButton) -> NSRect {
        guard let win = button.window else { return .zero }
        let inWindow = button.convert(button.bounds, to: nil)
        return win.convertToScreen(inWindow)
    }

    private func statusTitleScreenRect(for button: NSStatusBarButton, fallback: NSRect) -> NSRect {
        guard let win = button.window, let cell = button.cell else { return fallback }
        let titleRect = cell.titleRect(forBounds: button.bounds)
        guard !titleRect.isEmpty else { return fallback }
        let inWindow = button.convert(titleRect, to: nil)
        return win.convertToScreen(inWindow)
    }

    /// Converts the SwiftUI `targetRectInRoot` (flipped top-left origin inside the panel,
    /// offset below the top popover arrow) into AppKit screen coordinates (bottom-left origin).
    private func targetScreenRect(in panelFrame: NSRect) -> CGRect {
        let r = flightState.targetRectInRoot
        guard r.width > 1, r.height > 1 else { return .zero }
        let screenX = panelFrame.minX + r.minX
        let screenY = panelFrame.maxY - Self.arrowHeight - r.maxY
        return CGRect(x: screenX, y: screenY, width: r.width, height: r.height)
    }

    private func syncClipSize(_ size: NSSize) {
        guard size.height > 0 else { return }
        let targetFrame = NSRect(origin: .zero, size: size)
        if rootContainer.frame != targetFrame {
            rootContainer.frame = targetFrame
        }
        if abs(clipView.frame.width - size.width) > 0.5 || abs(clipView.frame.height - size.height) > 0.5 {
            clipView.frame = targetFrame
        }
        if materialView.frame != targetFrame {
            materialView.frame = targetFrame
        }
        rootContainer.needsLayout = true
        rootContainer.layoutSubtreeIfNeeded()
    }

    private func layoutHostingView() {
        let width = clipView.bounds.width > 0 ? clipView.bounds.width : 360
        let fitting = hosting.preferredContentSize.height > 0
            ? hosting.preferredContentSize.height
            : hosting.view.fittingSize.height
        let height = contentHeight > 0 ? contentHeight : max(fitting, clipView.bounds.height - Self.arrowHeight)
        let frame = NSRect(x: 0, y: Self.arrowHeight, width: width, height: height)
        guard hosting.view.frame != frame else { return }
        hosting.view.frame = frame
    }
}

/// High-res copy of the big battery percentage readout rendered in the flight overlay.
/// Scaling this 58pt label down to 11pt stays crisp across the entire animation.
private struct FlightBatteryLabel: View {
    let pctText: String
    let tint: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text(pctText)
                .font(.system(size: 58, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
            Text("%")
                .font(.system(size: 23, weight: .semibold, design: .rounded))
                .foregroundStyle(tint == .primary ? Color.secondary : tint.opacity(0.8))
        }
        .fixedSize()
    }
}
