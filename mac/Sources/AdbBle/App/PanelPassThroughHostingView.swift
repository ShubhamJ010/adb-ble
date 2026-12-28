import AppKit
import QuartzCore
import SwiftUI

final class PanelPassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
