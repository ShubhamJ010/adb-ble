import AVFoundation
import Carbon.HIToolbox
import XCTest
@testable import AdbBle

extension MirrorGateTests {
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

    func makeBGRA(width: Int, height: Int, fill: UInt8) throws -> CVPixelBuffer {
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

    func paintBGRA(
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

        XCTAssertEqual(DeviceStore.resizedMirrorSizeRaw("s", direction: 1), "m")
        XCTAssertEqual(DeviceStore.resizedMirrorSizeRaw("m", direction: 1), "l")
        XCTAssertEqual(DeviceStore.resizedMirrorSizeRaw("l", direction: 1), "l")
        XCTAssertEqual(DeviceStore.resizedMirrorSizeRaw("l", direction: -1), "m")
        XCTAssertEqual(DeviceStore.resizedMirrorSizeRaw("s", direction: -1), "s")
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
}
