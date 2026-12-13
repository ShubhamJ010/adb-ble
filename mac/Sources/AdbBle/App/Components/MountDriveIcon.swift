import SwiftUI

/// Drive icon for the compact mount row: the drive's own trapezoid top slab
/// above a frosted wavy band (its bottom slab), with the slot line and LED kept
/// so it reads as storage at 36 pt.
struct MountDriveIcon: View {
    let tint: Color
    let light: Color
    let deep: Color
    let isBusy: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            MountDriveLayers(tint: tint, light: light, deep: deep, isBusy: isBusy)
        }
        .frame(width: 36, height: 36)
        .liquidGlass(
            tint: tint,
            tintOpacity: isBusy ? 0.36 : 0.24,
            in: Circle()
        )
        .overlay {
            Circle()
                .stroke(tint.opacity(isBusy ? 0.72 : 0), lineWidth: 1.5)
                .scaleEffect(isBusy ? 1.28 : 1)
                .opacity(isBusy ? 0 : 0.72)
                .animation(
                    reduceMotion ? nil : (isBusy
                        ? .easeOut(duration: 1.15).repeatForever(autoreverses: false)
                        : .easeOut(duration: 0.2)),
                    value: isBusy
                )
        }
        .shadow(
            color: tint.opacity(isBusy ? 0.52 : 0),
            radius: isBusy ? 9 : 0
        )
        .animation(
            reduceMotion ? nil : (isBusy
                ? .easeInOut(duration: 0.6).repeatForever(autoreverses: true)
                : .easeOut(duration: 0.2)),
            value: isBusy
        )
        .accessibilityHidden(true)
    }
}

/// The three layers of the drive icon, in a 36 pt space. While busy the wave
/// ripples, the slab counter-bobs, and the LED pulses with activity.
private struct MountDriveLayers: View {
    let tint: Color
    let light: Color
    let deep: Color
    let isBusy: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var busyStart: Date?

    var body: some View {
        let animated = isBusy && !reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !animated)) { context in
            let elapsed = animated ? max(0, context.date.timeIntervalSince(busyStart ?? context.date)) : 0
            let phase = CGFloat(elapsed * 4.5)
            let bob = animated ? CGFloat(sin(elapsed * 4.5)) * 1.6 : 0
            let ledGlow = animated ? 0.55 + 0.45 * sin(elapsed * 7.5) : 0
            ZStack {
                // Trapezoid top slab with a subtle top specular rim.
                MountTopSlab()
                    .fill(LinearGradient(colors: [light, tint], startPoint: .top, endPoint: .bottom))
                    .overlay(
                        MountTopSlab()
                            .stroke(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.55), Color.white.opacity(0.08)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.65
                            )
                    )
                    .offset(y: -bob * 0.5)
                // Frosted wavy band + drive marks ride together.
                ZStack {
                    MountWaveBand(phase: phase)
                        .fill(.ultraThinMaterial)
                        .overlay(
                            MountWaveBand(phase: phase)
                                .fill(LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.68),
                                        light.opacity(0.46),
                                        Color.white.opacity(0.32),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ))
                        )
                        .overlay(
                            MountWaveCrest(phase: phase)
                                .stroke(
                                    LinearGradient(
                                        colors: [
                                            Color.white.opacity(0.92),
                                            light.opacity(0.55),
                                            Color.white.opacity(0.85),
                                        ],
                                        startPoint: .leading,
                                        endPoint: .trailing
                                    ),
                                    lineWidth: 0.95
                                )
                        )
                    // Slot line + activity LED, the cues that keep it a drive.
                    Capsule()
                        .fill(deep.opacity(0.85))
                        .frame(width: 8, height: 2)
                        .offset(x: -3.5, y: 7.1)
                    Circle()
                        .fill(animated ? light : deep)
                        .opacity(animated ? ledGlow : 0.92)
                        .shadow(color: animated ? light.opacity(0.85) : .clear, radius: animated ? 3 : 0)
                        .frame(width: 4.2, height: 4.2)
                        .offset(x: 6, y: 7)
                }
                .offset(y: bob)
            }
            .clipShape(Circle())
            .transaction { if animated { $0.animation = nil } }
        }
        .onChange(of: isBusy, initial: true) { _, busy in
            busyStart = busy ? Date() : nil
        }
    }
}

/// Top slab of `MountDriveIcon`: the external drive's trapezoid lid, drawn
/// in the same 36-unit space as `MountWaveBand`.
private struct MountTopSlab: Shape {
    func path(in rect: CGRect) -> Path {
        let unit = rect.width / 36
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * unit, y: rect.minY + y * unit)
        }
        var path = Path()
        path.move(to: point(14.2, 12.6))
        path.addLine(to: point(21.8, 12.6))
        path.addQuadCurve(to: point(23.4, 13.8), control: point(23, 12.6))
        path.addLine(to: point(24.9, 17.7))
        path.addQuadCurve(to: point(24.2, 18.4), control: point(25.4, 18.4))
        path.addLine(to: point(11.8, 18.4))
        path.addQuadCurve(to: point(11.1, 17.7), control: point(10.6, 18.4))
        path.addLine(to: point(12.6, 13.8))
        path.addQuadCurve(to: point(14.2, 12.6), control: point(13, 12.6))
        return path
    }
}

/// Top wave curve shared by `MountWaveBand` and `MountWaveCrest`.
private func mountWaveCrestPath(in rect: CGRect, phase: CGFloat) -> Path {
    let unit = rect.width / 36
    let dy1 = sin(phase) * 1.25
    let dy2 = sin(phase * 1.3) * 1.1
    func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: rect.minX + x * unit, y: rect.minY + y * unit)
    }
    var path = Path()
    path.move(to: point(-2, 21.5 + dy1))
    path.addCurve(
        to: point(18, 21.8 - dy1 * 0.6),
        control1: point(6, 18.5 + dy2),
        control2: point(11, 23.5 - dy2)
    )
    path.addCurve(
        to: point(38, 21.0 + dy1),
        control1: point(25, 20.1 + dy2),
        control2: point(30, 18.2 - dy2)
    )
    return path
}

/// Specular top rim of the frosted wave band.
private struct MountWaveCrest: Shape {
    var phase: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        mountWaveCrestPath(in: rect, phase: phase)
    }
}

/// Bottom slab of `MountDriveIcon`: a band whose top edge waves like the
/// reference icons, drawn in a 36-unit space scaled to the offered rect.
private struct MountWaveBand: Shape {
    var phase: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        let unit = rect.width / 36
        var path = mountWaveCrestPath(in: rect, phase: phase)
        path.addLine(to: CGPoint(x: rect.minX + 38 * unit, y: rect.minY + 38 * unit))
        path.addLine(to: CGPoint(x: rect.minX - 2 * unit, y: rect.minY + 38 * unit))
        path.closeSubpath()
        return path
    }
}
