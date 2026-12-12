import AppKit

/// Renders Android vector and layer-list drawables, so a launcher icon that has
/// no bitmap still shows its real art instead of a letter.
///
/// Supported: `<vector>` with `<group>` transforms, `<clip-path>` and `<path>`
/// fills/strokes (solid or inline `<gradient>`), `<layer-list>` items with
/// insets, `<inset>` drawables, colours from `resources.arsc`, and the usual
/// path commands (`M L H V C S Q T A Z`, absolute and relative).
enum ApkVectorIcon {
    /// One drawable parsed from binary XML.
    enum Drawable {
        /// Adaptive icon: optional background and foreground references.
        case adaptive(background: UInt32?, foreground: UInt32?, monochrome: UInt32?)
        /// Layer list: items drawn in order, each in its inset bounds.
        case layer([LayerItem])
        /// `<inset>` drawable: one reference drawn inside inset bounds.
        case inset(reference: UInt32, insets: EdgeInsets)
        /// A vector document, ready to draw.
        case vector(VectorDocument)
    }

    /// Fractional bounds inside a square layer (0 = edge, 0.5 = centre).
    struct EdgeInsets {
        var left: CGFloat = 0
        var top: CGFloat = 0
        var right: CGFloat = 0
        var bottom: CGFloat = 0
    }

    struct LayerItem {
        let reference: UInt32
        let insets: EdgeInsets
    }

    struct VectorDocument {
        let viewport: CGSize
        let nodes: [Node]
    }

    enum Node {
        case group(Transform, [Node])
        case clip(CGPath, Bool, [Node])
        case path(Path)
    }

    /// Paint for a path fill or stroke: a solid ARGB colour, or a gradient
    /// declared inline by the vector.
    enum Paint {
        case solid(UInt32)
        case gradient(Gradient)
    }

    enum GradientKind {
        case linear
        case radial
        case sweep
    }

    struct Gradient {
        var kind: GradientKind = .linear
        var stops: [(offset: CGFloat, color: UInt32)] = []
        // Linear endpoints / radial centre, in viewport coordinates.
        var x1: CGFloat = 0
        var y1: CGFloat = 0
        var x2: CGFloat = 0
        var y2: CGFloat = 0
        var radius: CGFloat = 0
    }

    struct Transform {
        var translate: CGPoint = .zero
        var scale: CGSize = CGSize(width: 1, height: 1)
        var rotation: CGFloat = 0
        var pivot: CGPoint = .zero
    }

    struct Path {
        var data: CGPath
        var fill: Paint?
        var fillAlpha: CGFloat = 1
        var stroke: Paint?
        var strokeAlpha: CGFloat = 1
        var strokeWidth: CGFloat = 0
        var strokeLineCap: CGLineCap = .butt
        var strokeLineJoin: CGLineJoin = .miter
        var strokeMiterLimit: CGFloat = 4
        var evenOdd: Bool = false
    }

    // MARK: - XML

    /// Reads a drawable XML into a drawable description. `color` resolves a
    /// colour resource id to ARGB.
    static func parse(_ data: Data, color: (UInt32) -> UInt32?) -> Drawable? {
        let bytes = Bytes(data)
        guard bytes.count >= 8, bytes.u16(0) == 0x0003 else { return nil }
        var pool: [String] = []
        var resourceMap: [UInt32] = []
        var offset = Int(bytes.u16(2))
        let end = min(bytes.count, Int(bytes.u32(4)))
        var stack: [String] = []
        var rootName: String?
        var layers: [LayerItem] = []
        var adaptive: [String: UInt32] = [:]
        var insetDrawable: (reference: UInt32, insets: EdgeInsets)?
        var vectorNodes: [Node] = []
        struct Frame {
            var transform = Transform()
            var clipPath: CGPath?
            var clipEvenOdd = false
            var nodes: [Node] = []
        }
        var frames: [Frame] = []
        // A `<path>` is only finished at its end element, so an inline
        // `<gradient>` child can still supply its paint.
        var pendingPaths: [[String: Value]] = []
        var pendingGradients: [Gradient?] = []
        var gradientStack: [Gradient] = []
        var viewport = CGSize(width: 24, height: 24)

        func appendNode(_ node: Node) {
            if frames.isEmpty {
                vectorNodes.append(node)
            } else {
                frames[frames.count - 1].nodes.append(node)
            }
        }

        while offset + 8 <= end {
            let chunk = bytes.u16(offset)
            let headerSize = Int(bytes.u16(offset + 2))
            let size = Int(bytes.u32(offset + 4))
            guard size >= 8, offset + size <= end else { break }
            if chunk == ChunkType.stringPool {
                pool = parseStringPool(bytes, at: offset)
            } else if chunk == ChunkType.resourceMap {
                resourceMap = AndroidManifest.resourceIds(bytes, at: offset, headerSize: headerSize, size: size)
            } else if chunk == ChunkType.xmlStartElement {
                let nameIndex = Int(bytes.u32(offset + 20))
                let name = nameIndex < pool.count ? pool[nameIndex] : ""
                if stack.isEmpty { rootName = name }
                stack.append(name)
                let attributes = attributes(bytes, at: offset, pool: pool, resourceMap: resourceMap)
                switch name {
                case "vector":
                    let width = attributes["viewportWidth"]?.number ?? 24
                    let height = attributes["viewportHeight"]?.number ?? 24
                    viewport = CGSize(width: max(width, 1), height: max(height, 1))
                case "group":
                    var transform = Transform()
                    transform.translate = CGPoint(
                        x: attributes["translateX"]?.number ?? 0,
                        y: attributes["translateY"]?.number ?? 0
                    )
                    transform.scale = CGSize(
                        width: attributes["scaleX"]?.number ?? 1,
                        height: attributes["scaleY"]?.number ?? 1
                    )
                    transform.rotation = attributes["rotation"]?.number ?? 0
                    transform.pivot = CGPoint(
                        x: attributes["pivotX"]?.number ?? 0,
                        y: attributes["pivotY"]?.number ?? 0
                    )
                    frames.append(Frame(transform: transform))
                case "clip-path":
                    var frame = Frame()
                    if let text = attributes["pathData"]?.string {
                        frame.clipPath = VectorPath.parse(text)
                    }
                    frame.clipEvenOdd = isEvenOdd(attributes["clipRule"]) || isEvenOdd(attributes["fillType"])
                    frames.append(frame)
                case "path":
                    pendingPaths.append(attributes)
                    pendingGradients.append(nil)
                case "gradient":
                    // Inline gradient paint inside a `<path>`.
                    if !pendingPaths.isEmpty {
                        var gradient = Gradient()
                        if let type = attributes["type"] {
                            if type.number == 1 || type.string == "radial" {
                                gradient.kind = .radial
                            } else if type.number == 2 || type.string == "sweep" {
                                gradient.kind = .sweep
                            }
                        }
                        gradient.x1 = attributes["centerX"]?.number ?? attributes["startX"]?.number ?? 0
                        gradient.y1 = attributes["centerY"]?.number ?? attributes["startY"]?.number ?? 0
                        gradient.x2 = attributes["endX"]?.number ?? 0
                        gradient.y2 = attributes["endY"]?.number ?? 0
                        gradient.radius = attributes["gradientRadius"]?.number ?? 0
                        gradientStack.append(gradient)
                    }
                case "item":
                    if !gradientStack.isEmpty {
                        if let colorValue = resolve(attributes["color"], color: color) {
                            let offset = attributes["offset"]?.number ?? CGFloat(gradientStack.count)
                            gradientStack[gradientStack.count - 1].stops.append((offset: offset, color: colorValue))
                        }
                    } else if let reference = attributes["drawable"]?.reference {
                        layers.append(LayerItem(reference: reference, insets: edgeInsets(attributes)))
                    }
                case "inset":
                    if stack.count == 1, let reference = attributes["drawable"]?.reference {
                        insetDrawable = (reference: reference, insets: edgeInsets(attributes))
                    }
                case "background":
                    if let reference = attributes["drawable"]?.reference { adaptive["background"] = reference }
                case "foreground":
                    if let reference = attributes["drawable"]?.reference { adaptive["foreground"] = reference }
                case "monochrome":
                    if let reference = attributes["drawable"]?.reference { adaptive["monochrome"] = reference }
                default:
                    break
                }
            } else if chunk == ChunkType.xmlEndElement {
                let name = stack.popLast()
                switch name {
                case "group":
                    if !frames.isEmpty, frames.last?.clipPath == nil {
                        let frame = frames.removeLast()
                        appendNode(.group(frame.transform, frame.nodes))
                    }
                case "clip-path":
                    if !frames.isEmpty, let clip = frames.last?.clipPath {
                        let frame = frames.removeLast()
                        appendNode(.clip(clip, frame.clipEvenOdd, frame.nodes))
                    } else if !frames.isEmpty {
                        _ = frames.removeLast()
                    }
                case "gradient":
                    if !gradientStack.isEmpty {
                        var gradient = gradientStack.removeLast()
                        // Radial/sweep gradients declare centre + radius;
                        // aapt also accepts start/end as centre fallbacks.
                        if gradient.kind != .linear, gradient.radius <= 0 {
                            gradient.radius = max(abs(gradient.x2 - gradient.x1), abs(gradient.y2 - gradient.y1), 1)
                        }
                        gradient.stops.sort { $0.offset < $1.offset }
                        if !pendingGradients.isEmpty {
                            pendingGradients[pendingGradients.count - 1] = gradient
                        }
                    }
                case "path":
                    if !pendingPaths.isEmpty {
                        let attributes = pendingPaths.removeLast()
                        let gradient = pendingGradients.isEmpty ? nil : pendingGradients.removeLast()
                        if let path = makePath(attributes, gradient: gradient, color: color) {
                            appendNode(.path(path))
                        }
                    }
                default:
                    break
                }
            }
            offset += size
        }

        switch rootName {
        case "adaptive-icon":
            guard !adaptive.isEmpty else { return nil }
            return .adaptive(
                background: adaptive["background"],
                foreground: adaptive["foreground"],
                monochrome: adaptive["monochrome"]
            )
        case "layer-list":
            return layers.isEmpty ? nil : .layer(layers)
        case "inset":
            guard let insetDrawable else { return nil }
            return .inset(reference: insetDrawable.reference, insets: insetDrawable.insets)
        case "vector":
            return .vector(VectorDocument(viewport: viewport, nodes: vectorNodes))
        default:
            return nil
        }
    }

    /// Draws a vector document into a square PNG. `background` paints the tile
    /// first, so the art keeps the launcher's colour behind it.
    static func render(
        _ document: VectorDocument,
        size: CGFloat,
        background: UInt32?,
        backgroundImage: Data? = nil,
        inset: CGFloat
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
        // Draw the backing picture with CGImage, not NSImage: this context is
        // not an NSGraphicsContext, so NSImage.draw silently drops the art.
        if let backgroundImage, let image = cgImage(from: backgroundImage) {
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
        } else if let background {
            context.setFillColor(color(background))
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        }
        let art = CGRect(x: 0, y: 0, width: size, height: size).insetBy(dx: size * inset, dy: size * inset)
        context.saveGState()
        // Vector coordinates are y-down; flip so paths land the right way up.
        context.translateBy(x: art.minX, y: art.maxY)
        context.scaleBy(x: art.width / document.viewport.width, y: -art.height / document.viewport.height)
        draw(document.nodes, in: context)
        context.restoreGState()
        guard let image = context.makeImage() else { return nil }
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:])
    }

    /// Decodes image data (PNG/JPEG/WebP…) to a CGImage for drawing into a
    /// bare CGContext.
    static func cgImage(from data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// A solid-colour square PNG, for colour-only drawable layers.
    static func solidImage(color argb: UInt32, size: CGFloat) -> Data? {
        render(
            VectorDocument(viewport: CGSize(width: 1, height: 1), nodes: []),
            size: size,
            background: argb,
            inset: 0
        )
    }

    /// Composites layers into one square PNG. Each layer is an image (or a
    /// solid colour) drawn into `rect`, given in top-left image space.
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

    private static func draw(_ nodes: [Node], in context: CGContext) {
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
    private static func drawGradient(_ gradient: Gradient, alpha: CGFloat, in context: CGContext) {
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

    private static func color(_ argb: UInt32, alpha: CGFloat = 1) -> CGColor {
        let a = CGFloat((argb >> 24) & 0xFF) / 255 * alpha
        return CGColor(
            red: CGFloat((argb >> 16) & 0xFF) / 255,
            green: CGFloat((argb >> 8) & 0xFF) / 255,
            blue: CGFloat(argb & 0xFF) / 255,
            alpha: a
        )
    }

    // MARK: - Attributes

    private struct Value {
        var number: CGFloat?
        var reference: UInt32?
        var colorValue: UInt32?
        var string: String?
    }

    private static func attributes(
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

    private static func makePath(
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
    private static func isEvenOdd(_ value: Value?) -> Bool {
        guard let value else { return false }
        return value.number == 1 || value.string == "evenOdd"
    }

    private static func edgeInsets(_ attributes: [String: Value]) -> EdgeInsets {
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
    private static func metric(_ value: Value?) -> CGFloat {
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

    private static func resolve(_ value: Value?, color: (UInt32) -> UInt32?) -> UInt32? {
        guard let value else { return nil }
        if let raw = value.colorValue { return raw }
        if let reference = value.reference { return color(reference) }
        return nil
    }
}

// MARK: - Path data

/// Turns Android/SVG path data into a `CGPath`.
enum VectorPath {
    static func parse(_ text: String) -> CGPath {
        let path = CGMutablePath()
        var scanner = Scanner(text)
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?
        var command: Character = "M"

        func number() -> CGFloat { scanner.number() }
        func point(relative: Bool) -> CGPoint {
            let p = CGPoint(x: number(), y: number())
            return relative ? CGPoint(x: current.x + p.x, y: current.y + p.y) : p
        }

        while true {
            scanner.skipSeparators()
            if let next = scanner.peek(), next.isLetter {
                command = scanner.advance()
                lastControl = nil
                if command == "Z" || command == "z" {
                    path.closeSubpath()
                    current = start
                    continue
                }
            } else if scanner.isAtEnd {
                break
            } else if command == "M" {
                command = "L"
            } else if command == "m" {
                command = "l"
            }
            let relative = command.isLowercase
            switch Character(command.lowercased()) {
            case "m":
                let p = point(relative: relative)
                path.move(to: p)
                current = p
                start = p
            case "l":
                let p = point(relative: relative)
                path.addLine(to: p)
                current = p
            case "h":
                let x = number()
                current = CGPoint(x: relative ? current.x + x : x, y: current.y)
                path.addLine(to: current)
            case "v":
                let y = number()
                current = CGPoint(x: current.x, y: relative ? current.y + y : y)
                path.addLine(to: current)
            case "c":
                let c1 = point(relative: relative)
                let c2 = point(relative: relative)
                let end = point(relative: relative)
                path.addCurve(to: end, control1: c1, control2: c2)
                lastControl = c2
                current = end
            case "s":
                let c2 = point(relative: relative)
                let end = point(relative: relative)
                let c1 = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                path.addCurve(to: end, control1: c1, control2: c2)
                lastControl = c2
                current = end
            case "q":
                let control = point(relative: relative)
                let end = point(relative: relative)
                path.addQuadCurve(to: end, control: control)
                lastControl = control
                current = end
            case "t":
                let end = point(relative: relative)
                let control = lastControl.map { CGPoint(x: 2 * current.x - $0.x, y: 2 * current.y - $0.y) } ?? current
                path.addQuadCurve(to: end, control: control)
                lastControl = control
                current = end
            case "a":
                let rx = number(), ry = number(), rotation = number()
                let large = number() != 0, sweep = number() != 0
                let end = point(relative: relative)
                addArc(to: path, from: current, to: end, rx: rx, ry: ry, rotation: rotation, large: large, sweep: sweep)
                current = end
            default:
                return path
            }
        }
        return path
    }

    /// SVG elliptical arc, approximated with cubic segments.
    private static func addArc(
        to path: CGMutablePath,
        from start: CGPoint,
        to end: CGPoint,
        rx: CGFloat,
        ry: CGFloat,
        rotation: CGFloat,
        large: Bool,
        sweep: Bool
    ) {
        var rx = abs(rx), ry = abs(ry)
        guard rx > 0, ry > 0, start != end else {
            path.addLine(to: end)
            return
        }
        let phi = rotation * .pi / 180
        let dx = (start.x - end.x) / 2, dy = (start.y - end.y) / 2
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= sqrt(lambda)
            ry *= sqrt(lambda)
        }
        let sign: CGFloat = large == sweep ? -1 : 1
        let numerator = max(0, rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1)
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        let factor = sign * sqrt(denominator == 0 ? 0 : numerator / denominator)
        let cx1 = factor * rx * y1 / ry
        let cy1 = -factor * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (start.x + end.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (start.y + end.y) / 2

        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        }
        let ux = (x1 - cx1) / rx, uy = (y1 - cy1) / ry
        let vx = (-x1 - cx1) / rx, vy = (-y1 - cy1) / ry
        let theta = angle(1, 0, ux, uy)
        var delta = angle(ux, uy, vx, vy)
        if !sweep, delta > 0 { delta -= 2 * .pi }
        if sweep, delta < 0 { delta += 2 * .pi }

        let segments = max(1, Int(ceil(abs(delta) / (.pi / 2))))
        let step = delta / CGFloat(segments)
        let k = 4 / 3 * tan(step / 4)
        var point = start
        var tangent = CGPoint(
            x: -rx * sin(theta) * cosPhi - ry * cos(theta) * sinPhi,
            y: -rx * sin(theta) * sinPhi + ry * cos(theta) * cosPhi
        )
        var angleNow = theta
        for _ in 0..<segments {
            let next = angleNow + step
            let nextPoint = CGPoint(
                x: cx + rx * cos(next) * cosPhi - ry * sin(next) * sinPhi,
                y: cy + rx * cos(next) * sinPhi + ry * sin(next) * cosPhi
            )
            let nextTangent = CGPoint(
                x: -rx * sin(next) * cosPhi - ry * cos(next) * sinPhi,
                y: -rx * sin(next) * sinPhi + ry * cos(next) * cosPhi
            )
            path.addCurve(
                to: nextPoint,
                control1: CGPoint(x: point.x + k * tangent.x, y: point.y + k * tangent.y),
                control2: CGPoint(x: nextPoint.x - k * nextTangent.x, y: nextPoint.y - k * nextTangent.y)
            )
            point = nextPoint
            tangent = nextTangent
            angleNow = next
        }
    }

    private struct Scanner {
        private let characters: [Character]
        private var index = 0
        private var pendingSign = false

        init(_ text: String) { characters = Array(text) }

        var isAtEnd: Bool { index >= characters.count }

        mutating func skipSeparators() {
            while index < characters.count {
                let c = characters[index]
                if c == " " || c == "," || c == "\n" || c == "\t" || c == "\r" {
                    index += 1
                } else {
                    return
                }
            }
        }

        func peek() -> Character? {
            var i = index
            while i < characters.count, characters[i] == " " || characters[i] == "," { i += 1 }
            return i < characters.count ? characters[i] : nil
        }

        mutating func advance() -> Character {
            skipSeparators()
            defer { index += 1 }
            return characters[index]
        }

        mutating func number() -> CGFloat {
            skipSeparators()
            var text = ""
            if index < characters.count, characters[index] == "+" || characters[index] == "-" {
                text.append(characters[index])
                index += 1
            }
            var seenDot = false
            var seenExponent = false
            while index < characters.count {
                let c = characters[index]
                if c.isNumber {
                    text.append(c)
                } else if c == ".", !seenDot, !seenExponent {
                    seenDot = true
                    text.append(c)
                } else if (c == "e" || c == "E") && !seenExponent {
                    seenExponent = true
                    text.append(c)
                    if index + 1 < characters.count, characters[index + 1] == "+" || characters[index + 1] == "-" {
                        index += 1
                        text.append(characters[index])
                    }
                } else {
                    break
                }
                index += 1
            }
            return CGFloat(Double(text) ?? 0)
        }
    }
}
