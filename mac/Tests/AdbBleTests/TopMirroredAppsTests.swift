import Foundation
import XCTest
@testable import AdbBle

final class TopMirroredAppsTests: XCTestCase {
    private func makeModel() -> (AppModel, String) {
        let suite = "in.sj010.adbble.tests.topmirrored.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let model = AppModel(defaults: defaults, startsControlServer: false)
        return (model, suite)
    }

    func testRanksByLaunchCountAndPinnedCountInsideLimit() {
        let (model, suite) = makeModel()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        model.appList.phoneInstalledApps = (0..<12).map { i in
            PhoneInstalledApp(pkg: "com.example.app\(i)", label: "App \(i)", versionCode: 1)
        }

        // Open app1 three times, app2 twice, and app3..app11 once each.
        for _ in 0..<3 { model.appList.recordMirrorLaunch("com.example.app1") }
        for _ in 0..<2 { model.appList.recordMirrorLaunch("com.example.app2") }
        for i in 3..<12 { model.appList.recordMirrorLaunch("com.example.app\(i)") }

        let unpinned = model.appList.topMirroredApps(limit: 10)
        XCTAssertEqual(unpinned.count, 10)
        XCTAssertEqual(unpinned[0].package, "com.example.app1")
        XCTAssertEqual(unpinned[0].count, 3)
        XCTAssertEqual(unpinned[1].package, "com.example.app2")
        XCTAssertEqual(unpinned[1].count, 2)

        // Pin an unlaunched app: it goes first and still counts inside the 10-slot cap.
        model.appList.togglePinMirrorApp("com.example.app0")
        let withPin = model.appList.topMirroredApps(limit: 10)
        XCTAssertEqual(withPin.count, 10)
        XCTAssertEqual(withPin[0].package, "com.example.app0")
        XCTAssertTrue(withPin[0].isPinned)
        XCTAssertEqual(withPin[0].count, 0)
        XCTAssertEqual(withPin[1].package, "com.example.app1")

        // Unpin removes it from the top slot.
        model.appList.togglePinMirrorApp("com.example.app0")
        let afterUnpin = model.appList.topMirroredApps(limit: 10)
        XCTAssertEqual(afterUnpin[0].package, "com.example.app1")
        XCTAssertFalse(afterUnpin.contains { $0.package == "com.example.app0" })

        // Dynamic limit + reset stats.
        model.appList.setMirrorTopAppLimit(3)
        XCTAssertEqual(model.appList.topMirroredApps().count, 3)
        model.appList.resetMirrorAppStats("com.example.app1")
        XCTAssertEqual(model.appList.topMirroredApps()[0].package, "com.example.app2")
    }
}
