import AdbBleControl
import Foundation
import Observation
import Security

/// Rule executed when an event topic matches `glob`.
struct EventRule: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var glob: String
    /// In-process `ControlServer` method (zero subprocess fork).
    var action: String?
    /// Optional rule expiry timer in seconds.
    var ttlSeconds: Int?
    /// Optional argv executed via `Process` (never shell-interpolated).
    var exec: [String]?
    /// Optional built-in action invoked when `ttlSeconds` expires or BLE drops.
    var onExpireAction: String?
    /// Optional argv invoked when `ttlSeconds` expires or BLE drops.
    var onExpireExec: [String]?
}

/// Recorded event entry in the bounded ring buffer.
struct EventRecord: Codable, Equatable, Sendable {
    var seq: Int
    var dir: String // "in" | "out" | "sys"
    var topic: String
    var payload: String?
    var timestamp: String

    var jsonValue: JSONValue {
        var obj: [String: JSONValue] = [
            "seq": .int(seq),
            "dir": .string(dir),
            "topic": .string(topic),
            "ts": .string(timestamp)
        ]
        if let payload { obj["payload"] = .string(payload) }
        return .object(obj)
    }
}

/// Mac-side owner for the generic CB06 event bridge (ADR-019):
/// - config + revocable `eventToken` pushed over existing `CB06` `0x06`
/// - synthesized lifecycle/telemetry events from `CB04` and `CB07`
/// - rule matching with in-process actions, argv exec, and TTL safety
@Observable
final class EventStore {
    static let maxHistory = 50

    private let defaults: UserDefaults
    @ObservationIgnored var sendConfig: (([String: Any]) -> Void)?
    @ObservationIgnored var sendEventFrame: (([String: Any]) -> Void)?
    @ObservationIgnored var isBleConnected: () -> Bool = { false }
    @ObservationIgnored var runBuiltinAction: ((String) -> Void)?
    @ObservationIgnored var runExec: (([String], [String: String]) -> Void)?
    @ObservationIgnored var log: (String) -> Void = { _ in }

    private(set) var enabled: Bool
    private(set) var targetPkg: String
    private(set) var rules: [EventRule]
    private(set) var history: [EventRecord] = []
    private(set) var lastIn: EventRecord?
    private(set) var lastOut: EventRecord?

    @ObservationIgnored private var token: String
    @ObservationIgnored private var nextSeq = 1
    @ObservationIgnored private var activeTTLWork: [String: DispatchWorkItem] = [:]

    // Edge-detection snapshots for synthesized CB04/CB07 events.
    @ObservationIgnored private var lastBleConnected: Bool?
    @ObservationIgnored private var lastForegroundApp: String?
    @ObservationIgnored private var lastScreenOn: Bool?
    @ObservationIgnored private var lastLocked: Bool?
    @ObservationIgnored private var lastBatteryPct: Int?
    @ObservationIgnored private var lastCharging: Bool?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.enabled = defaults.bool(forKey: Keys.eventBridgeEnabled)
        self.targetPkg = defaults.string(forKey: Keys.eventBridgeTargetPkg) ?? ""
        self.token = defaults.string(forKey: Keys.eventBridgeToken) ?? ""
        if let data = defaults.data(forKey: Keys.eventBridgeRules),
           let decoded = try? JSONDecoder().decode([EventRule].self, from: data) {
            self.rules = decoded
        } else {
            self.rules = []
        }
    }

    var hasToken: Bool { !token.isEmpty }

    func currentToken(createIfMissing: Bool = false) -> String {
        if token.isEmpty && createIfMissing {
            token = Self.generateToken()
            defaults.set(token, forKey: Keys.eventBridgeToken)
        }
        return token
    }

    @discardableResult
    func rotateToken() -> String {
        token = Self.generateToken()
        defaults.set(token, forKey: Keys.eventBridgeToken)
        pushConfigIfConnected()
        log("event · token rotated")
        return token
    }

    func updateConfig(enabled: Bool? = nil, targetPkg: String? = nil) {
        var changed = false
        if let enabled, enabled != self.enabled {
            self.enabled = enabled
            defaults.set(enabled, forKey: Keys.eventBridgeEnabled)
            if enabled && token.isEmpty {
                token = Self.generateToken()
                defaults.set(token, forKey: Keys.eventBridgeToken)
            }
            changed = true
        }
        if let targetPkg {
            let trimmed = targetPkg.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != self.targetPkg {
                self.targetPkg = trimmed
                defaults.set(trimmed, forKey: Keys.eventBridgeTargetPkg)
                changed = true
            }
        }
        if changed {
            pushConfigIfConnected()
            log("event · config updated (enabled=\(self.enabled))")
        }
    }

    func pushConfigIfConnected() {
        guard isBleConnected() else { return }
        if enabled && token.isEmpty {
            token = Self.generateToken()
            defaults.set(token, forKey: Keys.eventBridgeToken)
        }
        var body: [String: Any] = [
            "eventEnabled": enabled,
            "eventTargetPkg": targetPkg
        ]
        if !token.isEmpty {
            body["eventToken"] = token
        }
        sendConfig?(body)
    }

    // MARK: - Wire & Synthesized Events

    func handleIncoming(topic: String, payload: String?) {
        guard EventBridgeContract.isValidTopic(topic) else { return }
        let record = appendRecord(dir: "in", topic: topic, payload: payload)
        lastIn = record
        log("event · in \(topic)")
        dispatchRules(for: record)
    }

    func emitToPhone(topic: String, payload: String?) {
        var body: [String: Any] = ["t": topic]
        if let payload, !payload.isEmpty {
            body["d"] = payload
        }
        sendEventFrame?(body)
        let record = appendRecord(dir: "out", topic: topic, payload: payload)
        lastOut = record
        log("event · out \(topic)")
    }

    /// Synthesizes `ble.connected` / `ble.disconnected` from CB04/GATT link edges.
    /// Cancels active rule TTL timers on disconnect so stateful rules never leave Mac stuck.
    func recordBleStatus(connected: Bool) {
        if let previous = lastBleConnected, previous == connected { return }
        lastBleConnected = connected
        if connected {
            pushConfigIfConnected()
        } else {
            expireAllActiveTTLs(reason: "ble_disconnected")
        }
        emitSystem(topic: connected ? "ble.connected" : "ble.disconnected", payload: nil)
    }

    /// Synthesizes edge-triggered events from existing CB07 telemetry (zero extra BLE bytes).
    func recordTelemetry(
        foregroundApp: String?,
        previousApp: String?,
        isScreenOn: Bool?,
        isLocked: Bool?,
        batteryPct: Int?,
        isCharging: Bool
    ) {
        if foregroundApp != lastForegroundApp {
            let old = lastForegroundApp
            lastForegroundApp = foregroundApp
            if let fg = foregroundApp, !fg.isEmpty {
                let prev = previousApp ?? old ?? ""
                emitSystem(topic: "phone.fg.changed", payload: Self.jsonString(["pkg": fg, "prev": prev]))
            }
        }
        if let isScreenOn, isScreenOn != lastScreenOn {
            lastScreenOn = isScreenOn
            emitSystem(topic: isScreenOn ? "phone.screen.on" : "phone.screen.off", payload: nil)
        }
        if let isLocked, isLocked != lastLocked {
            lastLocked = isLocked
            emitSystem(topic: isLocked ? "phone.locked" : "phone.unlocked", payload: nil)
        }
        if let batteryPct, (batteryPct != lastBatteryPct || isCharging != lastCharging) {
            let hadPrevious = lastBatteryPct != nil
            lastBatteryPct = batteryPct
            lastCharging = isCharging
            if hadPrevious {
                emitSystem(topic: "phone.battery", payload: Self.jsonString(["pct": batteryPct, "chg": isCharging]))
            }
        }
    }

    private func emitSystem(topic: String, payload: String?) {
        let record = appendRecord(dir: "sys", topic: topic, payload: payload)
        dispatchRules(for: record)
    }

    // MARK: - Rules & TTL

    @discardableResult
    func addRule(_ rule: EventRule) -> EventRule {
        rules.removeAll { $0.id == rule.id }
        rules.append(rule)
        persistRules()
        return rule
    }

    @discardableResult
    func removeRule(id: String) -> Bool {
        let before = rules.count
        rules.removeAll { $0.id == id }
        activeTTLWork.removeValue(forKey: id)?.cancel()
        if rules.count != before {
            persistRules()
            return true
        }
        return false
    }

    func events(since seq: Int, glob: String?) -> [EventRecord] {
        history.filter { record in
            guard record.seq > seq else { return false }
            if let glob, !glob.isEmpty {
                return EventBridgeContract.matchesGlob(glob, topic: record.topic)
            }
            return true
        }
    }

    func configSummaryJSON() -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "enabled": .bool(enabled),
            "targetPkg": .string(targetPkg),
            "hasToken": .bool(hasToken),
            "ruleCount": .int(rules.count),
            "bleConnected": .bool(isBleConnected())
        ]
        if let lastIn { obj["lastIn"] = lastIn.jsonValue }
        if let lastOut { obj["lastOut"] = lastOut.jsonValue }
        return obj
    }

    private func dispatchRules(for record: EventRecord) {
        for rule in rules where EventBridgeContract.matchesGlob(rule.glob, topic: record.topic) {
            if let action = rule.action {
                runBuiltinAction?(action)
            }
            if let exec = rule.exec, !exec.isEmpty {
                runExec?(exec, env(for: record))
            }
            if let ttl = rule.ttlSeconds, ttl > 0, (rule.onExpireAction != nil || (rule.onExpireExec?.isEmpty == false)) {
                armTTL(for: rule, ttl: ttl)
            }
        }
    }

    private func armTTL(for rule: EventRule, ttl: Int) {
        activeTTLWork.removeValue(forKey: rule.id)?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.fireExpire(for: rule, reason: "ttl_expired")
        }
        activeTTLWork[rule.id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(ttl), execute: work)
    }

    private func expireAllActiveTTLs(reason: String) {
        let activeIDs = Array(activeTTLWork.keys)
        for id in activeIDs {
            activeTTLWork.removeValue(forKey: id)?.cancel()
            if let rule = rules.first(where: { $0.id == id }) {
                fireExpire(for: rule, reason: reason)
            }
        }
    }

    private func fireExpire(for rule: EventRule, reason: String) {
        activeTTLWork.removeValue(forKey: rule.id)
        if let action = rule.onExpireAction {
            runBuiltinAction?(action)
        }
        if let exec = rule.onExpireExec, !exec.isEmpty {
            runExec?(exec, [
                "ADBBLE_EVENT_TOPIC": rule.glob,
                "ADBBLE_EVENT_REASON": reason
            ])
        }
    }

    private func env(for record: EventRecord) -> [String: String] {
        var vars: [String: String] = [
            "ADBBLE_EVENT_TOPIC": record.topic,
            "ADBBLE_EVENT_DIR": record.dir
        ]
        if let payload = record.payload {
            vars["ADBBLE_EVENT_PAYLOAD"] = payload
        }
        return vars
    }

    private func appendRecord(dir: String, topic: String, payload: String?) -> EventRecord {
        let record = EventRecord(
            seq: nextSeq,
            dir: dir,
            topic: topic,
            payload: payload,
            timestamp: ISO8601DateFormatter().string(from: Date())
        )
        nextSeq += 1
        history.append(record)
        if history.count > Self.maxHistory {
            history.removeFirst(history.count - Self.maxHistory)
        }
        return record
    }

    private func persistRules() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: Keys.eventBridgeRules)
        }
    }

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    static func defaultExecRunner(argv: [String], extraEnv: [String: String]) {
        guard let executable = argv.first, !executable.isEmpty else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(argv.dropFirst())
        var env = ProcessInfo.processInfo.environment
        for (k, v) in extraEnv { env[k] = v }
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            PersistentLogStore.shared.log("event · exec failed (\(executable)): \(error.localizedDescription)")
        }
    }

    private static func jsonString(_ dict: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }
}
