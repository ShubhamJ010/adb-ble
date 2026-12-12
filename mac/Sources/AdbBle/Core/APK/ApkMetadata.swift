import Compression
import Foundation

/// What the Finder Quick Look card and the APK icon action need to know about
/// an `.apk` file: package identity, SDK levels, the app's own icon, and the
/// build layout. Everything is read straight out of the zip, so the preview
/// works on an offline Mac with no Android SDK and no `aapt`/`apksigner`.
enum ApkError: LocalizedError {
    case notAZip
    case manifestMissing
    case unreadableEntry(String)

    var errorDescription: String? {
        switch self {
        case .notAZip:
            return "This file is not a readable APK archive."
        case .manifestMissing:
            return "This APK has no AndroidManifest.xml."
        case .unreadableEntry(let name):
            return "This APK's \(name) is not readable."
        }
    }
}

struct ApkMetadata {
    let packageName: String
    let versionName: String?
    let versionCode: Int64?
    let minSdk: Int?
    let targetSdk: Int?
    let label: String?
    let permissions: [String]
    let architectures: [String]
    let dexCount: Int
    let signingSchemes: [String]
    /// The app's icon: one bitmap, or an adaptive icon's two layers.
    let icon: ApkIcon
    let fileSize: Int64
    let modified: Date?
    /// `android:requiredSplitTypes` (e.g. `base__abi,base__density` on a
    /// Play base APK). Non-empty with no native libs means the config
    /// splits are missing and `adb install` will refuse the file.
    let requiredSplitTypes: String?

    var displayName: String {
        if let label, !label.isEmpty { return label }
        return packageName
    }

    static func read(url: URL) throws -> ApkMetadata {
        let zip = try ZipArchive(url: url)
        guard let manifestBytes = zip.data(for: "AndroidManifest.xml") else {
            throw ApkError.manifestMissing
        }
        let manifest = AndroidManifest(data: manifestBytes)
        let table = zip.data(for: "resources.arsc").flatMap(ResourceTable.init)

        let label = resolveText(manifest.label, table: table)
        let icon = readIcon(manifest.icon, table: table, zip: zip)
        let names = zip.names

        var architectures: [String] = []
        for name in names where name.hasPrefix("lib/") && name.hasSuffix(".so") {
            let parts = name.split(separator: "/")
            guard parts.count >= 3 else { continue }
            let abi = String(parts[1])
            if !architectures.contains(abi) { architectures.append(abi) }
        }
        let abiOrder = ["arm64-v8a", "armeabi-v7a", "armeabi", "x86_64", "x86", "mips", "riscv64"]
        architectures.sort {
            (abiOrder.firstIndex(of: $0) ?? abiOrder.count) < (abiOrder.firstIndex(of: $1) ?? abiOrder.count)
        }

        let dexCount = names.filter { name in
            guard name.hasSuffix(".dex") else { return false }
            let base = name.split(separator: "/").last.map(String.init) ?? ""
            return base == "classes.dex" || base.hasPrefix("classes")
        }.count

        var schemes: [String] = []
        if names.contains(where: { name in
            name.hasPrefix("META-INF/")
                && (name.hasSuffix(".RSA") || name.hasSuffix(".DSA") || name.hasSuffix(".EC"))
        }) {
            schemes.append("v1")
        }
        if zip.hasSigningBlock { schemes.append("v2+") }

        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return ApkMetadata(
            packageName: manifest.packageName ?? "",
            versionName: manifest.versionName,
            versionCode: manifest.versionCode,
            minSdk: manifest.minSdk,
            targetSdk: manifest.targetSdk,
            label: label,
            permissions: manifest.permissions,
            architectures: architectures,
            dexCount: dexCount,
            signingSchemes: schemes,
            icon: icon,
            fileSize: Int64(values?.fileSize ?? 0),
            modified: values?.contentModificationDate,
            requiredSplitTypes: manifest.requiredSplitTypes
        )
    }

    // MARK: - Resource resolution

    private static func resolveText(_ value: AttrValue?, table: ResourceTable?) -> String? {
        guard let value else { return nil }
        if let string = value.string, !string.isEmpty { return string }
        if let ref = value.ref, let string = table?.displayString(for: ref) { return string }
        return nil
    }

    /// Decoded icon for an `android:icon` value. A legacy icon is one bitmap; an
    /// adaptive icon keeps its background and foreground apart so the card can
    /// stack them the way a launcher does. Vector-only icons are rendered, so the
    /// real art shows instead of a letter.
    private static func readIcon(_ icon: AttrValue?, table: ResourceTable?, zip: ZipArchive) -> ApkIcon {
        var candidates: [String] = []
        if let ref = icon?.ref, let path = table?.imagePath(for: ref) { candidates.append(path) }
        if let string = icon?.string { candidates.append(string) }

        for path in candidates {
            guard path.hasSuffix(".xml") else {
                guard let data = zip.data(for: path) else { continue }
                return ApkIcon(foreground: data, background: nil, backgroundColor: nil)
            }
            guard let xml = zip.data(for: path) else { continue }
            guard let drawable = ApkVectorIcon.parse(xml, color: { table?.color(for: $0) }) else { continue }
            switch drawable {
            case .adaptive(let backgroundRef, let foregroundRef, _):
                let background = backgroundRef.flatMap { resolve($0, table: table, zip: zip) }
                let foreground = foregroundRef.flatMap { resolve($0, table: table, zip: zip) }
                // The background layer is full-bleed: a vector background is
                // rendered edge to edge, never at the standalone inset.
                let backgroundImage = materialize(background, inset: 0)
                let backgroundColor = background?.color
                if let document = foreground?.document {
                    // Draw the art over its background once, both edge to edge:
                    // an adaptive foreground's own coordinates already leave
                    // the safe-zone padding a launcher masks to.
                    let image = ApkVectorIcon.render(
                        document,
                        size: 512,
                        background: backgroundColor,
                        backgroundImage: backgroundImage,
                        inset: 0
                    )
                    return ApkIcon(foreground: image, background: nil, backgroundColor: nil)
                }
                if let foreground {
                    return ApkIcon(
                        foreground: materialize(foreground, inset: 0),
                        background: backgroundImage,
                        backgroundColor: backgroundColor
                    )
                }
                if backgroundImage != nil || backgroundColor != nil {
                    return ApkIcon(foreground: nil, background: backgroundImage, backgroundColor: backgroundColor)
                }
            case .layer, .inset, .vector:
                // Standalone icon: a vector keeps its padding inset. An
                // adaptive icon (handled above) composites its layers itself.
                if let resolved = resolve(drawable, table: table, zip: zip),
                   let image = materialize(resolved, inset: 0.10) {
                    return ApkIcon(foreground: image, background: nil, backgroundColor: nil)
                }
            }
        }
        return .none
    }

    /// Follows a drawable reference through colours, bitmaps, layer lists and
    /// vectors until it finds something an icon can be drawn from.
    private static func resolve(
        _ ref: UInt32,
        table: ResourceTable?,
        zip: ZipArchive,
        depth: Int = 0
    ) -> Resolved? {
        guard depth < 5 else { return nil }
        if let color = table?.color(for: ref) { return Resolved(image: nil, color: color) }
        guard let path = table?.imagePath(for: ref), let data = zip.data(for: path) else { return nil }
        guard path.hasSuffix(".xml") else { return Resolved(image: data, color: nil) }
        guard let drawable = ApkVectorIcon.parse(data, color: { table?.color(for: $0) }) else { return nil }
        return resolve(drawable, table: table, zip: zip, depth: depth)
    }

    private static func resolve(
        _ drawable: ApkVectorIcon.Drawable,
        table: ResourceTable?,
        zip: ZipArchive,
        depth: Int = 0
    ) -> Resolved? {
        switch drawable {
        case .vector(let document):
            // Not pre-rendered: callers pick the inset (adaptive layers are
            // full-bleed, standalone icons get padding).
            return Resolved(image: nil, color: nil, document: document)
        case .layer(let items):
            return resolveLayerItems(items, table: table, zip: zip, depth: depth + 1)
        case .inset(let reference, let insets):
            guard let part = resolve(reference, table: table, zip: zip, depth: depth + 1) else { return nil }
            return Resolved(
                image: ApkVectorIcon.composite(
                    size: 512,
                    layers: [(image: materialize(part, inset: 0), color: part.color, rect: layerRect(insets: insets))]
                ),
                color: nil
            )
        case .adaptive(let backgroundRef, let foregroundRef, _):
            let background = backgroundRef.flatMap { resolve($0, table: table, zip: zip, depth: depth + 1) }
            let foreground = foregroundRef.flatMap { resolve($0, table: table, zip: zip, depth: depth + 1) }
            if let document = foreground?.document {
                let image = ApkVectorIcon.render(
                    document,
                    size: 512,
                    background: background?.color,
                    backgroundImage: materialize(background, inset: 0),
                    inset: 0
                )
                return Resolved(image: image, color: background?.color)
            }
            return foreground ?? background
        }
    }

    /// Renders a resolved drawable to image data at the given inset: a vector
    /// document is drawn, a bitmap passes through, a colour becomes a patch.
    private static func materialize(_ resolved: Resolved?, inset: CGFloat) -> Data? {
        guard let resolved else { return nil }
        if let document = resolved.document {
            return ApkVectorIcon.render(
                document,
                size: 512,
                background: resolved.color,
                inset: inset
            )
        }
        if let image = resolved.image { return image }
        if let color = resolved.color {
            return ApkVectorIcon.solidImage(color: color, size: 512)
        }
        return nil
    }

    /// Composites every layer-list item, in order, each inside its insets.
    private static func resolveLayerItems(
        _ items: [ApkVectorIcon.LayerItem],
        table: ResourceTable?,
        zip: ZipArchive,
        depth: Int = 0
    ) -> Resolved? {
        var layers: [(image: Data?, color: UInt32?, rect: CGRect)] = []
        for item in items {
            guard let part = resolve(item.reference, table: table, zip: zip, depth: depth + 1) else { continue }
            layers.append((
                image: materialize(part, inset: 0),
                color: part.color,
                rect: layerRect(insets: item.insets)
            ))
        }
        guard !layers.isEmpty else { return nil }
        return Resolved(
            image: ApkVectorIcon.composite(size: 512, layers: layers),
            color: nil
        )
    }

    private static func layerRect(insets: ApkVectorIcon.EdgeInsets) -> CGRect {
        let size: CGFloat = 512
        return CGRect(
            x: size * insets.left,
            y: size * insets.top,
            width: max(0, size * (1 - insets.left - insets.right)),
            height: max(0, size * (1 - insets.top - insets.bottom))
        )
    }

}

/// One resolved drawable reference: a bitmap, a colour, or a vector document
/// that still has to be drawn over its background.
private struct Resolved {
    var image: Data?
    var color: UInt32?
    var document: ApkVectorIcon.VectorDocument?
}

/// Icon bitmaps the APK carries. `backgroundColor` is the packed ARGB value of
/// an adaptive icon whose background is a colour, not a picture.
struct ApkIcon {
    let foreground: Data?
    let background: Data?
    let backgroundColor: UInt32?

    static let none = ApkIcon(foreground: nil, background: nil, backgroundColor: nil)
    var isEmpty: Bool { foreground == nil && background == nil && backgroundColor == nil }
}

// MARK: - Zip

/// Minimal read-only zip reader: central directory plus stored/deflated entries.
/// APKs are zip files, and this avoids shelling out to `unzip` from a sandboxed
/// Quick Look extension.
final class ZipArchive {
    /// Bounds for untrusted headers: entries read here are only the manifest,
    /// `resources.arsc`, and icon drawables, so 32 MiB is generous headroom.
    static let maxEntries = 100_000
    static let maxEntrySize = 32 * 1024 * 1024

    private struct Entry {
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let handle: FileHandle
    private let entries: [String: Entry]
    private let centralDirectoryOffset: Int
    let size: Int64

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        let end = try handle.seekToEnd()
        size = Int64(end)
        guard end >= 22, end < 4_000_000_000 else { throw ApkError.notAZip }

        let tailLength = min(Int(end), 66_000)
        guard let tail = try handle.read(from: Int(end) - tailLength, count: tailLength),
              let eocd = Self.lastEndOfCentralDirectory(in: tail)
        else { throw ApkError.notAZip }

        let directoryOffset = Int(Self.u32(tail, eocd + 16))
        centralDirectoryOffset = directoryOffset
        guard directoryOffset >= 0, directoryOffset < Int(end) else { throw ApkError.notAZip }

        var parsed: [String: Entry] = [:]
        var cursor = 0
        var entryCount = 0
        while entryCount < Self.maxEntries, cursor + 46 <= Int(end) - directoryOffset {
            entryCount += 1
            let start = directoryOffset + cursor
            let header = Int(try handle.read(from: start, count: min(46, Int(end) - start))?.count ?? 0)
            guard header >= 46, let head = try handle.read(from: start, count: header),
                  Self.u32(head, 0) == 0x0201_4B50
            else { break }
            let method = Self.u16(head, 10)
            let compressedSize = Int(Self.u32(head, 20))
            let uncompressedSize = Int(Self.u32(head, 24))
            let nameLength = Int(Self.u16(head, 28))
            let extraLength = Int(Self.u16(head, 30))
            let commentLength = Int(Self.u16(head, 32))
            let localOffset = Int(Self.u32(head, 42))
            if let nameData = try handle.read(from: start + 46, count: nameLength),
               let name = String(data: nameData, encoding: .utf8) {
                parsed[name] = Entry(
                    method: method,
                    compressedSize: compressedSize,
                    uncompressedSize: uncompressedSize,
                    localHeaderOffset: localOffset
                )
            }
            cursor += 46 + nameLength + extraLength + commentLength
        }
        guard !parsed.isEmpty else { throw ApkError.notAZip }
        entries = parsed
    }

    deinit {
        try? handle.close()
    }

    var names: [String] { Array(entries.keys) }

    /// APK Signing Block (`APK Sig Block 42`) sits right before the central
    /// directory once the APK has a v2/v3 signature.
    var hasSigningBlock: Bool {
        guard centralDirectoryOffset >= 24 else { return false }
        guard let block = try? handle.read(from: centralDirectoryOffset - 24, count: 24) else { return false }
        return block.count == 24 && String(decoding: block[8..<24], as: UTF8.self) == "APK Sig Block 42"
    }

    func data(for name: String) -> Data? {
        guard let entry = entries[name],
              entry.compressedSize >= 0, entry.compressedSize <= Self.maxEntrySize,
              entry.uncompressedSize >= 0, entry.uncompressedSize <= Self.maxEntrySize,
              entry.localHeaderOffset >= 0, entry.localHeaderOffset < size
        else { return nil }
        guard let local = try? handle.read(from: entry.localHeaderOffset, count: 30),
              local.count == 30,
              Self.u32(local, 0) == 0x0403_4B50
        else { return nil }
        let nameLength = Int(Self.u16(local, 26))
        let extraLength = Int(Self.u16(local, 28))
        let dataStart = entry.localHeaderOffset + 30 + nameLength + extraLength
        guard dataStart >= 0, dataStart + entry.compressedSize <= size,
              let raw = try? handle.read(from: dataStart, count: entry.compressedSize),
              raw.count == entry.compressedSize
        else { return nil }
        switch entry.method {
        case 0:
            return raw
        case 8:
            return Self.inflate(raw, expectedSize: entry.uncompressedSize)
        default:
            return nil
        }
    }

    private static func inflate(_ data: Data, expectedSize: Int) -> Data? {
        guard expectedSize > 0, expectedSize <= maxEntrySize else { return nil }
        var output = [UInt8](repeating: 0, count: expectedSize)
        let written = data.withUnsafeBytes { source -> Int in
            guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                &output, expectedSize, base, data.count, nil, COMPRESSION_ZLIB
            )
        }
        guard written > 0 else { return nil }
        return Data(output.prefix(written))
    }

    // MARK: Byte helpers

    fileprivate static func u16(_ bytes: Data, _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        let b = [UInt8](bytes[offset..<(offset + 2)])
        return UInt16(b[0]) | UInt16(b[1]) << 8
    }

    fileprivate static func u32(_ bytes: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        let b = [UInt8](bytes[offset..<(offset + 4)])
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }

    private static func lastEndOfCentralDirectory(in tail: Data) -> Int? {
        let bytes = [UInt8](tail)
        guard bytes.count >= 4 else { return nil }
        var index = bytes.count - 22
        while index >= 0 {
            if u32(tail, index) == 0x0605_4B50 { return index }
            index -= 1
        }
        return nil
    }
}

// MARK: - Bytes

/// Little-endian cursor over the chunk-based Android binary formats.
struct Bytes {
    let data: [UInt8]

    init(_ data: Data) { self.data = [UInt8](data) }

    var count: Int { data.count }

    func u8(_ offset: Int) -> UInt8 {
        guard offset >= 0, offset < data.count else { return 0 }
        return data[offset]
    }

    func u16(_ offset: Int) -> UInt16 {
        UInt16(u8(offset)) | UInt16(u8(offset + 1)) << 8
    }

    func u32(_ offset: Int) -> UInt32 {
        UInt32(u8(offset)) | UInt32(u8(offset + 1)) << 8
            | UInt32(u8(offset + 2)) << 16 | UInt32(u8(offset + 3)) << 24
    }
}

// MARK: - Attribute values

/// One binary-XML / resource value, kept in the three shapes Android uses.
struct AttrValue {
    var string: String?
    var ref: UInt32?
    var int: Int64?
}

private enum ResType: UInt8 {
    case reference = 0x01
    case string = 0x03
    case integer = 0x10
    case hex = 0x11
    case boolean = 0x12
    case colorArgb8 = 0x1c
    case colorRgb8 = 0x1d
    case colorArgb4 = 0x1e
    case colorRgba8 = 0x1f
}

enum ChunkType {
    static let stringPool: UInt16 = 0x0001
    static let resourceMap: UInt16 = 0x0180
    static let xmlStartElement: UInt16 = 0x0102
    static let xmlEndElement: UInt16 = 0x0103
    static let table: UInt16 = 0x0002
    static let tablePackage: UInt16 = 0x0200
    static let tableType: UInt16 = 0x0201
}

/// Decodes an Android string pool (`ResStringPool`), UTF-8 or UTF-16 flavoured.
func parseStringPool(_ bytes: Bytes, at offset: Int) -> [String] {
    let headerSize = Int(bytes.u16(offset + 2))
    let count = Int(bytes.u32(offset + 8))
    let flags = bytes.u32(offset + 16)
    let stringsStart = Int(bytes.u32(offset + 20))
    let isUTF8 = flags & 0x100 != 0
    guard count >= 0, count < 1_000_000 else { return [] }

    var strings: [String] = []
    strings.reserveCapacity(count)
    for index in 0..<count {
        let stringOffset = Int(bytes.u32(offset + headerSize + index * 4))
        var cursor = offset + stringsStart + stringOffset
        if isUTF8 {
            var utf16Length = Int(bytes.u8(cursor))
            cursor += 1
            if utf16Length & 0x80 != 0 {
                utf16Length = (utf16Length & 0x7F) << 8 | Int(bytes.u8(cursor))
                cursor += 1
            }
            guard utf16Length > 0 else {
                strings.append("")
                continue
            }
            var byteLength = Int(bytes.u8(cursor))
            cursor += 1
            if byteLength & 0x80 != 0 {
                byteLength = (byteLength & 0x7F) << 8 | Int(bytes.u8(cursor))
                cursor += 1
            }
            let slice = (0..<byteLength).map { bytes.u8(cursor + $0) }
            strings.append(String(decoding: slice, as: UTF8.self))
        } else {
            var length = Int(bytes.u16(cursor))
            cursor += 2
            if length & 0x8000 != 0 {
                length = ((length & 0x7FFF) << 16) | Int(bytes.u16(cursor))
                cursor += 2
            }
            guard length > 0 else {
                strings.append("")
                continue
            }
            var units: [UInt16] = []
            units.reserveCapacity(length)
            for index in 0..<length {
                units.append(bytes.u16(cursor + index * 2))
            }
            strings.append(String(decoding: units, as: UTF16.self))
        }
    }
    return strings
}

// MARK: - Binary AndroidManifest

/// Reads the parts of a binary (AAPT-compiled) AndroidManifest.xml the card shows.
final class AndroidManifest {
    private enum Attr {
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

    private(set) var packageName: String?
    private(set) var versionName: String?
    private(set) var versionCode: Int64?
    private(set) var minSdk: Int?
    private(set) var targetSdk: Int?
    private(set) var label: AttrValue?
    private(set) var icon: AttrValue?
    private(set) var requiredSplitTypes: String?
    private(set) var permissions: [String] = []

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

    private func readElement(_ bytes: Bytes, at offset: Int, pool: [String], resourceMap: [UInt32]) {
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

    private func sdk(_ value: AttrValue?) -> Int? {
        guard let value else { return nil }
        if let int = value.int { return Int(int) }
        if let string = value.string, let int = Int(string) { return int }
        return nil
    }

    private func readValue(_ bytes: Bytes, at base: Int, pool: [String]) -> AttrValue {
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

    /// Adaptive icon layer references, split by the `<background>` and
    /// `<foreground>` element that holds them.
    static func iconLayers(in data: Data) -> (background: [UInt32], foreground: [UInt32]) {
        let bytes = Bytes(data)
        guard bytes.count >= 8, bytes.u16(0) == 0x0003 else { return ([], []) }
        var pool: [String] = []
        var resourceMap: [UInt32] = []
        var background: [UInt32] = []
        var foreground: [UInt32] = []
        var offset = Int(bytes.u16(2))
        let end = min(bytes.count, Int(bytes.u32(4)))
        while offset + 8 <= end {
            let type = bytes.u16(offset)
            let headerSize = Int(bytes.u16(offset + 2))
            let size = Int(bytes.u32(offset + 4))
            guard size >= 8, offset + size <= end else { break }
            if type == ChunkType.stringPool {
                pool = parseStringPool(bytes, at: offset)
            } else if type == ChunkType.resourceMap {
                resourceMap = AndroidManifest.resourceIds(
                    bytes, at: offset, headerSize: headerSize, size: size
                )
            } else if type == ChunkType.xmlStartElement {
                let elementIndex = Int(bytes.u32(offset + 20))
                let element = elementIndex < pool.count ? pool[elementIndex] : ""
                let attributeStart = 16 + Int(bytes.u16(offset + 24))
                let attributeSize = Int(bytes.u16(offset + 26))
                let attributeCount = Int(bytes.u16(offset + 28))
                for index in 0..<max(0, min(attributeCount, 256)) {
                    let base = offset + attributeStart + index * attributeSize
                    let nameIdx = Int(bytes.u32(base + 4))
                    let name = nameIdx < pool.count ? pool[nameIdx] : ""
                    let attributeId = nameIdx < resourceMap.count ? resourceMap[nameIdx] : 0
                    let isDrawable = attributeId == Attr.drawable || name == "drawable"
                    guard isDrawable else { continue }
                    let dataType = bytes.u8(base + 15)
                    guard dataType == ResType.reference.rawValue else { continue }
                    switch element {
                    case "background": background.append(bytes.u32(base + 16))
                    case "foreground": foreground.append(bytes.u32(base + 16))
                    default: break
                    }
                }
            }
            offset += size
        }
        return (background, foreground)
    }
}

// MARK: - resources.arsc

/// Enough of the resource table to turn a `@mipmap/ic_launcher` reference into
/// the icon path inside the zip, and a `@string/app_name` into a label.
final class ResourceTable {
    private var globalStrings: [String] = []
    private var values: [UInt32: [(value: AttrValue, density: UInt16)]] = [:]
    private let bytes: Bytes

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

    private func readPackage(at packageOffset: Int, headerSize: Int, size: Int) {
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

    private func readType(at chunk: Int, packageId: UInt32) {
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

private extension FileHandle {
    /// Positioned read: Quick Look extensions have no file mapping helpers, and
    /// the zip reader wants small random reads only.
    func read(from offset: Int, count: Int) throws -> Data? {
        guard offset >= 0, count > 0 else { return Data() }
        try seek(toOffset: UInt64(offset))
        return try read(upToCount: count)
    }
}
