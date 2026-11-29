import AppKit
import SwiftUI

struct SurfaceRadialGlow: View {
    let color: Color
    let isActive: Bool

    var body: some View {
        ZStack {
            RadialGradient(
                colors: [
                    color.opacity(0.34),
                    color.opacity(0.13),
                    .clear,
                ],
                center: UnitPoint(x: 0.08, y: 0.22),
                startRadius: 0,
                endRadius: 195
            )

            RadialGradient(
                colors: [
                    color.opacity(0.12),
                    .clear,
                ],
                center: UnitPoint(x: 0.65, y: 0.60),
                startRadius: 8,
                endRadius: 210
            )
        }
        .opacity(isActive ? 1 : 0)
        .allowsHitTesting(false)
    }
}

struct SurfaceGlassModifier: ViewModifier {
    let dismissed: Bool
    let isHovered: Bool
    let primaryColor: Color
    let shape: RoundedRectangle

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content
                .glassEffect(
                    dismissed
                        ? .clear
                        : (isHovered ? .regular.tint(primaryColor.opacity(0.08)) : .regular),
                    in: shape
                )
        } else {
            content
                .background(.ultraThinMaterial, in: shape)
                .overlay(
                    shape.strokeBorder(
                        LinearGradient(
                            colors: [
                                (isHovered && !dismissed ? primaryColor : Color.white)
                                    .opacity(dismissed ? 0.06 : (isHovered ? 0.34 : 0.18)),
                                Color.white.opacity(dismissed ? 0.02 : 0.05),
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
                )
                .shadow(color: .black.opacity(0.14), radius: 4, y: 2)
        }
    }
}

extension NSImage {
    var dominantBleedColor: Color? {
        guard let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let alpha = CGFloat(pixel[3]) / 255.0
        guard alpha > 0.05 else { return nil }
        let r = min(1.0, CGFloat(pixel[0]) / 255.0 / alpha)
        let g = min(1.0, CGFloat(pixel[1]) / 255.0 / alpha)
        let b = min(1.0, CGFloat(pixel[2]) / 255.0 / alpha)
        let peak = max(r, g, b)
        let lift = peak > 0.05 && peak < 0.55 ? (0.55 / peak) : 1.0
        return Color(
            nsColor: NSColor(
                srgbRed: min(1.0, r * lift),
                green: min(1.0, g * lift),
                blue: min(1.0, b * lift),
                alpha: 1.0
            )
        )
    }
}
