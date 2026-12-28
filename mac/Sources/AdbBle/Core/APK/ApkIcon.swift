import Compression
import Foundation

struct ApkIcon {
    let foreground: Data?
    let background: Data?
    let backgroundColor: UInt32?

    static let none = ApkIcon(foreground: nil, background: nil, backgroundColor: nil)
    var isEmpty: Bool { foreground == nil && background == nil && backgroundColor == nil }
}
