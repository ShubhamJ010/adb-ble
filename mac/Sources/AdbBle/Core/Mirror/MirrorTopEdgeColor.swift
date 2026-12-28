import AppKit
import CoreVideo
import Darwin
import Foundation

struct MirrorTopEdgeColor: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double

    var luminance: Double {
        0.2126 * red + 0.7152 * green + 0.0722 * blue
    }

    func differsSignificantly(from other: MirrorTopEdgeColor) -> Bool {
        let dr = abs(red - other.red)
        let dg = abs(green - other.green)
        let db = abs(blue - other.blue)
        return max(dr, max(dg, db)) > 0.015
    }
}
