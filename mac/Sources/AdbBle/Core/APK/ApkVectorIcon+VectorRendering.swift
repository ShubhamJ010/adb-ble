import AppKit

extension ApkVectorIcon {
    static func composite(
        size: CGFloat,
        layers: [(image: Data?, color: UInt32?, rect: CGRect)]
    ) -> Data? {
        let pixels = Int(size)
        guard let context = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        for layer in layers {
            // Image space is top-left; CGContext space is bottom-left.
            let rect = CGRect(
                x: layer.rect.minX,
                y: size - layer.rect.maxY,
                width: layer.rect.width,
                height: layer.rect.height
            )
            if let data = layer.image, let image = cgImage(from: data) {
                context.draw(image, in: rect)
            } else if let argb = layer.color {
                context.setFillColor(color(argb))
                context.fill(rect)
            }
        }
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    // MARK: - Drawing

    static func draw(_ nodes: [Node], in context: CGContext) {
        for node in nodes {
            switch node {
            case .group(let transform, let children):
                context.saveGState()
                context.translateBy(x: transform.translate.x, y: transform.translate.y)
                context.translateBy(x: transform.pivot.x, y: transform.pivot.y)
                if transform.rotation != 0 { context.rotate(by: transform.rotation * .pi / 180) }
                context.scaleBy(x: transform.scale.width, y: transform.scale.height)
                context.translateBy(x: -transform.pivot.x, y: -transform.pivot.y)
                draw(children, in: context)
                context.restoreGState()
            case .clip(let clipPath, let evenOdd, let children):
                context.saveGState()
                context.addPath(clipPath)
                context.clip(using: evenOdd ? .evenOdd : .winding)
                draw(children, in: context)
                context.restoreGState()
            case .path(let path):
                if let fill = path.fill {
                    context.saveGState()
                    context.addPath(path.data)
                    switch fill {
                    case .solid(let argb):
                        context.setFillColor(color(argb, alpha: path.fillAlpha))
                        context.fillPath(using: path.evenOdd ? .evenOdd : .winding)
                    case .gradient(let gradient):
                        context.clip(using: path.evenOdd ? .evenOdd : .winding)
                        drawGradient(gradient, alpha: path.fillAlpha, in: context)
                    }
                    context.restoreGState()
                }
                if let stroke = path.stroke, path.strokeWidth > 0 {
                    context.saveGState()
                    context.setLineWidth(path.strokeWidth)
                    context.setLineCap(path.strokeLineCap)
                    context.setLineJoin(path.strokeLineJoin)
                    context.setMiterLimit(path.strokeMiterLimit)
                    switch stroke {
                    case .solid(let argb):
                        context.addPath(path.data)
                        context.setStrokeColor(color(argb, alpha: path.strokeAlpha))
                        context.strokePath()
                    case .gradient(let gradient):
                        context.addPath(path.data)
                        context.replacePathWithStrokedPath()
                        context.clip()
                        drawGradient(gradient, alpha: path.strokeAlpha, in: context)
                    }
                    context.restoreGState()
                }
            }
        }
    }

    /// Fills the current clip with a linear/radial gradient. Sweep gradients
    /// have no CG equivalent, so they fall back to radial from the centre.
    static func drawGradient(_ gradient: Gradient, alpha: CGFloat, in context: CGContext) {
        let stops = gradient.stops.isEmpty
            ? [(offset: CGFloat(0), color: UInt32(0xFF00_0000)), (offset: CGFloat(1), color: UInt32(0xFFFF_FFFF))]
            : gradient.stops
        let colors = stops.map { color($0.color, alpha: alpha) as CFTypeRef }
        let locations = stops.map { CGFloat(min(max($0.offset, 0), 1)) }
        guard let cgGradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: colors as CFArray,
            locations: locations
        ) else { return }
        switch gradient.kind {
        case .linear:
            context.drawLinearGradient(
                cgGradient,
                start: CGPoint(x: gradient.x1, y: gradient.y1),
                end: CGPoint(x: gradient.x2, y: gradient.y2),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        case .radial, .sweep:
            let centre = CGPoint(x: gradient.x1, y: gradient.y1)
            context.drawRadialGradient(
                cgGradient,
                startCenter: centre,
                startRadius: 0,
                endCenter: centre,
                endRadius: max(gradient.radius, 1),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
    }

    static func color(_ argb: UInt32, alpha: CGFloat = 1) -> CGColor {
        let a = CGFloat((argb >> 24) & 0xFF) / 255 * alpha
        return CGColor(
            red: CGFloat((argb >> 16) & 0xFF) / 255,
            green: CGFloat((argb >> 8) & 0xFF) / 255,
            blue: CGFloat(argb & 0xFF) / 255,
            alpha: a
        )
    }

    // MARK: - Attributes

    struct Value {
        var number: CGFloat?
        var reference: UInt32?
        var colorValue: UInt32?
        var string: String?
    }

    static func attributes(
        _ bytes: Bytes,
        at offset: Int,
        pool: [String],
        resourceMap: [UInt32]
    ) -> [String: Value] {
        let start = 16 + Int(bytes.u16(offset + 24))
        let size = Int(bytes.u16(offset + 26))
        let count = Int(bytes.u16(offset + 28))
        guard size >= 20, count > 0 else { return [:] }
        var result: [String: Value] = [:]
        for index in 0..<min(count, 256) {
            let base = offset + start + index * size
            let nameIndex = Int(bytes.u32(base + 4))
            let name = nameIndex < pool.count ? pool[nameIndex] : ""
            guard !name.isEmpty else { continue }
            let rawIndex = bytes.u32(base + 8)
            let dataType = bytes.u8(base + 15)
            let data = bytes.u32(base + 16)
            var value = Value()
            switch dataType {
            case 0x04:
                value.number = CGFloat(Float(bitPattern: data))
            case 0x10, 0x11:
                value.number = CGFloat(Int32(bitPattern: data))
            case 0x05, 0x06, 0x07:
                // Dimension/fraction: keep the raw fixed-point value; the
                // string form ("16dp", "16%") usually rides along as rawValue.
                value.number = CGFloat(Float(bitPattern: data)) / 65536
            case 0x1c...0x1f:
                value.colorValue = data
            case 0x01:
                value.reference = data
            case 0x03:
                if Int(data) < pool.count { value.string = pool[Int(data)] }
            default:
                break
            }
            if value.string == nil, rawIndex != 0xFFFF_FFFF, Int(rawIndex) < pool.count {
                value.string = pool[Int(rawIndex)]
            }
            _ = resourceMap
            result[name] = value
        }
        return result
    }

    static func makePath(
        _ attributes: [String: Value],
        gradient: Gradient?,
        color: (UInt32) -> UInt32?
    ) -> Path? {
        guard let text = attributes["pathData"]?.string, !text.isEmpty else { return nil }
        let path = VectorPath.parse(text)
        var item = Path(data: path)
        if let gradient, !gradient.stops.isEmpty {
            // An inline gradient replaces the solid paint on its path.
            if attributes["fillColor"] != nil || attributes["fillAlpha"] != nil {
                item.fill = .gradient(gradient)
            }
            if attributes["strokeColor"] != nil || attributes["strokeAlpha"] != nil {
                item.stroke = .gradient(gradient)
            }
            if item.fill == nil, item.stroke == nil { item.fill = .gradient(gradient) }
        }
        if item.fill == nil, let fill = resolve(attributes["fillColor"], color: color) {
            item.fill = .solid(fill)
        }
        if item.stroke == nil, let stroke = resolve(attributes["strokeColor"], color: color) {
            item.stroke = .solid(stroke)
        }
        item.fillAlpha = attributes["fillAlpha"]?.number ?? 1
        item.strokeAlpha = attributes["strokeAlpha"]?.number ?? 1
        item.strokeWidth = attributes["strokeWidth"]?.number ?? 0
        item.evenOdd = isEvenOdd(attributes["fillType"])
        if let cap = attributes["strokeLineCap"], let number = cap.number {
            item.strokeLineCap = number == 1 ? .round : (number == 2 ? .square : .butt)
        }
        if let join = attributes["strokeLineJoin"], let number = join.number {
            item.strokeLineJoin = number == 1 ? .round : (number == 2 ? .bevel : .miter)
        }
        item.strokeMiterLimit = attributes["strokeMiterLimit"]?.number ?? 4
        return item
    }

    /// Compiled AXML stores enums as ints (`evenOdd` = 1), not strings.
    static func isEvenOdd(_ value: Value?) -> Bool {
        guard let value else { return false }
        return value.number == 1 || value.string == "evenOdd"
    }

    static func edgeInsets(_ attributes: [String: Value]) -> EdgeInsets {
        EdgeInsets(
            left: metric(attributes["insetLeft"]),
            top: metric(attributes["insetTop"]),
            right: metric(attributes["insetRight"]),
            bottom: metric(attributes["insetBottom"])
        )
    }

    /// An inset as a fraction of the layer bounds. Dimensions are read as
    /// density-independent units against the 108dp adaptive-icon canvas;
    /// bare fractions (<= 1) are taken at face value.
    static func metric(_ value: Value?) -> CGFloat {
        guard let value else { return 0 }
        if let string = value.string {
            let trimmed = string.trimmingCharacters(in: .whitespaces)
            if trimmed.hasSuffix("%"), let percent = Double(trimmed.dropLast()) {
                return CGFloat(max(0, min(percent / 100, 1)))
            }
            let number = trimmed.prefix { $0.isNumber || $0 == "-" || $0 == "." }
            if let dp = Double(number), !number.isEmpty {
                return CGFloat(max(0, min(dp / 108, 1)))
            }
        }
        guard let number = value.number else { return 0 }
        if number <= 1 { return CGFloat(max(0, number)) }
        return CGFloat(max(0, min(number / 108, 1)))
    }

    static func resolve(_ value: Value?, color: (UInt32) -> UInt32?) -> UInt32? {
        guard let value else { return nil }
        if let raw = value.colorValue { return raw }
        if let reference = value.reference { return color(reference) }
        return nil
    }
}
