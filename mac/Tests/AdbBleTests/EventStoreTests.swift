import AdbBleControl
import Foundation
import XCTest
@testable import AdbBle

final class EventStoreTests: XCTestCase {
    private func makeStore() -> (EventStore, UserDefaults, String) {
        let suite = "EventStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (EventStore(defaults: defaults), defaults, suite)
    }

    func testContractValidationAndGlobMatching() {
        XCTAssertTrue(EventBridgeContract.isValidTopic("location.home"))
        XCTAssertTrue(EventBridgeContract.isValidTopic("bt.earbuds.reconnect"))
        XCTAssertFalse(EventBridgeContract.isValidTopic(""))
        XCTAssertFalse(EventBridgeContract.isValidTopic("bad topic with spaces"))
        XCTAssertFalse(EventBridgeContract.isValidTopic("UPPER.CASE"))

        XCTAssertTrue(EventBridgeContract.matchesGlob("app.*", topic: "app.d3.open"))
        XCTAssertTrue(EventBridgeContract.matchesGlob("phone.fg.changed", topic: "phone.fg.changed"))
        XCTAssertFalse(EventBridgeContract.matchesGlob("bt.*", topic: "location.home"))

        XCTAssertTrue(EventBridgeContract.isValidPackageName("com.example.app"))
        XCTAssertFalse(EventBridgeContract.isValidPackageName("not-a-package"))
    }

    func testSynthesizesTelemetryEdgesWithoutDuplicates() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.recordTelemetry(
            foregroundApp: "in.sj010.d3",
            previousApp: "com.android.launcher",
            isScreenOn: true,
            isLocked: false,
            batteryPct: 80,
            isCharging: false
        )
        // Repeat identical snapshot — must emit zero extra events.
        store.recordTelemetry(
            foregroundApp: "in.sj010.d3",
            previousApp: "com.android.launcher",
            isScreenOn: true,
            isLocked: false,
            batteryPct: 80,
            isCharging: false
        )
        let firstTopics = store.history.map(\.topic)
        XCTAssertEqual(firstTopics, ["phone.fg.changed", "phone.screen.on", "phone.unlocked"])

        // Battery change emits phone.battery once baseline exists.
        store.recordTelemetry(
            foregroundApp: "in.sj010.d3",
            previousApp: "com.android.launcher",
            isScreenOn: true,
            isLocked: false,
            batteryPct: 79,
            isCharging: true
        )
        XCTAssertEqual(store.history.last?.topic, "phone.battery")
    }

    func testRuleDispatchesBuiltinActionAndExecWithEnvVars() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        var capturedAction: (String, Int?)?
        var capturedExec: ([String], [String: String])?
        store.runBuiltinAction = { action, ttl in capturedAction = (action, ttl) }
        store.runExec = { argv, env in capturedExec = (argv, env) }

        store.addRule(EventRule(
            id: "home-adb",
            glob: "location.*",
            action: "adb.connect",
            ttlSeconds: 600,
            exec: ["/usr/bin/true", "--flag"],
            onExpireAction: nil,
            onExpireExec: nil
        ))
        store.handleIncoming(topic: "location.home", payload: "{\"zone\":\"home\"}")

        XCTAssertEqual(capturedAction?.0, "adb.connect")
        XCTAssertEqual(capturedAction?.1, 600)
        XCTAssertEqual(capturedExec?.0, ["/usr/bin/true", "--flag"])
        XCTAssertEqual(capturedExec?.1["ADBBLE_EVENT_TOPIC"], "location.home")
        XCTAssertEqual(capturedExec?.1["ADBBLE_EVENT_PAYLOAD"], "{\"zone\":\"home\"}")
        XCTAssertEqual(capturedExec?.1["ADBBLE_EVENT_DIR"], "in")
    }

    func testBleDisconnectExpiresActiveTTLs() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        var actions: [String] = []
        store.runBuiltinAction = { action, _ in actions.append(action) }
        store.recordBleStatus(connected: true)
        store.addRule(EventRule(
            id: "fg-awake",
            glob: "phone.fg.changed",
            action: "caffeinate.on",
            ttlSeconds: 300,
            exec: nil,
            onExpireAction: "caffeinate.off",
            onExpireExec: nil
        ))
        store.recordTelemetry(
            foregroundApp: "com.example.app",
            previousApp: nil,
            isScreenOn: true,
            isLocked: false,
            batteryPct: 50,
            isCharging: false
        )
        XCTAssertEqual(actions, ["caffeinate.on"])

        store.recordBleStatus(connected: false)
        XCTAssertEqual(actions, ["caffeinate.on", "caffeinate.off"])
    }

    func testConfigSummaryRedactsTokenAndSnippetIncludesIt() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        var pushedBody: [String: Any]?
        store.isBleConnected = { true }
        store.sendConfig = { pushedBody = $0 }

        store.updateConfig(enabled: true, targetPkg: "com.termux")
        let token = store.currentToken()
        XCTAssertEqual(token.count, 32)
        XCTAssertEqual(pushedBody?["eventEnabled"] as? Bool, true)
        XCTAssertEqual(pushedBody?["eventToken"] as? String, token)
        XCTAssertEqual(pushedBody?["eventTargetPkg"] as? String, "com.termux")

        let summary = store.configSummaryJSON()
        XCTAssertEqual(summary["enabled"]?.boolValue, true)
        XCTAssertEqual(summary["hasToken"]?.boolValue, true)
        XCTAssertNil(summary["token"])

        let snippet = EventBridgeContract.amBroadcastSnippet(token: token, topic: "location.home")
        XCTAssertTrue(snippet.contains(EventBridgeContract.actionEmit))
        XCTAssertTrue(snippet.contains(token))
    }
}
