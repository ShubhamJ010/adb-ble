import CoreSpotlight
import Foundation
import XCTest
@testable import AdbBle

final class SpotlightAppIndexerTests: XCTestCase {
    func testPackageFromUserActivity() {
        let valid = NSUserActivity(activityType: CSSearchableItemActionType)
        valid.userInfo = [CSSearchableItemActivityIdentifier: "adbble.app.com.application.zomato"]
        XCTAssertEqual(SpotlightAppIndexer.package(from: valid), "com.application.zomato")

        let wrongPrefix = NSUserActivity(activityType: CSSearchableItemActionType)
        wrongPrefix.userInfo = [CSSearchableItemActivityIdentifier: "other.com.application.zomato"]
        XCTAssertNil(SpotlightAppIndexer.package(from: wrongPrefix))

        let emptyPkg = NSUserActivity(activityType: CSSearchableItemActionType)
        emptyPkg.userInfo = [CSSearchableItemActivityIdentifier: "adbble.app."]
        XCTAssertNil(SpotlightAppIndexer.package(from: emptyPkg))

        let wrongType = NSUserActivity(activityType: "in.sj010.other")
        wrongType.userInfo = [CSSearchableItemActivityIdentifier: "adbble.app.com.application.zomato"]
        XCTAssertNil(SpotlightAppIndexer.package(from: wrongType))
    }
}
