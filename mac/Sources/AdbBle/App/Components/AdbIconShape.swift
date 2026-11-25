import SwiftUI

/// Exact SwiftUI vector port of Android `res/drawable/ic_adb.xml` (`24x24` viewport).
struct AdbIconShape: Shape {
    func path(in rect: CGRect) -> Path {
        let sx = rect.width / 24.0
        let sy = rect.height / 24.0
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
        }

        var path = Path()

        // Head dome + antennae
        path.move(to: pt(6.077, 11.192))
        path.addLine(to: pt(6.077, 10.343))
        path.addQuadCurve(to: pt(6.764, 7.568), control: pt(6.077, 8.815))
        path.addQuadCurve(to: pt(8.615, 5.506), control: pt(7.452, 6.321))
        path.addLine(to: pt(7.03, 3.919))
        path.addLine(to: pt(7.77, 3.154))
        path.addLine(to: pt(9.568, 4.952))
        path.addQuadCurve(to: pt(10.731, 4.557), control: pt(10.103, 4.690))
        path.addQuadCurve(to: pt(11.997, 4.423), control: pt(11.359, 4.424))
        path.addQuadCurve(to: pt(13.267, 4.557), control: pt(12.636, 4.423))
        path.addQuadCurve(to: pt(14.434, 4.952), control: pt(13.898, 4.691))
        path.addLine(to: pt(16.232, 3.154))
        path.addLine(to: pt(16.972, 3.919))
        path.addLine(to: pt(15.386, 5.506))
        path.addQuadCurve(to: pt(17.236, 7.568), control: pt(16.549, 6.321))
        path.addQuadCurve(to: pt(17.924, 10.343), control: pt(17.924, 8.815))
        path.addLine(to: pt(17.924, 11.193))
        path.addLine(to: pt(6.077, 11.193))
        path.closeSubpath()

        // Right eye cutout (even-odd)
        path.move(to: pt(14.538, 9.5))
        path.addQuadCurve(to: pt(15.385, 8.654), control: pt(15.141, 9.5))
        path.addQuadCurve(to: pt(14.538, 7.808), control: pt(15.385, 8.051))
        path.addQuadCurve(to: pt(13.692, 8.654), control: pt(13.936, 7.808))
        path.addQuadCurve(to: pt(14.538, 9.5), control: pt(13.692, 9.257))
        path.closeSubpath()

        // Left eye cutout (even-odd)
        path.move(to: pt(9.462, 9.5))
        path.addQuadCurve(to: pt(10.308, 8.654), control: pt(10.064, 9.5))
        path.addQuadCurve(to: pt(9.462, 7.808), control: pt(10.308, 8.051))
        path.addQuadCurve(to: pt(8.615, 8.654), control: pt(8.859, 7.808))
        path.addQuadCurve(to: pt(9.462, 9.5), control: pt(8.615, 9.257))
        path.closeSubpath()

        // Lower body capsule
        path.move(to: pt(12.0, 21.346))
        path.addQuadCurve(to: pt(7.801, 19.622), control: pt(9.525, 21.346))
        path.addQuadCurve(to: pt(6.077, 15.423), control: pt(6.077, 17.898))
        path.addLine(to: pt(6.077, 12.038))
        path.addLine(to: pt(17.923, 12.038))
        path.addLine(to: pt(17.923, 15.428))
        path.addQuadCurve(to: pt(16.199, 19.626), control: pt(17.923, 17.906))
        path.addQuadCurve(to: pt(12.0, 21.346), control: pt(14.475, 21.346))
        path.closeSubpath()

        return path
    }
}
