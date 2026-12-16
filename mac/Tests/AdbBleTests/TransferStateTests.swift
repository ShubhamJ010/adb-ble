import XCTest
@testable import AdbBle

/// The transfer pill derives everything from `TransferState`, so the math and
/// the status line are the contract the UI has with the download engine.
final class TransferStateTests: XCTestCase {
    private func state(
        direction: TransferState.Direction = .outgoing,
        phase: TransferState.Phase = .progress,
        total: Int64 = 200,
        done: Int64 = 50
    ) -> TransferState {
        TransferState(
            direction: direction,
            displayName: "Shared 2026-12-08 14.30.05",
            isFolder: true,
            itemCount: 3,
            totalBytes: total,
            completedBytes: done,
            phase: phase
        )
    }

    func testFractionIsClamped() {
        XCTAssertEqual(state(total: 200, done: 50).fraction, 0.25)
        XCTAssertEqual(state(total: 200, done: 900).fraction, 1)
        XCTAssertEqual(state(total: 0, done: 10).fraction, 0)
    }

    func testStatusTextTracksDirectionAndPhase() {
        XCTAssertEqual(state(direction: .incoming, done: 100).statusText, "Receiving · 50%")
        XCTAssertEqual(state(direction: .outgoing, done: 100).statusText, "Sending · 50%")
        XCTAssertEqual(state(phase: .succeeded).statusText, "Sent")
        XCTAssertEqual(state(direction: .incoming, phase: .succeeded).statusText, "Saved")
        XCTAssertEqual(state(phase: .failed("boom")).statusText, "Failed")
        XCTAssertEqual(state(phase: .installing).statusText, "Installing…")
    }

    func testAwaitingAcceptanceCountsItems() {
        let text = state(phase: .awaitingAcceptance, total: 3_000).statusText
        XCTAssertTrue(text.contains("3 items"))
    }

    func testInstallableRemotePathMatchesAndroidPathCheck() {
        XCTAssertTrue(AppModel.isInstallableRemotePath("Download/app.apk"))
        XCTAssertTrue(AppModel.isInstallableRemotePath("Download/sub-dir/my_app-1.2.apk"))
        XCTAssertFalse(AppModel.isInstallableRemotePath("Download/My App.apk"))
        XCTAssertFalse(AppModel.isInstallableRemotePath("Download/../evil.apk"))
        XCTAssertFalse(AppModel.isInstallableRemotePath("Music/app.apk"))
        XCTAssertFalse(AppModel.isInstallableRemotePath("Download/app.zip"))
    }

    func testOnlyProgressIsActive() {
        XCTAssertTrue(state().isActive)
        XCTAssertTrue(state(phase: .installing).isActive)
        XCTAssertFalse(state(phase: .awaitingAcceptance).isActive)
        XCTAssertFalse(state(phase: .succeeded).isActive)
        XCTAssertEqual(TransferPillMetrics.width(for: state(phase: .installing)), TransferPillMetrics.longWidth)
    }
}
