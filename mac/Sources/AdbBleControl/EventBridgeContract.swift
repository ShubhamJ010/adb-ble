import Foundation

/// Single source of truth for the generic CB06 event bridge contract (ADR-019).
/// Shared by `AdbBle.app` and `adbble` CLI so schema, validation, and snippets never drift.
public enum EventBridgeContract {
    public static let packageName = "in.sj010.adbble"
    public static let actionEmit = "in.sj010.adbble.EVENT_EMIT"
    public static let actionReceived = "in.sj010.adbble.EVENT_RECEIVED"

    public static let extraToken = "token"
    public static let extraTopic = "topic"
    public static let extraPayload = "payload"

    public static let maxPayloadBytes = 2048
    public static let rateLimitMs = 1000
    public static let topicPattern = "^[a-z0-9][a-z0-9._-]{0,63}$"

    /// In-process `ControlServer` methods allowed as rule `--action` / `--on-expire-action`.
    public static let builtinActions: [String] = [
        "caffeinate.on",
        "caffeinate.off",
        "adb.connect",
        "adb.disconnect",
        "mount",
        "unmount"
    ]

    /// Synthesized Mac-side lifecycle/telemetry topics (zero extra BLE traffic).
    public static let systemTopics: [String] = [
        "ble.connected",
        "ble.disconnected",
        "phone.fg.changed",
        "phone.screen.on",
        "phone.screen.off",
        "phone.locked",
        "phone.unlocked",
        "phone.battery"
    ]

    public static func isValidTopic(_ topic: String) -> Bool {
        guard !topic.isEmpty, topic.count <= 64 else { return false }
        return topic.range(of: topicPattern, options: .regularExpression) != nil
    }

    /// Validates a glob pattern used in `event.sub` / `event.watch` (same charset plus `*`).
    public static func isValidGlob(_ glob: String) -> Bool {
        guard !glob.isEmpty, glob.count <= 64 else { return false }
        return glob.range(of: "^[a-z0-9*][a-z0-9._*-]{0,63}$", options: .regularExpression) != nil
    }

    /// Simple glob matcher supporting `*` across `.`-separated topic names.
    public static func matchesGlob(_ pattern: String, topic: String) -> Bool {
        if pattern == topic { return true }
        if pattern == "*" { return true }
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
        return topic.range(of: "^\(escaped)$", options: .regularExpression) != nil
    }

    public static func isValidPackageName(_ pkg: String) -> Bool {
        guard !pkg.isEmpty, pkg.count <= 128 else { return false }
        return pkg.range(of: "^[a-zA-Z][a-zA-Z0-9_]*(\\.[a-zA-Z][a-zA-Z0-9_]*)+$", options: .regularExpression) != nil
    }

    public static func amBroadcastSnippet(token: String, topic: String = "location.home", payload: String? = nil) -> String {
        var parts = [
            "am broadcast",
            "-a \(actionEmit)",
            "-p \(packageName)",
            "--es \(extraToken) '\(token)'",
            "--es \(extraTopic) '\(topic)'"
        ]
        if let payload, !payload.isEmpty {
            let escaped = payload.replacingOccurrences(of: "'", with: "'\\''")
            parts.append("--es \(extraPayload) '\(escaped)'")
        }
        return parts.joined(separator: " ")
    }

    public static func schemaJSON() -> [String: JSONValue] {
        [
            "schemaVersion": .string(ControlSocketConfig.schemaVersion),
            "package": .string(packageName),
            "actionIn": .string(actionEmit),
            "actionOut": .string(actionReceived),
            "extras": .object([
                "token": .string(extraToken),
                "topic": .string(extraTopic),
                "payload": .string(extraPayload)
            ]),
            "topicPattern": .string(topicPattern),
            "maxPayloadBytes": .int(maxPayloadBytes),
            "rateLimitMs": .int(rateLimitMs),
            "syncAck": .string("ordered broadcast setResultData JSON (am broadcast)"),
            "coalesce": .string("latest-wins 1-slot per topic during rate-limit window"),
            "builtinActions": .array(builtinActions.map(JSONValue.string)),
            "systemTopics": .array(systemTopics.map(JSONValue.string))
        ]
    }
}
