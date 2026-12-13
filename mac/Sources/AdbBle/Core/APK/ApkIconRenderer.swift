import AppKit

/// Draws an APK's own icon as a macOS app tile for the Quick Look preview and
/// the Quick Look thumbnail (the Finder icon), so both show the same picture.
/// One CGContext core backs both: `tile` wraps it in an `NSImage`, the
/// thumbnail appex draws the CGImage directly (rasterizing a handler-based
/// `NSImage` there lands the art in one quadrant at 2× scale).
enum ApkIconRenderer {
    /// Squircle tile holding the app's icon, in the style of a macOS app icon.
    /// An adaptive icon is stacked the way a launcher stacks it: background,
    /// then the foreground art at the size the APK already leaves room for.
    static func tile(for metadata: ApkMetadata?, size: CGFloat) -> NSImage {
        guard let cg = render(for: metadata, size: size, forFinder: false) else {
            return NSImage(size: NSSize(width: size, height: size))
        }
        return NSImage(cgImage: cg, size: NSSize(width: size, height: size))
    }

    /// The Finder thumbnail. Finder draws it inside its document card, so the
    /// art fills the square (corners prefilled before the squircle clip, or
    /// Dock's white page shows through as slivers): no padding for the card
    /// to eat.
    static func finderCGImage(for metadata: ApkMetadata?, size: CGFloat) -> CGImage? {
        render(for: metadata, size: size, forFinder: true)
    }

    private static func render(for metadata: ApkMetadata?, size: CGFloat, forFinder: Bool) -> CGImage? {
        let pixels = Int(size)
        guard pixels > 0,
              let context = CGContext(
                  data: nil,
                  width: pixels,
                  height: pixels,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        let radius = size * 0.2237
        let icon = metadata?.icon ?? .none
        let hasBackground = icon.background != nil || icon.backgroundColor != nil

        if forFinder {
            if let data = icon.background, let image = ApkVectorIcon.cgImage(from: data) {
                drawAspectFill(image, in: rect, context: context)
            } else if let argb = icon.backgroundColor {
                context.setFillColor(cgColor(argb))
                context.fill(rect)
            } else if let data = icon.foreground, let image = ApkVectorIcon.cgImage(from: data) {
                context.draw(image, in: rect)
            } else {
                context.setFillColor(fallbackColor(for: metadata))
                context.fill(rect)
            }
        }

        context.addPath(CGPath(
            roundedRect: rect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        ))
        context.clip()

        if hasBackground {
            if let data = icon.background, let image = ApkVectorIcon.cgImage(from: data) {
                drawAspectFill(image, in: rect, context: context)
            } else if let argb = icon.backgroundColor {
                context.setFillColor(cgColor(argb))
                context.fill(rect)
            }
        }
        var drewForeground = false
        if let data = icon.foreground, let image = ApkVectorIcon.cgImage(from: data) {
            context.draw(image, in: rect)
            drewForeground = true
        }
        if !drewForeground, !hasBackground {
            // No usable art: letter tile from the package name, same in both
            // entry points. NSBezierPath/text drawing goes through an
            // NSGraphicsContext wrapping this same CGContext.
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            drawLetterTile(for: metadata, in: rect)
            NSGraphicsContext.restoreGraphicsState()
        }
        if !forFinder || !hasBackground {
            context.setStrokeColor(CGColor(gray: 0, alpha: 0.10))
            context.setLineWidth(1)
            context.addPath(CGPath(
                roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                cornerWidth: radius,
                cornerHeight: radius,
                transform: nil
            ))
            context.strokePath()
        }
        return context.makeImage()
    }

    private static func cgColor(_ argb: UInt32) -> CGColor {
        CGColor(
            red: CGFloat((argb >> 16) & 0xFF) / 255,
            green: CGFloat((argb >> 8) & 0xFF) / 255,
            blue: CGFloat(argb & 0xFF) / 255,
            alpha: CGFloat((argb >> 24) & 0xFF) / 255
        )
    }

    /// Scales the picture to cover the square and centres it, the way a launcher
    /// crops an adaptive background.
    private static func drawAspectFill(_ image: CGImage, in rect: CGRect, context: CGContext) {
        let source = CGSize(width: image.width, height: image.height)
        guard source.width > 0, source.height > 0 else { return }
        let scale = max(rect.width / source.width, rect.height / source.height)
        let drawn = CGSize(width: source.width * scale, height: source.height * scale)
        context.draw(image, in: CGRect(
            x: rect.midX - drawn.width / 2,
            y: rect.midY - drawn.height / 2,
            width: drawn.width,
            height: drawn.height
        ))
    }

    /// Stable hue from the package/display name, so every APK without usable
    /// art gets the same letter tile everywhere.
    private static func fallbackHue(for metadata: ApkMetadata?) -> CGFloat {
        var seed = metadata?.displayName ?? ""
        if seed.isEmpty { seed = "APK" }
        let hashed = seed.unicodeScalars.reduce(0) { $0 &* 31 &+ Int($1.value) }
        return CGFloat(hashed.magnitude % 360) / 360
    }

    private static func fallbackColor(for metadata: ApkMetadata?) -> CGColor {
        NSColor(hue: fallbackHue(for: metadata), saturation: 0.62, brightness: 0.82, alpha: 1).cgColor
    }

    /// Fallback tile for a missing/unreadable icon: the stable colour above,
    /// with the app's first letter. Never blank.
    private static func drawLetterTile(for metadata: ApkMetadata?, in rect: NSRect) {
        NSColor(
            hue: fallbackHue(for: metadata),
            saturation: 0.62,
            brightness: 0.82,
            alpha: 1
        ).setFill()
        rect.fill()
        let name = metadata?.displayName.first.map(String.init) ?? "A"
        let letter = (name.first?.isLetter == true || name.first?.isNumber == true) ? name.uppercased() : "A"
        let text = letter as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: rect.width * 0.5, weight: .bold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let textSize = text.size(withAttributes: attributes)
        text.draw(
            at: NSPoint(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2),
            withAttributes: attributes
        )
    }
}
