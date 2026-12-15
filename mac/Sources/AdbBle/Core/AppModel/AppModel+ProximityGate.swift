import Foundation

/// Proximity auto-Mirror gate: phone very close (smoothed BLE RSSI at or
/// above `thresholdDbm`) AND tilted up, held for `dwellSeconds`, opens the
/// Mirror window once. Rearms after the phone moves away. Pure value
/// state machine — no views, no timers of its own.
struct ProximityGateEngine: Equatable {
    /// Signal at/above this counts as "right next to the Mac".
    static let thresholdDbm = -40
    /// Smoothed signal must fall below this before the gate rearms.
    static let rearmDbm = -52
    /// Continuous close + tilted hold before triggering.
    static let dwellSeconds: TimeInterval = 1.5
    /// Phone tilt (degrees from flat face-up) that counts as "tilted up":
    /// excludes lying flat on the desk and face-down.
    static let tiltRange = 20 ... 160

    private(set) var smoothedRSSI: Int?
    private(set) var isCoolingDown = false
    private var recent: [Int] = []
    private var warmingSince: Date?

    mutating func reset() {
        recent = []
        smoothedRSSI = nil
        warmingSince = nil
        isCoolingDown = false
    }

    /// Feeds one RSSI sample. Returns true exactly once per approach,
    /// when the dwell completes with the phone close and tilted up.
    mutating func ingest(rssi: Int, tiltDeg: Int?, at now: Date = .now) -> Bool {
        recent.append(rssi)
        if recent.count > 5 { recent.removeFirst(recent.count - 5) }
        let sorted = recent.sorted()
        let smoothed = sorted[sorted.count / 2]
        smoothedRSSI = smoothed

        let close = smoothed >= Self.thresholdDbm
        if isCoolingDown {
            if !close { isCoolingDown = false }
            warmingSince = nil
            return false
        }

        let tiltedUp = tiltDeg.map { Self.tiltRange.contains($0) } ?? false
        guard close, tiltedUp else {
            warmingSince = nil
            return false
        }
        if warmingSince == nil { warmingSince = now }
        guard now.timeIntervalSince(warmingSince ?? now) >= Self.dwellSeconds else { return false }
        warmingSince = nil
        isCoolingDown = true
        return true
    }
}

extension AppModel {
    /// One live RSSI sample while the proximity gate is on. Triggers the
    /// Mirror window through the app delegate's existing request hook.
    func handleProximitySample(_ rssi: Int) {
        guard isProximityMirrorEnabled, !isMirrorLive else { return }
        if proximityGate.ingest(rssi: rssi, tiltDeg: phoneTiltDeg) {
            appendLog("proximity gate · phone close and tilted · opening Mirror")
            mirrorWindowRequest?(true)
        }
    }

    /// Starts/stops controller-level RSSI polling to match the setting.
    /// Polling is a no-op while disconnected, so reconnects resume it.
    func syncProximityPolling() {
        if !isProximityMirrorEnabled {
            proximityGate.reset()
        }
        ble.setProximityPolling(isProximityMirrorEnabled)
    }
}
