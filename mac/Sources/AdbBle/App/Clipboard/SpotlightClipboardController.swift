import AppKit
import QuartzCore
import QuickLookUI
import SwiftUI

/// Borderless, non-activating panel that can still become key so the search
/// capsule takes typing. Key navigation (Esc, Return, Up/Down) is intercepted
/// ahead of the field editor, the same pattern Whisk and MacClipboard use.
final class SpotlightClipboardController: NSObject, NSWindowDelegate {
    let model: AppModel
    let state = SpotlightClipboardState()
    let panel: SpotlightClipPanel
    let canvasHeight: CGFloat = SpotlightClipLayout.maxCanvasHeight
    var menuTrackingCount = 0
    var menuObservers: [NSObjectProtocol] = []
    var dragMonitor: Any?
    var globalClickMonitor: Any?
    var previewKeyMonitor: Any?
    var dragStartScreen: NSPoint?
    var dragStartOrigin: NSPoint?
    var isDraggingPanel = false
    var lastPreviewOpenAt = Date.distantPast
    var lastPreviewFrame: NSRect?
    var resizeDepth = 0
    var presentationID = 0
    var isHiding = false
    let originXKey = "spotlightClipboard.originX"
    let originTopYKey = "spotlightClipboard.originTopY"

    init(model: AppModel) {
        self.model = model
        self.panel = SpotlightClipPanel(
            contentRect: NSRect(
                x: 0,
                y: 0,
                width: SpotlightClipLayout.canvasWidth,
                height: canvasHeight
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        configurePanel()
        installView()
        observeMenuTracking()
        installDragMonitor()
    }

    deinit {
        if let dragMonitor {
            NSEvent.removeMonitor(dragMonitor)
        }
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
        }
        if let previewKeyMonitor {
            NSEvent.removeMonitor(previewKeyMonitor)
        }
        for observer in menuObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// The ellipsis menu is a system NSMenu: taking key while it tracks must
    /// not count as clicking away, and the panel takes key back when it ends.
}
