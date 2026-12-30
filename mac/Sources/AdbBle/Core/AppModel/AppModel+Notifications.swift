import AppKit
import Foundation
import SwiftUI

extension AppModel {
    // MARK: - Phone Notification Forwarding Commands

    #if DEBUG
    /// Settings preview stub (debug builds only): drives the exact
    /// `activeCall` seam a real BLE call uses, so the pill/Live Activity,
    /// morph, and Accept/Decline all run for real — locally only.
    func simulateCall(state: String) {
        Self.writeStubCallArt() // before activeCall: sync reads artExists synchronously
        notifications.isStubCall = true
        notifications.activeCall = PhoneCallState(
            state: state,
            name: "Alex Carter",
            number: "+1 (415) 555-0132",
            contactHash: "stub-avatar",
            notifKey: "stub-call"
        )
    }

    /// Procedural caller art for the stub: random gradient + soft circles +
    /// initials, written where the widget extension reads call photos.
    /// shortcut: pre-27.3 (no Live Activity) skips art; pill shows initials.
    static func writeStubCallArt() {
        guard #available(macOS 27.3, *),
              let fileName = LiveActivityArt.fileName(hash: "stub-avatar")
        else { return }
        let size = 96 // docs: image asset ≤ smallest presentation (compact ~37pt@3x)
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return }
        bitmap.size = NSSize(width: size, height: size)
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context

        // Curated palette: fully random hues land in muddy olive/grey often.
        let palette: [(CGFloat, CGFloat)] = [
            (0.58, 0.50), (0.35, 0.55), (0.78, 0.45), (0.03, 0.60), (0.48, 0.50), (0.88, 0.45),
        ]
        let (hue, saturation) = palette.randomElement() ?? palette[0]
        let gradient = NSGradient(colors: [
            NSColor(calibratedHue: hue, saturation: saturation, brightness: 0.62, alpha: 1),
            NSColor(calibratedHue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: saturation, brightness: 0.36, alpha: 1),
        ])
        gradient?.draw(in: NSRect(x: 0, y: 0, width: size, height: size), angle: 45)
        NSColor.white.withAlphaComponent(0.14).setFill()
        for _ in 0..<5 {
            NSBezierPath(ovalIn: NSRect(
                x: .random(in: -40...CGFloat(size)),
                y: .random(in: -40...CGFloat(size)),
                width: .random(in: 50...130), height: .random(in: 50...130))).fill()
        }
        let initials = "AC" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 38, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let textSize = initials.size(withAttributes: attrs)
        initials.draw(at: NSPoint(x: (CGFloat(size) - textSize.width) / 2, y: (CGFloat(size) - textSize.height) / 2), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()

        guard let png = bitmap.representation(using: .png, properties: [:]) else { return }
        let directory = LiveActivityArt.widgetContainerData()
            .appendingPathComponent("Library/Application Support/\(LiveActivityArt.directoryName)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? png.write(to: directory.appendingPathComponent(fileName), options: .atomic)
    }

    func endStubCall() {
        guard notifications.isStubCall else { return }
        notifications.isStubCall = false
        notifications.activeCall = nil
    }
    #endif

}
