import SwiftUI

/// One row of the clipboard list. `index` is 1-based; index 1 is the freshest entry.
struct ClipEntry: Identifiable {
    let id: Int
    let text: String

    var index: Int { id + 1 }
}
