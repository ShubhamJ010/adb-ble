import Compression
import Foundation

final class ResourceTable {
    var globalStrings: [String] = []
    var values: [UInt32: [(value: AttrValue, density: UInt16)]] = [:]
    let bytes: Bytes

    init(_ data: Data) {
        bytes = Bytes(data)
        guard bytes.count >= 12, bytes.u16(0) == ChunkType.table else { return }
        var offset = Int(bytes.u16(2))
        let end = min(bytes.count, Int(bytes.u32(4)))
        var sawGlobalPool = false
        while offset + 8 <= end {
            let type = bytes.u16(offset)
            let headerSize = Int(bytes.u16(offset + 2))
            let size = Int(bytes.u32(offset + 4))
            guard size >= 8, offset + size <= end else { break }
            if type == ChunkType.stringPool {
                if !sawGlobalPool {
                    globalStrings = parseStringPool(bytes, at: offset)
                    sawGlobalPool = true
                }
            } else if type == ChunkType.tablePackage {
                readPackage(at: offset, headerSize: headerSize, size: size)
            }
            offset += size
        }
    }

    func readPackage(at packageOffset: Int, headerSize: Int, size: Int) {
        let packageId = bytes.u32(packageOffset + 8)
        var offset = packageOffset + headerSize
        let end = packageOffset + size
        while offset + 8 <= end {
            let type = bytes.u16(offset)
            let size = Int(bytes.u32(offset + 4))
            guard size >= 8, offset + size <= end else { break }
            if type == ChunkType.tableType {
                readType(at: offset, packageId: packageId)
            }
            offset += size
        }
    }

    func readType(at chunk: Int, packageId: UInt32) {
        let headerSize = Int(bytes.u16(chunk + 2))
        let typeId = UInt32(bytes.u8(chunk + 8))
        let flags = bytes.u8(chunk + 9)
        let entryCount = Int(bytes.u32(chunk + 12))
        let entriesStart = Int(bytes.u32(chunk + 16))
        let configSize = Int(bytes.u32(chunk + 20))
        guard entryCount >= 0, entryCount < 200_000, typeId > 0 else { return }

        let density: UInt16 = configSize >= 16 ? bytes.u16(chunk + 20 + 14) : 0

        let offsetsBase = chunk + headerSize
        let entriesBase = chunk + entriesStart
        let sparse = flags & 0x01 != 0
        let offset16 = flags & 0x02 != 0

        func store(entryIndex: Int, entryOffset: Int) {
            guard entryOffset != 0xFFFF_FFFF, entryOffset >= 0 else { return }
            let entry = entriesBase + entryOffset
            guard entry + 8 <= bytes.count else { return }
            let entrySize = Int(bytes.u16(entry))
            let entryFlags = bytes.u16(entry + 2)
            guard entryFlags & 0x0001 == 0 else { return }
            let valueOffset = entry + entrySize
            guard valueOffset + 8 <= bytes.count else { return }
            let dataType = bytes.u8(valueOffset + 3)
            let data = bytes.u32(valueOffset + 4)
            var value = AttrValue()
            if dataType == ResType.string.rawValue, Int(data) < globalStrings.count {
                value.string = globalStrings[Int(data)]
            } else if dataType == ResType.reference.rawValue {
                value.ref = data
            } else if dataType == ResType.integer.rawValue || dataType == ResType.hex.rawValue {
                value.int = Int64(Int32(bitPattern: data))
            } else if dataType >= ResType.colorArgb8.rawValue, dataType <= ResType.colorRgba8.rawValue {
                value.int = Int64(Int32(bitPattern: data))
            }
            let resourceId = packageId << 24 | typeId << 16 | UInt32(entryIndex)
            values[resourceId, default: []].append((value, density))
        }

        if sparse {
            for index in 0..<entryCount {
                let pair = offsetsBase + index * 4
                guard pair + 4 <= bytes.count else { break }
                let entryIndex = Int(bytes.u16(pair))
                let entryOffset = Int(bytes.u16(pair + 2)) * 4
                store(entryIndex: entryIndex, entryOffset: entryOffset)
            }
        } else if offset16 {
            for index in 0..<entryCount {
                let slot = offsetsBase + index * 2
                guard slot + 2 <= bytes.count else { break }
                store(entryIndex: index, entryOffset: Int(bytes.u16(slot)) * 4)
            }
        } else {
            for index in 0..<entryCount {
                let slot = offsetsBase + index * 4
                guard slot + 4 <= bytes.count else { break }
                let offset = bytes.u32(slot)
                store(entryIndex: index, entryOffset: offset == 0xFFFF_FFFF ? -1 : Int(offset))
            }
        }
    }


    /// Packed ARGB colour for a colour resource, if this id holds one.
    /// Follows `@color/a` -> `@color/b` reference chains, then falls back to
    /// framework `@android:color/*` constants (package 0x01, type 0x06),
    /// which are never inside an APK's own `resources.arsc` — e.g. Material
    /// You `system_*` colours, whose absence used to render a blank icon.
    func color(for id: UInt32, depth: Int = 0) -> UInt32? {
        if depth < 6, let candidates = values[id] {
            for candidate in candidates {
                if let value = candidate.value.int { return UInt32(truncatingIfNeeded: value) }
            }
            for candidate in candidates {
                if let ref = candidate.value.ref, ref != id, let chained = color(for: ref, depth: depth + 1) {
                    return chained
                }
            }
        }
        return Self.frameworkColor(id)
    }

    static func frameworkColor(_ id: UInt32) -> UInt32? {
        guard id >> 16 == 0x0106 else { return nil }
        return FrameworkColors.argbByEntry[id & 0xFFFF]
    }

    /// Plain text value, preferring the default configuration.
    func displayString(for id: UInt32, depth: Int = 0) -> String? {
        guard depth < 6, let candidates = values[id] else { return nil }
        let strings = candidates.compactMap { $0.value.string }
        if let first = strings.first { return first }
        if let ref = candidates.compactMap({ $0.value.ref }).first {
            return displayString(for: ref, depth: depth + 1)
        }
        return nil
    }

    /// Score for picking among variants of one resource. XML (vector or
    /// adaptive, density-independent) always beats a bitmap, which can only
    /// be downscaled; a bitmap's explicit density beats `nodpi` (`0xFFFF`),
    /// which is density-free rather than the densest bucket.
    static func imageScore(path: String, density: UInt16) -> Int? {
        let lower = path.lowercased()
        let isBitmap = lower.hasSuffix(".png") || lower.hasSuffix(".webp") || lower.hasSuffix(".jpg")
        let isXML = lower.hasSuffix(".xml")
        guard isBitmap || isXML else { return nil }
        let bucket: Int = switch density {
        case 0xFFFE: 640 // anydpi
        case 0xFFFF: 160 // nodpi
        case 0: 160 // default bucket (mdpi)
        default: Int(density)
        }
        return (isXML ? 10_000 : 0) + bucket
    }

    /// Best drawable path (`res/...png|webp|jpg|xml`) for this resource.
    func imagePath(for id: UInt32) -> String? {
        guard let candidates = values[id] else { return nil }
        var best: (path: String, score: Int)?
        for candidate in candidates {
            guard let path = candidate.value.string,
                  let score = Self.imageScore(path: path, density: candidate.density)
            else { continue }
            if best == nil || score > best!.score {
                best = (path, score)
            }
        }
        return best?.path
    }
}
