import AppKit
import Foundation

extension IconCache {
    struct ManifestEntry: Codable {
        let pkg: String
        let label: String
        let versionCode: Int64
        let fetchedAt: Date
    }

    struct MarbleIconData {
        let image: NSImage
        let mainColor: NSColor
        let strippedBackground: Bool
    }

    func loadManifest() {
        guard let data = try? Data(contentsOf: manifestURL),
              let decoded = try? JSONDecoder().decode([String: ManifestEntry].self, from: data)
        else { return }
        manifest = decoded
    }

    func saveManifest() {
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }

    static func hexKey(_ hash: UInt16) -> String {
        String(format: "%04x", hash)
    }

    /// Returns cached icon file URL if present and matching `expectedVersion` (when > 0).
    func cachedIconURL(for hash: UInt16, expectedVersion: Int64 = 0) -> URL? {
        queue.sync {
            let key = Self.hexKey(hash)
            let fileURL = appIconsDir.appendingPathComponent("\(key).png")
            guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
            if expectedVersion > 0, let entry = manifest[key], entry.versionCode != expectedVersion {
                return nil
            }
            return fileURL
        }
    }

    /// Returns cached `NSImage` for UI rows.
    func cachedAppIconImage(for hash: UInt16) -> NSImage? {
        queue.sync {
            let key = Self.hexKey(hash)
            if let img = nsImageCache[key] { return img }
            let url = appIconsDir.appendingPathComponent("\(key).png")
            guard let img = NSImage(contentsOf: url) else { return nil }
            nsImageCache[key] = img
            return img
        }
    }

    /// Returns the extracted primary chromatic color for an app icon, if cached.
    func cachedAppPrimaryColor(for hash: UInt16) -> NSColor? {
        cachedMarbleAppIcon(for: hash)?.mainColor
    }

    /// Returns a processed icon with any outer white background removed and its
    /// dominant chromatic color extracted for marble badge rendering.
    func cachedMarbleAppIcon(for hash: UInt16) -> MarbleIconData? {
        queue.sync {
            let key = Self.hexKey(hash)
            if let cached = marbleIconCache[key] { return cached }
            let source: NSImage
            if let img = nsImageCache[key] {
                source = img
            } else {
                let url = appIconsDir.appendingPathComponent("\(key).png")
                guard let img = NSImage(contentsOf: url) else { return nil }
                nsImageCache[key] = img
                source = img
            }
            let processed = Self.buildMarbleIconData(from: source)
            marbleIconCache[key] = processed
            return processed
        }
    }

    static func buildMarbleIconData(from image: NSImage) -> MarbleIconData {
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return MarbleIconData(image: image, mainColor: .systemBlue, strippedBackground: false)
        }
        let width = min(max(cgImage.width, 1), 96)
        let height = min(max(cgImage.height, 1), 96)
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)

        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return MarbleIconData(image: image, mainColor: .systemBlue, strippedBackground: false)
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        let mainColor = dominantChromaticColor(pixels: pixels, count: width * height)
        let stripped = stripOuterWhiteBackground(pixels: &pixels, width: width, height: height)

        guard stripped, let outCG = ctx.makeImage() else {
            return MarbleIconData(image: image, mainColor: mainColor, strippedBackground: false)
        }
        let outImage = NSImage(cgImage: outCG, size: NSSize(width: width, height: height))
        return MarbleIconData(image: outImage, mainColor: mainColor, strippedBackground: true)
    }

    static func dominantChromaticColor(pixels: [UInt8], count: Int) -> NSColor {
        let bucketCount = 24
        var weights = [Double](repeating: 0, count: bucketCount)
        var sumR = [Double](repeating: 0, count: bucketCount)
        var sumG = [Double](repeating: 0, count: bucketCount)
        var sumB = [Double](repeating: 0, count: bucketCount)

        for i in 0..<count {
            let base = i * 4
            let a = Double(pixels[base + 3]) / 255.0
            guard a > 0.5 else { continue }
            // Un-premultiply
            let r = min(1.0, Double(pixels[base]) / 255.0 / a)
            let g = min(1.0, Double(pixels[base + 1]) / 255.0 / a)
            let b = min(1.0, Double(pixels[base + 2]) / 255.0 / a)

            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            guard maxC > 0.15, delta > 0.14 else { continue }
            let sat = delta / maxC
            guard sat > 0.2 else { continue }

            var hue: Double
            if maxC == r {
                hue = ((g - b) / delta).truncatingRemainder(dividingBy: 6)
            } else if maxC == g {
                hue = (b - r) / delta + 2
            } else {
                hue = (r - g) / delta + 4
            }
            if hue < 0 { hue += 6 }
            let bucket = min(bucketCount - 1, Int((hue / 6.0) * Double(bucketCount)))
            let weight = sat * sat * a
            weights[bucket] += weight
            sumR[bucket] += r * weight
            sumG[bucket] += g * weight
            sumB[bucket] += b * weight
        }

        var best = -1
        var bestWeight = 0.0
        for b in 0..<bucketCount where weights[b] > bestWeight {
            bestWeight = weights[b]
            best = b
        }
        guard best >= 0, bestWeight > 0 else {
            return .controlAccentColor
        }
        return NSColor(
            srgbRed: sumR[best] / bestWeight,
            green: sumG[best] / bestWeight,
            blue: sumB[best] / bestWeight,
            alpha: 1.0
        )
    }

    /// Flood-fills from the perimeter through transparent and near-white pixels,
    /// turning exterior white backgrounds transparent while preserving interior whites.
    private static func traversablePixel(_ idx: Int, pixels: [UInt8]) -> (ok: Bool, isWhite: Bool) {
        let base = idx * 4
        let a = pixels[base + 3]
        if a < 32 { return (true, false) }
        let af = Double(a) / 255.0
        let r = min(255.0, Double(pixels[base]) / af)
        let g = min(255.0, Double(pixels[base + 1]) / af)
        let b = min(255.0, Double(pixels[base + 2]) / af)
        let minC = min(r, min(g, b))
        let maxC = max(r, max(g, b))
        let isWhite = minC > 212 && (maxC - minC) < 36
        return (isWhite, isWhite)
    }

    static func stripOuterWhiteBackground(pixels: inout [UInt8], width: Int, height: Int) -> Bool {
        let total = width * height
        var visited = [Bool](repeating: false, count: total)
        var clearedWhite = [Bool](repeating: false, count: total)
        var queue = [Int]()
        queue.reserveCapacity(total / 2)

        func enqueue(_ x: Int, _ y: Int) {
            let idx = y * width + x
            guard !visited[idx] else { return }
            let check = traversablePixel(idx, pixels: pixels)
            guard check.ok else { return }
            visited[idx] = true
            if check.isWhite { clearedWhite[idx] = true }
            queue.append(idx)
        }

        for x in 0..<width {
            enqueue(x, 0)
            enqueue(x, height - 1)
        }
        for y in 0..<height {
            enqueue(0, y)
            enqueue(width - 1, y)
        }

        var head = 0
        while head < queue.count {
            let idx = queue[head]
            head += 1
            let x = idx % width
            let y = idx / width
            if x > 0 { enqueue(x - 1, y) }
            if x + 1 < width { enqueue(x + 1, y) }
            if y > 0 { enqueue(x, y - 1) }
            if y + 1 < height { enqueue(x, y + 1) }
        }

        var whiteCount = 0
        for idx in 0..<total where clearedWhite[idx] {
            whiteCount += 1
            let base = idx * 4
            pixels[base] = 0
            pixels[base + 1] = 0
            pixels[base + 2] = 0
            pixels[base + 3] = 0
        }

        // Only consider it a white-background icon if a meaningful region was cleared
        guard whiteCount > total / 16 else { return false }

        // Softly feather 1px anti-aliased fringe adjacent to cleared white pixels
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let idx = y * width + x
                guard !visited[idx] else { continue }
                let touchesCleared =
                    clearedWhite[idx - 1] || clearedWhite[idx + 1] ||
                    clearedWhite[idx - width] || clearedWhite[idx + width]
                guard touchesCleared else { continue }
                let base = idx * 4
                let a = Double(pixels[base + 3])
                guard a > 0 else { continue }
                let af = a / 255.0
                let r = min(255.0, Double(pixels[base]) / af)
                let g = min(255.0, Double(pixels[base + 1]) / af)
                let b = min(255.0, Double(pixels[base + 2]) / af)
                let minC = min(r, min(g, b))
                let maxC = max(r, max(g, b))
                if minC > 180 && (maxC - minC) < 48 {
                    let scale = max(0.2, 1.0 - (minC - 180.0) / 75.0)
                    pixels[base] = UInt8(Double(pixels[base]) * scale)
                    pixels[base + 1] = UInt8(Double(pixels[base + 1]) * scale)
                    pixels[base + 2] = UInt8(Double(pixels[base + 2]) * scale)
                    pixels[base + 3] = UInt8(Double(pixels[base + 3]) * scale)
                }
            }
        }
        return true
    }

    func cachedContactPhotoURL(for hash: String) -> URL? {
        queue.sync {
            let url = contactPhotosDir.appendingPathComponent("\(hash).png")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    func cachedContactImage(for hash: String) -> NSImage? {
        if let cached = imageMemoryCache.object(forKey: "c:\(hash)" as NSString) {
            return cached
        }
        guard let url = cachedContactPhotoURL(for: hash), let image = NSImage(contentsOf: url) else {
            return nil
        }
        imageMemoryCache.setObject(image, forKey: "c:\(hash)" as NSString)
        return image
    }

    func cachedNotifImage(for key: String) -> NSImage? {
        if let cached = imageMemoryCache.object(forKey: "n:\(key)" as NSString) {
            return cached
        }
        guard let url = cachedNotifImageURL(for: key), let image = NSImage(contentsOf: url) else {
            return nil
        }
        imageMemoryCache.setObject(image, forKey: "n:\(key)" as NSString)
        return image
    }

    func cachedNotifImageURL(for key: String) -> URL? {
        queue.sync {
            let url = notifImagesDir.appendingPathComponent("\(key).png")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    func cachedAlbumArtURL(for hash: String) -> URL? {
        queue.sync {
            let url = albumArtDir.appendingPathComponent("\(hash).jpg")
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    func cachedAlbumArtImage(for hash: String) -> NSImage? {
        if let cached = imageMemoryCache.object(forKey: "a:\(hash)" as NSString) {
            return cached
        }
        return queue.sync {
            let url = albumArtDir.appendingPathComponent("\(hash).jpg")
            guard let img = NSImage(contentsOf: url) else { return nil }
            imageMemoryCache.setObject(img, forKey: "a:\(hash)" as NSString)
            return img
        }
    }

    /// Fetches missing/stale icons for the top-5 list in a single `/app/icons` sprite bundle.
}
