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
        XCTAssertTrue(EventBridgeContract.isValidTopic("alpha.beta"))
        XCTAssertTrue(EventBridgeContract.isValidTopic("domain.entity.event"))
        XCTAssertFalse(EventBridgeContract.isValidTopic(""))
        XCTAssertFalse(EventBridgeContract.isValidTopic("bad topic with spaces"))
        XCTAssertFalse(EventBridgeContract.isValidTopic("UPPER.CASE"))

        XCTAssertTrue(EventBridgeContract.matchesGlob("alpha.*", topic: "alpha.beta.gamma"))
        XCTAssertTrue(EventBridgeContract.matchesGlob("phone.fg.changed", topic: "phone.fg.changed"))
        XCTAssertFalse(EventBridgeContract.matchesGlob("beta.*", topic: "alpha.beta"))

        XCTAssertTrue(EventBridgeContract.isValidPackageName("com.example.app"))
        XCTAssertFalse(EventBridgeContract.isValidPackageName("not-a-package"))
    }

    func testSynthesizesTelemetryEdgesWithoutDuplicates() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.recordTelemetry(
            foregroundApp: "com.example.one",
            previousApp: "com.example.two",
            isScreenOn: true,
            isLocked: false,
            batteryPct: 80,
            isCharging: false
        )
        // Repeat identical snapshot — must emit zero extra events.
        store.recordTelemetry(
            foregroundApp: "com.example.one",
            previousApp: "com.example.two",
            isScreenOn: true,
            isLocked: false,
            batteryPct: 80,
            isCharging: false
        )
        let firstTopics = store.history.map(\.topic)
        XCTAssertEqual(firstTopics, ["phone.fg.changed", "phone.screen.on", "phone.unlocked"])

        // Battery change emits phone.battery once baseline exists.
        store.recordTelemetry(
            foregroundApp: "com.example.one",
            previousApp: "com.example.two",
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

        var capturedAction: String?
        var capturedExec: ([String], [String: String])?
        store.runBuiltinAction = { action in capturedAction = action }
        store.runExec = { argv, env in capturedExec = (argv, env) }

        store.addRule(EventRule(
            id: "rule-1",
            glob: "alpha.*",
            action: "adb.connect",
            ttlSeconds: 60,
            exec: ["/usr/bin/true", "--flag"],
            onExpireAction: nil,
            onExpireExec: nil
        ))
        store.handleIncoming(topic: "alpha.ping", payload: "{\"k\":\"v\"}")

        XCTAssertEqual(capturedAction, "adb.connect")
        XCTAssertEqual(capturedExec?.0, ["/usr/bin/true", "--flag"])
        XCTAssertEqual(capturedExec?.1["ADBBLE_EVENT_TOPIC"], "alpha.ping")
        XCTAssertEqual(capturedExec?.1["ADBBLE_EVENT_PAYLOAD"], "{\"k\":\"v\"}")
        XCTAssertEqual(capturedExec?.1["ADBBLE_EVENT_DIR"], "in")
    }

    func testBleDisconnectExpiresActiveTTLs() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        var actions: [String] = []
        store.runBuiltinAction = { action in actions.append(action) }
        store.recordBleStatus(connected: true)
        store.addRule(EventRule(
            id: "rule-2",
            glob: "phone.fg.changed",
            action: "mount",
            ttlSeconds: 300,
            exec: nil,
            onExpireAction: "unmount",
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
        XCTAssertEqual(actions, ["mount"])

        store.recordBleStatus(connected: false)
        XCTAssertEqual(actions, ["mount", "unmount"])
    }

    func testDeduplicatedCountsSavedEventsAndQuickToggle() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(store.showQuickEvents)
        store.setShowQuickEvents(true)
        XCTAssertTrue(store.showQuickEvents)

        // Setup notification must not fire when bridge is disabled.
        var pushed: [[String: Any]] = []
        store.isBleConnected = { true }
        store.sendConfig = { pushed.append($0) }
        store.sendSetupNotificationToPhone()
        XCTAssertTrue(pushed.isEmpty)

        XCTAssertTrue(store.addSavedEvent(topic: "door.open", payload: "{\"room\":\"studio\"}", showInMenuBar: true))
        XCTAssertFalse(store.addSavedEvent(topic: "INVALID TOPIC"))
        XCTAssertEqual(store.menuBarEvents.count, 1)
        XCTAssertEqual(store.menuBarEvents.first?.payload, "{\"room\":\"studio\"}")

        store.setSavedEventInMenuBar(topic: "door.open", show: false)
        XCTAssertTrue(store.menuBarEvents.isEmpty)
        store.removeSavedEvent(topic: "door.open")
        XCTAssertTrue(store.savedEvents.isEmpty)

        store.emitToPhone(topic: "event.test", payload: nil)
        XCTAssertTrue(store.savedEvents.isEmpty)
        store.emitToPhone(topic: "bt.earbuds.reconnect", payload: nil)
        XCTAssertEqual(store.savedEvents.map(\.topic), ["bt.earbuds.reconnect"])
        XCTAssertFalse(store.savedEvents[0].showInMenuBar)

        store.handleIncoming(topic: "bt.earbuds.connect", payload: nil)
        store.handleIncoming(topic: "bt.earbuds.connect", payload: "{\"ok\":true}")
        store.handleIncoming(topic: "termux.ping", payload: nil)

        XCTAssertEqual(store.aggregatedReceived.count, 2)
        XCTAssertEqual(store.aggregatedReceived[0].topic, "termux.ping")
        XCTAssertEqual(store.aggregatedReceived[0].count, 1)
        XCTAssertEqual(store.aggregatedReceived[1].topic, "bt.earbuds.connect")
        XCTAssertEqual(store.aggregatedReceived[1].count, 2)
        XCTAssertEqual(store.aggregatedReceived[1].payload, "{\"ok\":true}")

        // Built-in filter syncs via visibleReceived.
        store.recordBleStatus(connected: true)
        XCTAssertTrue(store.hideBuiltinEvents)
        XCTAssertEqual(store.visibleReceived.count, 2)
        store.setHideBuiltinEvents(false)
        XCTAssertEqual(store.visibleReceived.count, 3)

        XCTAssertEqual(EventStore.compactCount(1), "1")
        XCTAssertEqual(EventStore.compactCount(999), "999")
        XCTAssertEqual(EventStore.compactCount(1_000), "1K")
        XCTAssertEqual(EventStore.compactCount(1_400), "1.4K")
        XCTAssertEqual(EventStore.compactCount(1_000_000), "1M")

        let now = Date()
        XCTAssertEqual(EventStore.compactAge(now.addingTimeInterval(-2), relativeTo: now), "now")
        XCTAssertEqual(EventStore.compactAge(now.addingTimeInterval(-25), relativeTo: now), "25s")
        XCTAssertEqual(EventStore.compactAge(now.addingTimeInterval(-23 * 60), relativeTo: now), "23m")
        XCTAssertEqual(EventStore.compactAge(now.addingTimeInterval(-3 * 3600), relativeTo: now), "3h")
    }

    func testConfigSummaryRedactsTokenAndSnippetIncludesIt() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        var pushedBody: [String: Any]?
        store.isBleConnected = { true }
        store.sendConfig = { pushedBody = $0 }

        store.updateConfig(enabled: true, targetPkg: "com.example.client")
        let token = store.currentToken()
        XCTAssertEqual(token.count, 32)
        XCTAssertEqual(pushedBody?["eventEnabled"] as? Bool, true)
        XCTAssertEqual(pushedBody?["eventToken"] as? String, token)
        XCTAssertEqual(pushedBody?["eventTargetPkg"] as? String, "com.example.client")

        let summary = store.configSummaryJSON()
        XCTAssertEqual(summary["enabled"]?.boolValue, true)
        XCTAssertEqual(summary["hasToken"]?.boolValue, true)
        XCTAssertNil(summary["token"])

        let snippet = EventBridgeContract.amBroadcastSnippet(token: token, topic: "alpha.ping")
        XCTAssertTrue(snippet.contains(EventBridgeContract.actionEmit))
        XCTAssertTrue(snippet.contains(token))
    }
}
