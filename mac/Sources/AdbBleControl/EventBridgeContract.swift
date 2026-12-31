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

    /// Generic setup prompt copied from Settings UI (never contains the secret token).
    public static let setupPrompt = """
    Set up generic Android <-> Mac events with `adbble event` (run `adbble event schema` for the full contract).
    - Phone -> Mac (requires token): send broadcast `\(actionEmit)` to package `\(packageName)` with extras `\(extraToken)`, `\(extraTopic)`, optional `\(extraPayload)`. Run `adbble event sub <glob> --action <method> | --exec <cmd>` on Mac.
    - Mac -> Phone (no token): run `adbble event emit <topic> [--payload JSON]`. Catch broadcast `\(actionReceived)` on Android with extra `\(extraTopic)`.
    - Optional target lock: `adbble event config set --target-pkg <android.package.name>`.
    - Get the token separately with `adbble event token` (rotate with `--rotate --yes`).
    """

    /// In-process `ControlServer` methods allowed as rule `--action` / `--on-expire-action`.
    public static let builtinActions: [String] = [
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

    public static func amBroadcastSnippet(token: String, topic: String = "example.ping", payload: String? = nil) -> String {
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

    public static let commands: [ControlCommandDescriptor] = [
        ControlCommandDescriptor(
            method: "event.schema",
            cli: "adbble event schema",
            summary: "Return the canonical CB06 event bridge Intent contract, limits, built-in actions, and system topics",
            mutating: false,
            result: "{schemaVersion, package, actionIn, actionOut, extras, topicPattern, maxPayloadBytes, rateLimitMs, builtinActions[], systemTopics[]}"
        ),
        ControlCommandDescriptor(
            method: "event.config.get",
            cli: "adbble event config get",
            summary: "Return event bridge status and config with eventToken redacted",
            mutating: false,
            result: "{enabled, targetPkg, hasToken, ruleCount, bleConnected, lastIn?, lastOut?}"
        ),
        ControlCommandDescriptor(
            method: "event.config.set",
            cli: "adbble event config set [--enabled true|false] [--target-pkg PKG]",
            summary: "Update event bridge config and push over CB06 0x06 when BLE is connected",
            mutating: true,
            params: [
                ControlCommandParam(name: "enabled", type: "bool", required: false, summary: "Enable or disable the generic event bridge"),
                ControlCommandParam(name: "targetPkg", type: "string", required: false, summary: "Optional Android package to scope outbound EVENT_RECEIVED broadcasts (empty clears)")
            ],
            result: "{enabled, targetPkg, hasToken, ruleCount, bleConnected, lastIn?, lastOut?}"
        ),
        ControlCommandDescriptor(
            method: "event.token",
            cli: "adbble event token [--rotate --yes]",
            summary: "Reveal or rotate the revocable event bridge token (separate from BLE pairToken and HTTP token)",
            mutating: true,
            params: [
                ControlCommandParam(name: "rotate", type: "bool", required: false, summary: "Generate a new random token and push to phone (invalidates existing callers)")
            ],
            result: "{token, rotated}"
        ),
        ControlCommandDescriptor(
            method: "event.snippet",
            cli: "adbble event snippet [--topic T] [--payload JSON]",
            summary: "Emit a ready-to-paste am broadcast command with the current eventToken pre-filled",
            mutating: false,
            params: [
                ControlCommandParam(name: "topic", type: "string", required: false, summary: "Topic name", defaultValue: .string("example.ping")),
                ControlCommandParam(name: "payload", type: "string", required: false, summary: "Optional JSON payload string")
            ],
            result: "{command, action, package, topic}"
        ),
        ControlCommandDescriptor(
            method: "event.emit",
            cli: "adbble event emit <topic> [--payload JSON]",
            summary: "Send a generic event over CB06 0x1D to broadcast EVENT_RECEIVED on Android",
            mutating: true,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "topic", type: "string", required: true, summary: "Event topic matching ^[a-z0-9][a-z0-9._-]{0,63}$"),
                ControlCommandParam(name: "payload", type: "string", required: false, summary: "Optional JSON payload string (<= 2048 bytes)")
            ],
            result: "{sent:true, topic}"
        ),
        ControlCommandDescriptor(
            method: "event.test",
            cli: "adbble event test",
            summary: "Send a synthetic event.test broadcast to Android to verify the bridge end to end",
            mutating: true,
            requiresBle: true,
            result: "{sent:true, topic:\"event.test\", enabled}"
        ),
        ControlCommandDescriptor(
            method: "event.sub",
            cli: "adbble event sub <glob> [--action METHOD | --exec CMD...] [--ttl SEC] [--on-expire-action METHOD]",
            summary: "Subscribe a rule to incoming CB06 and synthesized CB04/CB07 topics",
            mutating: true,
            params: [
                ControlCommandParam(name: "id", type: "string", required: false, summary: "Optional rule id (defaults to generated id)"),
                ControlCommandParam(name: "glob", type: "string", required: true, summary: "Topic or glob pattern (e.g. domain.entity.event, domain.*)"),
                ControlCommandParam(name: "action", type: "string", required: false, summary: "In-process ControlServer action (no subprocess fork)", enumValues: EventBridgeContract.builtinActions),
                ControlCommandParam(name: "exec", type: "[string]", required: false, summary: "Argv array executed via Process with ADBBLE_EVENT_TOPIC/PAYLOAD env vars"),
                ControlCommandParam(name: "ttl", type: "int", required: false, summary: "Optional rule expiry timer in seconds", minValue: 1, maxValue: 86400),
                ControlCommandParam(name: "onExpireAction", type: "string", required: false, summary: "In-process action on TTL expiry or BLE disconnect", enumValues: EventBridgeContract.builtinActions),
                ControlCommandParam(name: "onExpireExec", type: "[string]", required: false, summary: "Argv executed on TTL expiry or BLE disconnect")
            ],
            result: "{rule}"
        ),
        ControlCommandDescriptor(
            method: "event.unsub",
            cli: "adbble event unsub <id>",
            summary: "Remove an event rule and cancel any active TTL timer",
            mutating: true,
            params: [
                ControlCommandParam(name: "id", type: "string", required: true, summary: "Rule id from event.ls")
            ],
            result: "{removed, id}"
        ),
        ControlCommandDescriptor(
            method: "event.ls",
            cli: "adbble event ls",
            summary: "List subscribed event rules and recent bridge activity",
            mutating: false,
            result: "{count, rules[], lastIn?, lastOut?}"
        ),
        ControlCommandDescriptor(
            method: "event.watch",
            cli: "adbble event watch [glob] [--since SEQ]",
            summary: "Return recent wire and synthesized system events since a sequence cursor",
            mutating: false,
            params: [
                ControlCommandParam(name: "glob", type: "string", required: false, summary: "Optional topic glob filter"),
                ControlCommandParam(name: "since", type: "int", required: false, summary: "Return events with seq > since", defaultValue: .int(0), minValue: 0)
            ],
            result: "{count, lastSeq, events[]}"
        )
    ]
}
