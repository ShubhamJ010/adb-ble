import AppKit
import Carbon.HIToolbox
import CoreServices
import SwiftUI

enum MenuBarSymbolFrames {
    static func scaled(_ name: String, scale: CGFloat) -> NSImage? {
        guard let symbol = baseSymbol(name) else { return nil }
        return canvasImage { rect, _ in
            let size = NSSize(
                width: symbol.size.width * scale,
                height: symbol.size.height * scale
            )
            symbol.draw(in: NSRect(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2,
                width: size.width,
                height: size.height
            ))
        }
    }

    static func baseSymbol(_ name: String) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
    }

    static func canvasImage(
        _ draw: @escaping (NSRect, CGContext) -> Void
    ) -> NSImage {
        let image = NSImage(size: NSSize(width: 22, height: 20), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            draw(rect, context)
            context.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
    }
}
