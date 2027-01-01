import AVFoundation
import Carbon.HIToolbox
import XCTest
@testable import AdbBle

extension MirrorGateTests {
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
        model.device.onMirrorDisplayPower = { on, delay in
            calls.append((on, delay))
        }

        // Not live, not connected -> no-op.
        model.clipboard.updatePhoneScreenState(true)
        XCTAssertTrue(calls.isEmpty)

        // Reset off, mark live + connected -> false->true schedules display off.
        model.clipboard.updatePhoneScreenState(false)
        model.link.isGattConnected = true
        model.device.setMirrorLive(true)
        model.clipboard.updatePhoneScreenState(true)
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0].0, false)
        XCTAssertEqual(calls[0].1, 0.25, accuracy: 0.001)

        // Repeated true->true does not re-trigger.
        model.clipboard.updatePhoneScreenState(true)
        XCTAssertEqual(calls.count, 1)

        // While pocketed (soft-released), waking the phone must not turn display back off.
        model.clipboard.updatePhoneScreenState(false)
        model.device.isMirrorPocketed = true
        model.clipboard.updatePhoneScreenState(true)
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

        // Settled pocket panel adds the inward reach margin for the edge tab
        // while keeping the mirror slice glued to the screen edge.
        let reach = MirrorPanelController.pocketEdgeTabReach
        let rightPanel = MirrorPanelController.pocketPanelFrame(
            layout: right, side: .right, visibleFrame: visible)
        let leftPanel = MirrorPanelController.pocketPanelFrame(
            layout: left, side: .left, visibleFrame: visible)
        XCTAssertEqual(rightPanel.width, peek + reach, accuracy: 0.5)
        XCTAssertEqual(rightPanel.maxX, visible.maxX, accuracy: 0.5)
        XCTAssertEqual(rightPanel.minX, visible.maxX - peek - reach, accuracy: 0.5)
        XCTAssertEqual(rightPanel.minY, rightClipped.minY, accuracy: 0.5)
        XCTAssertEqual(rightPanel.height, rightClipped.height, accuracy: 0.5)
        XCTAssertEqual(leftPanel.width, peek + reach, accuracy: 0.5)
        XCTAssertEqual(leftPanel.minX, visible.minX, accuracy: 0.5)
        XCTAssertEqual(leftPanel.minY, leftClipped.minY, accuracy: 0.5)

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

    /// Edge tab seats diagonally on the mirror's rounded top corner with 6pt
    /// overlap, blooming from that corner while staying inside the panel.
    func testPocketEdgeTabGeometry() {
        let visible = NSRect(x: 0, y: 0, width: 1470, height: 922)
        let size = NSSize(width: 306, height: 660)
        let peek = MirrorPanelController.pocketPeekWidth
        let reach = MirrorPanelController.pocketEdgeTabReach
        let grip = MirrorPanelController.pocketEdgeTabGrip
        let tabSize = MirrorPanelController.pocketEdgeTabSize
        let hitPad = MirrorPanelController.pocketEdgeTabHitPadding
        let cornerRadius = MirrorPanelController.pocketMirrorCornerRadius
        let outset = MirrorPanelController.pocketEdgeTabCornerOutset
        let rightPanel = MirrorPanelController.pocketPanelFrame(
            layout: MirrorPanelController.pocketLayout(
                phoneSize: size, side: .right, visibleFrame: visible),
            side: .right, visibleFrame: visible)
        let leftPanel = MirrorPanelController.pocketPanelFrame(
            layout: MirrorPanelController.pocketLayout(
                phoneSize: size, side: .left, visibleFrame: visible),
            side: .left, visibleFrame: visible)
        XCTAssertEqual(rightPanel.width, peek + reach, accuracy: 0.5)
        XCTAssertEqual(leftPanel.width, peek + reach, accuracy: 0.5)
        let radians = MirrorPanelController.pocketAngleDegrees * .pi / 180
        let cornerY = size.width * sin(radians)
        let rightCorner = NSPoint(x: rightPanel.maxX - peek, y: rightPanel.maxY - cornerY)
        let leftCorner = NSPoint(x: leftPanel.minX + peek, y: leftPanel.maxY - cornerY)
        let rightOpen = MirrorPanelController.pocketEdgeTabRect(
            phoneSize: size, side: .right, visibleFrame: visible,
            includeHitPadding: false)
        let leftOpen = MirrorPanelController.pocketEdgeTabRect(
            phoneSize: size, side: .left, visibleFrame: visible,
            includeHitPadding: false)
        XCTAssertEqual(rightOpen.width, tabSize, accuracy: 0.5)
        XCTAssertEqual(rightOpen.height, tabSize, accuracy: 0.5)
        XCTAssertEqual(rightOpen.midX, rightCorner.x - 0.866_025_403_8 * outset, accuracy: 0.5)
        XCTAssertEqual(rightOpen.midY, rightCorner.y + 0.5 * outset, accuracy: 0.5)
        XCTAssertEqual(leftOpen.width, tabSize, accuracy: 0.5)
        XCTAssertEqual(leftOpen.height, tabSize, accuracy: 0.5)
        XCTAssertEqual(leftOpen.midX, leftCorner.x + 0.866_025_403_8 * outset, accuracy: 0.5)
        XCTAssertEqual(leftOpen.midY, leftCorner.y + 0.5 * outset, accuracy: 0.5)
        // Circle and rounded mirror corner overlap by exactly the grip along
        // the corner diagonal.
        let cornerCenterOffset = cornerRadius * sqrt(2)
        let rightCornerArc = NSPoint(
            x: rightCorner.x + 0.866_025_403_8 * cornerCenterOffset,
            y: rightCorner.y - 0.5 * cornerCenterOffset)
        let rightDistance = hypot(rightOpen.midX - rightCornerArc.x, rightOpen.midY - rightCornerArc.y)
        XCTAssertEqual(rightDistance, cornerRadius + tabSize / 2 - grip, accuracy: 0.5)
        let leftCornerArc = NSPoint(
            x: leftCorner.x - 0.866_025_403_8 * cornerCenterOffset,
            y: leftCorner.y - 0.5 * cornerCenterOffset)
        let leftDistance = hypot(leftOpen.midX - leftCornerArc.x, leftOpen.midY - leftCornerArc.y)
        XCTAssertEqual(leftDistance, cornerRadius + tabSize / 2 - grip, accuracy: 0.5)
        XCTAssertTrue(rightPanel.contains(rightOpen))
        XCTAssertTrue(leftPanel.contains(leftOpen))
        let padded = MirrorPanelController.pocketEdgeTabRect(
            phoneSize: size, side: .right, visibleFrame: visible)
        XCTAssertEqual(padded.width, tabSize + 2 * hitPad, accuracy: 0.5)
        XCTAssertEqual(padded.height, tabSize + 2 * hitPad, accuracy: 0.5)
        XCTAssertEqual(padded.midX, rightOpen.midX, accuracy: 0.5)
        XCTAssertEqual(padded.midY, rightOpen.midY, accuracy: 0.5)
    }

    func testPocketWedgeHitTest() {
        let visible = NSRect(x: 0, y: 0, width: 1470, height: 922)
        let size = NSSize(width: 306, height: 660)
        let radians = MirrorPanelController.pocketAngleDegrees * .pi / 180
        let right = MirrorPanelController.pocketLayout(phoneSize: size, side: .right, visibleFrame: visible)
        let left = MirrorPanelController.pocketLayout(phoneSize: size, side: .left, visibleFrame: visible)
        let rightClipped = MirrorPanelController.pocketClippedFrame(layout: right, visibleFrame: visible)
        let leftClipped = MirrorPanelController.pocketClippedFrame(layout: left, visibleFrame: visible)
        let rightCornerY = right.frame.midY
            - (size.width / 2) * sin(radians)
            + (size.height / 2) * cos(radians)

        // Only the tilted visible corner wedge is clickable; empty transparent
        // space at the middle/bottom of the clipped bounding box passes through.
        let rightWedgePoint = NSPoint(x: visible.maxX - 10, y: rightCornerY - 30)
        XCTAssertTrue(MirrorPanelController.isPointInPocketWedge(
            rightWedgePoint, phoneSize: size, side: .right, visibleFrame: visible))
        let rightTransparentBottom = NSPoint(x: visible.maxX - 24, y: rightClipped.minY + 16)
        XCTAssertTrue(rightClipped.contains(rightTransparentBottom))
        XCTAssertFalse(MirrorPanelController.isPointInPocketWedge(
            rightTransparentBottom, phoneSize: size, side: .right, visibleFrame: visible))
        let leftWedgePoint = NSPoint(x: visible.minX + 10, y: rightCornerY - 30)
        XCTAssertTrue(MirrorPanelController.isPointInPocketWedge(
            leftWedgePoint, phoneSize: size, side: .left, visibleFrame: visible))
        let leftTransparentBottom = NSPoint(x: visible.minX + 24, y: leftClipped.minY + 16)
        XCTAssertTrue(leftClipped.contains(leftTransparentBottom))
        XCTAssertFalse(MirrorPanelController.isPointInPocketWedge(
            leftTransparentBottom, phoneSize: size, side: .left, visibleFrame: visible))
    }

    func testMirrorSettingsDefaultsAndQualitySizeMapping() {
        let suite = UserDefaults(suiteName: "MirrorGateTests.\(UUID().uuidString)")!
        let model = AppModel(adb: MockAdbRunner(), defaults: suite, startsControlServer: false)

        XCTAssertTrue(model.settings.isMirrorHoverFocusEnabled)
        XCTAssertTrue(model.settings.isMirrorScreenOffEnabled)
        XCTAssertTrue(model.settings.isMirrorAlwaysOnTop)
        XCTAssertEqual(model.settings.mirrorQualityRaw, "auto")
        XCTAssertEqual(model.settings.mirrorSizeRaw, "m")
        XCTAssertTrue(model.settings.isMirrorAutoPocketEnabled)
        XCTAssertFalse(model.settings.isMirrorPocketAlwaysEnabled)
        XCTAssertTrue(model.settings.isMirrorPocketAutoHideEnabled)
        XCTAssertEqual(model.settings.mirrorPocketAutoHideDelay, 5)
        XCTAssertFalse(model.device.isMirrorPocketed)
        XCTAssertEqual(model.device.mirrorWindowHeight, 540)
        XCTAssertFalse(model.device.isMirrorLowPower)
        XCTAssertFalse(model.settings.isMirrorMicForwardingEnabled)

        model.settings.mirrorSizeRaw = "s"
        XCTAssertEqual(model.device.mirrorWindowHeight, 440)
        model.settings.mirrorSizeRaw = "l"
        XCTAssertEqual(model.device.mirrorWindowHeight, 660)

        model.settings.mirrorQualityRaw = "saver"
        XCTAssertTrue(model.device.isMirrorLowPower)
        model.settings.mirrorQualityRaw = "high"
        XCTAssertFalse(model.device.isMirrorLowPower)

        // New pocket settings persist across a reload.
        model.settings.isMirrorAutoPocketEnabled = false
        model.settings.isMirrorPocketAlwaysEnabled = true
        model.settings.isMirrorPocketAutoHideEnabled = false
        model.settings.mirrorPocketAutoHideDelay = 15
        let reloaded = AppModel(adb: MockAdbRunner(), defaults: suite, startsControlServer: false)
        XCTAssertFalse(reloaded.settings.isMirrorAutoPocketEnabled)
        XCTAssertTrue(reloaded.settings.isMirrorPocketAlwaysEnabled)
        XCTAssertFalse(reloaded.settings.isMirrorPocketAutoHideEnabled)
        XCTAssertEqual(reloaded.settings.mirrorPocketAutoHideDelay, 15)
    }

    func testMediaRemoteInfoCurrentPosSecExtrapolation() {
        let base = MediaRemoteSource.Info(
            title: "Video", artist: "Channel", playing: true,
            posSec: 0, durSec: 600, bundleID: "net.imput.helium",
            sampleRate: 1.0, sampleTimestamp: 1000)
        XCTAssertEqual(base.currentPosSec(at: 1457), 457)
        XCTAssertEqual(base.currentPosSec(at: 2000), 600)

        let doubleSpeed = MediaRemoteSource.Info(
            title: "Video", artist: "Channel", playing: true,
            posSec: 10, durSec: 600, bundleID: "net.imput.helium",
            sampleRate: 2.0, sampleTimestamp: 1000)
        XCTAssertEqual(doubleSpeed.currentPosSec(at: 1020), 50)

        let paused = MediaRemoteSource.Info(
            title: "Video", artist: "Channel", playing: false,
            posSec: 120, durSec: 600, bundleID: "net.imput.helium",
            sampleRate: 0, sampleTimestamp: 1000)
        XCTAssertEqual(paused.currentPosSec(at: 1500), 120)

        let fractional = MediaRemoteSource.Info(
            title: "Video", artist: "Channel", playing: true,
            posSec: 10, durSec: 600, bundleID: "net.imput.helium",
            sampleRate: 1.0, sampleTimestamp: 1000, samplePos: 10.8)
        XCTAssertEqual(fractional.currentPosSec(at: 1000.3), 11)
    }

    func testStreamHoldSleepAssertionLifecycle() {
        var holdEnabled = false
        var created = 0
        var released: [UInt32] = []
        let store = StreamStore(dependencies: .init(
            isGattConnected: { true },
            isAutoVideoHandoverEnabled: { false },
            streamSendResumePos: { false },
            streamCancelOnResume: { false },
            streamOfferTTLMinutes: { 2 },
            streamIdleMinutes: { 5 },
            streamHoldSleep: { holdEnabled },
            lastMediaInfo: { nil },
            fetchMediaInfoOnce: { $0(nil) },
            refreshMediaRemote: {},
            updateMediaRemoteHelper: {},
            writeCommand: { _, _ in },
            log: { _ in }
        ))
        store.sleepAssertionProvider = {
            created += 1
            return UInt32(42 + created)
        }
        store.sleepAssertionReleaser = { released.append($0) }

        // Default off: never acquires.
        store.activeStreamName = "movie.mp4"
        store.activeStreamIsLocal = true
        store.syncSleepAssertion()
        XCTAssertEqual(created, 0)
        XCTAssertEqual(store.sleepAssertionID, 0)

        // Web-link offer never acquires even when toggle is on.
        holdEnabled = true
        store.activeStreamIsLocal = false
        store.syncSleepAssertion()
        XCTAssertEqual(created, 0)

        // Active local stream acquires once (idempotent).
        store.activeStreamIsLocal = true
        store.syncSleepAssertion()
        store.syncSleepAssertion()
        XCTAssertEqual(created, 1)
        XCTAssertEqual(store.sleepAssertionID, 43)

        // Toggle off releases immediately.
        holdEnabled = false
        store.syncSleepAssertion()
        XCTAssertEqual(released, [43])
        XCTAssertEqual(store.sleepAssertionID, 0)

        // stopStream releases held assertion.
        holdEnabled = true
        store.syncSleepAssertion()
        XCTAssertEqual(store.sleepAssertionID, 44)
        store.stopStream(sendCancel: false)
        XCTAssertEqual(released, [43, 44])
        XCTAssertEqual(store.sleepAssertionID, 0)
    }

    /// Rotation resize: the long side stays 540 in both orientations
    /// (same footprint, rotated), shrunk to fit a small screen.
}
