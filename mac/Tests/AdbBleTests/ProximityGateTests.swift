@testable import AdbBle
import Foundation
import XCTest

final class ProximityGateTests: XCTestCase {
    private func feed(
        _ engine: inout ProximityGateEngine, rssi: Int, tilt: Int?, t0: Date, times: [TimeInterval]
    ) -> Bool {
        var fired = false
        for t in times {
            fired = engine.ingest(rssi: rssi, tiltDeg: tilt, at: t0.addingTimeInterval(t)) || fired
        }
        return fired
    }

    func testTriggersAfterDwellWhenCloseAndTiltedUp() {
        var engine = ProximityGateEngine()
        let t0 = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(feed(&engine, rssi: -25, tilt: 45, t0: t0, times: [0, 0.4, 0.8, 1.2]))
        XCTAssertTrue(feed(&engine, rssi: -25, tilt: 45, t0: t0, times: [1.6]))
        XCTAssertEqual(engine.smoothedRSSI, -25)
    }

    func testFlatAndFaceDownNeverTrigger() {
        let t0 = Date(timeIntervalSince1970: 0)
        var flat = ProximityGateEngine()
        XCTAssertFalse(feed(&flat, rssi: -25, tilt: 0, t0: t0, times: [0, 1, 2, 3, 4]))
        var faceDown = ProximityGateEngine()
        XCTAssertFalse(feed(&faceDown, rssi: -25, tilt: 178, t0: t0, times: [0, 1, 2, 3, 4]))
        var noTilt = ProximityGateEngine()
        XCTAssertFalse(feed(&noTilt, rssi: -25, tilt: nil, t0: t0, times: [0, 1, 2, 3, 4]))
    }

    func testFarSignalNeverTriggersAndRearmsAfterTrigger() {
        var engine = ProximityGateEngine()
        let t0 = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(feed(&engine, rssi: -70, tilt: 45, t0: t0, times: [0, 1, 2, 3]))
        XCTAssertTrue(feed(&engine, rssi: -25, tilt: 45, t0: t0, times: [4, 4.4, 4.8, 5.2, 5.6, 6, 6.4, 6.8]))
        // Cooldown: still close, no second fire.
        XCTAssertFalse(feed(&engine, rssi: -25, tilt: 45, t0: t0, times: [7.5, 8, 8.5]))
        // Move far below rearm, then close again: fires again.
        XCTAssertFalse(feed(&engine, rssi: -80, tilt: 45, t0: t0, times: [10, 10.4, 10.8, 11.2, 11.6]))
        XCTAssertFalse(engine.isCoolingDown)
        XCTAssertTrue(feed(&engine, rssi: -25, tilt: 45, t0: t0, times: [12, 12.4, 12.8, 13.2, 13.6, 14, 14.4]))
    }

    func testTiltedUpRangeBounds() {
        XCTAssertTrue(ProximityGateEngine.tiltRange.contains(20))
        XCTAssertTrue(ProximityGateEngine.tiltRange.contains(160))
        XCTAssertFalse(ProximityGateEngine.tiltRange.contains(19))
        XCTAssertFalse(ProximityGateEngine.tiltRange.contains(161))
    }

    func testTelemetryDecodesTilt() throws {
        let data = CborCodec.encode([
            "bat": 80,
            "chg": false,
            "rng": 2,
            "nc": 0,
            "tilt": 45
        ])
        let telemetry = try XCTUnwrap(DeviceTelemetry(cborData: data))
        XCTAssertEqual(telemetry.tiltDeg, 45)
    }
}
