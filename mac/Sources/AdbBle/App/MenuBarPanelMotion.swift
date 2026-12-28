import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

/// Critically damped playhead for the menu-bar panel reveal.
/// Motion model and return curve follow Portal's macOS menu-bar example
/// (https://github.com/Aeastr/Portal, MIT License, Copyright (c) 2025 Aether).
struct MenuBarRevealMotion: Equatable {
    private(set) var value: Double = 0
    private(set) var target: Double = 0
    private(set) var velocity: Double = 0

    var isSettled: Bool { value == target && velocity == 0 }

    mutating func reset(to newValue: Double) {
        value = newValue
        target = newValue
        velocity = 0
    }

    mutating func animate(to newTarget: Double) {
        target = newTarget
        // A reversal keeps momentum but may not overshoot past the new stop.
        let limit = abs(newTarget - value) * 20
        velocity = max(-limit, min(limit, velocity))
    }

    mutating func tick(_ dt: Double) {
        guard !isSettled else { return }
        let rate = target == 0 ? 21.0 : 22.0
        let distance = value - target
        let slope = velocity + rate * distance
        let decay = exp(-rate * dt)
        value = target + (distance + slope * dt) * decay
        velocity = (velocity - rate * slope * dt) * decay
        if abs(value - target) < (target == 0 ? 0.002 : 0.001) && abs(velocity) < 0.03 {
            value = target
            velocity = 0
        }
    }
}

/// Progress of the flying percentage readout. Opening shares the panel spring;
/// a fresh dismissal uses Portal's third-order return curve for a gentle
/// departure, faster middle, and long approach at the menu bar.
struct MenuBarGlyphMotion {
    private var spring = MenuBarRevealMotion()
    private var returnElapsed: Double?

    var value: Double {
        guard let returnElapsed else { return spring.value }
        let x = 26 * returnElapsed
        return (1 + x + x * x / 2) * exp(-x)
    }

    var isSettled: Bool {
        returnElapsed == nil && spring.isSettled
    }

    mutating func reset(to newValue: Double = 0) {
        spring.reset(to: newValue)
        returnElapsed = nil
    }

    mutating func open() {
        if returnElapsed != nil {
            spring.reset(to: value)
            returnElapsed = nil
        }
        spring.animate(to: 1)
    }

    mutating func close(fromRest: Bool) {
        if fromRest {
            spring.reset(to: 1)
            returnElapsed = 0
        } else {
            returnElapsed = nil
            spring.animate(to: 0)
        }
    }

    mutating func tick(_ dt: Double) {
        if let elapsed = returnElapsed {
            let nextElapsed = elapsed + dt
            let x = 26 * nextElapsed
            let nextValue = (1 + x + x * x / 2) * exp(-x)
            // Stop once within ~0.4% so the glyph never sits frozen waiting on a sub-pixel tail.
            if nextValue < 0.004 {
                spring.reset(to: 0)
                returnElapsed = nil
            } else {
                returnElapsed = nextElapsed
            }
            return
        }
        spring.tick(dt)
    }
}

/// Shared big battery readout for the popover telemetry card.
/// The flying overlay rasterizes matching Semibold Rounded textures.
struct BatteryReadoutLabel: View {
    let pctText: String
    let tint: Color

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text(pctText)
                .font(.system(size: 58, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText())
                .foregroundStyle(tint)
            Text("%")
                .font(.system(size: 23, weight: .semibold, design: .rounded))
                .foregroundStyle(tint == .primary ? Color.secondary : tint.opacity(0.82))
        }
        .fixedSize()
    }
}

/// Renders atomic high-DPI bitmaps for the flying battery readout.
/// Variant A splits digits and `%` so the `%` glyph grows/shrinks smoothly
/// between the card's small baseline `%` and the menu bar's full-height `%`.
enum BatteryReadoutRaster {
    struct Snapshot {
        let image: CGImage
        let contentSize: CGSize
        let textureSize: CGSize
        let scale: CGFloat
    }

    static func renderMenuBar(
        text: String,
        tint: Color,
        scale: CGFloat,
        appearance: NSAppearance?
    ) -> Snapshot? {
        let pixelScale = max(4, scale * 4)
        let base = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        let font = base.fontDescriptor.withDesign(.rounded)
            .flatMap { NSFont(descriptor: $0, size: 11) } ?? base
        let color = resolveColor(tint, appearance: appearance)
        let attr = NSAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: color, .baselineOffset: 0.5]
        )
        return rasterize(attr: attr, pixelScale: pixelScale, pad: 2)
    }

    static func renderCardPart(
        text: String,
        fontSize: CGFloat,
        weight: NSFont.Weight,
        tint: Color,
        alpha: CGFloat = 1,
        scale: CGFloat,
        appearance: NSAppearance?
    ) -> Snapshot? {
        let pixelScale = max(2, scale)
        let base = fontSize >= 40
            ? NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: weight)
            : NSFont.systemFont(ofSize: fontSize, weight: weight)
        let font = base.fontDescriptor.withDesign(.rounded)
            .flatMap { NSFont(descriptor: $0, size: fontSize) } ?? base
        let color = resolveColor(tint, appearance: appearance).withAlphaComponent(alpha)
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        return rasterize(attr: attr, pixelScale: pixelScale, pad: 4)
    }

    private static func resolveColor(_ tint: Color, appearance: NSAppearance?) -> NSColor {
        var color = NSColor.white
        let work = {
            if tint == .primary {
                // Full-opacity white/black matches macOS menu bar vibrancy without labelColor's 0.85 dimness.
                let isDark = appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                color = isDark ? .white : .black
            } else {
                color = NSColor(tint).usingColorSpace(.sRGB) ?? .white
            }
        }
        if let appearance {
            appearance.performAsCurrentDrawingAppearance(work)
        } else {
            work()
        }
        return color
    }

    private static func rasterize(attr: NSAttributedString, pixelScale: CGFloat, pad: CGFloat) -> Snapshot? {
        let measured = attr.size()
        let contentSize = CGSize(width: ceil(measured.width), height: ceil(measured.height))
        guard contentSize.width > 1, contentSize.height > 1 else { return nil }
        let textureSize = CGSize(width: contentSize.width + pad * 2, height: contentSize.height + pad * 2)
        let pxW = max(1, Int(ceil(textureSize.width * pixelScale)))
        let pxH = max(1, Int(ceil(textureSize.height * pixelScale)))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pxW,
            pixelsHigh: pxH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = textureSize

        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        ctx.cgContext.clear(CGRect(origin: .zero, size: textureSize))
        attr.draw(at: NSPoint(x: pad, y: pad))
        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = rep.cgImage else { return nil }
        return Snapshot(image: cgImage, contentSize: contentSize, textureSize: textureSize, scale: pixelScale)
    }
}

/// Variant A split-glyph morph: digits and `%` each crossfade between their menu bar
/// (`11pt Semibold Rounded`) and card (`58pt Semibold Rounded`) textures, while the `%`
/// container independently scales/moves from full height to lower baseline.
final class MenuBarFlightGlyphLayers {
    let containerLayer = CALayer()
    private let menuDigitsLayer = CALayer()
    private let cardDigitsLayer = CALayer()
    private let pctContainerLayer = CALayer()
    private let menuPctLayer = CALayer()
    private let cardPctLayer = CALayer()
    private(set) var labelSize: CGSize = .zero

    private var menuPctPos: CGPoint = .zero
    private var cardPctPos: CGPoint = .zero
    private var menuPctScale: CGFloat = 1
    private var cardPctScale: CGFloat = 0.42

    init() {
        containerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        containerLayer.masksToBounds = false
        containerLayer.shadowOpacity = 0
        pctContainerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        pctContainerLayer.masksToBounds = false
        pctContainerLayer.shadowOpacity = 0

        for child in [menuDigitsLayer, cardDigitsLayer, menuPctLayer, cardPctLayer] {
            child.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            child.contentsGravity = .resize
            child.minificationFilter = .trilinear
            child.magnificationFilter = .trilinear
            child.masksToBounds = false
            child.shadowOpacity = 0
        }
        containerLayer.addSublayer(menuDigitsLayer)
        containerLayer.addSublayer(cardDigitsLayer)
        pctContainerLayer.addSublayer(menuPctLayer)
        pctContainerLayer.addSublayer(cardPctLayer)
        containerLayer.addSublayer(pctContainerLayer)
    }

    func prepare(
        pctText: String,
        tint: Color,
        scale: CGFloat,
        appearance: NSAppearance?,
        startRect: CGRect,
        overlayOrigin: CGPoint
    ) -> (contentSize: CGSize, textureSize: CGSize)? {
        guard let cardDigits = BatteryReadoutRaster.renderCardPart(
            text: pctText, fontSize: 58, weight: .semibold, tint: tint, scale: scale, appearance: appearance
        ), let cardPct = BatteryReadoutRaster.renderCardPart(
            text: "%", fontSize: 58, weight: .semibold, tint: tint, alpha: 0.82, scale: scale, appearance: appearance
        ), let menuDigits = BatteryReadoutRaster.renderMenuBar(
            text: pctText, tint: tint, scale: scale, appearance: appearance
        ), let menuPct = BatteryReadoutRaster.renderMenuBar(
            text: "%", tint: tint, scale: scale, appearance: appearance
        ) else { return nil }

        let totalContent = CGSize(
            width: cardDigits.contentSize.width + 1 + cardPct.contentSize.width * 0.42,
            height: cardDigits.contentSize.height
        )
        let pad: CGFloat = 4
        let containerSize = CGSize(width: totalContent.width + pad * 2, height: totalContent.height + pad * 2)
        labelSize = totalContent

        let midY = containerSize.height / 2
        let digitsCenterX = pad + cardDigits.contentSize.width / 2
        let menuFit = cardDigits.contentSize.height / menuDigits.contentSize.height
        let menuDigitsBounds = CGRect(
            x: 0, y: 0,
            width: menuDigits.textureSize.width * menuFit,
            height: menuDigits.textureSize.height * menuFit
        )
        let menuPctBounds = CGRect(
            x: 0, y: 0,
            width: menuPct.textureSize.width * menuFit,
            height: menuPct.textureSize.height * menuFit
        )

        // Menu bar `%`: full height inline right beside digits.
        let menuFullPctWidth = menuPct.contentSize.width * menuFit
        let menuFullPctHeight = menuPct.contentSize.height * menuFit
        menuPctScale = menuFullPctHeight / cardPct.contentSize.height
        menuPctPos = CGPoint(
            x: digitsCenterX + (menuDigits.contentSize.width * menuFit) / 2 + 0.5 + menuFullPctWidth / 2,
            y: midY
        )

        // Card `%`: ~42% size, sitting cleanly along the lower baseline beside the big rounded digits.
        cardPctScale = 0.42
        let cardSmallPctH = cardPct.contentSize.height * cardPctScale
        let cardSmallPctW = cardPct.contentSize.width * cardPctScale
        cardPctPos = CGPoint(
            x: pad + cardDigits.contentSize.width + 1 + cardSmallPctW / 2,
            y: pad + cardSmallPctH / 2 + cardDigits.contentSize.height * 0.16
        )

        let pctCenter = CGPoint(x: cardPct.textureSize.width / 2, y: cardPct.textureSize.height / 2)
        // Compensate for pctContainerLayer's menuPctScale so menuPctLayer draws at exact natural size at p=0.
        let menuPctInnerBounds = CGRect(
            x: 0, y: 0,
            width: menuPctBounds.width / menuPctScale,
            height: menuPctBounds.height / menuPctScale
        )

        let startScale = startRect.height / totalContent.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.removeAllAnimations()
        containerLayer.bounds = CGRect(origin: .zero, size: containerSize)
        containerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        containerLayer.position = CGPoint(x: startRect.midX - overlayOrigin.x, y: startRect.midY - overlayOrigin.y)
        containerLayer.transform = CATransform3DMakeScale(startScale, startScale, 1)
        containerLayer.opacity = 1
        applySnapshot(cardDigitsLayer, snap: cardDigits, bounds: CGRect(origin: .zero, size: cardDigits.textureSize), scale: cardDigits.scale, position: CGPoint(x: digitsCenterX, y: midY), opacity: 0)
        applySnapshot(menuDigitsLayer, snap: menuDigits, bounds: menuDigitsBounds, scale: menuDigits.scale / menuFit, position: CGPoint(x: digitsCenterX, y: midY), opacity: 1)
        pctContainerLayer.bounds = CGRect(origin: .zero, size: cardPct.textureSize)
        pctContainerLayer.position = menuPctPos
        pctContainerLayer.transform = CATransform3DMakeScale(menuPctScale, menuPctScale, 1)
        pctContainerLayer.opacity = 1
        applySnapshot(cardPctLayer, snap: cardPct, bounds: CGRect(origin: .zero, size: cardPct.textureSize), scale: cardPct.scale, position: pctCenter, opacity: 0)
        applySnapshot(menuPctLayer, snap: menuPct, bounds: menuPctInnerBounds, scale: menuPct.scale * menuPctScale / menuFit, position: pctCenter, opacity: 1)
        CATransaction.commit()
        return (totalContent, containerSize)
    }

    private func applySnapshot(
        _ layer: CALayer,
        snap: BatteryReadoutRaster.Snapshot,
        bounds: CGRect,
        scale: CGFloat,
        position: CGPoint,
        opacity: Float
    ) {
        layer.contents = snap.image
        layer.contentsScale = scale
        layer.bounds = bounds
        layer.position = position
        layer.opacity = opacity
    }

    func update(rect: CGRect, overlayOrigin: CGPoint, progress: CGFloat) {
        guard labelSize.width > 0, labelSize.height > 0 else { return }
        let p = min(1, max(0, progress))
        let e = p * p * (3 - 2 * p)
        let scale = rect.height / labelSize.height
        let menuAlpha = Float(1 - e)
        let cardAlpha = Float(e)

        let pctX = menuPctPos.x + (cardPctPos.x - menuPctPos.x) * e
        let pctY = menuPctPos.y + (cardPctPos.y - menuPctPos.y) * e
        let pctScale = menuPctScale + (cardPctScale - menuPctScale) * e

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.position = CGPoint(x: rect.midX - overlayOrigin.x, y: rect.midY - overlayOrigin.y)
        containerLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        containerLayer.opacity = 1

        menuDigitsLayer.opacity = menuAlpha
        cardDigitsLayer.opacity = cardAlpha
        menuPctLayer.opacity = menuAlpha
        cardPctLayer.opacity = cardAlpha

        pctContainerLayer.position = CGPoint(x: pctX, y: pctY)
        pctContainerLayer.transform = CATransform3DMakeScale(pctScale, pctScale, 1)
        CATransaction.commit()
    }
}

/// Geometry shared by the panel mask and the flying readout.
enum MenuBarPanelGeometry {
    static func interpolate(from start: CGRect, to end: CGRect, progress: CGFloat) -> CGRect {
        let t = min(1, max(0, progress))
        return CGRect(
            x: start.minX + (end.minX - start.minX) * t,
            y: start.minY + (end.minY - start.minY) * t,
            width: start.width + (end.width - start.width) * t,
            height: start.height + (end.height - start.height) * t
        )
    }

    /// Unified rounded-rectangle + curved top popover arrow path in flipped coordinates
    /// (origin top-left, arrow tip at `(arrowX, 0)`, card top edge at `y = arrowHeight`).
    static func popoverArrowPath(
        size: NSSize,
        arrowX: CGFloat,
        arrowWidth: CGFloat,
        arrowHeight: CGFloat,
        cornerRadius: CGFloat
    ) -> CGPath {
        let w = size.width
        let h = size.height
        let top = arrowHeight
        let r = min(cornerRadius, min(w / 2, max(0, (h - top) / 2)))
        let half = arrowWidth / 2
        let tipX = min(max(arrowX, r + half), w - r - half)
        let leftBaseX = tipX - half
        let rightBaseX = tipX + half
        let tipRadius: CGFloat = 2.0

        let path = CGMutablePath()
        path.move(to: CGPoint(x: r, y: top))
        path.addLine(to: CGPoint(x: leftBaseX, y: top))
        path.addCurve(
            to: CGPoint(x: tipX - tipRadius, y: tipRadius * 0.6),
            control1: CGPoint(x: leftBaseX + half * 0.42, y: top),
            control2: CGPoint(x: tipX - half * 0.36, y: top * 0.28)
        )
        path.addQuadCurve(
            to: CGPoint(x: tipX + tipRadius, y: tipRadius * 0.6),
            control: CGPoint(x: tipX, y: 0)
        )
        path.addCurve(
            to: CGPoint(x: rightBaseX, y: top),
            control1: CGPoint(x: tipX + half * 0.36, y: top * 0.28),
            control2: CGPoint(x: rightBaseX - half * 0.42, y: top)
        )
        path.addLine(to: CGPoint(x: w - r, y: top))
        path.addArc(
            center: CGPoint(x: w - r, y: top + r),
            radius: r,
            startAngle: -.pi / 2,
            endAngle: 0,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: w, y: h - r))
        path.addArc(
            center: CGPoint(x: w - r, y: h - r),
            radius: r,
            startAngle: 0,
            endAngle: .pi / 2,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: r, y: h))
        path.addArc(
            center: CGPoint(x: r, y: h - r),
            radius: r,
            startAngle: .pi / 2,
            endAngle: .pi,
            clockwise: false
        )
        path.addLine(to: CGPoint(x: 0, y: top + r))
        path.addArc(
            center: CGPoint(x: r, y: top + r),
            radius: r,
            startAngle: .pi,
            endAngle: -.pi / 2,
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}
