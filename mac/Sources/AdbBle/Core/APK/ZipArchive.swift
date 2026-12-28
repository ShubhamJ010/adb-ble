import Compression
import Foundation

final class ZipArchive {
    /// Bounds for untrusted headers: entries read here are only the manifest,
    /// `resources.arsc`, and icon drawables, so 32 MiB is generous headroom.
    static let maxEntries = 100_000
    static let maxEntrySize = 32 * 1024 * 1024

    struct Entry {
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    let handle: FileHandle
    let entries: [String: Entry]
    let centralDirectoryOffset: Int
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

    static func inflate(_ data: Data, expectedSize: Int) -> Data? {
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

    static func u16(_ bytes: Data, _ offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= bytes.count else { return 0 }
        let b = [UInt8](bytes[offset..<(offset + 2)])
        return UInt16(b[0]) | UInt16(b[1]) << 8
    }

    static func u32(_ bytes: Data, _ offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= bytes.count else { return 0 }
        let b = [UInt8](bytes[offset..<(offset + 4)])
        return UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }

    static func lastEndOfCentralDirectory(in tail: Data) -> Int? {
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
