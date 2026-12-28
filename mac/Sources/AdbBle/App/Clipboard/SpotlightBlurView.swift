import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

final class SpotlightBlurView: NSVisualEffectView {
    var cornerRadius: CGFloat = 0 {
        didSet {
            if cornerRadius != oldValue { needsLayout = true }
        }
    }

    var maskKey = ""

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.height > 0 else { return }
        let key = "\(bounds.width)x\(bounds.height)-\(cornerRadius)"
        guard key != maskKey else { return }
        maskKey = key
        let mask = NSImage(size: bounds.size)
        mask.lockFocus()
        NSColor.white.setFill()
        NSBezierPath(
            roundedRect: NSRect(origin: .zero, size: bounds.size),
            xRadius: cornerRadius,
            yRadius: cornerRadius
        ).fill()
        mask.unlockFocus()
        maskImage = mask
    }
}
