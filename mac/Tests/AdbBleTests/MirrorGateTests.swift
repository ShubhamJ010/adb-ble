import XCTest
@testable import AdbBle

/// Gates added after review: unsupported scrcpy versions fail loudly
/// instead of guessing server arguments, and a dropped ADB transport
/// tears a live session down instead of freezing the last frame.
final class MirrorGateTests: XCTestCase {
    func testSupportedVersionIsScrcpy5Only() {
        XCTAssertTrue(ScrcpyInstall(path: "/usr/bin/scrcpy", version: "5.0.1").isSupportedVersion)
        XCTAssertFalse(ScrcpyInstall(path: "/usr/bin/scrcpy", version: "3.3").isSupportedVersion)
        XCTAssertFalse(ScrcpyInstall(path: "/usr/bin/scrcpy", version: "unknown").isSupportedVersion)
        XCTAssertFalse(ScrcpyInstall(path: "/usr/bin/scrcpy", version: "").isSupportedVersion)
    }

    /// Regression: a static phone screen makes scrcpy-server go silent
    /// (no new frames captured). That silence must never kill a live
    /// stream — only a stream that never produced a packet times out.
    func testWatchdogNeverFailsLiveStreamOnPacketSilence() {
        XCTAssertFalse(ScrcpyStreamEngine.shouldFailStartup(sawPacket: true, idleSeconds: 3))
        XCTAssertFalse(ScrcpyStreamEngine.shouldFailStartup(sawPacket: true, idleSeconds: 3600))
        XCTAssertFalse(ScrcpyStreamEngine.shouldFailStartup(sawPacket: false, idleSeconds: 9))
        XCTAssertTrue(ScrcpyStreamEngine.shouldFailStartup(sawPacket: false, idleSeconds: 10))
    }

    func testSocketClassificationByFirstBytes() {
        // Audio socket: 4-byte codec id first.
        XCTAssertEqual(
            ScrcpyStreamEngine.classifySocket(firstBytes: Data([0x00, 0x72, 0x61, 0x77])),
            .audio)
        XCTAssertEqual(
            ScrcpyStreamEngine.classifySocket(firstBytes: Data([0x00, 0x61, 0x61, 0x63])),
            .audio)
        XCTAssertEqual(
            ScrcpyStreamEngine.classifySocket(firstBytes: Data("opus".utf8)),
            .discard)
        // Video socket: 80-byte device handshake (name + "h264"/"h265" + meta).
        var video = Data(repeating: 0, count: 64)
        video.append(contentsOf: "h264".utf8)
        video.append(contentsOf: [UInt8](repeating: 0, count: 12))
        XCTAssertEqual(ScrcpyStreamEngine.classifySocket(firstBytes: video), .video)
        XCTAssertEqual(ScrcpyStreamEngine.detectVideoCodec(handshake: video), .h264)
        var videoHevc = Data(repeating: 0, count: 64)
        videoHevc.append(contentsOf: "h265".utf8)
        videoHevc.append(contentsOf: [UInt8](repeating: 0, count: 12))
        XCTAssertEqual(ScrcpyStreamEngine.detectVideoCodec(handshake: videoHevc), .h265)
        XCTAssertEqual(ScrcpyControlMessage.setDisplayPower(on: false), Data([10, 0]))
        XCTAssertEqual(ScrcpyControlMessage.setDisplayPower(on: true), Data([10, 2]))
        // Too few bytes to tell yet.
        XCTAssertNil(ScrcpyStreamEngine.classifySocket(firstBytes: Data("KB".utf8)))
        XCTAssertNil(ScrcpyStreamEngine.classifySocket(firstBytes: Data(repeating: 0x41, count: 40)))
    }

    func testAudioParserSkipsFourByteCodecHandshake() {
        let parser = ScrcpyStreamParser(handshakeLength: ScrcpyStreamParser.audioHandshakeLength)
        var data = Data([0x00, 0x72, 0x61, 0x77]) // "\0raw"
        data.append(contentsOf: (0..<8).map { _ in UInt8(0) }) // pts = 0
        data.append(contentsOf: [0, 0, 0, 4]) // size = 4
        data.append(contentsOf: [1, 2, 3, 4])
        XCTAssertEqual(parser.feed(data), [.media(Data([1, 2, 3, 4]), ptsUs: 0, keyFrame: false)])
    }

    func testRawPcmConversionDeinterleavesAndScales() throws {
        // One stereo frame: L = 16384 (0.5), R = -32768 (-1.0), little-endian.
        var data = Data()
        data.append(contentsOf: [0x00, 0x40])
        data.append(contentsOf: [0x00, 0x80])
        let buffer = try XCTUnwrap(MirrorAudioPlayer.pcmBuffer(fromS16Le: data))
        XCTAssertEqual(buffer.frameLength, 1)
        XCTAssertEqual(buffer.floatChannelData?[0][0] ?? 0, 0.5, accuracy: 0.0001)
        XCTAssertEqual(buffer.floatChannelData?[1][0] ?? 0, -1.0, accuracy: 0.0001)
        XCTAssertNil(MirrorAudioPlayer.pcmBuffer(fromS16Le: Data([0x00, 0x01])))
    }

    func testEngineRejectsUnsupportedVersionBeforeJarLookup() {
        let engine = ScrcpyStreamEngine(adb: MockAdbRunner())
        XCTAssertThrowsError(try engine.start(
            install: ScrcpyInstall(path: "/nonexistent/scrcpy", version: "3.3"),
            serial: "192.168.1.2:37123",
            onExit: { _ in },
            onFrame: { _ in })) { error in
            XCTAssertEqual(
                (error as? ScrcpyStreamEngine.StreamError),
                .unsupportedVersion("3.3"))
        }
    }
}
