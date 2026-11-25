import Foundation

/// Minimal zero-dependency RFC 8949 CBOR encoder/decoder and raw-deflate codec
/// matching Android's `CborCodec` (`Deflater(..., true)` / `.zlib`).
enum CborCodec {
    enum Error: Swift.Error {
        case unexpectedEOF
        case invalidAdditionalInfo(UInt8)
        case unsupportedMajorType(UInt8)
        case invalidUTF8
        case decompressionFailed
    }

    /// Deterministic non-zero 16-bit FNV-1a hash matching Android `CborCodec.appHash16`.
    static func appHash16(_ pkg: String) -> UInt16 {
        guard !pkg.isEmpty else { return 1 }
        var h: UInt32 = 0x811c_9dc5
        for b in pkg.utf8 {
            h ^= UInt32(b)
            h = h &* 0x0100_0193
        }
        let folded = UInt16(((h >> 16) ^ h) & 0xFFFF)
        return folded == 0 ? 1 : folded
    }

    // MARK: - Frame Helpers

    static func encodeCommand(opcode: UInt8, body: [String: Any]? = nil) -> Data {
        var data = Data([opcode])
        if let body {
            data.append(encode(body))
        }
        return data
    }

    /// Decodes `[msgType:1B][flags:1B][payload...]` frame into `(msgType, decodedValue)`.
    static func decodeFrame(_ data: Data) throws -> (UInt8, Any?) {
        guard data.count >= 2 else { throw Error.unexpectedEOF }
        let msgType = data[data.startIndex]
        let flags = data[data.startIndex + 1]
        var body = Data(data.dropFirst(2))
        if (flags & 0x01) != 0, !body.isEmpty {
            body = try decompressRaw(body)
        }
        let decoded = try decode(body)
        return (msgType, decoded)
    }

    static func decompressRaw(_ data: Data) throws -> Data {
        do {
            return try (data as NSData).decompressed(using: .zlib) as Data
        } catch {
            throw Error.decompressionFailed
        }
    }

    static func compressRaw(_ data: Data) -> Data? {
        try? (data as NSData).compressed(using: .zlib) as Data
    }

    // MARK: - Encoder

    static func encode(_ value: Any?) -> Data {
        var out = Data()
        writeValue(value, to: &out)
        return out
    }

    private static func writeValue(_ value: Any?, to out: inout Data) {
        guard let value else {
            out.append(0xF6)
            return
        }
        if let b = value as? Bool {
            out.append(b ? 0xF5 : 0xF4)
        } else if let n = value as? Int {
            writeSigned(Int64(n), to: &out)
        } else if let n = value as? Int64 {
            writeSigned(n, to: &out)
        } else if let n = value as? UInt16 {
            writeHead(majorType: 0, value: UInt64(n), to: &out)
        } else if let n = value as? UInt32 {
            writeHead(majorType: 0, value: UInt64(n), to: &out)
        } else if let n = value as? UInt64 {
            writeHead(majorType: 0, value: n, to: &out)
        } else if let d = value as? Data {
            writeHead(majorType: 2, value: UInt64(d.count), to: &out)
            out.append(d)
        } else if let s = value as? String {
            let utf8 = Data(s.utf8)
            writeHead(majorType: 3, value: UInt64(utf8.count), to: &out)
            out.append(utf8)
        } else if let arr = value as? [Any] {
            writeHead(majorType: 4, value: UInt64(arr.count), to: &out)
            for item in arr {
                writeValue(item, to: &out)
            }
        } else if let dict = value as? [String: Any] {
            writeHead(majorType: 5, value: UInt64(dict.count), to: &out)
            for (k, v) in dict {
                writeValue(k, to: &out)
                writeValue(v, to: &out)
            }
        } else {
            let utf8 = Data(String(describing: value).utf8)
            writeHead(majorType: 3, value: UInt64(utf8.count), to: &out)
            out.append(utf8)
        }
    }

    private static func writeSigned(_ n: Int64, to out: inout Data) {
        if n >= 0 {
            writeHead(majorType: 0, value: UInt64(n), to: &out)
        } else {
            writeHead(majorType: 1, value: UInt64(-1 - n), to: &out)
        }
    }

    private static func writeHead(majorType: UInt8, value: UInt64, to out: inout Data) {
        let mt = majorType << 5
        if value < 24 {
            out.append(mt | UInt8(value))
        } else if value <= 0xFF {
            out.append(mt | 24)
            out.append(UInt8(value))
        } else if value <= 0xFFFF {
            out.append(mt | 25)
            out.append(UInt8((value >> 8) & 0xFF))
            out.append(UInt8(value & 0xFF))
        } else if value <= 0xFFFF_FFFF {
            out.append(mt | 26)
            out.append(UInt8((value >> 24) & 0xFF))
            out.append(UInt8((value >> 16) & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
            out.append(UInt8(value & 0xFF))
        } else {
            out.append(mt | 27)
            for shift in stride(from: 56, through: 0, by: -8) {
                out.append(UInt8((value >> shift) & 0xFF))
            }
        }
    }

    // MARK: - Decoder

    static func decode(_ data: Data) throws -> Any? {
        var cursor = Cursor(data: data)
        return try readValue(&cursor)
    }

    private struct Cursor {
        let data: Data
        var offset: Int = 0

        mutating func readByte() throws -> UInt8 {
            guard offset < data.count else { throw Error.unexpectedEOF }
            let idx = data.index(data.startIndex, offsetBy: offset)
            offset += 1
            return data[idx]
        }

        mutating func readUInt(_ count: Int) throws -> UInt64 {
            var val: UInt64 = 0
            for _ in 0..<count {
                val = (val << 8) | UInt64(try readByte())
            }
            return val
        }

        mutating func readBytes(_ count: Int) throws -> Data {
            guard count >= 0, offset + count <= data.count else { throw Error.unexpectedEOF }
            let start = data.index(data.startIndex, offsetBy: offset)
            let end = data.index(start, offsetBy: count)
            offset += count
            return data[start..<end]
        }
    }

    private static func readArg(_ cursor: inout Cursor, ai: UInt8) throws -> UInt64 {
        switch ai {
        case 0..<24: return UInt64(ai)
        case 24: return try cursor.readUInt(1)
        case 25: return try cursor.readUInt(2)
        case 26: return try cursor.readUInt(4)
        case 27: return try cursor.readUInt(8)
        default: throw Error.invalidAdditionalInfo(ai)
        }
    }

    private static func readValue(_ cursor: inout Cursor) throws -> Any? {
        let ib = try cursor.readByte()
        let mt = (ib >> 5) & 0x07
        let ai = ib & 0x1F
        switch mt {
        case 0:
            let u = try readArg(&cursor, ai: ai)
            return Int64(bitPattern: u)
        case 1:
            let u = try readArg(&cursor, ai: ai)
            return -1 - Int64(bitPattern: u)
        case 2:
            let len = Int(try readArg(&cursor, ai: ai))
            return try cursor.readBytes(len)
        case 3:
            let len = Int(try readArg(&cursor, ai: ai))
            let bytes = try cursor.readBytes(len)
            guard let s = String(data: bytes, encoding: .utf8) else { throw Error.invalidUTF8 }
            return s
        case 4:
            let count = Int(try readArg(&cursor, ai: ai))
            var arr: [Any] = []
            arr.reserveCapacity(min(count, 64))
            for _ in 0..<count {
                arr.append(try readValue(&cursor) as Any)
            }
            return arr
        case 5:
            let count = Int(try readArg(&cursor, ai: ai))
            var dict: [String: Any] = [:]
            for _ in 0..<count {
                let rawKey = try readValue(&cursor)
                let key = (rawKey as? String) ?? String(describing: rawKey ?? "")
                let val = try readValue(&cursor)
                dict[key] = val ?? NSNull()
            }
            return dict
        case 7:
            switch ai {
            case 20: return false
            case 21: return true
            case 22, 23: return nil
            default: throw Error.invalidAdditionalInfo(ai)
            }
        default:
            throw Error.unsupportedMajorType(mt)
        }
    }
}
