@testable import AdbBle
import AdbBleControl
import Darwin
import XCTest

extension ControlServerTests {
    @MainActor
    func testLaunchStartsControlServerFromPersistedSetting() {
        let suiteName = "ControlServerTests-Launch-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        // Persisted ON before the model exists: init alone (no Settings
        // visit, no toggle) must bring the socket up.
        defaults.set(true, forKey: AppModel.Keys.aiAgentControlEnabled)

        let model = AppModel(defaults: defaults)
        defer {
            model.cancelControlEnsureTimer()
            model.control.controlServer?.stop()
        }
        XCTAssertTrue(model.aiAgentControlEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ControlSocketConfig.socketURL.path))
    }
}
