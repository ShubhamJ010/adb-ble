import Compression
import Foundation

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
