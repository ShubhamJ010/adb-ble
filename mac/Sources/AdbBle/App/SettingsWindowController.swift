import AppKit
import Observation
import SwiftUI

/// Drives the selected pane in `SettingsWindowView` so reopening Settings
/// with a target pane switches immediately even when the window is already open.
@Observable
final class SettingsNavigationState {
    var selection: SettingsPane

    init(selection: SettingsPane = .general) {
        self.selection = selection
    }
}

/// On-demand Settings window. Nothing here exists until the user opens
/// Settings: the window, its SwiftUI view tree and the tab content are built
/// on first show, and closing the window releases all of them (contentView is
/// cleared, the window is nilled, and the app delegate drops this controller).
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private let onClosed: (SettingsWindowController) -> Void
    private let navigation = SettingsNavigationState()
    private var window: NSWindow?

    init(model: AppModel, onClosed: @escaping (SettingsWindowController) -> Void) {
        self.model = model
        self.onClosed = onClosed
        super.init()
    }

    var isVisible: Bool {
        window?.isVisible == true
    }

    func show(initialPane: SettingsPane = .general) {
        navigation.selection = initialPane
        if window == nil {
            makeWindow()
        }
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeWindow() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "ADB BLE Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.minSize = NSSize(width: 740, height: 540)
        window.delegate = self
        window.collectionBehavior = [.fullScreenAuxiliary]

        let hosting = NSHostingView(rootView: SettingsWindowView(model: model, navigation: navigation))
        hosting.sizingOptions = []
        window.contentView = hosting

        if !window.setFrameUsingName("AdbBleSettingsWindow") {
            window.center()
        }
        window.setFrameAutosaveName("AdbBleSettingsWindow")
        self.window = window
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        // Drop the hosting view tree before the window deallocates so the
        // entire settings UI and its caches leave memory right away.
        closing.delegate = nil
        closing.contentView = nil
        window = nil
        model.shortcuts.isRecording = false
        let callback = onClosed
        DispatchQueue.main.async {
            callback(self)
        }
    }
}

/// Translucent sidebar / window material for the settings split view.
struct VisualEffectBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blending: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blending
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blending
    }
}
