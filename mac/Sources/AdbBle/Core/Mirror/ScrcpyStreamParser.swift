import Foundation

/// One packet from the scrcpy server's video stream.
enum ScrcpyPacket: Equatable {
    /// Annex-B SPS+PPS. Creates the decoder format; carries no picture.
    case config(Data)
    /// One access unit in Annex-B. `ptsUs` is the presentation timestamp
    /// with the flag nibble masked off.
    case media(Data, ptsUs: UInt64, keyFrame: Bool)
}

/// Incremental parser for the scrcpy server stream (verified against
/// scrcpy-server 5.0.1):
/// - handshake: 80 bytes (device name, codec id, width/height tail) — skipped
/// - packets: BE u64 pts-and-flags + BE u32 size + payload. The top nibble
///   flags the packet: 4 = config, 2 = key frame, 0 = normal.
///
/// Feeds may split anywhere; incomplete bytes wait for the next feed.
final class ScrcpyStreamParser {
    private static let handshakeLength = 80
    private static let headerLength = 12

    private var buffer: [UInt8] = []
    private var handshakeSkipped = false

    func feed(_ data: Data) -> [ScrcpyPacket] {
        buffer.append(contentsOf: data)
        var packets: [ScrcpyPacket] = []
        if !handshakeSkipped {
            guard buffer.count >= Self.handshakeLength else { return packets }
            handshakeSkipped = true
            buffer.removeFirst(Self.handshakeLength)
        }
        while buffer.count >= Self.headerLength {
            let ptsAndFlags = Self.be64(buffer, at: 0)
            let size = Int(Self.be32(buffer, at: 8))
            guard buffer.count >= Self.headerLength + size else { break }
            let payload = Data(buffer[Self.headerLength..<(Self.headerLength + size)])
            switch ptsAndFlags >> 60 {
            case 0x4:
                packets.append(.config(payload))
            case 0x8:
                break // stream-info packet: no payload semantics for us
            default:
                packets.append(.media(
                    payload,
                    ptsUs: ptsAndFlags & 0x0FFF_FFFF_FFFF_FFFF,
                    keyFrame: (ptsAndFlags >> 60) == 0x2
                ))
            }
            buffer.removeFirst(Self.headerLength + size)
        }
        return packets
    }

    private static func be32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        bytes[offset..<(offset + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    private static func be64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        bytes[offset..<(offset + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
}
