import CoreImage
import CoreVideo
import QuartzCore
import SwiftUI

final class MirrorVideoPassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
