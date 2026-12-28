import AppKit
import Observation
import SwiftUI

extension SettingsWindowView {
    func pickMacShareFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Share"
        if panel.runModal() == .OK, let url = panel.url {
            model.macShareCustomPath = url.path
        }
    }
}
