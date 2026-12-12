import XCTest
@testable import AdbBle

final class PhoneHttpTests: XCTestCase {
    private func freshKey() -> String {
        PhoneHttp.httpKey(ip: "203.0.113.\(Int.random(in: 1...254))", port: 65535)
    }

    func testTwoFailuresTripCooldownAndExpiryReopens() {
        let key = freshKey()
        let now = Date()
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now))
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now.addingTimeInterval(29)))
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now.addingTimeInterval(31)))
    }

    func testStatusSemantics() {
        let key = freshKey()
        let now = Date()
        // 5xx/transport-error count as failures; two in a row trip.
        PhoneHttp.recordHttpStatus(key, status: 500, now: now)
        PhoneHttp.recordHttpStatus(key, status: nil, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
        // A pre-trip in-flight success (even 404 = endpoint alive) must not
        // close a breaker the trip just opened.
        PhoneHttp.recordHttpStatus(key, status: 404, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
        // After cooldown expiry the probe resets.
        PhoneHttp.recordHttpStatus(key, status: 200, now: now.addingTimeInterval(31))
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now.addingTimeInterval(31)))
        // 401 = endpoint alive, token rejected -> reachable (not a failure):
        // tripping would only move the same failure to L2CAP, same token.
        PhoneHttp.recordHttpStatus(key, status: 401, now: now)
        PhoneHttp.recordHttpStatus(key, status: 401, now: now)
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now))
        PhoneHttp.recordHttpStatus(key, status: 503, now: now)
        PhoneHttp.recordHttpStatus(key, status: 503, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
    }

    func testHalfOpenProbeFailureRetripsImmediately() {
        let key = freshKey()
        let now = Date()
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
        // One failure after expiry re-trips (no fresh pair required).
        PhoneHttp.recordHttp(key, reachable: false, now: now.addingTimeInterval(31))
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now.addingTimeInterval(31)))
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now.addingTimeInterval(62)))
    }

    func testReachableResetsBreaker() {
        let key = freshKey()
        let now = Date()
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
        // Success during cooldown (a pre-trip flight) does not close it.
        PhoneHttp.recordHttp(key, reachable: true, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
        // Post-cooldown probe success resets the counter.
        PhoneHttp.recordHttp(key, reachable: true, now: now.addingTimeInterval(31))
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now.addingTimeInterval(31)))
        // Counter reset: a single new failure does not re-trip.
        PhoneHttp.recordHttp(key, reachable: false, now: now.addingTimeInterval(31))
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now.addingTimeInterval(31)))
    }
}
