@testable import AdbBle
import XCTest

final class StorageSyncTests: XCTestCase {
    func testSyncFolderIsParentOfFilePath() {
        XCTAssertEqual(WebDavServer.syncFolder("/Pictures/nicole/IMG_0001.jpg"), "/Pictures/nicole")
        XCTAssertEqual(WebDavServer.syncFolder("/Music/song.flac"), "/Music")
        XCTAssertEqual(WebDavServer.syncFolder("/IMG_0001.jpg"), "/")
        XCTAssertEqual(WebDavServer.syncFolder("/Music"), "/")
    }

    func testMatchEntryPrefersExactCaseThenFallsBack() {
        let entries = [
            FsEntry(name: "Nicole", isDirectory: true, size: 0, modified: Date()),
            FsEntry(name: "nicole-backup", isDirectory: true, size: 0, modified: Date())
        ]
        XCTAssertEqual(WebDavServer.matchEntry(name: "nicole-backup", in: entries)?.name, "nicole-backup")
        XCTAssertEqual(WebDavServer.matchEntry(name: "nicole", in: entries)?.name, "Nicole")
        XCTAssertEqual(WebDavServer.matchEntry(name: "NICOLE", in: entries)?.name, "Nicole")
        XCTAssertNil(WebDavServer.matchEntry(name: "missing", in: entries))
    }
}
