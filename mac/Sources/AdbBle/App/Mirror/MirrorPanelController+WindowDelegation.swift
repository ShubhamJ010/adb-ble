import AppKit
import Carbon
import SwiftUI

extension MirrorPanelController: NSWindowDelegate {
    /// Wake sleeping phone when mirror gains focus (covers click-to-focus mode).
    func windowDidBecomeKey(_ notification: Notification) {
        guard !isPocketed else { return }
        wakePhoneIfAsleep()
    }

    func windowDidResignKey(_ notification: Notification) {
        if session.singleAppPackage != nil {
            session.detachSingleAppKeyboard()
            return
        }
        // Usage sheet taking key or pocket mode must not power the phone screen off.
        guard !usagePanel.isVisible, !isPocketed else { return }
        if session.phase == .live && model.isGattConnected && model.isMirrorScreenOffEnabled {
            session.setDisplayPower(on: false)
        }
    }

    /// Any close path must still stop scrcpy + monitors.
    func windowWillClose(_ notification: Notification) {
        resetPresentationState()
        session.stop()
    }
}
