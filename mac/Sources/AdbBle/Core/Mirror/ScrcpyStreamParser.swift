import Foundation

/// One packet from the scrcpy server's video stream.
enum ScrcpyPacket: Equatable {
    /// New encoding session (start, rotation): the 12-byte header carries
    /// width/height and NO payload. A config packet + key frame follow.
    case session(width: Int, height: Int)
    /// Annex-B SPS+PPS. Creates the decoder format; carries no picture.
    case config(Data)
    /// One access unit in Annex-B. `ptsUs` is the presentation timestamp
    /// with the flag nibble masked off.
    case media(Data, ptsUs: UInt64, keyFrame: Bool)
}

/// Incremental parser for one scrcpy-server socket stream (verified
/// against scrcpy-server 5.0.1):
/// - handshake — skipped: 80 bytes on the video socket (device name,
///   codec id, session meta), 4 bytes (codec id) on the audio socket
/// - packets: BE u64 pts-and-flags + BE u32 size + payload. Top nibble:
///   4 = config, 2 = key frame, 0 = normal. Flag 8 (bit 63) is a session
///   packet instead: 12-byte header only (flags, width, height), no
///   payload — treating height as a payload size desyncs the stream on
///   rotation (the first session packet hides in the 80-byte handshake).
///
/// Feeds may split anywhere; incomplete bytes wait for the next feed.
///
/// Header sizes are untrusted wire bytes: a packet claiming more than
/// `maxPacketSize` fails the parser instead of buffering forever waiting
/// for bytes that will never arrive. Consumed bytes advance a cursor —
/// `removeFirst` per packet is O(n) over everything still buffered.
final class ScrcpyStreamParser {
    static let maxPacketSize = 4 * 1024 * 1024
    /// Video socket handshake: 64B device name + codec id + session meta.
    /// Audio socket handshake: 4B codec id only. Same packet framing after.
    static let videoHandshakeLength = 80
    static let audioHandshakeLength = 4
    private static let headerLength = 12
    /// Compact the consumed prefix only once it is worth the memmove.
    private static let compactionThreshold = 64 * 1024

    private let handshakeLength: Int

    private(set) var failure: String?
    private var buffer: [UInt8] = []
    private var offset = 0
    private var handshakeSkipped = false

    init(handshakeLength: Int = ScrcpyStreamParser.videoHandshakeLength) {
        self.handshakeLength = handshakeLength
    }

    func feed(_ data: Data) -> [ScrcpyPacket] {
        guard failure == nil else { return [] }
        buffer.append(contentsOf: data)
        var packets: [ScrcpyPacket] = []
        if !handshakeSkipped {
            guard buffer.count - offset >= handshakeLength else { return packets }
            handshakeSkipped = true
            offset += handshakeLength
        }
        while buffer.count - offset >= Self.headerLength {
            let ptsAndFlags = Self.be64(buffer, at: offset)
            if ptsAndFlags >> 63 == 1 {
                packets.append(.session(
                    width: Int(Self.be32(buffer, at: offset + 4)),
                    height: Int(Self.be32(buffer, at: offset + 8))))
                offset += Self.headerLength
                continue
            }
            let size = Self.be32(buffer, at: offset + 8)
            guard Int(size) <= Self.maxPacketSize else {
                failure = "oversized packet (\(size) bytes)"
                buffer.removeAll(keepingCapacity: true)
                offset = 0
                return packets
            }
            let packetLength = Self.headerLength + Int(size)
            guard buffer.count - offset >= packetLength else { break }
            let payloadStart = offset + Self.headerLength
            let payload = Data(buffer[payloadStart..<(payloadStart + Int(size))])
            switch ptsAndFlags >> 60 {
            case 0x4:
                packets.append(.config(payload))
            default:
                packets.append(.media(
                    payload,
                    ptsUs: ptsAndFlags & 0x0FFF_FFFF_FFFF_FFFF,
                    keyFrame: (ptsAndFlags >> 60) == 0x2
                ))
            }
            offset += packetLength
        }
        compact()
        return packets
    }

    private func compact() {
        if offset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            offset = 0
        } else if offset >= Self.compactionThreshold {
            buffer.removeFirst(offset)
            offset = 0
        }
    }

    private static func be32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        bytes[offset..<(offset + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    private static func be64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        bytes[offset..<(offset + 8)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
    }
}
