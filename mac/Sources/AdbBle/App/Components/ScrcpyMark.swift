import AppKit
import SwiftUI

/// The scrcpy logo, loaded once from the bundled vector
/// (`mac/Resources/scrcpy.svg`, copied into the app by `mac-build.sh` next
/// to the APK). Transparent background, so it passes through onto whatever
/// glass tile or title bar hosts it. The `_NSSVGImageRep` stays vector at
/// every size the UI asks for.
struct ScrcpyMark: View {
    var body: some View {
        Image(nsImage: ScrcpyMarkArtwork.image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .accessibilityHidden(true)
    }
}

enum ScrcpyMarkArtwork {
    static let image: NSImage = {
        if let resource = Bundle.main.resourceURL?.appendingPathComponent("scrcpy.svg"),
           let image = NSImage(contentsOf: resource) {
            return image
        }
        // Outside the bundled app (tests, previews): a plain display glyph
        // beats a blank tile.
        return NSImage(systemSymbolName: "display", accessibilityDescription: nil) ?? NSImage()
    }()
}
