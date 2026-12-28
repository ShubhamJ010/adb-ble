import Compression
import Foundation

final class AndroidManifest {
    enum Attr {
        static let name: UInt32 = 0x0101_0003
        static let label: UInt32 = 0x0101_0001
        static let icon: UInt32 = 0x0101_0002
        static let minSdkVersion: UInt32 = 0x0101_020C
        static let targetSdkVersion: UInt32 = 0x0101_0270
        static let versionCode: UInt32 = 0x0101_021B
        static let versionName: UInt32 = 0x0101_021C
        static let requiredSplitTypes: UInt32 = 0x0101_064E
        static let drawable: UInt32 = 0x0101_0199
    }

    var packageName: String?
    var versionName: String?
    var versionCode: Int64?
    var minSdk: Int?
    var targetSdk: Int?
    var label: AttrValue?
    var icon: AttrValue?
    var requiredSplitTypes: String?
    var permissions: [String] = []

    init(data: Data) {
        let bytes = Bytes(data)
        guard bytes.count >= 8, bytes.u16(0) == 0x0003 else { return }
        var pool: [String] = []
        var resourceMap: [UInt32] = []
        var offset = Int(bytes.u16(2))
        let end = min(bytes.count, Int(bytes.u32(4)))

        while offset + 8 <= end {
            let type = bytes.u16(offset)
            let headerSize = Int(bytes.u16(offset + 2))
            let size = Int(bytes.u32(offset + 4))
            guard size >= 8, offset + size <= end else { break }
            switch type {
            case ChunkType.stringPool:
                pool = parseStringPool(bytes, at: offset)
            case ChunkType.resourceMap:
                resourceMap = Self.resourceIds(bytes, at: offset, headerSize: headerSize, size: size)
            case ChunkType.xmlStartElement:
                readElement(bytes, at: offset, pool: pool, resourceMap: resourceMap)
            default:
                break
            }
            offset += size
        }
    }

    /// Resource-map chunk. Some shrinkers drop the `count` field, so fall back
    /// to the chunk size when the stored count cannot fit.
    static func resourceIds(_ bytes: Bytes, at offset: Int, headerSize: Int, size: Int) -> [UInt32] {
        guard size > headerSize, headerSize >= 8 else { return [] }
        let capacity = (size - headerSize) / 4
        let raw = Int(bytes.u32(offset + 8))
        let count: Int
        let base: Int
        if raw <= capacity {
            count = min(raw, capacity)
            base = offset + headerSize + 4
        } else {
            count = capacity
            base = offset + headerSize
        }
        guard count > 0, count < 100_000 else { return [] }
        return (0..<count).map { bytes.u32(base + $0 * 4) }
    }

    func readElement(_ bytes: Bytes, at offset: Int, pool: [String], resourceMap: [UInt32]) {
        let nameIndex = Int(bytes.u32(offset + 20))
        guard nameIndex < pool.count else { return }
        let element = pool[nameIndex]
        // `attributeStart` counts from the attrExt after the 16-byte node header.
        let attributeStart = 16 + Int(bytes.u16(offset + 24))
        let attributeSize = Int(bytes.u16(offset + 26))
        let attributeCount = Int(bytes.u16(offset + 28))
        guard attributeCount >= 0, attributeCount < 256, attributeSize >= 20 else { return }

        var attributes: [UInt32: AttrValue] = [:]
        var unqualified: [String: AttrValue] = [:]
        for index in 0..<attributeCount {
            let base = offset + attributeStart + index * attributeSize
            let nameIdx = Int(bytes.u32(base + 4))
            guard nameIdx < pool.count else { continue }
            let name = pool[nameIdx]
            let value = readValue(bytes, at: base, pool: pool)
            if nameIdx < resourceMap.count, resourceMap[nameIdx] != 0 {
                attributes[resourceMap[nameIdx]] = value
            } else {
                unqualified[name] = value
            }
        }

        switch element {
        case "manifest":
            packageName = unqualified["package"]?.string
            versionCode = attributes[Attr.versionCode]?.int
            versionName = attributes[Attr.versionName]?.string
            requiredSplitTypes = attributes[Attr.requiredSplitTypes]?.string
        case "uses-sdk":
            minSdk = sdk(attributes[Attr.minSdkVersion])
            targetSdk = sdk(attributes[Attr.targetSdkVersion])
        case "application":
            label = attributes[Attr.label]
            icon = attributes[Attr.icon]
        case "uses-permission", "uses-permission-sdk-23":
            if let permission = attributes[Attr.name]?.string {
                permissions.append(permission)
            }
        default:
            break
        }
    }

    func sdk(_ value: AttrValue?) -> Int? {
        guard let value else { return nil }
        if let int = value.int { return Int(int) }
        if let string = value.string, let int = Int(string) { return int }
        return nil
    }

    func readValue(_ bytes: Bytes, at base: Int, pool: [String]) -> AttrValue {
        let rawIndex = bytes.u32(base + 8)
        let dataType = bytes.u8(base + 15)
        let data = bytes.u32(base + 16)
        var value = AttrValue()
        if dataType == ResType.string.rawValue, Int(data) < pool.count {
            value.string = pool[Int(data)]
        } else if dataType == ResType.reference.rawValue {
            value.ref = data
        } else if dataType == ResType.integer.rawValue || dataType == ResType.hex.rawValue {
            value.int = Int64(Int32(bitPattern: data))
        } else if dataType >= ResType.colorArgb8.rawValue, dataType <= ResType.colorRgba8.rawValue {
            value.int = Int64(Int32(bitPattern: data))
        } else if dataType == ResType.boolean.rawValue {
            value.int = data == 0 ? 0 : 1
        }
        if value.string == nil, rawIndex != 0xFFFF_FFFF, Int(rawIndex) < pool.count {
            value.string = pool[Int(rawIndex)]
        }
        return value
    }
}
