import XCTest
@testable import AdbBle

/// Pure mapping/timer/format logic behind the macOS 27.3 Live Activities;
/// the ActivityKit calls themselves need a live system and are not unit-tested.
@available(macOS 27.3, *)
final class LiveActivityTests: XCTestCase {
    private func transfer(
        phase: TransferState.Phase,
        total: Int64 = 200,
        done: Int64 = 50,
        installURL: URL? = nil
    ) -> TransferState {
        TransferState(
            direction: .outgoing,
            displayName: "clip.mov",
            isFolder: false,
            itemCount: 1,
            totalBytes: total,
            completedBytes: done,
            phase: phase,
            installURL: installURL
        )
    }

    func testTransferContentMapsPhases() {
        let progress = LiveActivityManager.transferContent(for: transfer(phase: .progress))
        XCTAssertEqual(progress.phase, TransferActivityPhase.progress)
        XCTAssertEqual(progress.percent, 25)
        XCTAssertEqual(progress.detailText, progress.statusText)
        XCTAssertFalse(progress.hasInstall)

        let succeeded = LiveActivityManager.transferContent(for: transfer(phase: .succeeded))
        XCTAssertEqual(succeeded.phase, TransferActivityPhase.succeeded)
        XCTAssertEqual(succeeded.detailText, "Sent to Android")

        let failed = LiveActivityManager.transferContent(
            for: transfer(phase: .failed(String(repeating: "x", count: 300))))
        XCTAssertEqual(failed.phase, TransferActivityPhase.failed)
        XCTAssertEqual(failed.detailText.count, 140)
    }

    func testTransferContentKeepsInstallOffer() {
        let content = LiveActivityManager.transferContent(
            for: transfer(phase: .succeeded, installURL: URL(fileURLWithPath: "/tmp/app.apk")))
        XCTAssertTrue(content.hasInstall)
    }

    func testLiveCallElapsed() {
        XCTAssertEqual(liveCallElapsed(0), "0:00")
        XCTAssertEqual(liveCallElapsed(7), "0:07")
        XCTAssertEqual(liveCallElapsed(95), "1:35")
        XCTAssertEqual(liveCallElapsed(3723), "1:02:03")
        XCTAssertEqual(liveCallElapsed(-5), "0:00")
    }

    func testArtFileNameRejectsTraversal() {
        XCTAssertEqual(LiveActivityArt.fileName(kind: "call", hash: "abc-123"), "call-abc-123.png")
        XCTAssertNil(LiveActivityArt.fileName(kind: "call", hash: ""))
        XCTAssertNil(LiveActivityArt.fileName(kind: "call", hash: "../evil"))
        XCTAssertNil(LiveActivityArt.fileName(kind: "call", hash: "a/b"))
    }
}
