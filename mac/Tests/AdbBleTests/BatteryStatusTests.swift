import XCTest
@testable import AdbBle

final class BatteryStatusTests: XCTestCase {
    private let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private func telemetry(_ pct: Int, charging: Bool) -> DeviceTelemetry {
        DeviceTelemetry(
            batteryPct: pct, isCharging: charging, ringerMode: .normal,
            notificationCount: 0
        )
    }

    // MARK: - Trend gating

    func testRateNeedsSpanAndDelta() {
        var tracker = BatteryTrendTracker()
        tracker.record(pct: 80, isCharging: true, at: t0)
        tracker.record(pct: 81, isCharging: true, at: t0.addingTimeInterval(60))
        XCTAssertNil(tracker.ratePctPerHour)

        tracker.record(pct: 82, isCharging: true, at: t0.addingTimeInterval(180))
        XCTAssertEqual(tracker.ratePctPerHour ?? 0, 40, accuracy: 0.001)
    }

    func testChargingEtaFromRate() {
        var tracker = BatteryTrendTracker()
        tracker.record(pct: 80, isCharging: true, at: t0)
        tracker.record(pct: 85, isCharging: true, at: t0.addingTimeInterval(600))
        XCTAssertEqual(tracker.minutesToFull(pct: 85), 30)
        XCTAssertNil(tracker.drainPctPerHour)
    }

    func testDrainRateOnBattery() {
        var tracker = BatteryTrendTracker()
        tracker.record(pct: 90, isCharging: false, at: t0)
        tracker.record(pct: 85, isCharging: false, at: t0.addingTimeInterval(600))
        XCTAssertEqual(tracker.drainPctPerHour ?? 0, 30, accuracy: 0.001)
        XCTAssertNil(tracker.minutesToFull(pct: 85))
        XCTAssertEqual(
            BatteryStatusText.drainText(pctPerHour: tracker.drainPctPerHour),
            "-30%/hr"
        )
    }

    func testChargingFlipResetsSamples() {
        var tracker = BatteryTrendTracker()
        tracker.record(pct: 80, isCharging: true, at: t0)
        tracker.record(pct: 84, isCharging: true, at: t0.addingTimeInterval(600))
        tracker.record(pct: 84, isCharging: false, at: t0.addingTimeInterval(660))
        XCTAssertEqual(tracker.samples.count, 1)
        XCTAssertNil(tracker.ratePctPerHour)
    }

    func testLargeJumpResetsSamples() {
        var tracker = BatteryTrendTracker()
        tracker.record(pct: 50, isCharging: false, at: t0)
        tracker.record(pct: 57, isCharging: false, at: t0.addingTimeInterval(120))
        XCTAssertEqual(tracker.samples.map(\.pct), [57])
    }

    func testWindowPrunesOldSamples() {
        var tracker = BatteryTrendTracker()
        tracker.record(pct: 50, isCharging: true, at: t0)
        tracker.record(pct: 52, isCharging: true, at: t0.addingTimeInterval(16 * 60))
        XCTAssertEqual(tracker.samples.map(\.pct), [52])
    }

    // MARK: - Charge text

    func testChargeTextForms() {
        XCTAssertEqual(BatteryStatusText.chargeText(pct: 100, minutesToFull: 0), "Full")
        XCTAssertEqual(BatteryStatusText.chargeText(pct: 85, minutesToFull: nil), "Charging")
        XCTAssertEqual(
            BatteryStatusText.chargeText(pct: 70, minutesToFull: 30),
            "~\u{00A0}30m to full"
        )
        XCTAssertEqual(
            BatteryStatusText.chargeText(pct: 70, minutesToFull: 80),
            "~\u{00A0}1h 20m to full"
        )
        XCTAssertEqual(
            BatteryStatusText.chargeText(pct: 70, minutesToFull: 60),
            "~\u{00A0}1h to full"
        )
        XCTAssertEqual(
            BatteryStatusText.chargeText(pct: 70, minutesToFull: 13 * 60),
            "Slow charge"
        )
    }

    // MARK: - Status line

    private func resolve(
        charging: Bool = false,
        chargeText: String? = nil,
        screenKnown: Bool = true,
        screenOn: Bool = true,
        lockKnown: Bool = true,
        locked: Bool = false,
        foregroundApp: String? = nil
    ) -> PhoneStatusLine {
        PhoneStatusLine.resolve(PhoneStatusLine.ResolveInput(
            isCharging: charging,
            chargeText: chargeText,
            screenStateKnown: screenKnown,
            isScreenOn: screenOn,
            lockStateKnown: lockKnown,
            isLocked: locked,
            foregroundApp: foregroundApp
        ))
    }

    func testChargingKeepsScreenState() {
        let line = resolve(
            charging: true, chargeText: "~\u{00A0}30m to full", screenOn: false
        )
        XCTAssertEqual(line.text, "~\u{00A0}30m to full \u{00B7} Screen off")
        XCTAssertEqual(line.leaderSymbol(fallback: "battery.50percent"), "bolt.fill")
        XCTAssertEqual(line.stateSymbol, "moon.zzz.fill")
    }

    func testOnBatteryStates() {
        XCTAssertEqual(resolve(screenOn: false).text, "Screen off")
        XCTAssertEqual(resolve(locked: true).text, "Locked")
        XCTAssertEqual(resolve(locked: true).stateSymbol, "lock.fill")

        let app = resolve(foregroundApp: "com.whatsapp")
        XCTAssertEqual(app.text, "WhatsApp")
        XCTAssertEqual(app.stateSymbol, "iphone")

        let awake = resolve()
        XCTAssertEqual(awake.text, "Awake")
        XCTAssertEqual(awake.stateSymbol, "sun.max.fill")
    }

    func testForegroundPackageRules() {
        XCTAssertEqual(resolve(foregroundApp: "com.google.android.apps.nexuslauncher").text, "Awake")
        XCTAssertEqual(resolve(foregroundApp: "com.android.systemui").text, "Awake")
        XCTAssertEqual(
            BatteryStatusText.shortAppName(forPackage: "org.telegram.messenger"),
            "Telegram"
        )
        XCTAssertEqual(BatteryStatusText.shortAppName(forPackage: "com.foo.bar"), "Bar")
        XCTAssertTrue(BatteryStatusText.isLauncherOrSystem(package: "com.example.launcher3"))
        XCTAssertFalse(BatteryStatusText.isLauncherOrSystem(package: "com.whatsapp"))
    }

    func testUnknownScreenStateFallsBack() {
        let charging = resolve(charging: true, chargeText: "Charging", screenKnown: false)
        XCTAssertEqual(charging.text, "Charging")
        XCTAssertNil(charging.stateText)

        let onBattery = resolve(screenKnown: false)
        XCTAssertEqual(onBattery.text, "On battery")
        XCTAssertEqual(
            onBattery.leaderSymbol(fallback: "battery.50percent"),
            "battery.50percent"
        )
    }

    // MARK: - AppModel wiring

    @MainActor
    func testApplyTelemetryFeedsTrendAndResetClearsIt() {
        let defaults = UserDefaults(suiteName: "BatteryStatusTests")!
        defaults.removePersistentDomain(forName: "BatteryStatusTests")
        defer { defaults.removePersistentDomain(forName: "BatteryStatusTests") }
        let model = AppModel(defaults: defaults, startsControlServer: false)

        model.device.applyTelemetry(telemetry(80, charging: true), at: t0)
        model.device.applyTelemetry(telemetry(84, charging: true), at: t0.addingTimeInterval(600))
        XCTAssertEqual(model.device.batteryTrend.minutesToFull(pct: 84), 40)

        model.device.resetTelemetry()
        XCTAssertTrue(model.device.batteryTrend.samples.isEmpty)
    }
}
