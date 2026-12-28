import AppKit
import CoreVideo
import Darwin
import Foundation

extension MirrorSession {
    static func hasVisibleContent(_ buffer: CVPixelBuffer, dense: Bool) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let width: Int
        let height: Int
        let isContent: (Int, Int) -> Bool
        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return true }
            width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            // Black is Y=16 (video range) / 0 (full range); the margin
            // absorbs encoder ringing around flat black.
            let threshold: UInt8 = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ? 24 : 10
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            isContent = { x, y in ptr[y * stride + x] > threshold }
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return true }
            width = CVPixelBufferGetWidth(buffer)
            height = CVPixelBufferGetHeight(buffer)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            isContent = { x, y in
                let offset = y * stride + x * 4
                return ptr[offset] > 16 || ptr[offset + 1] > 16 || ptr[offset + 2] > 16
            }
        default:
            // Unknown format: never claim black (matches the old guard).
            return true
        }
        guard width >= 8, height >= 8 else { return true }
        for rowFraction in [0.08, 0.15, 0.30, 0.50, 0.70, 0.85, 0.93] {
            let y = min(height - 1, Int(rowFraction * Double(height)))
            for colFraction in [0.12, 0.35, 0.50, 0.65, 0.88] {
                let x = min(width - 1, Int(colFraction * Double(width)))
                if isContent(x, y) { return true }
            }
        }
        if !dense { return false }
        // Exclude status bar (top ~6%) and gesture bar (bottom ~4%):
        // system bars stay rendered over FLAG_SECURE black, so scanning
        // them would mask every secure/PIN screen.
        var y = max(3, height / 16)
        let yMax = height * 24 / 25
        while y < yMax {
            var x = 3
            while x < width {
                if isContent(x, y) { return true }
                x += 6
            }
            y += 6
        }
        return false
    }

    /// Drag (click, hold, move, release): one finger stays down for the
    /// whole gesture, so Android sees a swipe/drag, not a series of taps.
    func handleDragBegan(atUnitPoint point: CGPoint) {
        guard phase == .live, let engine else { return }
        engine.sendTouch(.down, atUnitPoint: point)
    }

    func handleDragMoved(atUnitPoint point: CGPoint) {
        guard phase == .live, let engine else { return }
        engine.sendTouch(.move, atUnitPoint: point)
    }

    func handleDragEnded(atUnitPoint point: CGPoint) {
        guard phase == .live, let engine else { return }
        engine.sendTouch(.up, atUnitPoint: point)
    }

    /// Android long-press (two-finger hold on the trackpad): one finger
    /// down, held past Android's ~500ms long-press timeout, then up. No
    /// move events, so the target must stay still — same result as holding
    /// a finger on the phone (context menus, "hold to edit", drag pickup).
    func handleLongPress(atUnitPoint point: CGPoint) {
        guard phase == .live, let engine else { return }
        engine.sendTouch(.down, atUnitPoint: point)
        Task { [weak engine] in
            try? await Task.sleep(for: .milliseconds(650))
            engine?.sendTouch(.up, atUnitPoint: point)
        }
    }

    func refreshDeviceSize() async {
        guard let serial = serial(),
              let output = try? await adb.shell(["wm", "size"], serial: serial)
        else { return }
        var physical: (width: Int, height: Int)?
        var override: (width: Int, height: Int)?
        for line in output.components(separatedBy: .newlines) {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let label = line[..<colon]
            let size = line[line.index(after: colon)...]
                .split(separator: "x")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard size.count == 2 else { continue }
            if label.contains("Override") {
                override = (size[0], size[1])
            } else if label.contains("Physical") {
                physical = (size[0], size[1])
            }
        }
        deviceSize = override ?? physical
    }

    func updateTopEdgeColor(for buffer: CVPixelBuffer) {
        guard singleAppPackage != nil else { return }
        guard topEdgeColor == nil || topEdgeColorGate.admits() else { return }
        guard let sampled = Self.sampleTopEdgeColor(buffer) else { return }
        if let current = topEdgeColor, !current.differsSignificantly(from: sampled) {
            return
        }
        topEdgeColor = sampled
    }

    /// Samples a row near the very top edge of the decoded frame (12 points across
    /// the middle 84% of width) so the synthetic single-app status bar bleeds the
    /// app's own top-bar background color.
    static func sampleTopEdgeColor(_ buffer: CVPixelBuffer) -> MirrorTopEdgeColor? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let sampleCount = 12
        var rSum = 0.0
        var gSum = 0.0
        var bSum = 0.0

        switch format {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let uvBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            let uvWidth = CVPixelBufferGetWidthOfPlane(buffer, 1)
            let uvHeight = CVPixelBufferGetHeightOfPlane(buffer, 1)
            guard width >= 16, height >= 8, uvWidth >= 8, uvHeight >= 4 else { return nil }
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let yRow = min(3, height - 1)
            let uvRow = min(yRow / 2, uvHeight - 1)

            for idx in 0..<sampleCount {
                let frac = 0.08 + 0.84 * (Double(idx) / Double(sampleCount - 1))
                let x = min(width - 1, Int(frac * Double(width)))
                let uvX = min(uvWidth - 1, x / 2)
                let yRaw = Double(yPtr[yRow * yStride + x])
                let uvOffset = uvRow * uvStride + uvX * 2
                let cbRaw = Double(uvPtr[uvOffset])
                let crRaw = Double(uvPtr[uvOffset + 1])

                let yVal = fullRange ? yRaw / 255.0 : max(0, (yRaw - 16.0) / 219.0)
                let cbVal = (cbRaw - 128.0) / (fullRange ? 255.0 : 224.0)
                let crVal = (crRaw - 128.0) / (fullRange ? 255.0 : 224.0)

                rSum += min(max(yVal + 1.5748 * crVal, 0), 1)
                gSum += min(max(yVal - 0.1873 * cbVal - 0.4681 * crVal, 0), 1)
                bSum += min(max(yVal + 1.8556 * cbVal, 0), 1)
            }
        case kCVPixelFormatType_32BGRA:
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
            let width = CVPixelBufferGetWidth(buffer)
            let height = CVPixelBufferGetHeight(buffer)
            guard width >= 16, height >= 8 else { return nil }
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            let row = min(3, height - 1)

            for idx in 0..<sampleCount {
                let frac = 0.08 + 0.84 * (Double(idx) / Double(sampleCount - 1))
                let x = min(width - 1, Int(frac * Double(width)))
                let offset = row * stride + x * 4
                bSum += Double(ptr[offset]) / 255.0
                gSum += Double(ptr[offset + 1]) / 255.0
                rSum += Double(ptr[offset + 2]) / 255.0
            }
        default:
            return nil
        }

        let count = Double(sampleCount)
        return MirrorTopEdgeColor(red: rSum / count, green: gSum / count, blue: bSum / count)
    }
}
