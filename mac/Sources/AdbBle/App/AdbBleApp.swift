import AppKit
import SwiftUI

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private static var instance: AppDelegate?

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private let model = AppModel()
    private var lastCloseTime: Date = .distantPast

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        AppDelegate.instance = delegate
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.target = self
            button.action = #selector(togglePopover(_:))
        }
        self.statusItem = item

        observeMenuIcon()
    }

    private func observeMenuIcon() {
        withObservationTracking {
            let iconName = model.menuIcon
            if let button = statusItem?.button {
                button.image = NSImage(systemSymbolName: iconName, accessibilityDescription: "ADB BLE")
            }
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeMenuIcon()
            }
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if let popover = self.popover, popover.isShown {
            closePopover()
            return
        }
        if Date().timeIntervalSince(lastCloseTime) < 0.2 {
            return
        }
        showPopover()
    }

    private func showPopover() {
        guard let button = statusItem?.button else { return }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentViewController = NSHostingController(rootView: MenuBarView(model: model))

        self.popover = popover
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func closePopover() {
        popover?.performClose(nil)
        popover?.contentViewController = nil
        popover = nil
    }

    func popoverDidClose(_ notification: Notification) {
        lastCloseTime = Date()
        popover?.contentViewController = nil
        popover = nil
    }
}
