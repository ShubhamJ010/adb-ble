import AppKit
import Carbon.HIToolbox
import CoreServices
import SwiftUI

func hotKeyNumber(for action: ShortcutAction) -> UInt32 {
    switch action {
    case .menuBarPane: return 1
    case .notifications: return 2
    case .mount: return 3
    case .widgets: return 7
    case .mirror: return 4
    case .stream: return 5
    case .clipboard: return 6
    }
}
