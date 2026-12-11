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
        // 5xx/401/transport-error count as failures; two in a row trip.
        PhoneHttp.recordHttpStatus(key, status: 500, now: now)
        PhoneHttp.recordHttpStatus(key, status: nil, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
        // 404 = endpoint alive, asset absent -> resets.
        PhoneHttp.recordHttpStatus(key, status: 404, now: now)
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now))
        PhoneHttp.recordHttpStatus(key, status: 401, now: now)
        PhoneHttp.recordHttpStatus(key, status: 503, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
        // 2xx resets.
        PhoneHttp.recordHttpStatus(key, status: 200, now: now)
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now))
    }

    func testReachableResetsBreaker() {
        let key = freshKey()
        let now = Date()
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        XCTAssertTrue(PhoneHttp.shouldSkipHttp(key, now: now))
        PhoneHttp.recordHttp(key, reachable: true, now: now)
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now))
        // Counter reset: a single new failure does not re-trip.
        PhoneHttp.recordHttp(key, reachable: false, now: now)
        XCTAssertFalse(PhoneHttp.shouldSkipHttp(key, now: now))
    }
}
