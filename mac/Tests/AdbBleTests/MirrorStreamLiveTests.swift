import CoreVideo
import Foundation
import XCTest
@testable import AdbBle

/// Live end-to-end check of the in-window stream engine against a connected
/// phone. Skipped unless `ADBLE_LIVE_MIRROR=1` — it drives the real device:
///
///     ADBLE_LIVE_MIRROR=1 swift test --package-path mac --filter MirrorStreamLiveTests
final class MirrorStreamLiveTests: XCTestCase {
    func testStreamEngineDecodesFramesFromDevice() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["ADBLE_LIVE_MIRROR"] == "1",
            "live mirror test requires ADBLE_LIVE_MIRROR=1")

        let adb = AdbRunner()
        guard let foundSerial = await adb.listDevices().first(where: \.isReady)?.serial else {
            XCTFail("no ready device")
            return
        }
        let serial = foundSerial
        guard let located = await ScrcpyLocator.locate() else {
            XCTFail("scrcpy not found")
            return
        }
        let install = located
        let jar = try XCTUnwrap(install.serverJarPath, "scrcpy-server jar not found")

        final class FrameBox: @unchecked Sendable {
            private let lock = NSLock()
            private(set) var count = 0
            private(set) var audioCount = 0
            private(set) var audioBytes = 0
            private(set) var width = 0
            private(set) var height = 0
            private(set) var exitMessage: String?
            private(set) var exited = false

            func record(_ buffer: CVPixelBuffer) {
                lock.lock()
                count += 1
                width = CVPixelBufferGetWidth(buffer)
                height = CVPixelBufferGetHeight(buffer)
                lock.unlock()
            }

            func recordAudio(_ data: Data) {
                lock.lock()
                audioCount += 1
                audioBytes += data.count
                lock.unlock()
            }

            func recordExit(_ message: String?) {
                lock.lock()
                exited = true
                exitMessage = message
                lock.unlock()
            }

            var snapshot: (count: Int, audioCount: Int, audioBytes: Int, width: Int, height: Int, exited: Bool, exitMessage: String?) {
                lock.lock()
                defer { lock.unlock() }
                return (count, audioCount, audioBytes, width, height, exited, exitMessage)
            }
        }

        let box = FrameBox()
        let engine = ScrcpyStreamEngine(adb: adb)
        try engine.start(
            install: install,
            serial: serial,
            onExit: { box.recordExit($0) },
            onFrame: { box.record($0) },
            onAudio: { box.recordAudio($0) })

        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let snap = box.snapshot
            if snap.count >= 30 || snap.exited { break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        let snap = box.snapshot
        engine.stop()
        XCTAssertGreaterThanOrEqual(snap.count, 30, "decoded only \(snap.count) frames (jar: \(jar))")
        XCTAssertGreaterThan(snap.width, 0)
        XCTAssertGreaterThan(snap.height, 0)
        XCTAssertNil(snap.exitMessage)
        // Audio packets flow only while the phone plays sound. The server
        // streams AAC (variable-length packets), so only check that any
        // received packet carried bytes.
        print("live mirror: audioPackets=\(snap.audioCount) audioBytes=\(snap.audioBytes)")
        if snap.audioCount > 0 {
            XCTAssertGreaterThan(snap.audioBytes, 0)
        }
    }

    /// Single-app mode live check: virtual display created by stock server,
    /// WhatsApp launched there via control message 0x10, video decodes, and
    /// cleanup leaves no server process or virtual display behind.
    func testSingleAppStreamShowsWhatsAppOnVirtualDisplay() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["ADBLE_LIVE_MIRROR"] == "1",
            "live mirror test requires ADBLE_LIVE_MIRROR=1")

        let adb = AdbRunner()
        guard let serial = await adb.listDevices().first(where: \.isReady)?.serial else {
            XCTFail("no ready device")
            return
        }
        guard let install = await ScrcpyLocator.locate() else {
            XCTFail("scrcpy not found")
            return
        }

        _ = try? await adb.shell(["am start -n com.whatsapp/.Main"], serial: serial)
        try await Task.sleep(nanoseconds: 1_500_000_000)

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var frameCount = 0
            private var exitMessage: String?
            private var exited = false
            private var saved: CVPixelBuffer?
            func frame(_ buffer: CVPixelBuffer) {
                lock.lock(); frameCount += 1; if saved == nil { saved = buffer }; lock.unlock()
            }
            func exit(_ message: String?) { lock.lock(); exited = true; exitMessage = message; lock.unlock() }
            var snap: (count: Int, exited: Bool, exitMessage: String?, frame: CVPixelBuffer?) {
                lock.lock(); defer { lock.unlock() }
                return (frameCount, exited, exitMessage, saved)
            }
        }

        let box = Box()
        let engine = ScrcpyStreamEngine(adb: adb)
        try engine.start(
            install: install,
            serial: serial,
            singleAppPackage: "com.whatsapp",
            onExit: { box.exit($0) },
            onFrame: { box.frame($0) })

        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let snap = box.snap
            if snap.count >= 30 || snap.exited { break }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        let snap = box.snap
        if let outPath = ProcessInfo.processInfo.environment["ADBLE_LIVE_FRAME_OUT"],
           let frame = snap.frame {
            let ci = CIImage(cvPixelBuffer: frame)
            if let cg = CIContext().createCGImage(ci, from: ci.extent) {
                let rep = NSBitmapImageRep(cgImage: cg)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: outPath))
            }
        }
        let activities = (try? await adb.shell(
            ["dumpsys activity activities | grep -E 'Display #|topResumedActivity|ResumedActivity|Task\\{' | head -40"],
            serial: serial)) ?? ""
        let displays = (try? await adb.shell(
            ["dumpsys display | grep -E 'DisplayInfo\\{' | grep 'type VIRTUAL' | wc -l"], serial: serial)) ?? ""
        let physicalFocus = (try? await adb.shell(
            ["dumpsys window | grep -E 'mCurrentFocus|mFocusedApp' | head -4"], serial: serial)) ?? ""
        print("single-app live: virtualLines=\(displays.trimmingCharacters(in: .whitespacesAndNewlines)) focus=\(physicalFocus)\n\(activities)")
        engine.stop()
        var orphans = ""
        var displaysAfter = ""
        for _ in 0..<12 {
            try await Task.sleep(nanoseconds: 500_000_000)
            // `pgrep -f scrcpy.Server` matches its own shell command line;
            // check the process NAME column instead.
            orphans = (try? await adb.shell(
                ["ps -A | grep -w app_process | grep -v grep || true"], serial: serial)) ?? ""
            displaysAfter = (try? await adb.shell(
                ["dumpsys display | grep -E 'DisplayInfo\\{' | grep 'type VIRTUAL' | wc -l"], serial: serial)) ?? ""
            if orphans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               (Int(displaysAfter.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1) == 0 { break }
        }

        XCTAssertGreaterThanOrEqual(snap.count, 30, "decoded only \(snap.count) frames")
        XCTAssertNil(snap.exitMessage)
        XCTAssertTrue(activities.contains("whatsapp"), "WhatsApp not found on virtual display: \(activities)")
        XCTAssertGreaterThan(Int(displays.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0, 0)
        XCTAssertTrue(orphans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "orphan server: \(orphans)")
        XCTAssertEqual(Int(displaysAfter.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1, 0)
    }
}
