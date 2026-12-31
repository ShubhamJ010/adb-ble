import AppKit
import CoreGraphics
import QuartzCore
import SwiftUI

/// Underdamped spring playhead for the menu-bar panel reveal.
/// Open uses a slight overshoot (zeta ~0.72) for Droppy-like bounce;
/// close uses a tighter, faster return (zeta ~0.86).
struct MenuBarRevealMotion: Equatable {
    var openOmega: Double = 13.5
    var openZeta: Double = 0.76
    var closeOmega: Double = 19.0
    var closeZeta: Double = 0.88

    private(set) var value: Double = 0
    private(set) var target: Double = 0
    private(set) var velocity: Double = 0

    var isSettled: Bool { value == target && velocity == 0 }

    mutating func reset(to newValue: Double) {
        value = newValue
        target = newValue
        velocity = 0
    }

    mutating func animate(to newTarget: Double, initialVelocity: Double? = nil) {
        target = newTarget
        let rawVelocity = initialVelocity ?? velocity
        let limit = max(6.0, abs(newTarget - value) * 24)
        velocity = max(-limit, min(limit, rawVelocity))
    }

    mutating func tick(_ dt: Double) {
        guard !isSettled else { return }
        let omega = target == 0 ? closeOmega : openOmega
        let zeta = target == 0 ? closeZeta : openZeta
        (value, velocity) = stepUnderdampedSpring(
            value: value, target: target, velocity: velocity,
            omega: omega, zeta: zeta, dt: dt
        )
        let eps = target == 0 ? 0.002 : 0.001
        if abs(value - target) < eps && abs(velocity) < 0.025 {
            value = target
            velocity = 0
        }
    }
}

private func stepUnderdampedSpring(
    value: Double,
    target: Double,
    velocity: Double,
    omega: Double,
    zeta: Double,
    dt: Double
) -> (Double, Double) {
    let alpha = omega * zeta
    let omegaD = omega * sqrt(max(0.0001, 1 - zeta * zeta))
    let distance = value - target
    let decay = exp(-alpha * dt)
    let cosT = cos(omegaD * dt)
    let sinT = sin(omegaD * dt)
    let bCoeff = (velocity + alpha * distance) / omegaD
    let nextValue = target + decay * (distance * cosT + bCoeff * sinT)
    let nextVelocity = decay * (
        (bCoeff * omegaD - alpha * distance) * cosT
            - (distance * omegaD + alpha * bCoeff) * sinT
    )
    return (nextValue, nextVelocity)
}

/// Spring-backed rubber-band stretch scalar for overscroll / boundary pull.
struct MenuBarStretchMotion: Equatable {
    private(set) var value: Double = 0
    private(set) var target: Double = 0
    private(set) var velocity: Double = 0

    var isSettled: Bool { value == target && velocity == 0 }

    mutating func reset() {
        value = 0
        target = 0
        velocity = 0
    }

    mutating func setTarget(_ newTarget: Double) {
        target = max(-0.08, min(0.08, newTarget))
    }

    mutating func tick(_ dt: Double) {
        guard !isSettled else { return }
        // Fast tracking while actively pulling; bouncy snap-back when released.
        let omega = target == 0 ? 22.0 : 34.0
        let zeta = target == 0 ? 0.62 : 0.90
        (value, velocity) = stepUnderdampedSpring(
            value: value, target: target, velocity: velocity,
            omega: omega, zeta: zeta, dt: dt
        )
        if abs(value - target) < 0.0008 && abs(velocity) < 0.01 {
            value = target
            velocity = 0
        }
    }

    /// Nonlinear rubber-band damping (approaches `±limit` asymptotically).
    static func rubberBand(delta: Double, limit: Double = 0.065, scale: Double = 140) -> Double {
        let sign = delta >= 0 ? 1.0 : -1.0
        return sign * limit * (1.0 - exp(-abs(delta) / scale))
    }
}

/// Progress of the flying percentage readout. Shares the panel's underdamped
/// spring so the glyph and card stay locked together on both open and close.
struct MenuBarGlyphMotion {
    private var spring = MenuBarRevealMotion()

    var value: Double { spring.value }
    var isSettled: Bool { spring.isSettled }

    mutating func reset(to newValue: Double = 0) {
        spring.reset(to: newValue)
    }

    mutating func open() {
        spring.animate(to: 1)
    }

    mutating func close(fromRest: Bool) {
        if fromRest {
            spring.reset(to: 1)
        }
        spring.animate(to: 0)
    }

    mutating func tick(_ dt: Double) {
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
                .foregroundStyle(tint == .primary ? Color.primary.opacity(0.82) : tint.opacity(0.82))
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
        let resolved = resolveColor(tint, appearance: appearance)
        let color = resolved.withAlphaComponent(resolved.alphaComponent * alpha)
        let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        return rasterize(attr: attr, pixelScale: pixelScale, pad: 4)
    }

    private static func resolveColor(_ tint: Color, appearance: NSAppearance?) -> NSColor {
        let isDark = appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let resolve = { () -> NSColor in
            if tint == .primary {
                // Dark-mode SwiftUI `.primary` over `.popover` vibrancy composites brighter
                // (~0.90 white) than raw `NSColor.labelColor` (0.847) on a clear overlay window.
                if isDark {
                    return NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.90)
                }
                return NSColor.labelColor.usingColorSpace(.sRGB) ?? .labelColor
            }
            return NSColor(tint).usingColorSpace(.sRGB) ?? .white
        }
        guard let appearance else { return resolve() }
        var color = NSColor.white
        appearance.performAsCurrentDrawingAppearance {
            color = resolve()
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

/// Single-texture split-glyph morph: one crisp high-DPI `58pt Semibold Rounded`
/// bitmap for the digits (zero double-vision ghosting from optical-size mismatch)
/// and one matching `%` bitmap whose container scales/moves between inline full
/// height (menu bar) and lower `0.42×` baseline (card).
final class MenuBarFlightGlyphLayers {
    let containerLayer = CALayer()
    private let digitsLayer = CALayer()
    private let pctContainerLayer = CALayer()
    private let pctLayer = CALayer()
    private(set) var labelSize: CGSize = .zero

    private var menuPctPos: CGPoint = .zero
    private var cardPctPos: CGPoint = .zero
    private var menuCenterX: CGFloat = 0
    private var menuContentWidth: CGFloat = 0
    private var cardCenterX: CGFloat = 0
    private var containerSize: CGSize = .zero
    private var menuPctScale: CGFloat = 1
    private var cardPctScale: CGFloat = 23.0 / 58.0

    init() {
        containerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        containerLayer.masksToBounds = false
        containerLayer.shadowOpacity = 0
        pctContainerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        pctContainerLayer.masksToBounds = false
        pctContainerLayer.shadowOpacity = 0

        for child in [digitsLayer, pctLayer] {
            child.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            child.contentsGravity = .resize
            child.minificationFilter = .trilinear
            child.magnificationFilter = .trilinear
            child.masksToBounds = false
            child.shadowOpacity = 0
        }
        containerLayer.addSublayer(digitsLayer)
        pctContainerLayer.addSublayer(pctLayer)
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
            text: "%", fontSize: 58, weight: .semibold, tint: tint, scale: scale, appearance: appearance
        ) else { return nil }

        let pctRatio: CGFloat = 23.0 / 58.0
        let totalContent = CGSize(
            width: cardDigits.contentSize.width + 1 + cardPct.contentSize.width * pctRatio,
            height: cardDigits.contentSize.height
        )
        let pad: CGFloat = 4
        let containerSize = CGSize(width: totalContent.width + pad * 2, height: totalContent.height + pad * 2)
        self.containerSize = containerSize
        labelSize = totalContent

        let midY = containerSize.height / 2
        let digitsCenterX = pad + cardDigits.contentSize.width / 2

        // Menu bar `%`: full height and full opacity inline beside digits (matches 11pt menu bar title).
        menuPctScale = 1.0
        let menuFullPctWidth = cardPct.contentSize.width * menuPctScale
        menuPctPos = CGPoint(
            x: digitsCenterX + cardDigits.contentSize.width / 2 + menuFullPctWidth / 2,
            y: midY
        )
        menuContentWidth = cardDigits.contentSize.width + menuFullPctWidth
        menuCenterX = pad + menuContentWidth / 2

        // Card `%`: exact 23/58 ratio aligned to the shared font baseline (matches SwiftUI firstTextBaseline).
        cardPctScale = pctRatio
        let baseFont58 = NSFont.monospacedDigitSystemFont(ofSize: 58, weight: .semibold)
        let font58 = baseFont58.fontDescriptor.withDesign(.rounded)
            .flatMap { NSFont(descriptor: $0, size: 58) } ?? baseFont58
        let baselineOffsetFromBottom = pad + abs(font58.descender)
        let cardSmallPctW = cardPct.contentSize.width * cardPctScale
        let cardPctBaselineFromCenter = (cardPct.textureSize.height / 2) - baselineOffsetFromBottom
        cardPctPos = CGPoint(
            x: pad + cardDigits.contentSize.width + 1 + cardSmallPctW / 2,
            y: baselineOffsetFromBottom + cardPctBaselineFromCenter * cardPctScale
        )
        cardCenterX = pad + totalContent.width / 2

        let pctCenter = CGPoint(x: cardPct.textureSize.width / 2, y: cardPct.textureSize.height / 2)
        let startScale = startRect.height / totalContent.height
        let startOffsetX = (containerSize.width / 2 - menuCenterX) * startScale
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.removeAllAnimations()
        containerLayer.bounds = CGRect(origin: .zero, size: containerSize)
        containerLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        containerLayer.position = CGPoint(
            x: startRect.midX - overlayOrigin.x + startOffsetX,
            y: startRect.midY - overlayOrigin.y
        )
        containerLayer.transform = CATransform3DMakeScale(startScale, startScale, 1)
        containerLayer.opacity = 1
        applySnapshot(digitsLayer, snap: cardDigits, bounds: CGRect(origin: .zero, size: cardDigits.textureSize), scale: cardDigits.scale, position: CGPoint(x: digitsCenterX, y: midY), opacity: 1)
        pctContainerLayer.bounds = CGRect(origin: .zero, size: cardPct.textureSize)
        pctContainerLayer.position = menuPctPos
        pctContainerLayer.transform = CATransform3DMakeScale(menuPctScale, menuPctScale, 1)
        pctContainerLayer.opacity = 1
        applySnapshot(pctLayer, snap: cardPct, bounds: CGRect(origin: .zero, size: cardPct.textureSize), scale: cardPct.scale, position: pctCenter, opacity: 1)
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
        // At the menu bar end (e = 0) match the exact horizontal width of the 11pt
        // title so 58pt→11pt optical-aspect mismatch never causes a 2px settle snap.
        let heightScale = rect.height / labelSize.height
        let menuWidthScale = menuContentWidth > 0 ? (rect.width / menuContentWidth) : heightScale
        let scale = menuWidthScale + (heightScale - menuWidthScale) * e

        let pctX = menuPctPos.x + (cardPctPos.x - menuPctPos.x) * e
        let pctY = menuPctPos.y + (cardPctPos.y - menuPctPos.y) * e
        let pctScale = menuPctScale + (cardPctScale - menuPctScale) * e
        let contentCenterX = menuCenterX + (cardCenterX - menuCenterX) * e
        let offsetX = (containerSize.width / 2 - contentCenterX) * scale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.position = CGPoint(x: rect.midX - overlayOrigin.x + offsetX, y: rect.midY - overlayOrigin.y)
        containerLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        containerLayer.opacity = 1

        pctContainerLayer.position = CGPoint(x: pctX, y: pctY)
        pctContainerLayer.transform = CATransform3DMakeScale(pctScale, pctScale, 1)
        pctContainerLayer.opacity = Float(1.0 - 0.18 * e)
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

    /// Maps the flying readout onto the panel's scaled coordinate space so it rides
    /// locked inside the card for `progress >= 0.45` and glides cleanly between the
    /// menu bar slot and the emerging arrow tip for `progress < 0.45`.
    static func cardLockedFlightRect(
        start: CGRect,
        end: CGRect,
        anchor: CGPoint,
        panelScale: CGFloat,
        progress: CGFloat
    ) -> CGRect {
        let scaledEnd = CGRect(
            x: anchor.x + (end.minX - anchor.x) * panelScale,
            y: anchor.y + (end.minY - anchor.y) * panelScale,
            width: end.width * panelScale,
            height: end.height * panelScale
        )
        let u = min(1, max(0, progress / 0.45))
        let w = u * u * (3 - 2 * u)
        return interpolate(from: start, to: scaledEnd, progress: w)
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
