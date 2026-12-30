import XCTest
@testable import AdbBle

final class PhoneNotificationBannersTests: XCTestCase {
    /// The deadline must actually bound the wait: a task-group race would
    /// return only after the slow task finished (it awaits every child).
    func testValueWithinTimesOutPromptly() async {
        let slow = Task<URL?, Never> {
            // 350ms >> 100ms deadline, but awaiting the abandoned task below
            // then costs ~250ms instead of ~1.9s of dead CI time.
            try? await Task.sleep(for: .milliseconds(350))
            return URL(fileURLWithPath: "/tmp/slow")
        }
        let started = Date()
        let outcome = await PhoneNotificationBanners.valueWithin(slow, deadline: .milliseconds(100))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(outcome.timedOut)
        XCTAssertNil(outcome.value ?? nil)
        XCTAssertLessThan(elapsed, 1.0)
        // The abandoned task is still awaitable afterwards.
        let lateValue = await slow.value
        XCTAssertNotNil(lateValue)
    }

    func testValueWithinReturnsFastValue() async {
        let fast = Task<String, Never> { "done" }
        let outcome = await PhoneNotificationBanners.valueWithin(fast, deadline: .seconds(5))
        XCTAssertFalse(outcome.timedOut)
        XCTAssertEqual(outcome.value, "done")
    }

    @MainActor
    func testHandlePhoneCallStateMergesAndDropsPlaceholder() {
        let model = AppModel()
        model.settings.isNotifForwardEnabled = true

        // First partial update with placeholder name should store empty name, not "Incoming Call".
        model.notifications.handlePhoneCallState(["state": "active", "name": "Incoming Call"])
        XCTAssertEqual(model.notifications.activeCall?.name, "")
        XCTAssertEqual(model.notifications.activeCall?.state, "active")

        // Notification arrives with real caller + photo hash.
        model.notifications.handlePhoneCallState(["state": "active", "name": "Mummy", "number": "+919876543210", "ch": "abc123", "nk": "k1"])
        XCTAssertEqual(model.notifications.activeCall?.name, "Mummy")
        XCTAssertEqual(model.notifications.activeCall?.number, "+919876543210")
        XCTAssertEqual(model.notifications.activeCall?.contactHash, "abc123")

        // Subsequent partial telephony update must not wipe name, number, or photo hash.
        model.notifications.handlePhoneCallState(["state": "active"])
        XCTAssertEqual(model.notifications.activeCall?.name, "Mummy")
        XCTAssertEqual(model.notifications.activeCall?.number, "+919876543210")
        XCTAssertEqual(model.notifications.activeCall?.contactHash, "abc123")

        model.notifications.handlePhoneCallState(["state": "ended", "nk": "k1"])
        XCTAssertNil(model.notifications.activeCall)
    }
}
