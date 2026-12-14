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
}
