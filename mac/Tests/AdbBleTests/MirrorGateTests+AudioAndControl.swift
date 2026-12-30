import AVFoundation
import Carbon.HIToolbox
import XCTest
@testable import AdbBle

extension MirrorGateTests {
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
        XCTAssertFalse(model.settings.isMirrorMicForwardingEnabled)
        model.settings.isMirrorMicForwardingEnabled = true
        let relaunched = AppModel(adb: MockAdbRunner(), defaults: suite, startsControlServer: false)
        XCTAssertTrue(relaunched.settings.isMirrorMicForwardingEnabled)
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
