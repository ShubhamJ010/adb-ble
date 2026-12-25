@testable import AdbBle
import XCTest

final class StorageSyncTests: XCTestCase {
    func testSyncFolderIsParentOfFilePath() {
        XCTAssertEqual(WebDavServer.syncFolder("/Pictures/trips/IMG_0001.jpg"), "/Pictures/trips")
        XCTAssertEqual(WebDavServer.syncFolder("/Music/song.flac"), "/Music")
        XCTAssertEqual(WebDavServer.syncFolder("/IMG_0001.jpg"), "/")
        XCTAssertEqual(WebDavServer.syncFolder("/Music"), "/")
    }

    func testMatchEntryPrefersExactCaseThenFallsBack() {
        let entries = [
            FsEntry(name: "Trips", isDirectory: true, size: 0, modified: Date()),
            FsEntry(name: "trips-backup", isDirectory: true, size: 0, modified: Date())
        ]
        XCTAssertEqual(WebDavServer.matchEntry(name: "trips-backup", in: entries)?.name, "trips-backup")
        XCTAssertEqual(WebDavServer.matchEntry(name: "trips", in: entries)?.name, "Trips")
        XCTAssertEqual(WebDavServer.matchEntry(name: "TRIPS", in: entries)?.name, "Trips")
        XCTAssertNil(WebDavServer.matchEntry(name: "missing", in: entries))
    }

    func testHeadlessSyncHistoryCapsAtFiveNewestFirst() {
        var history: [HeadlessSyncRecord] = []
        for i in 0..<7 {
            let rec = HeadlessSyncRecord(date: Date(timeIntervalSince1970: Double(i)), bytes: Int64(i * 1024), folder: nil, failed: false)
            history = HeadlessSyncRecord.append(rec, to: history)
        }
        XCTAssertEqual(history.count, 5)
        XCTAssertEqual(history.first?.bytes, 6144)
        XCTAssertEqual(history.last?.bytes, 2048)
    }

    func testHeadlessSyncRecordResultText() {
        let upToDate = HeadlessSyncRecord(date: Date(), bytes: 0, folder: nil, failed: false)
        let failed = HeadlessSyncRecord(date: Date(), bytes: 0, folder: nil, failed: true)
        let copied = HeadlessSyncRecord(date: Date(), bytes: 174_000, folder: "/Pictures/Nicole", failed: false)
        XCTAssertEqual(upToDate.resultText, "Up to date")
        XCTAssertEqual(failed.resultText, "Failed")
        XCTAssertFalse(copied.resultText.isEmpty)
    }
}
