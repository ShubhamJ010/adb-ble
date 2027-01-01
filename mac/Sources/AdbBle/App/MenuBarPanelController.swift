import AppKit
import QuartzCore
import SwiftUI

/// Shared state between `MenuBarPanelController` and `DeviceTab` for the
/// experimental Dots-style menu-bar → popover battery percentage flight.
final class MenuBarPanelController: NSObject {
    let panel: MenuBarFloatingPanel
    /// Plain flipped content view owned by AppKit; its layer is never transformed.
    let rootContainer: MenuBarPanelClipView
    /// Live interactive content clipped and transformed for open/close.
    let clipView: MenuBarPanelClipView
    /// Unified behind-window material filling both the card and the top arrow.
    let materialView = NSVisualEffectView()
    /// Unified rounded-rect + popover-arrow mask (always active).
    let clipMaskLayer = CAShapeLayer()
    /// Crisp hairline stroke following the exact same arrow + card path.
    let borderLayer = CAShapeLayer()
    let hosting: NSHostingController<MenuBarView>
    let edgeHosting: PanelPassThroughHostingView<DeviceShadeEdgeOverlay>
    let flightWindow: NSPanel
    let flightContainer: NSView
    /// Split-glyph morph layers (Variant A: digits + independent `%` scale/baseline).
    let flightGlyphs = MenuBarFlightGlyphLayers()
    let flightState: MenuBarBatteryFlightState
    let shadeState: ShadeAnimationState

    let onStatusTitleHidden: (Bool) -> Void
    let onRevealProgress: (CGFloat) -> Void
    let onDidClose: () -> Void
    weak var anchorButton: NSStatusBarButton?

    var contentHeight: CGFloat = 0
    var panelTopY: CGFloat = 0
    var currentArrowX: CGFloat = 180
    /// Captured before `32%` is removed so close lands back in the exact original slot.
    var savedTitleScreenRect: NSRect = .zero
    var pendingShowWork: DispatchWorkItem?
    var pendingOpen: (id: Int, pctText: String?, tint: Color, allowFlight: Bool)?
    var transitionID = 0
    var isClosing = false
    var isShownState = false
    var isAnimatingOpen = false
    var menuTrackingCount = 0
    var menuObservers: [NSObjectProtocol] = []
    var globalClickMonitor: Any?
    var localKeyMonitor: Any?
    var rawOverscroll: Double = 0
    var scrollResetWork: DispatchWorkItem?

    var displayLink: CADisplayLink?
    var displayLinkProxy: MenuBarDisplayLinkProxy?
    var lastFrameTime: CFTimeInterval?
    var panelMotion = MenuBarRevealMotion()
    var glyphMotion = MenuBarGlyphMotion()
    var stretchMotion = MenuBarStretchMotion()
    var flightIsActive = false
    var flightNeedsOrderFront = false
    var flightStartScreenRect: CGRect = .zero
    var flightEndScreenRect: CGRect = .zero
    var flightLabelSize: CGSize = .zero
    var flightFadeGeneration = 0

    static let arrowHeight: CGFloat = 10
    static let arrowWidth: CGFloat = 26
    /// Distance from the menu bar bottom to the tip of the popover arrow.
    static let panelGap: CGFloat = 0
    static let screenMargin: CGFloat = 8
    static let cornerRadius: CGFloat = 34
    /// Invisible bottom space inside the borderless panel so downward bounce and
    /// overscroll stretch never clip the rounded corners at the WindowServer edge.
    static let bottomBleed: CGFloat = 28
    /// Start scale large enough that the rounded corners and arrow never collapse into a box.
    static let closedPanelScale: CGFloat = 0.22
    static let flightHandoffFadeDuration: CFTimeInterval = 0.05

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
        self.rootContainer = MenuBarPanelClipView(frame: NSRect(x: 0, y: 0, width: 334, height: 460))
        self.clipView = MenuBarPanelClipView(frame: NSRect(x: 0, y: 0, width: 334, height: 460))
        self.flightState = flightState
        self.shadeState = shadeState
        self.anchorButton = anchorButton
        self.onStatusTitleHidden = onStatusTitleHidden
        self.onRevealProgress = onRevealProgress
        self.onDidClose = onDidClose

        self.panel = MenuBarFloatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 334, height: 460),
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
        shadeState.onOverscroll = { [weak self] delta in
            self?.handleShadeOverscroll(delta)
        }
        shadeState.onSpringBounce = { [weak self] stretch in
            guard let self, self.isShownState, !self.isClosing, !self.isAnimatingOpen,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            if self.displayLink == nil, stretch != 0 {
                self.setClipAnchor(width: self.panel.frame.width)
            }
            self.stretchMotion.setTarget(stretch)
            if !self.stretchMotion.isSettled {
                self.startDisplayLink()
            }
        }
    }

    deinit {
        pendingShowWork?.cancel()
        scrollResetWork?.cancel()
        shadeState.onOverscroll = nil
        shadeState.onSpringBounce = nil
        removeMonitors()
        stopDisplayLink()
        flightFadeGeneration &+= 1
        flightWindow.orderOut(nil)
        panel.orderOut(nil)
        for observer in menuObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

}
