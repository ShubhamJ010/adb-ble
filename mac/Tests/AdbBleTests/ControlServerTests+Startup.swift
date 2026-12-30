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
        defaults.set(true, forKey: Keys.aiAgentControlEnabled)

        let model = AppModel(defaults: defaults)
        defer {
            model.control.cancelControlEnsureTimer()
            model.control.controlServer?.stop()
        }
        XCTAssertTrue(model.settings.aiAgentControlEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: ControlSocketConfig.socketURL.path))
    }
}
