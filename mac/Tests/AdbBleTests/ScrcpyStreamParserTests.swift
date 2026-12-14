import Foundation
import XCTest
@testable import AdbBle

/// The stream framing is the contract with the phone's scrcpy-server; these
/// packets are built byte-for-byte the way the server (5.0.1) sends them.
final class ScrcpyStreamParserTests: XCTestCase {
    private func be64(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> UInt64(56 - 8 * $0)) }
    }

    private func be32(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> UInt32(24 - 8 * $0)) }
    }

    private func handshake() -> Data {
        var bytes = [UInt8](repeating: 0, count: 64)
        bytes.replaceSubrange(0..<6, with: [UInt8]("KB2001".utf8))
        var data = Data(bytes)
        data.append(contentsOf: [UInt8]("h264".utf8))
        data.append(contentsOf: be32(0x8000_0000)) // tail flags
        data.append(contentsOf: be32(486))
        data.append(contentsOf: be32(1080))
        return data
    }

    private func packet(ptsAndFlags: UInt64, payload: [UInt8]) -> Data {
        var data = Data(be64(ptsAndFlags))
        data.append(contentsOf: be32(UInt32(payload.count)))
        data.append(contentsOf: payload)
        return data
    }

    private func stream() -> Data {
        var data = handshake()
        data.append(packet(ptsAndFlags: 0x4000_0000_0000_0000, payload: [0, 0, 0, 1, 0x67, 0x42]))
        data.append(packet(ptsAndFlags: 0x2000_0000_0000_0064, payload: [0, 0, 0, 1, 0x65, 0x88]))
        data.append(packet(ptsAndFlags: 0x0000_0000_0000_00C8, payload: [0, 0, 0, 1, 0x41, 0x9A]))
        return data
    }

    func testHandshakeAndPackets() {
        let parser = ScrcpyStreamParser()
        let packets = parser.feed(stream())

        XCTAssertEqual(packets, [
            .config(Data([0, 0, 0, 1, 0x67, 0x42])),
            .media(Data([0, 0, 0, 1, 0x65, 0x88]), ptsUs: 100, keyFrame: true),
            .media(Data([0, 0, 0, 1, 0x41, 0x9A]), ptsUs: 200, keyFrame: false),
        ])
    }

    func testSplitFeedsYieldTheSamePackets() {
        let expected = ScrcpyStreamParser().feed(stream())
        let parser = ScrcpyStreamParser()
        var packets: [ScrcpyPacket] = []
        for byte in stream() {
            packets.append(contentsOf: parser.feed(Data([byte])))
        }
        XCTAssertEqual(packets, expected)
    }

    /// Rotation: the server sends a 12-byte session packet (bit 63;
    /// width/height in the header, NO payload) then a fresh config.
    /// Treating height as a payload size desyncs every following packet.
    func testSessionPacketOnRotationHasNoPayload() {
        var data = handshake()
        data.append(packet(ptsAndFlags: 0x4000_0000_0000_0000, payload: [0, 0, 0, 1, 0x67]))
        data.append(packet(ptsAndFlags: 0, payload: [0x41]))
        var session = Data(be32(0x8000_0000))
        session.append(contentsOf: be32(1080))
        session.append(contentsOf: be32(486))
        data.append(session)
        data.append(packet(ptsAndFlags: 0x4000_0000_0000_0000, payload: [0, 0, 0, 1, 0x67]))
        data.append(packet(ptsAndFlags: 0x2000_0000_0000_0064, payload: [0x65]))

        let parser = ScrcpyStreamParser()
        let packets = parser.feed(data)
        XCTAssertEqual(packets, [
            .config(Data([0, 0, 0, 1, 0x67])),
            .media(Data([0x41]), ptsUs: 0, keyFrame: false),
            .session(width: 1080, height: 486),
            .config(Data([0, 0, 0, 1, 0x67])),
            .media(Data([0x65]), ptsUs: 100, keyFrame: true),
        ])
        XCTAssertNil(parser.failure)
    }

    func testOversizedPacketFailsParserInsteadOfBufferingForever() {
        let parser = ScrcpyStreamParser()
        var data = handshake()
        // Header claims more than the cap: fail now, don't wait for bytes.
        data.append(contentsOf: be64(0))
        data.append(contentsOf: be32(UInt32(ScrcpyStreamParser.maxPacketSize + 1)))
        XCTAssertTrue(parser.feed(data).isEmpty)
        XCTAssertNotNil(parser.failure)
        // A failed parser stays failed — later bytes never revive it.
        XCTAssertTrue(parser.feed(stream()).isEmpty)
    }

    func testManyPacketsAcrossCompactionBoundary() {
        var data = handshake()
        for i in 0..<3000 {
            data.append(packet(ptsAndFlags: UInt64(i), payload: [UInt8](repeating: 0x41, count: 32)))
        }
        let packets = ScrcpyStreamParser().feed(data)
        XCTAssertEqual(packets.count, 3000)
        XCTAssertNil(ScrcpyStreamParser().failure)
    }

    func testChunkedFeedsAcrossCompactionBoundary() {
        var data = handshake()
        for i in 0..<3000 {
            data.append(packet(ptsAndFlags: UInt64(i), payload: [UInt8](repeating: 0x41, count: 32)))
        }
        let expected = ScrcpyStreamParser().feed(data)
        let parser = ScrcpyStreamParser()
        var packets: [ScrcpyPacket] = []
        var index = data.startIndex
        while index < data.endIndex {
            let next = data.index(index, offsetBy: 1000, limitedBy: data.endIndex) ?? data.endIndex
            packets.append(contentsOf: parser.feed(Data(data[index..<next])))
            index = next
        }
        XCTAssertEqual(packets, expected)
    }

    func testIncompletePacketWaitsForMoreBytes() {
        let parser = ScrcpyStreamParser()
        var data = handshake()
        let packetData = packet(ptsAndFlags: 0x4000_0000_0000_0000, payload: [1, 2, 3])
        data.append(packetData.prefix(5))
        XCTAssertTrue(parser.feed(data).isEmpty)
        XCTAssertEqual(parser.feed(Data(packetData.suffix(packetData.count - 5))).count, 1)
    }
}
