import XCTest
@testable import AdbBle

// shortcut: NO_LIVE_ACTIVITIES builds pills-only on pre-27.3 SDKs (CI runners without SDK 27.3); drop guards when hosted runners ship Xcode 27.3.
#if !NO_LIVE_ACTIVITIES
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

    /// One row per phase: the widget keys its UI (buttons, progress, tint)
    /// off `phase`, and `detailText` is the status line it shows.
    func testTransferContentMapsEveryPhase() {
        let cases: [(state: TransferState, phase: TransferActivityPhase, detail: String)] = [
            (transfer(phase: .progress), TransferActivityPhase.progress, "Sending · 25%"),
            (transfer(phase: .installing), TransferActivityPhase.installing, "Installing…"),
            (transfer(phase: .awaitingAcceptance), TransferActivityPhase.awaitingAcceptance, transfer(phase: .awaitingAcceptance).statusText),
            (transfer(phase: .succeeded), TransferActivityPhase.succeeded, "Sent to Android"),
            (transfer(phase: .failed("boom")), TransferActivityPhase.failed, "boom"),
        ]
        for row in cases {
            let content = LiveActivityManager.transferContent(for: row.state)
            XCTAssertEqual(content.phase, row.phase, row.phase.rawValue)
            XCTAssertEqual(content.detailText, row.detail, row.phase.rawValue)
        }
    }

    func testTransferContentTruncatesFailureDetailAtStateBudget() {
        // ContentState must stay small for ActivityKit; 140 chars is the cap.
        let exact = String(repeating: "x", count: 140)
        XCTAssertEqual(
            LiveActivityManager.transferContent(for: transfer(phase: .failed(exact))).detailText, exact)
        let over = LiveActivityManager.transferContent(
            for: transfer(phase: .failed(exact + "y")))
        XCTAssertEqual(over.detailText.count, 140)
    }

    func testTransferContentRoundsPercentAtBoundaries() {
        XCTAssertEqual(
            LiveActivityManager.transferContent(for: transfer(phase: .progress, total: 200, done: 0)).percent, 0)
        XCTAssertEqual(
            LiveActivityManager.transferContent(for: transfer(phase: .progress, total: 3, done: 2)).percent, 67)
        XCTAssertEqual(
            LiveActivityManager.transferContent(for: transfer(phase: .progress, total: 200, done: 200)).percent, 100)
    }

    func testSucceededTransferWithApkKeepsInstallOffer() {
        let withInstall = LiveActivityManager.transferContent(
            for: transfer(phase: .succeeded, installURL: URL(fileURLWithPath: "/tmp/app.apk")))
        XCTAssertTrue(withInstall.hasInstall)
        let without = LiveActivityManager.transferContent(for: transfer(phase: .succeeded))
        XCTAssertFalse(without.hasInstall)
    }

    func testCallTimerFormatsMinutesHoursAndClampsNegative() {
        let cases: [(tick: Int, expected: String)] = [
            (-5, "0:00"), (0, "0:00"), (7, "0:07"), (59, "0:59"), (60, "1:00"),
            (95, "1:35"), (3599, "59:59"), (3600, "1:00:00"), (3723, "1:02:03"),
        ]
        for row in cases {
            XCTAssertEqual(liveCallElapsed(row.tick), row.expected, "\(row.tick)s")
        }
    }

    func testTransferAutoDismissDelaysByRestingPhase() {
        // Non-APK results clear fast; install offers and failures linger
        // a minute; moving/decision states never auto-dismiss.
        let cases: [(phase: TransferState.Phase, hasInstall: Bool, expected: TimeInterval?)] = [
            (.succeeded, false, 6),
            (.succeeded, true, 60),
            (.failed("boom"), false, 60),
            (.progress, false, nil),
            (.installing, true, nil),
            (.awaitingAcceptance, false, nil),
        ]
        for row in cases {
            XCTAssertEqual(
                LiveActivityManager.autoDismissDelay(for: row.phase, hasInstall: row.hasInstall),
                row.expected, "\(row.phase)")
        }
    }

    func testArtFileNameRejectsPathTraversalInHash() {
        XCTAssertEqual(LiveActivityArt.fileName(hash: "abc-123_x"), "call-abc-123_x.png")
        XCTAssertNil(LiveActivityArt.fileName(hash: ""))
        XCTAssertNil(LiveActivityArt.fileName(hash: "../evil"))
        XCTAssertNil(LiveActivityArt.fileName(hash: "a/b"))
        XCTAssertNil(LiveActivityArt.fileName(hash: "a.b"))
    }

    func testCallInitialsShareOneImplementation() {
        XCTAssertEqual(callInitials(from: "Aarav Mehta"), "AM")
        XCTAssertEqual(callInitials(from: "Aarav"), "A")
        XCTAssertEqual(callInitials(from: ""), "")
        XCTAssertEqual(callInitials(from: "  aarav   mehta "), "AM")
    }

    func testTransferPercentMatchesStatusText() {
        for (total, done) in [(200, 0), (3, 2), (200, 200)] as [(Int64, Int64)] {
            let state = transfer(phase: .progress, total: total, done: done)
            XCTAssertEqual(state.percent, Int((state.fraction * 100).rounded()))
            XCTAssertEqual(LiveActivityManager.transferContent(for: state).percent, state.percent)
        }
    }
}
#endif
