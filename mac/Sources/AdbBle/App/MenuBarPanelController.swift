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

/// Breaks the `CADisplayLink` retain cycle so the controller can deallocate.
private final class MenuBarDisplayLinkProxy: NSObject {
    weak var target: MenuBarPanelController?

    @objc func step(_ link: CADisplayLink) {
        target?.displayStep(link)
    }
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
    /// Split-glyph morph layers (Variant A: digits + independent `%` scale/baseline).
    private let flightGlyphs = MenuBarFlightGlyphLayers()
    private let flightState: MenuBarBatteryFlightState

    private let onStatusTitleHidden: (Bool) -> Void
    private let onRevealProgress: (CGFloat) -> Void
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

    private var displayLink: CADisplayLink?
    private var displayLinkProxy: MenuBarDisplayLinkProxy?
    private var lastFrameTime: CFTimeInterval?
    private var panelMotion = MenuBarRevealMotion()
    private var glyphMotion = MenuBarGlyphMotion()
    private var flightIsActive = false
    private var flightNeedsOrderFront = false
    private var flightStartScreenRect: CGRect = .zero
    private var flightEndScreenRect: CGRect = .zero
    private var flightLabelSize: CGSize = .zero
    private var flightFadeGeneration = 0

    private static let arrowHeight: CGFloat = 8
    private static let arrowWidth: CGFloat = 22
    /// Distance from the menu bar bottom to the tip of the popover arrow.
    private static let panelGap: CGFloat = 2
    private static let screenMargin: CGFloat = 8
    private static let cornerRadius: CGFloat = 18
    /// Portal's macOS menu-bar reveal scales the card out of its top anchor.
    private static let closedPanelScale: CGFloat = 0.06
    private static let flightHandoffFadeDuration: CFTimeInterval = 0.05

    var isVisible: Bool { isShownState && !isClosing }
    var window: NSWindow { panel }

    init(
        rootView: MenuBarView,
        shadeState: ShadeAnimationState,
        flightState: MenuBarBatteryFlightState,
        anchorButton: NSStatusBarButton,
        onStatusTitleHidden: @escaping (Bool) -> Void,
        onRevealProgress: @escaping (CGFloat) -> Void = { _ in },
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
        self.onRevealProgress = onRevealProgress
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

        super.init()
        configurePanel()
        configureFlightWindow()
        installObservers()
    }

    deinit {
        pendingShowWork?.cancel()
        removeMonitors()
        stopDisplayLink()
        flightFadeGeneration &+= 1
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
        flightContainer.layer?.masksToBounds = false
        flightContainer.layer?.addSublayer(flightGlyphs.containerLayer)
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
        stopDisplayLink()
        flightFadeGeneration &+= 1
        flightWindow.alphaValue = 1
        flightWindow.orderOut(nil)
        flightIsActive = false
        flightNeedsOrderFront = false
        flightState.isFlightHidden = false
        panelMotion.reset(to: 0)
        glyphMotion.reset(to: 0)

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
            pctText: pending.pctText,
            tint: pending.tint,
            allowFlight: pending.allowFlight
        )
    }

    private func beginOpenAnimation(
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

        // Portal's macOS menu-bar reveal scales the card out of its arrow tip.
        let anchorX = min(0.88, max(0.12, currentArrowX / finalFrame.width))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.anchorPoint = CGPoint(x: anchorX, y: 0)
        layer.position = CGPoint(x: finalFrame.width * anchorX, y: 0)
        layer.transform = CATransform3DMakeScale(Self.closedPanelScale, Self.closedPanelScale, 1)
        layer.opacity = 0
        CATransaction.commit()

        panel.alphaValue = 1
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
        renderFrame()
        panelMotion.animate(to: 1)
        glyphMotion.open()
        startDisplayLink()
    }

    private func finishOpenAnimation() {
        stopDisplayLink()
        isAnimatingOpen = false
        flightState.isFlightHidden = false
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
        finishClose()
    }

    private func finishClose() {
        stopDisplayLink()
        // Hide and order out the window BEFORE resetting clipView.layer back to
        // opacity 1 / identity transform, preventing the 1-frame flash on close.
        panel.alphaValue = 0
        panel.orderOut(nil)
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

    private func applyArrowShape(for panelFrame: NSRect, relativeTo button: NSStatusBarButton) {
        let btnRect = buttonScreenFrame(button)
        let minArrowX = Self.cornerRadius + Self.arrowWidth / 2 + 4
        let maxArrowX = max(minArrowX, panelFrame.width - Self.cornerRadius - Self.arrowWidth / 2 - 4)
        let arrowX = min(max(btnRect.midX - panelFrame.minX, minArrowX), maxArrowX)
        currentArrowX = arrowX
        applyClipMask(for: panelFrame.size, arrowX: arrowX)
    }

    private func applyClipMask(for size: NSSize, arrowX: CGFloat) {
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

    private func resetClipLayer() {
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

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        lastFrameTime = nil
        let proxy = MenuBarDisplayLinkProxy()
        proxy.target = self
        let link = panel.displayLink(target: proxy, selector: #selector(MenuBarDisplayLinkProxy.step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        displayLinkProxy = proxy
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil
        lastFrameTime = nil
    }

    fileprivate func displayStep(_ link: CADisplayLink) {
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
    private func renderFrame() {
        let progress = CGFloat(min(1, max(0, panelMotion.value)))
        let scale = Self.closedPanelScale + (1 - Self.closedPanelScale) * progress
        if let layer = clipView.layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = CATransform3DMakeScale(scale, scale, 1)
            layer.opacity = Float(min(1, progress * 1.35))
            CATransaction.commit()
        }
        if flightIsActive {
            updateFlightOverlay(
                progress: CGFloat(min(1, max(0, glyphMotion.value))),
                panelScale: scale
            )
            if flightNeedsOrderFront {
                flightNeedsOrderFront = false
                flightWindow.orderFrontRegardless()
            }
        }
        onRevealProgress(progress)
    }

    /// Sets up the click-through flight window covering both endpoints.
    /// `from` is the menu bar title rect (progress 0), `to` the popover readout (progress 1).
    private func prepareFlightOverlay(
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

    private func updateFlightOverlay(progress: CGFloat, panelScale: CGFloat) {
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
    private func fadeOutFlightWindow(completion: @escaping () -> Void = {}) {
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
        let rendered = button.attributedTitle.size()
        let width = (rendered.width > 1 && rendered.width < titleRect.width) ? rendered.width : titleRect.width
        let height = (rendered.height > 1 && rendered.height < titleRect.height) ? rendered.height : titleRect.height
        let baselineOffset: CGFloat = button.attributedTitle.length > 0
            ? (button.attributedTitle.attribute(.baselineOffset, at: 0, effectiveRange: nil) as? CGFloat ?? 0)
            : 0
        let clampedRect = NSRect(
            x: titleRect.minX,
            y: titleRect.minY + (titleRect.height - height) / 2 - baselineOffset,
            width: width,
            height: height
        )
        let inWindow = button.convert(clampedRect, to: nil)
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
