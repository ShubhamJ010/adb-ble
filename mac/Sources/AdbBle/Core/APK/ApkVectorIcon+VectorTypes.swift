import AppKit

extension ApkVectorIcon {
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

    private struct DrawableParseState {
        var stack: [String] = []
        var rootName: String?
        var layers: [LayerItem] = []
        var adaptive: [String: UInt32] = [:]
        var insetDrawable: (reference: UInt32, insets: EdgeInsets)?
        var vectorNodes: [Node] = []
        var frames: [Frame] = []
        // A `<path>` is only finished at its end element, so an inline
        // `<gradient>` child can still supply its paint.
        var pendingPaths: [[String: Value]] = []
        var pendingGradients: [Gradient?] = []
        var gradientStack: [Gradient] = []
        var viewport = CGSize(width: 24, height: 24)

        mutating func appendNode(_ node: Node) {
            if frames.isEmpty {
                vectorNodes.append(node)
            } else {
                frames[frames.count - 1].nodes.append(node)
            }
        }
    }

    private struct Frame {
        var transform = Transform()
        var clipPath: CGPath?
        var clipEvenOdd = false
        var nodes: [Node] = []
    }

    /// Reads a drawable XML into a drawable description. `color` resolves a
    /// colour resource id to ARGB.
    static func parse(_ data: Data, color: (UInt32) -> UInt32?) -> Drawable? {
        let bytes = Bytes(data)
        guard bytes.count >= 8, bytes.u16(0) == 0x0003 else { return nil }
        var pool: [String] = []
        var resourceMap: [UInt32] = []
        var offset = Int(bytes.u16(2))
        let end = min(bytes.count, Int(bytes.u32(4)))
        var state = DrawableParseState()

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
                if state.stack.isEmpty { state.rootName = name }
                state.stack.append(name)
                let attrs = attributes(bytes, at: offset, pool: pool, resourceMap: resourceMap)
                handleStartElement(name, attributes: attrs, color: color, state: &state)
            } else if chunk == ChunkType.xmlEndElement {
                handleEndElement(state.stack.popLast(), color: color, state: &state)
            }
            offset += size
        }
        return finishDrawable(state)
    }

    private static func handleStartElement(
        _ name: String,
        attributes: [String: Value],
        color: (UInt32) -> UInt32?,
        state: inout DrawableParseState
    ) {
        switch name {
        case "vector":
            let width = attributes["viewportWidth"]?.number ?? 24
            let height = attributes["viewportHeight"]?.number ?? 24
            state.viewport = CGSize(width: max(width, 1), height: max(height, 1))
        case "group":
            var transform = Transform()
            transform.translate = CGPoint(x: attributes["translateX"]?.number ?? 0, y: attributes["translateY"]?.number ?? 0)
            transform.scale = CGSize(width: attributes["scaleX"]?.number ?? 1, height: attributes["scaleY"]?.number ?? 1)
            transform.rotation = attributes["rotation"]?.number ?? 0
            transform.pivot = CGPoint(x: attributes["pivotX"]?.number ?? 0, y: attributes["pivotY"]?.number ?? 0)
            state.frames.append(Frame(transform: transform))
        case "clip-path":
            var frame = Frame()
            if let text = attributes["pathData"]?.string { frame.clipPath = VectorPath.parse(text) }
            frame.clipEvenOdd = isEvenOdd(attributes["clipRule"]) || isEvenOdd(attributes["fillType"])
            state.frames.append(frame)
        case "path":
            state.pendingPaths.append(attributes)
            state.pendingGradients.append(nil)
        case "gradient":
            pushGradient(attributes, state: &state)
        case "item":
            handleItemElement(attributes, color: color, state: &state)
        case "inset":
            if state.stack.count == 1, let reference = attributes["drawable"]?.reference {
                state.insetDrawable = (reference: reference, insets: edgeInsets(attributes))
            }
        case "background", "foreground", "monochrome":
            if let reference = attributes["drawable"]?.reference { state.adaptive[name] = reference }
        default:
            break
        }
    }

    private static func pushGradient(_ attributes: [String: Value], state: inout DrawableParseState) {
        guard !state.pendingPaths.isEmpty else { return }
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
        state.gradientStack.append(gradient)
    }

    private static func handleItemElement(
        _ attributes: [String: Value],
        color: (UInt32) -> UInt32?,
        state: inout DrawableParseState
    ) {
        if !state.gradientStack.isEmpty {
            if let colorValue = resolve(attributes["color"], color: color) {
                let offset = attributes["offset"]?.number ?? CGFloat(state.gradientStack.count)
                state.gradientStack[state.gradientStack.count - 1].stops.append((offset: offset, color: colorValue))
            }
        } else if let reference = attributes["drawable"]?.reference {
            state.layers.append(LayerItem(reference: reference, insets: edgeInsets(attributes)))
        }
    }

    private static func handleEndElement(
        _ name: String?,
        color: (UInt32) -> UInt32?,
        state: inout DrawableParseState
    ) {
        switch name {
        case "group":
            if !state.frames.isEmpty, state.frames.last?.clipPath == nil {
                let frame = state.frames.removeLast()
                state.appendNode(.group(frame.transform, frame.nodes))
            }
        case "clip-path":
            if !state.frames.isEmpty, let clip = state.frames.last?.clipPath {
                let frame = state.frames.removeLast()
                state.appendNode(.clip(clip, frame.clipEvenOdd, frame.nodes))
            } else if !state.frames.isEmpty {
                _ = state.frames.removeLast()
            }
        case "gradient":
            if !state.gradientStack.isEmpty {
                var gradient = state.gradientStack.removeLast()
                // Radial/sweep gradients declare centre + radius; aapt also accepts start/end as fallbacks.
                if gradient.kind != .linear, gradient.radius <= 0 {
                    gradient.radius = max(abs(gradient.x2 - gradient.x1), abs(gradient.y2 - gradient.y1), 1)
                }
                gradient.stops.sort { $0.offset < $1.offset }
                if !state.pendingGradients.isEmpty {
                    state.pendingGradients[state.pendingGradients.count - 1] = gradient
                }
            }
        case "path":
            if !state.pendingPaths.isEmpty {
                let attributes = state.pendingPaths.removeLast()
                let gradient = state.pendingGradients.isEmpty ? nil : state.pendingGradients.removeLast()
                if let path = makePath(attributes, gradient: gradient, color: color) {
                    state.appendNode(.path(path))
                }
            }
        default:
            break
        }
    }

    private static func finishDrawable(_ state: DrawableParseState) -> Drawable? {
        switch state.rootName {
        case "adaptive-icon":
            guard !state.adaptive.isEmpty else { return nil }
            return .adaptive(
                background: state.adaptive["background"],
                foreground: state.adaptive["foreground"],
                monochrome: state.adaptive["monochrome"]
            )
        case "layer-list":
            return state.layers.isEmpty ? nil : .layer(state.layers)
        case "inset":
            guard let insetDrawable = state.insetDrawable else { return nil }
            return .inset(reference: insetDrawable.reference, insets: insetDrawable.insets)
        case "vector":
            return .vector(VectorDocument(viewport: state.viewport, nodes: state.vectorNodes))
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
}
