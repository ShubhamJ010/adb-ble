import Compression
import Foundation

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
