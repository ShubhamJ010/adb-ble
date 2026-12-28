import AppKit
import Carbon.HIToolbox
import CoreServices
import SwiftUI

@MainActor
extension AppDelegate {
    func showDeviceSwitcher() {
        guard let button = statusItem?.button else { return }
        if let switcher = deviceSwitcherPopover, switcher.isShown {
            switcher.performClose(nil)
            return
        }
        if isMenuBarPanelShown {
            closePopover()
        }
        let hosting = NSHostingController(
            rootView: DeviceSwitcherPanel(model: model) { [weak self] record in
                guard let self else { return }
                self.model.switchToDevice(record)
                if self.model.bluetoothOK {
                    self.closeDeviceSwitcher()
                }
            }
        )
        hosting.sizingOptions = .preferredContentSize
        hosting.view.layoutSubtreeIfNeeded()

        let switcher = NSPopover()
        switcher.behavior = .transient
        switcher.animates = true
        switcher.delegate = self
        switcher.contentViewController = hosting
        let size = hosting.view.fittingSize
        if size.width > 0, size.height > 0 {
            switcher.contentSize = size
        }
        deviceSwitcherPopover = switcher
        NSApp.activate(ignoringOtherApps: true)
        switcher.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        switcher.contentViewController?.view.window?.makeKey()
    }

    func closeDeviceSwitcher() {
        deviceSwitcherPopover?.performClose(nil)
    }

    func applicationDidResignActive(_ notification: Notification) {
        if isMenuBarPanelShown {
            closePopover()
        }
        if deviceSwitcherPopover?.isShown == true {
            closeDeviceSwitcher()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover,
              closed === deviceSwitcherPopover else { return }
        closed.contentViewController = nil
        deviceSwitcherPopover = nil
    }
}
