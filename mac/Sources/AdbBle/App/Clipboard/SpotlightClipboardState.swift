import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@Observable
final class SpotlightClipboardState {
    var query = ""
    var selectedIndex = 0
    /// Highlight only appears once arrow keys move the selection, so a fresh
    /// panel matches the clean Spotlight list in the reference.
    var isKeyboardSelected = false
    var copiedID: String?
    var savedID: String?
    var focusToken = 0
    var isHeaderPresented = false
    var isBodyPresented = false

    var isPresented: Bool {
        get { isHeaderPresented || isBodyPresented }
        set {
            isHeaderPresented = newValue
            isBodyPresented = newValue
        }
    }

    func reset() {
        query = ""
        selectedIndex = 0
        isKeyboardSelected = false
        copiedID = nil
        savedID = nil
        focusToken += 1
    }
}
