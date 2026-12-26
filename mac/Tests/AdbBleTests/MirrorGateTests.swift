import AVFoundation
import Carbon.HIToolbox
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

    func testSetDisplayPowerEncodesOffAndNormalModes() {
        XCTAssertEqual(ScrcpyControlMessage.setDisplayPower(on: false), Data([10, 0]))
        XCTAssertEqual(ScrcpyControlMessage.setDisplayPower(on: true), Data([10, 2]))
    }

    /// SET_CLIPBOARD (type 9): BE i64 sequence, u8 paste, BE u32 len + UTF-8.
    func testSetClipboardEncoding() {
        var expected = Data([9])
        expected.append(contentsOf: [UInt8](repeating: 0, count: 8)) // sequence 0 = no ack
        expected.append(1) // paste
        expected.append(contentsOf: [0, 0, 0, 2])
        expected.append(contentsOf: "hi".utf8)
        XCTAssertEqual(ScrcpyControlMessage.setClipboard(text: "hi", paste: true), expected)

        var noPaste = Data([9])
        noPaste.append(contentsOf: [UInt8](repeating: 0, count: 9)) // sequence + paste=0
        noPaste.append(contentsOf: [0, 0, 0, 0])
        XCTAssertEqual(ScrcpyControlMessage.setClipboard(text: "", paste: false), noPaste)
    }

    /// Device messages: fragmented clipboard, ack (9B) and UHID output are
    /// consumed framed; only clipboard texts surface.
    func testDeviceMessageParserClipboardAckAndFragmentation() {
        var parser = ScrcpyDeviceMessageParser()
        var frame = Data([0, 0, 0, 0, 5])
        frame.append(contentsOf: "hello".utf8)
        frame.append(contentsOf: [1] + [UInt8](repeating: 0, count: 8)) // ack
        frame.append(contentsOf: [2, 0, 1, 0, 1, 0x05]) // UHID output id=1 len=1
        var second = Data([0, 0, 0, 0, 2])
        second.append(contentsOf: "yo".utf8)
        frame.append(second)

        XCTAssertTrue(parser.feed(Data(frame.prefix(3))).isEmpty)
        XCTAssertEqual(parser.feed(Data(frame.dropFirst(3))), ["hello", "yo"])
        // Unknown type drops the buffer without surfacing garbage.
        XCTAssertTrue(parser.feed(Data([99, 1, 2, 3])).isEmpty)
    }

    func testPhoneScreenWakeReassertsMirrorDisplayOffOnlyWhenLiveAndConnected() {
        let suite = UserDefaults(suiteName: "MirrorGateTests.\(UUID().uuidString)")!
        let model = AppModel(adb: MockAdbRunner(), defaults: suite, startsControlServer: false)
        var calls: [(Bool, TimeInterval)] = []
        model.onMirrorDisplayPower = { on, delay in
            calls.append((on, delay))
        }

        // Not live, not connected -> no-op.
        model.updatePhoneScreenState(true)
        XCTAssertTrue(calls.isEmpty)

        // Reset off, mark live + connected -> false->true schedules display off.
        model.updatePhoneScreenState(false)
        model.isGattConnected = true
        model.setMirrorLive(true)
        model.updatePhoneScreenState(true)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].0, false)
        XCTAssertEqual(calls[0].1, 0.25, accuracy: 0.001)

        // Repeated true->true does not re-trigger.
        model.updatePhoneScreenState(true)
        XCTAssertEqual(calls.count, 1)

        // While pocketed (soft-released), waking the phone must not turn display back off.
        model.updatePhoneScreenState(false)
        model.isMirrorPocketed = true
        model.updatePhoneScreenState(true)
        XCTAssertEqual(calls.count, 1)
    }

    /// ⌘Q passthrough: plain ⌘Q (Caps ignored) only — ⇧⌘Q / ⌃⌘Q / plain Q
    /// stay phone HID input, other ⌘ keys keep their monitor handling.
    func testPassthroughQuitKeyClassification() {
        XCTAssertTrue(MirrorPanelController.isPassthroughQuitKey(flags: [.command], keyCode: 12))
        XCTAssertTrue(MirrorPanelController.isPassthroughQuitKey(flags: [.command, .capsLock], keyCode: 12))
        XCTAssertFalse(MirrorPanelController.isPassthroughQuitKey(flags: [.command, .shift], keyCode: 12))
        XCTAssertFalse(MirrorPanelController.isPassthroughQuitKey(flags: [.command, .control], keyCode: 12))
        XCTAssertFalse(MirrorPanelController.isPassthroughQuitKey(flags: [.command, .option], keyCode: 12))
        XCTAssertFalse(MirrorPanelController.isPassthroughQuitKey(flags: [], keyCode: 12))
        XCTAssertFalse(MirrorPanelController.isPassthroughQuitKey(flags: [.command], keyCode: 13))
    }

    /// NX_KEYTYPE decode (ev_keymap.h): sound 0/1, brightness 2/3, power 6,
    /// mute 7. Down (0x0A) and repeat (0x0C) act in both nibble forms;
    /// key-up (0x0B) and unmapped codes (play 16, F6-Focus unknown) don't.
    func testMediaKeyDecode() {
        XCTAssertEqual(MirrorPanelController.mediaKeyAction(code: 0, stateByte: 0x0A), .volumeUp)
        XCTAssertEqual(MirrorPanelController.mediaKeyAction(code: 1, stateByte: 0x0C), .volumeDown)
        XCTAssertEqual(MirrorPanelController.mediaKeyAction(code: 2, stateByte: 0xA0), .brightnessUp)
        XCTAssertEqual(MirrorPanelController.mediaKeyAction(code: 3, stateByte: 0xAD), .brightnessDown)
        XCTAssertEqual(MirrorPanelController.mediaKeyAction(code: 7, stateByte: 0x0A), .mute)
        XCTAssertEqual(MirrorPanelController.mediaKeyAction(code: 6, stateByte: 0x0A), .power)
        XCTAssertNil(MirrorPanelController.mediaKeyAction(code: 0, stateByte: 0x0B))
        XCTAssertNil(MirrorPanelController.mediaKeyAction(code: 16, stateByte: 0x0A))
        XCTAssertNil(MirrorPanelController.mediaKeyAction(code: 21, stateByte: 0x0A))
    }

    /// Snap toggle rule: right -> left, left -> right, user-moved -> left.
    func testNextSnapSideToggleRule() {
        let visible = NSRect(x: 0, y: 0, width: 1470, height: 922)
        let size = NSSize(width: 252, height: 540)
        let right = MirrorPanelController.snapOrigin(size: size, side: .right, visibleFrame: visible)
        let left = MirrorPanelController.snapOrigin(size: size, side: .left, visibleFrame: visible)
        XCTAssertEqual(right.x, 1470 - 252 - 24, accuracy: 0.5)
        XCTAssertEqual(left.x, 24, accuracy: 0.5)
        XCTAssertEqual(right.y, 922 / 2 - 270, accuracy: 0.5)
        XCTAssertEqual(
            MirrorPanelController.nextSnapSide(currentOrigin: right, size: size, visibleFrame: visible),
            .left)
        XCTAssertEqual(
            MirrorPanelController.nextSnapSide(currentOrigin: left, size: size, visibleFrame: visible),
            .right)
        XCTAssertEqual(
            MirrorPanelController.nextSnapSide(
                currentOrigin: NSPoint(x: 500, y: 100), size: size, visibleFrame: visible),
            .left)
    }

    /// Pocket origin hides the panel past the screen edge, leaving only a
    /// peek sliver; the side is the nearer edge.
    func testPocketLayoutAndSide() {
        let visible = NSRect(x: 0, y: 0, width: 1470, height: 922)
        let size = NSSize(width: 306, height: 660)
        let peek = MirrorPanelController.pocketPeekWidth
        let radians = MirrorPanelController.pocketAngleDegrees * .pi / 180
        let expectedWidth = size.width * cos(radians) + size.height * sin(radians)
        let expectedHeight = size.width * sin(radians) + size.height * cos(radians)
        let right = MirrorPanelController.pocketLayout(phoneSize: size, side: .right, visibleFrame: visible)
        let left = MirrorPanelController.pocketLayout(phoneSize: size, side: .left, visibleFrame: visible)

        // Tilted phone: window is the rotated bounding box, content centered.
        XCTAssertEqual(right.rotation, MirrorPanelController.pocketAngleDegrees)
        XCTAssertEqual(left.rotation, -MirrorPanelController.pocketAngleDegrees)
        for layout in [right, left] {
            XCTAssertEqual(layout.frame.width, expectedWidth, accuracy: 0.5)
            XCTAssertEqual(layout.frame.height, expectedHeight, accuracy: 0.5)
            XCTAssertEqual(layout.frame.midY, visible.midY, accuracy: 0.5)
            XCTAssertEqual(layout.contentFrame.width, size.width, accuracy: 0.5)
            XCTAssertEqual(layout.contentFrame.height, size.height, accuracy: 0.5)
            XCTAssertEqual(layout.contentFrame.midX, layout.frame.width / 2, accuracy: 0.5)
            XCTAssertEqual(layout.contentFrame.midY, layout.frame.height / 2, accuracy: 0.5)
        }
        // Only `peek` depth of the rotated phone is inside the screen edge.
        XCTAssertEqual(visible.maxX - right.frame.minX, peek, accuracy: 0.5)
        XCTAssertEqual(left.frame.maxX - visible.minX, peek, accuracy: 0.5)
        XCTAssertLessThan(right.frame.minX, visible.maxX)
        XCTAssertGreaterThan(left.frame.maxX, visible.minX)

        // Settled pocket window stays strictly inside visibleFrame so Space
        // switching never drags off-screen pixels across adjacent desktops.
        let rightClipped = MirrorPanelController.pocketClippedFrame(
            layout: right, visibleFrame: visible)
        let leftClipped = MirrorPanelController.pocketClippedFrame(
            layout: left, visibleFrame: visible)
        XCTAssertEqual(rightClipped.width, peek, accuracy: 0.5)
        XCTAssertEqual(rightClipped.maxX, visible.maxX, accuracy: 0.5)
        XCTAssertEqual(leftClipped.width, peek, accuracy: 0.5)
        XCTAssertEqual(leftClipped.minX, visible.minX, accuracy: 0.5)

        XCTAssertEqual(
            MirrorPanelController.pocketSide(origin: NSPoint(x: 1200, y: 100), size: size, visibleFrame: visible),
            .right)
        XCTAssertEqual(
            MirrorPanelController.pocketSide(origin: NSPoint(x: 20, y: 100), size: size, visibleFrame: visible),
            .left)

        // Compact Apps button sits upright above the peeking top corner on both edges.
        let buttonSize = MirrorPanelController.pocketAppsPanelSize
        let rightApps = MirrorPanelController.pocketAppsOrigin(
            phoneSize: size, side: .right, visibleFrame: visible)
        let leftApps = MirrorPanelController.pocketAppsOrigin(
            phoneSize: size, side: .left, visibleFrame: visible)
        XCTAssertEqual(rightApps.x, visible.maxX - buttonSize - 2, accuracy: 0.5)
        XCTAssertEqual(leftApps.x, visible.minX + 2, accuracy: 0.5)
        XCTAssertEqual(rightApps.y, leftApps.y, accuracy: 0.5)
        let rightCornerY = right.frame.midY
            - (size.width / 2) * sin(radians)
            + (size.height / 2) * cos(radians)
        XCTAssertGreaterThan(rightApps.y, rightCornerY)
        XCTAssertLessThanOrEqual(rightApps.y + buttonSize, visible.maxY)

        // Sleep flow: 15 s asleep -> pocket, then 15 s pocketed -> hard release.
        XCTAssertEqual(MirrorPanelController.autoPocketDelay, 15)
        XCTAssertEqual(MirrorPanelController.pocketHardReleaseDelay, 15)

        // Edge reveal proximity check for both left and right pocketed sides.
        let edge = MirrorPanelController.pocketEdgeRevealDistance
        XCTAssertTrue(MirrorPanelController.isCursorNearPocketEdge(
            NSPoint(x: visible.maxX - edge, y: visible.midY), side: .right, visibleFrame: visible))
        XCTAssertTrue(MirrorPanelController.isCursorNearPocketEdge(
            NSPoint(x: visible.maxX, y: visible.midY), side: .right, visibleFrame: visible))
        XCTAssertFalse(MirrorPanelController.isCursorNearPocketEdge(
            NSPoint(x: visible.maxX - edge - 1, y: visible.midY), side: .right, visibleFrame: visible))
        XCTAssertFalse(MirrorPanelController.isCursorNearPocketEdge(
            NSPoint(x: visible.maxX - 1, y: visible.midY), side: .left, visibleFrame: visible))
        XCTAssertTrue(MirrorPanelController.isCursorNearPocketEdge(
            NSPoint(x: visible.minX + edge, y: visible.midY), side: .left, visibleFrame: visible))
        XCTAssertTrue(MirrorPanelController.isCursorNearPocketEdge(
            NSPoint(x: visible.minX, y: visible.midY), side: .left, visibleFrame: visible))
        XCTAssertFalse(MirrorPanelController.isCursorNearPocketEdge(
            NSPoint(x: visible.minX + edge + 1, y: visible.midY), side: .left, visibleFrame: visible))
        XCTAssertFalse(MirrorPanelController.isCursorNearPocketEdge(
            NSPoint(x: visible.maxX, y: visible.maxY + 10), side: .right, visibleFrame: visible))
    }

    func testMirrorSettingsDefaultsAndQualitySizeMapping() {
        let suite = UserDefaults(suiteName: "MirrorGateTests.\(UUID().uuidString)")!
        let model = AppModel(adb: MockAdbRunner(), defaults: suite, startsControlServer: false)

        XCTAssertTrue(model.isMirrorHoverFocusEnabled)
        XCTAssertTrue(model.isMirrorScreenOffEnabled)
        XCTAssertTrue(model.isMirrorAlwaysOnTop)
        XCTAssertEqual(model.mirrorQualityRaw, "auto")
        XCTAssertEqual(model.mirrorSizeRaw, "m")
        XCTAssertTrue(model.isMirrorAutoPocketEnabled)
        XCTAssertFalse(model.isMirrorPocketAlwaysEnabled)
        XCTAssertTrue(model.isMirrorPocketAutoHideEnabled)
        XCTAssertEqual(model.mirrorPocketAutoHideDelay, 5)
        XCTAssertFalse(model.isMirrorPocketed)
        XCTAssertEqual(model.mirrorWindowHeight, 540)
        XCTAssertFalse(model.isMirrorLowPower)
        XCTAssertFalse(model.isMirrorMicForwardingEnabled)

        model.mirrorSizeRaw = "s"
        XCTAssertEqual(model.mirrorWindowHeight, 440)
        model.mirrorSizeRaw = "l"
        XCTAssertEqual(model.mirrorWindowHeight, 660)

        model.mirrorQualityRaw = "saver"
        XCTAssertTrue(model.isMirrorLowPower)
        model.mirrorQualityRaw = "high"
        XCTAssertFalse(model.isMirrorLowPower)

        // New pocket settings persist across a reload.
        model.isMirrorAutoPocketEnabled = false
        model.isMirrorPocketAlwaysEnabled = true
        model.isMirrorPocketAutoHideEnabled = false
        model.mirrorPocketAutoHideDelay = 15
        let reloaded = AppModel(adb: MockAdbRunner(), defaults: suite, startsControlServer: false)
        XCTAssertFalse(reloaded.isMirrorAutoPocketEnabled)
        XCTAssertTrue(reloaded.isMirrorPocketAlwaysEnabled)
        XCTAssertFalse(reloaded.isMirrorPocketAutoHideEnabled)
        XCTAssertEqual(reloaded.mirrorPocketAutoHideDelay, 15)
    }

    /// Rotation resize: the long side stays 540 in both orientations
    /// (same footprint, rotated), shrunk to fit a small screen.
    func testFittedSizePortraitLandscapeAndClamp() {
        let big = NSSize(width: 1512, height: 982)
        let portrait = MirrorPanelController.fittedSize(
            aspect: 1080.0 / 2400.0, preferredLongSide: 540, available: big)
        XCTAssertEqual(portrait.height, 540, accuracy: 1)
        XCTAssertEqual(portrait.width, 252, accuracy: 1)

        let landscape = MirrorPanelController.fittedSize(
            aspect: 2400.0 / 1080.0, preferredLongSide: 540, available: big)
        XCTAssertEqual(landscape.width, 540, accuracy: 1)
        XCTAssertEqual(landscape.height, 252, accuracy: 1)

        let clamped = MirrorPanelController.fittedSize(
            aspect: 2400.0 / 1080.0, preferredLongSide: 540,
            available: NSSize(width: 500, height: 700))
        XCTAssertEqual(clamped.width, 500, accuracy: 1)
        XCTAssertEqual(clamped.height, 234, accuracy: 1)
    }

    func testDeviceTelemetryDecodesLockState() throws {
        let data = CborCodec.encode([
            "bat": 80,
            "chg": false,
            "rng": 2,
            "nc": 0,
            "scr": true,
            "lck": true
        ])
        let telemetry = try XCTUnwrap(DeviceTelemetry(cborData: data))
        XCTAssertEqual(telemetry.isLocked, true)
    }

    func testIsFrameBlackDetectsBlackVsLitBgraBuffers() throws {
        var blackBuf: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &blackBuf),
            kCVReturnSuccess)
        let black = try XCTUnwrap(blackBuf)
        CVPixelBufferLockBaseAddress(black, [])
        if let base = CVPixelBufferGetBaseAddress(black) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(black) * 16)
        }
        CVPixelBufferUnlockBaseAddress(black, [])
        XCTAssertTrue(MirrorSession.isFrameBlack(black))

        var litBuf: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, nil, &litBuf),
            kCVReturnSuccess)
        let lit = try XCTUnwrap(litBuf)
        CVPixelBufferLockBaseAddress(lit, [])
        if let base = CVPixelBufferGetBaseAddress(lit) {
            memset(base, 128, CVPixelBufferGetBytesPerRow(lit) * 16)
        }
        CVPixelBufferUnlockBaseAddress(lit, [])
        XCTAssertFalse(MirrorSession.isFrameBlack(lit))
    }

    // MARK: - Black-frame tuning (ChatGPT / X dark UI false positives)

    private func makeBGRA(width: Int, height: Int, fill: UInt8) throws -> CVPixelBuffer {
        var raw: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &raw),
            kCVReturnSuccess)
        let buffer = try XCTUnwrap(raw)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, Int32(fill), CVPixelBufferGetBytesPerRow(buffer) * height)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func paintBGRA(
        _ buffer: CVPixelBuffer, x: Int, y: Int, w: Int, h: Int, value: UInt8
    ) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        for row in y..<(y + h) {
            for col in x..<(x + w) {
                let offset = row * stride + col * 4
                ptr[offset] = value
                ptr[offset + 1] = value
                ptr[offset + 2] = value
                ptr[offset + 3] = 255
            }
        }
    }

    /// ChatGPT dark mode (measured on device): pure-black middle, live UI
    /// only in a top bar and the bottom input pill. The old 20/40/60/80%
    /// grid landed entirely on black and flagged Private Screen.
    func testChatGPTLikeEdgeBandsAreNotBlack() throws {
        let buffer = try makeBGRA(width: 120, height: 120, fill: 0)
        paintBGRA(buffer, x: 0, y: 6, w: 120, h: 9, value: 255) // top bar ~5-12%
        paintBGRA(buffer, x: 0, y: 105, w: 120, h: 10, value: 255) // input pill ~87-95%
        XCTAssertFalse(MirrorSession.isFrameBlack(buffer))
    }

    /// X dark mode (measured on device): pure-black middle, sparse white
    /// icons/text at the very bottom. Tier-2 stride scan must catch what
    /// the sparse tier-1 grid points miss.
    func testXLikeSparseBottomContentIsNotBlack() throws {
        let buffer = try makeBGRA(width: 120, height: 120, fill: 0)
        paintBGRA(buffer, x: 6, y: 108, w: 8, h: 8, value: 255)
        XCTAssertFalse(MirrorSession.isFrameBlack(buffer))
    }

    /// System bars stay rendered over FLAG_SECURE black, so content in
    /// only the top status bar / bottom gesture bar must not clear it.
    func testBarsOnlyContentIsStillBlack() throws {
        let buffer = try makeBGRA(width: 120, height: 120, fill: 0)
        paintBGRA(buffer, x: 0, y: 0, w: 120, h: 6, value: 255)
        paintBGRA(buffer, x: 0, y: 116, w: 120, h: 4, value: 255)
        XCTAssertTrue(MirrorSession.isFrameBlack(buffer))
    }

    func testPureBlackAndVideoRangeBlackAreBlack() throws {
        let bgra = try makeBGRA(width: 120, height: 120, fill: 0)
        XCTAssertTrue(MirrorSession.isFrameBlack(bgra))

        var raw: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault, 120, 120,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &raw),
            kCVReturnSuccess)
        let video = try XCTUnwrap(raw)
        CVPixelBufferLockBaseAddress(video, [])
        if let base = CVPixelBufferGetBaseAddressOfPlane(video, 0) {
            memset(
                base, 16,
                CVPixelBufferGetBytesPerRowOfPlane(video, 0)
                    * CVPixelBufferGetHeightOfPlane(video, 0))
        }
        CVPixelBufferUnlockBaseAddress(video, [])
        XCTAssertTrue(MirrorSession.isFrameBlack(video), "video-range black is Y=16")
    }

    /// Real fl= lines captured on device; neither app sets FLAG_SECURE.
    func testFocusedWindowSecureParser() {
        XCTAssertEqual(
            MirrorSession.focusedWindowSecure(
                flagsOutput: "      fl=LAYOUT_IN_SCREEN LAYOUT_INSET_DECOR SPLIT_TOUCH HARDWARE_ACCELERATED DRAWS_SYSTEM_BAR_BACKGROUNDS"),
            false)
        XCTAssertEqual(
            MirrorSession.focusedWindowSecure(
                flagsOutput: "      fl=KEEP_SCREEN_ON LAYOUT_IN_SCREEN SECURE FULLSCREEN"),
            true)
        XCTAssertNil(MirrorSession.focusedWindowSecure(flagsOutput: "unknown"))
        XCTAssertNil(MirrorSession.focusedWindowSecure(flagsOutput: ""))
    }

    func testTouchGestureStateThreeTapAndTwoHold() {
        typealias Sample = MirrorTouchGestureState.TouchSample
        var state = MirrorTouchGestureState()

        // Quick 3-finger tap fires once on lift.
        let s1 = Sample(id: 1, position: CGPoint(x: 0.3, y: 0.5))
        let s2 = Sample(id: 2, position: CGPoint(x: 0.5, y: 0.5))
        let s3 = Sample(id: 3, position: CGPoint(x: 0.7, y: 0.5))
        XCTAssertEqual(state.update(touching: [s1, s2], at: 10.0).hold, .arm)
        XCTAssertEqual(state.update(touching: [s1, s2, s3], at: 10.02).hold, .cancel)
        let lift = state.update(touching: [], at: 10.12)
        XCTAssertEqual(lift.event, .threeFingerTap)
        XCTAssertEqual(lift.hold, .none)

        // Drifting 3-finger swipe does NOT fire tap.
        _ = state.update(touching: [s1, s2, s3], at: 20.0)
        let moved3 = Sample(id: 3, position: CGPoint(x: 0.85, y: 0.5))
        _ = state.update(touching: [s1, s2, moved3], at: 20.05)
        XCTAssertNil(state.update(touching: [], at: 20.12).event)

        // Two-finger still hold arms once; drift cancels it.
        XCTAssertEqual(state.update(touching: [s1, s2], at: 30.0).hold, .arm)
        XCTAssertEqual(state.update(touching: [s1, s2], at: 30.1).hold, .none)
        let moved2 = Sample(id: 2, position: CGPoint(x: 0.6, y: 0.5))
        XCTAssertEqual(state.update(touching: [s1, moved2], at: 30.2).hold, .cancel)
        XCTAssertNil(state.update(touching: [], at: 30.3).event)
    }

    func testTouchGestureStateTwoFingerSwipe() {
        typealias Sample = MirrorTouchGestureState.TouchSample
        var state = MirrorTouchGestureState()
        let a = Sample(id: 1, position: CGPoint(x: 0.7, y: 0.5))
        let b = Sample(id: 2, position: CGPoint(x: 0.6, y: 0.55))
        // Two fingers move left past the threshold, lift -> negative dx.
        _ = state.update(touching: [a, b], at: 10.0)
        let a2 = Sample(id: 1, position: CGPoint(x: 0.45, y: 0.5))
        let b2 = Sample(id: 2, position: CGPoint(x: 0.35, y: 0.56))
        _ = state.update(touching: [a2, b2], at: 10.08)
        let left = state.update(touching: [], at: 10.12)
        guard let swipeEvent = left.event,
              case .twoFingerSwipe(let dx, let dy) = swipeEvent else {
            return XCTFail("expected two-finger swipe, got \(String(describing: left.event))")
        }
        XCTAssertEqual(dx, -0.25, accuracy: 0.01)
        XCTAssertEqual(dy, 0.005, accuracy: 0.01)

        // Mostly vertical two-finger move down: negative dy (normalized).
        _ = state.update(touching: [a, b], at: 20.0)
        let down = Sample(id: 1, position: CGPoint(x: 0.71, y: 0.2))
        let down2 = Sample(id: 2, position: CGPoint(x: 0.61, y: 0.25))
        _ = state.update(touching: [down, down2], at: 20.08)
        let downLift = state.update(touching: [], at: 20.12)
        guard let downEvent = downLift.event,
              case .twoFingerSwipe(let downDx, let downDy) = downEvent else {
            return XCTFail("expected vertical swipe, got \(String(describing: downLift.event))")
        }
        XCTAssertEqual(downDx, 0.01, accuracy: 0.01)
        XCTAssertEqual(downDy, -0.3, accuracy: 0.01)

        // Mostly vertical two-finger move up: positive dy.
        _ = state.update(touching: [a, b], at: 30.0)
        let up = Sample(id: 1, position: CGPoint(x: 0.71, y: 0.75))
        let up2 = Sample(id: 2, position: CGPoint(x: 0.61, y: 0.8))
        _ = state.update(touching: [up, up2], at: 30.08)
        let upLift = state.update(touching: [], at: 30.12)
        guard let upEvent = upLift.event,
              case .twoFingerSwipe(let upDx, let upDy) = upEvent else {
            return XCTFail("expected vertical swipe up, got \(String(describing: upLift.event))")
        }
        XCTAssertEqual(upDx, 0.01, accuracy: 0.01)
        XCTAssertEqual(upDy, 0.25, accuracy: 0.01)
    }

    func testMirrorTopEdgeGesturesAndSizeSteps() {
        XCTAssertTrue(MirrorPanelController.isInTopGestureBand(screenY: 922, panelMaxY: 922))
        XCTAssertTrue(MirrorPanelController.isInTopGestureBand(screenY: 914, panelMaxY: 922))
        XCTAssertFalse(MirrorPanelController.isInTopGestureBand(screenY: 913, panelMaxY: 922))

        XCTAssertEqual(MirrorPanelController.topSwipeAction(dx: -0.2, dy: 0.01), .snap(.left))
        XCTAssertEqual(MirrorPanelController.topSwipeAction(dx: 0.2, dy: -0.01), .snap(.right))
        XCTAssertEqual(MirrorPanelController.topSwipeAction(dx: 0.01, dy: 0.2), .resize(1))
        XCTAssertEqual(MirrorPanelController.topSwipeAction(dx: 0.01, dy: -0.2), .resize(-1))
        XCTAssertEqual(MirrorPanelController.topSwipeAction(dx: 0.02, dy: 0.02), .none)

        XCTAssertEqual(AppModel.resizedMirrorSizeRaw("s", direction: 1), "m")
        XCTAssertEqual(AppModel.resizedMirrorSizeRaw("m", direction: 1), "l")
        XCTAssertEqual(AppModel.resizedMirrorSizeRaw("l", direction: 1), "l")
        XCTAssertEqual(AppModel.resizedMirrorSizeRaw("l", direction: -1), "m")
        XCTAssertEqual(AppModel.resizedMirrorSizeRaw("s", direction: -1), "s")
    }

    func testMirrorUsageGateSeenOnlyAfterMarkSeen() {
        let suite = UserDefaults(suiteName: "MirrorGateTests.\(UUID().uuidString)")!
        let gate = MirrorUsageGate(defaults: suite)
        XCTAssertFalse(gate.hasSeen)
        gate.markSeen()
        XCTAssertTrue(gate.hasSeen)
        XCTAssertTrue(MirrorUsageGate(defaults: suite).hasSeen)
        gate.reset()
        XCTAssertFalse(gate.hasSeen)
    }

    func testMirrorUsagePanelCentersOnScreen() {
        let visible = NSRect(x: 100, y: 50, width: 1512, height: 950)
        let origin = MirrorUsagePanelController.centeredOrigin(
            size: MirrorUsageView.sheetSize, visibleFrame: visible)
        XCTAssertEqual(origin.x, visible.midX - MirrorUsageView.sheetSize.width / 2, accuracy: 0.5)
        XCTAssertEqual(origin.y, visible.midY - MirrorUsageView.sheetSize.height / 2, accuracy: 0.5)

        // Oversized sheet clamps inside the visible frame, never offscreen.
        let clamped = MirrorUsagePanelController.centeredOrigin(
            size: NSSize(width: 2000, height: 2000), visibleFrame: visible)
        XCTAssertEqual(clamped.x, 100, accuracy: 0.5)
        XCTAssertEqual(clamped.y, 50, accuracy: 0.5)
    }

    @MainActor
    func testPendingDeviceRestorePersistsAcrossDisconnectAndClearsOnSuccess() async {
        let suite = UserDefaults(suiteName: "MirrorGateTests.\(UUID().uuidString)")!
        suite.set(true, forKey: MirrorSession.rotationDirtyKey)
        suite.set("0", forKey: MirrorSession.priorAutoRotateKey)
        suite.set("1", forKey: ScrcpyStreamEngine.imeRestoreKey)
        let adb = MockAdbRunner()
        var currentSerial: String? = nil
        let session = MirrorSession(adb: adb, defaults: suite, serial: { currentSerial })

        // ADB still down: flags stay dirty and no shell command runs.
        XCTAssertTrue(session.hasPendingDeviceRestore)
        session.restorePendingDeviceState()
        await Task.yield()
        XCTAssertTrue(suite.bool(forKey: MirrorSession.rotationDirtyKey))
        XCTAssertEqual(suite.string(forKey: ScrcpyStreamEngine.imeRestoreKey), "1")
        XCTAssertTrue(adb.shellCommands.isEmpty)

        // ADB reconnects, but shell fails: flags stay dirty for retry.
        currentSerial = "192.168.1.2:37123"
        adb.shellErrorForCommand = { _ in NSError(domain: "test", code: 1) }
        session.restorePendingDeviceState()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(suite.bool(forKey: MirrorSession.rotationDirtyKey))
        XCTAssertEqual(suite.string(forKey: ScrcpyStreamEngine.imeRestoreKey), "1")

        // ADB succeeds: frees rotation, preserves prior auto-rotate=0, restores IME, clears flags.
        adb.shellErrorForCommand = nil
        session.restorePendingDeviceState()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(suite.bool(forKey: MirrorSession.rotationDirtyKey))
        XCTAssertNil(suite.string(forKey: MirrorSession.priorAutoRotateKey))
        XCTAssertNil(suite.string(forKey: ScrcpyStreamEngine.imeRestoreKey))
        XCTAssertFalse(session.hasPendingDeviceRestore)
        XCTAssertTrue(adb.shellCommands.contains([
            "cmd window set-ignore-orientation-request false; cmd window user-rotation free; settings put system accelerometer_rotation 0"
        ]))
        XCTAssertTrue(adb.shellCommands.contains([
            "settings put secure show_ime_with_hard_keyboard 1"
        ]))

        // Unset prior IME ("null") deletes the secure setting instead of writing "null".
        suite.set("null", forKey: ScrcpyStreamEngine.imeRestoreKey)
        session.restorePendingDeviceState()
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(suite.string(forKey: ScrcpyStreamEngine.imeRestoreKey))
        XCTAssertTrue(adb.shellCommands.contains([
            "settings delete secure show_ime_with_hard_keyboard"
        ]))
    }

    /// Mic capture: mono float input becomes s16le stereo 48 kHz PCM and the
    /// tunnel frame prefixes the payload with a BE u32 byte count.
    func testMicCaptureConvertsToPcm16StereoAndFrames() throws {
        let mono = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48000,
            channels: 1, interleaved: false))
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 480))
        input.frameLength = 480
        let channel = try XCTUnwrap(input.floatChannelData?[0])
        for index in 0..<480 {
            channel[index] = index.isMultiple(of: 2) ? 0.5 : -0.5
        }
        let converter = try XCTUnwrap(MirrorMicCapture.makeConverter(from: mono))
        let pcm = try XCTUnwrap(MirrorMicCapture.convert(input, converter: converter))
        XCTAssertGreaterThan(pcm.count, 0)
        XCTAssertEqual(pcm.count % 4, 0)
        let samples: [Int16] = pcm.withUnsafeBytes { raw in
            (0..<(pcm.count / 2)).map {
                Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))
            }
        }
        let first = try XCTUnwrap(samples.firstIndex(where: { $0 != 0 }))
        XCTAssertEqual(Int(samples[first]), 16384, accuracy: 10)
        XCTAssertEqual(samples[first], samples[first + 1])

        XCTAssertEqual(MirrorMicCapture.frame(Data([1, 2, 3])), Data([0, 0, 0, 3, 1, 2, 3]))
        XCTAssertTrue(MirrorMicCapture.frame(Data()).isEmpty)
    }

    func testMicCaptureResamples44kContinuously() throws {
        let inputFormat = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 44100,
            channels: 1, interleaved: false))
        let converter = try XCTUnwrap(MirrorMicCapture.makeConverter(from: inputFormat))
        var allSamples: [Int16] = []
        let freq = 440.0
        for block in 0..<2 {
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: 1024))
            input.frameLength = 1024
            let channel = try XCTUnwrap(input.floatChannelData?[0])
            for i in 0..<1024 {
                let sampleIndex = block * 1024 + i
                channel[i] = Float(sin(2.0 * .pi * freq * Double(sampleIndex) / 44100.0) * 0.5)
            }
            let pcm = try XCTUnwrap(MirrorMicCapture.convert(input, converter: converter))
            XCTAssertEqual(pcm.count % 4, 0)
            pcm.withUnsafeBytes { raw in
                for byteOffset in stride(from: 0, to: pcm.count, by: 4) {
                    allSamples.append(Int16(littleEndian: raw.loadUnaligned(
                        fromByteOffset: byteOffset, as: Int16.self)))
                }
            }
        }
        // ~2048 frames @ 44.1kHz -> ~2229 frames @ 48kHz.
        XCTAssertGreaterThan(allSamples.count, 2100)
        // Check adjacent-sample delta after initial filter warm-up: smooth 440 Hz
        // sine at 48 kHz changes by at most ~950 per sample (no boundary step).
        let steady = Array(allSamples.dropFirst(32))
        var maxDelta = 0
        for i in 1..<steady.count {
            maxDelta = max(maxDelta, abs(Int(steady[i]) - Int(steady[i - 1])))
        }
        XCTAssertLessThan(maxDelta, 1500)
    }

    func testMicLevelComputationFromS16LePcm() {
        XCTAssertEqual(MirrorMicCapture.normalizedLevel(fromS16Le: Data()), 0)
        let silence = Data(repeating: 0, count: 64)
        XCTAssertEqual(MirrorMicCapture.normalizedLevel(fromS16Le: silence), 0)

        var speech = Data()
        for i in 0..<64 {
            let val: Int16 = i.isMultiple(of: 2) ? 4096 : -4096
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { speech.append(contentsOf: $0) }
        }
        let speechLevel = MirrorMicCapture.normalizedLevel(fromS16Le: speech)
        XCTAssertGreaterThan(speechLevel, 0.4)
        XCTAssertLessThan(speechLevel, 0.9)

        var peak = Data()
        for _ in 0..<32 {
            var le = Int16.max.littleEndian
            withUnsafeBytes(of: &le) { peak.append(contentsOf: $0) }
        }
        XCTAssertEqual(MirrorMicCapture.normalizedLevel(fromS16Le: peak), 1.0, accuracy: 0.001)
    }

    func testVoipFramesDrainCompleteAndKeepPartialTail() {
        var buffer = MirrorMicCapture.frame(Data([1, 2, 3, 4]))
            + MirrorMicCapture.frame(Data([5, 6]))
        XCTAssertEqual(
            ScrcpyStreamEngine.drainVoipFrames(buffer: &buffer),
            [Data([1, 2, 3, 4]), Data([5, 6])])
        XCTAssertTrue(buffer.isEmpty)

        // Split delivery: nothing drains until the frame completes.
        buffer = MirrorMicCapture.frame(Data([7, 8, 9])).prefix(5)
        XCTAssertTrue(ScrcpyStreamEngine.drainVoipFrames(buffer: &buffer).isEmpty)
        buffer.append(Data([8, 9]))
        XCTAssertEqual(ScrcpyStreamEngine.drainVoipFrames(buffer: &buffer), [Data([7, 8, 9])])

        // Bad length clears the buffer instead of wedging the lane.
        buffer = Data(repeating: 0xFF, count: 8)
        XCTAssertTrue(ScrcpyStreamEngine.drainVoipFrames(buffer: &buffer).isEmpty)
        XCTAssertTrue(buffer.isEmpty)
    }

    @MainActor
    func testMirrorMicForwardingDefaultsOffAndPersists() {
        let suite = UserDefaults(suiteName: "MirrorGateTests.\(UUID().uuidString)")!
        let model = AppModel(adb: MockAdbRunner(), defaults: suite, startsControlServer: false)
        XCTAssertFalse(model.isMirrorMicForwardingEnabled)
        model.isMirrorMicForwardingEnabled = true
        let relaunched = AppModel(adb: MockAdbRunner(), defaults: suite, startsControlServer: false)
        XCTAssertTrue(relaunched.isMirrorMicForwardingEnabled)
    }

    // MARK: - Single-app mirror mode

    func testMirrorTargetResolutionOrderAndFallback() {
        XCTAssertEqual(
            MirrorTarget.resolve(foreground: "com.whatsapp", previous: "com.instagram"),
            "com.whatsapp")
        // Launcher/SystemUI never becomes the single-app target; previous app does.
        XCTAssertEqual(
            MirrorTarget.resolve(foreground: "com.android.launcher3", previous: "com.whatsapp"),
            "com.whatsapp")
        XCTAssertEqual(
            MirrorTarget.resolve(foreground: "com.android.systemui", previous: "com.whatsapp"),
            "com.whatsapp")
        // No telemetry -> nil. Screen-off last app still resolves (picker
        // shows it as "Last opened"; caller gates display on screen state).
        XCTAssertEqual(MirrorTarget.resolve(
            foreground: "com.whatsapp", previous: nil), "com.whatsapp")
        XCTAssertNil(MirrorTarget.resolve(
            foreground: nil, previous: "com.android.launcher3"))
        XCTAssertNil(MirrorTarget.resolve(foreground: nil, previous: nil))
    }

    func testMirrorTargetRejectsUnsafePackageNames() {
        let bad = [
            "com.whatsapp; rm -rf /", "com.whatsapp && id", "com.whatsapp\n",
            "$(whoami)", "whatsapp", "com..whatsapp", "1com.app", "com.whatsapp'",
            "com.whatsapp `id`", "com.whatsapp|x"
        ]
        for name in bad {
            XCTAssertFalse(MirrorTarget.isValidPackageName(name), name)
        }
        XCTAssertTrue(MirrorTarget.isValidPackageName("com.whatsapp"))
        XCTAssertTrue(MirrorTarget.isValidPackageName("com.google.android.apps.messaging"))
    }

    func testServerCommandFullAndSingleAppModes() {
        let full = ScrcpyStreamEngine.serverCommand(
            version: "5.0.1", scidHex: "0a1b2c3d", bitRate: 5_000_000, maxFps: 60,
            singleApp: false)
        XCTAssertFalse(full.contains("new_display"))
        XCTAssertTrue(full.contains("audio_source=playback"))
        XCTAssertTrue(full.contains("stay_awake=true"))
        XCTAssertTrue(full.contains("scid=0a1b2c3d"))
        XCTAssertTrue(full.hasSuffix(
            "clipboard_autosync=true > /data/local/tmp/scrcpy.log 2>&1 & echo started"))

        let single = ScrcpyStreamEngine.serverCommand(
            version: "5.0.1", scidHex: "0a1b2c3d", bitRate: 5_000_000, maxFps: 60,
            singleApp: true)
        XCTAssertTrue(single.contains("stay_awake=false"))
        XCTAssertTrue(single.contains("audio_source=playback"))
        XCTAssertTrue(single.contains(
            "clipboard_autosync=true new_display= vd_system_decorations=false vd_destroy_content=true"))
        XCTAssertTrue(single.hasSuffix("> /data/local/tmp/scrcpy.log 2>&1 & echo started"))

        let keep = ScrcpyStreamEngine.serverCommand(
            version: "5.0.1", scidHex: "0a1b2c3d", bitRate: 5_000_000, maxFps: 60,
            singleApp: true, destroyContentOnClose: false)
        XCTAssertTrue(keep.contains("vd_destroy_content=false"))

        let audioOnly = ScrcpyStreamEngine.serverCommand(
            version: "5.0.1", scidHex: "0a1b2c3d", bitRate: 5_000_000, maxFps: 60,
            singleApp: false, audioOnly: true)
        XCTAssertTrue(audioOnly.contains("video=false"))
        XCTAssertTrue(audioOnly.contains("audio=true"))
        XCTAssertTrue(audioOnly.contains("audio_source=playback"))
        XCTAssertTrue(audioOnly.contains("control=false"))
        XCTAssertTrue(audioOnly.contains("stay_awake=false"))
        XCTAssertTrue(audioOnly.contains("send_dummy_byte=false"))
        XCTAssertTrue(audioOnly.contains("send_device_meta=false"))
        XCTAssertFalse(audioOnly.contains("new_display"))
    }

    func testStartAppControlMessageEncoding() {
        let payload = Array("com.whatsapp".utf8)
        var expected = Data([16, UInt8(payload.count)])
        expected.append(contentsOf: payload)
        XCTAssertEqual(ScrcpyControlMessage.startApp(package: "com.whatsapp"), expected)
    }

    func testMirrorShortcutStoreAndConflictWarnings() {
        let suite = "in.sj010.adbble.tests.shortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ShortcutStore(defaults: defaults)
        XCTAssertTrue(store.isMirrorDefault(.pocket))

        let cmdComma = ShortcutChord(keyCode: 43, modifiers: UInt32(cmdKey))
        store.setMirror(cmdComma, for: .pocket)
        XCTAssertEqual(store.mirrorChord(for: .pocket), cmdComma)
        XCTAssertTrue(store.conflictTitles(for: .mirror(.pocket)).contains("Quick Settings (fixed)"))

        let globalMirror = store.chord(for: .mirror)
        store.setMirror(globalMirror, for: .close)
        XCTAssertTrue(store.conflictTitles(for: .mirror(.close)).contains("Mirror / Pocket (Global)"))

        store.resetAllMirror()
        XCTAssertTrue(store.isMirrorDefault(.pocket))
        XCTAssertTrue(store.isMirrorDefault(.close))
    }

    func testEngineRejectsInvalidSingleAppPackage() throws {
        let engine = ScrcpyStreamEngine(adb: MockAdbRunner())
        XCTAssertThrowsError(try engine.start(
            install: ScrcpyInstall(path: "/nonexistent/scrcpy", version: "5.0.1"),
            serial: "192.168.1.2:37123",
            singleAppPackage: "com.whatsapp;id",
            onExit: { _ in },
            onFrame: { _ in })) { error in
            XCTAssertEqual((error as? ScrcpyStreamEngine.StreamError), .invalidPackage)
        }
    }

    func testTelemetryDecodesUsageRankedApps() throws {
        let data = CborCodec.encode([
            "used": [
                ["pkg": "com.whatsapp", "label": "WhatsApp", "min": Int64(120)],
                ["pkg": "com.instagram.android", "label": "Instagram", "min": Int64(30)]
            ]
        ])
        let telemetry = try XCTUnwrap(DeviceTelemetry(cborData: data))
        XCTAssertEqual(telemetry.topUsedApps.map(\.package), ["com.whatsapp", "com.instagram.android"])
        XCTAssertEqual(telemetry.topUsedApps.first?.label, "WhatsApp")
        XCTAssertEqual(telemetry.topUsedApps.first?.foregroundMinutes, 120)
        XCTAssertEqual(telemetry.topUsedApps.last?.foregroundMinutes, 30)
    }

    /// Screenshot chord saves a PNG on disk named like Mac screenshots and
    /// numbers same-second collisions instead of overwriting.
    func testScreenshotWriteNumbersCollisions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("screenshot-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let date = Date(timeIntervalSince1970: 0)
        let first = try MirrorSession.writeScreenshot(png, directory: dir, date: date)
        let second = try MirrorSession.writeScreenshot(png, directory: dir, date: date)
        XCTAssertTrue(first.lastPathComponent.hasPrefix("Screenshot "))
        XCTAssertEqual(first.pathExtension, "png")
        XCTAssertEqual(
            second.lastPathComponent,
            first.deletingPathExtension().lastPathComponent + " 2.png")
        XCTAssertEqual(try Data(contentsOf: first), png)
    }

    func testMacScreenshotDirectoryExpandsAndFallsBack() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("screencap-loc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suiteName = "MirrorGateTests.screencap.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }

        suite.set(dir.path, forKey: "location")
        XCTAssertEqual(
            MirrorSession.macScreenshotDirectory(suite: suite).standardizedFileURL,
            dir.standardizedFileURL)

        suite.set(dir.appendingPathComponent("missing").path, forKey: "location")
        let fallback = MirrorSession.macScreenshotDirectory(suite: suite)
        XCTAssertEqual(fallback.lastPathComponent, "Desktop")
    }

    func testForegroundPackageParsesDumpsysAndFiltersLauncher() {
        let appOut = """
            topResumedActivity=ActivityRecord{884c89c u0 com.t3tools.t3code/.MainActivity t86473}
        """
        XCTAssertEqual(MirrorTarget.foregroundPackage(fromDumpsys: appOut), "com.t3tools.t3code")

        let launcherOut = """
            topResumedActivity=ActivityRecord{1234 u0 com.android.launcher3/.Launcher t1}
        """
        XCTAssertNil(MirrorTarget.foregroundPackage(fromDumpsys: launcherOut))
    }

    func testTargetImeValueForSingleAppVsFullMirror() {
        XCTAssertEqual(ScrcpyStreamEngine.targetImeValue(singleApp: false), "0")
        XCTAssertEqual(ScrcpyStreamEngine.targetImeValue(singleApp: true), "1")
    }

    @MainActor
    func testIdlePocketPhaseIsIdleAndNotLaunching() {
        let suite = UserDefaults(suiteName: "MirrorGateTests.\(UUID().uuidString)")!
        let session = MirrorSession(adb: MockAdbRunner(), defaults: suite, serial: { nil })
        XCTAssertEqual(session.phase, .checking)
        session.startWhenReady = true
        session.markPocketIdle()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(session.startWhenReady)
        XCTAssertFalse(session.isMirroring)
    }

    @MainActor
    func testStopFromCheckingLeavesIdleNotChecking() {
        let suite = UserDefaults(suiteName: "MirrorGateTests.\(UUID().uuidString)")!
        let session = MirrorSession(adb: MockAdbRunner(), defaults: suite, serial: { nil })
        XCTAssertEqual(session.phase, .checking)
        session.stop()
        XCTAssertEqual(session.phase, .idle)
    }
}
