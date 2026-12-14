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
        // Audio packets flow only while the phone plays sound; when it
        // does they must be whole stereo frames (4-byte aligned).
        print("live mirror: audioPackets=\(snap.audioCount) audioBytes=\(snap.audioBytes)")
        XCTAssertEqual(snap.audioBytes % 4, 0)
    }
}
