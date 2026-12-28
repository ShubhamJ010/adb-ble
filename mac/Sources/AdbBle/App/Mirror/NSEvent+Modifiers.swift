import AppKit
import Carbon
import SwiftUI

extension NSEvent.ModifierFlags {
    var isOnlyCommand: Bool {
        contains(.command) && !contains(.control) && !contains(.option) && !contains(.shift)
    }

    var isOnlyOption: Bool {
        contains(.option) && !contains(.command) && !contains(.control) && !contains(.shift)
    }

    var isPlain: Bool {
        !contains(.command) && !contains(.control) && !contains(.option) && !contains(.shift)
    }
}
