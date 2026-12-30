import CoreGraphics
/// Renders Android vector and layer-list drawables, so a launcher icon that has
/// no bitmap still shows its real art instead of a letter.
///
/// Supported: `<vector>` with `<group>` transforms, `<clip-path>` and `<path>`
/// fills/strokes (solid or inline `<gradient>`), `<layer-list>` items with
/// insets, `<inset>` drawables, colours from `resources.arsc`, and the usual
/// path commands (`M L H V C S Q T A Z`, absolute and relative).
enum VectorPath {
    struct ArcSpec {
        var to: CGPoint
        var rx: CGFloat
        var ry: CGFloat
        var rotation: CGFloat
        var large: Bool
        var sweep: Bool
    }

    static func parse(_ text: String) -> CGPath {
        var parser = Parser(text)
        return parser.run()
    }

    private struct Parser {
        var scanner: Scanner
        var path = CGMutablePath()
        var current = CGPoint.zero
        var start = CGPoint.zero
        var lastControl: CGPoint?
        var command: Character = "M"

        init(_ text: String) { scanner = Scanner(text) }

        mutating func number() -> CGFloat { scanner.number() }

        mutating func point(relative: Bool) -> CGPoint {
            let p = CGPoint(x: number(), y: number())
            return relative ? CGPoint(x: current.x + p.x, y: current.y + p.y) : p
        }

        mutating func run() -> CGPath {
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
                apply(command)
            }
            return path
        }

        private mutating func apply(_ command: Character) {
            let relative = command.isLowercase
            switch command.lowercased() {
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
                addArc(to: path, from: current, spec: ArcSpec(
                    to: end, rx: rx, ry: ry, rotation: rotation, large: large, sweep: sweep
                ))
                current = end
            default:
                return
            }
        }
    }
    /// SVG elliptical arc, approximated with cubic segments.
    static func addArc(to path: CGMutablePath, from start: CGPoint, spec: ArcSpec) {
        var rx = abs(spec.rx), ry = abs(spec.ry)
        guard rx > 0, ry > 0, start != spec.to else {
            path.addLine(to: spec.to)
            return
        }
        let phi = spec.rotation * .pi / 180
        let dx = (start.x - spec.to.x) / 2, dy = (start.y - spec.to.y) / 2
        let cosPhi = cos(phi), sinPhi = sin(phi)
        let x1 = cosPhi * dx + sinPhi * dy
        let y1 = -sinPhi * dx + cosPhi * dy
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry)
        if lambda > 1 {
            rx *= sqrt(lambda)
            ry *= sqrt(lambda)
        }
        let sign: CGFloat = spec.large == spec.sweep ? -1 : 1
        let numerator = max(0, rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1)
        let denominator = rx * rx * y1 * y1 + ry * ry * x1 * x1
        let factor = sign * sqrt(denominator == 0 ? 0 : numerator / denominator)
        let cx1 = factor * rx * y1 / ry
        let cy1 = -factor * ry * x1 / rx
        let cx = cosPhi * cx1 - sinPhi * cy1 + (start.x + spec.to.x) / 2
        let cy = sinPhi * cx1 + cosPhi * cy1 + (start.y + spec.to.y) / 2

        func angle(_ ux: CGFloat, _ uy: CGFloat, _ vx: CGFloat, _ vy: CGFloat) -> CGFloat {
            atan2(ux * vy - uy * vx, ux * vx + uy * vy)
        }
        let ux = (x1 - cx1) / rx, uy = (y1 - cy1) / ry
        let vx = (-x1 - cx1) / rx, vy = (-y1 - cy1) / ry
        let theta = angle(1, 0, ux, uy)
        var delta = angle(ux, uy, vx, vy)
        if !spec.sweep, delta > 0 { delta -= 2 * .pi }
        if spec.sweep, delta < 0 { delta += 2 * .pi }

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

    struct Scanner {
        let characters: [Character]
        var index = 0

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
