import Darwin
import Foundation

/// Shared IPC contract between `AdbBle.app` (`ControlServer`) and `adbble` CLI.
public enum ControlSocketConfig {
    /// Must match the app version trio (AndroidManifest/Info.plist/SetupConfig);
    /// `scripts/check-version.sh` enforces it so the schema can never drift.
    public static let schemaVersion = "0.1.1"
    public static let maxPayloadBytes = 64 * 1024

    /// Exit codes: 0 ok, 1 command/validation error, 2 control disabled or app
    /// unreachable, 3 phone BLE link disconnected.
    public static let exitCodes: [Int32: String] = [
        0: "ok",
        1: "command_error",
        2: "disabled_or_unreachable",
        3: "ble_disconnected"
    ]

    /// Single source for the agent setup prompt (Settings UI copy + CLI `prompt`).
    public static let cavemanPrompt = """
    Use `adbble` CLI (auto JSON when piped, or `--json`) to control paired Android via AdbBle.app.
    Setup if missing (never use sudo):
    1. Link CLI: `mkdir -p ~/.local/bin && ln -sf /Applications/AdbBle.app/Contents/Helpers/adbble ~/.local/bin/adbble`
    2. Check socket `0600`: `stat -f '%OLp' "$HOME/Library/Application Support/AdbBle/control.sock"` (if missing, ask user to toggle Local Agent Control ON in AdbBle Settings -> AI Agentic).
    3. Install global skill + symlink active agent dirs (~/.claude, ~/.codex, ~/.cursor, ~/.gemini/antigravity): `mkdir -p ~/.agents/skills/adbble && ln -sf /Applications/AdbBle.app/Contents/Resources/SKILL.md ~/.agents/skills/adbble/SKILL.md`, then `ln -sfn ~/.agents/skills/adbble <dir>/skills/adbble` only where `<dir>` exists.
    Use: `adbble adb connect` -> get `serial` -> `adb -s <serial> ...`. Run `adbble doctor` to verify setup, `adbble --help` or `adbble schema` for all commands.
    Phone app setup/update/reinstall: `adbble --setup [--intent add|update|reinstall] [--serial S] [--pair ADDR --code CODE] [--connect ADDR] [--shizuku]` (default add; reinstall needs --yes); it guides with `next[]` when the phone needs connection or debugging approval.
    Shizuku (wireless ADB wake): `adbble shizuku [--serial S]` installs the recommended thedjchi fork when missing and starts it over ADB; results include `next[]` for manual phone steps.
    Download found files: `adbble files download <phone-path...>` (dest defaults to ~/Downloads; `--waiting` pulls a phone Share Sheet batch). `adbble files upload <path...> --wait` waits for the transfer to finish.
    """

    public static var directoryURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AdbBle", isDirectory: true)
    }

    public static var socketURL: URL {
        directoryURL.appendingPathComponent("control.sock")
    }
}

/// Minimal JSON value representation for typed IPC envelopes without `Any`.
public enum JSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([JSONValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: JSONValue].self) {
            self = .object(o)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let b): try container.encode(b)
        case .int(let i): try container.encode(i)
        case .double(let d): try container.encode(d)
        case .string(let s): try container.encode(s)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }
}

public struct ControlRequest: Codable, Sendable {
    public let id: String
    public let method: String
    public let params: [String: JSONValue]
    /// Validate only (server-side); never execute the mutating action.
    public let dryRun: Bool
    /// share.* only: server waits for the started transfer to settle and
    /// returns its terminal phase instead of a bare `started`.
    public let wait: Bool
    /// Retried mutating calls with the same key replay the stored response
    /// instead of executing twice.
    public let idempotencyKey: String?
    /// Explicit confirmation for destructive methods (enforced server-side).
    public let confirm: Bool

    public init(
        id: String = UUID().uuidString,
        method: String,
        params: [String: JSONValue] = [:],
        dryRun: Bool = false,
        wait: Bool = false,
        idempotencyKey: String? = nil,
        confirm: Bool = false
    ) {
        self.id = id
        self.method = method
        self.params = params
        self.dryRun = dryRun
        self.wait = wait
        self.idempotencyKey = idempotencyKey
        self.confirm = confirm
    }
}

public struct ControlError: Codable, Sendable {
    public let code: String
    public let message: String
    public let exitCode: Int32
    /// True when retrying the same call can succeed without user intervention
    /// (transient link/app errors); false means fix the cause first.
    public let retryable: Bool
    /// Recovery next step for the agent, derived from `code` when not given.
    public let hint: String?

    private static let retryableCodes: Set<String> = [
        "ble_disconnected", "app_unreachable", "app_terminating",
        "fetch_port_failed", "adb_connect_failed", "mount_failed", "socket_error",
        "transfer_timeout"
    ]

    private static let hintsByCode: [String: String] = [
        "ble_disconnected": "Run 'adbble status'; reconnect the phone in AdbBle, then retry (retryable).",
        "disabled": "Ask the user to enable Local Agent Control in AdbBle Settings -> AI Agentic.",
        "control_disabled": "Ask the user to launch AdbBle and enable Local Agent Control in Settings -> AI Agentic.",
        "app_unreachable": "Ensure AdbBle is running and Local Agent Control is on, then retry (retryable).",
        "app_terminating": "Relaunch AdbBle, then retry (retryable).",
        "confirmation_required": "Retry with --yes to confirm this destructive command.",
        "invalid_params": "Run 'adbble schema <method>' for typed params, fix the named param, then retry.",
        "file_not_found": "Check the path with 'adbble files list <dir>' or 'adbble files find <name>', then retry.",
        "file_exists": "Pick a different dest or retry with --force to overwrite.",
        "idempotency_conflict": "Retry with a new --idempotency-key for the changed params.",
        "wifi_ip_missing": "Connect Mac and Android to the same Wi-Fi, keep AdbBle open, then retry.",
        "unknown_method": "Run 'adbble schema' for available methods.",
        "unknown_command": "Run 'adbble --help' for available commands.",
        "fs_unreachable": "Keep the Android on this Wi-Fi with AdbBle open, then retry (retryable).",
        "fs_permission": "Ask the user to grant All files access to AdbBle on the Android.",
        "transfer_busy": "Wait for the current transfer to settle (poll 'adbble status'), then retry (retryable).",
        "transfer_failed": "See the transfer pill / 'adbble logs' for the cause; fix it, then retry the send.",
        "transfer_timeout": "Poll 'adbble status' for transfer.phase; retry the command once it settles (retryable).",
        "adb_busy": "Wait for the current ADB operation to settle (poll 'adbble status'), then retry (retryable).",
        "fs_error": "Run 'adbble doctor' and 'adbble logs' for the cause; fix it, then retry.",
        "invalid_request": "Send one JSON object per line with id/method/params; run 'adbble schema' for the contract.",
        "missing_path": "Pass the required path argument (see 'adbble schema <method>').",
        "missing_paths": "Pass at least one path argument (see 'adbble schema <method>').",
        "partial_failure": "Successes listed in result are done — keep them and retry only the paths in result.errors (with --force if file_exists).",
        "screen_locked": "Ask the user to unlock the Mac screen, then retry.",
        "encode_error": "Retry the command; if it repeats, report it with 'adbble logs'.",
        "write_error": "Ensure AdbBle is running and Local Agent Control is on, then retry (retryable).",
        "invalid_response": "Ensure AdbBle is running and Local Agent Control is on, then retry (retryable).",
        "fetch_port_failed": "Keep AdbBle open with BLE connected on the same Wi-Fi, then retry (retryable).",
        "adb_connect_failed": "Run 'adbble status'; use 'adbble adb connect' to re-establish wireless ADB, then retry (retryable).",
        "mount_failed": "Run 'adbble doctor'; keep BLE connected and the phone on this Wi-Fi, then retry (retryable).",
        "socket_error": "Ensure AdbBle is running and Local Agent Control is on, then retry (retryable).",
        "window_unavailable": "Update AdbBle; this build has no mirror window.",
        "adb_missing": "Install Android platform-tools or set $ADB, then retry.",
        "no_device": "Connect the phone with USB debugging on (or --connect <ip:port>), approve the prompt, then rerun 'adbble --setup'.",
        "device_unauthorized": "Approve the debugging prompt on the phone, then rerun 'adbble --setup'.",
        "device_offline": "Reconnect USB or wireless ADB, then rerun 'adbble --setup'.",
        "device_not_found": "Run 'adb devices -l' to check attached serials, then retry with a valid --serial <serial>.",
        "already_setup": "Use 'adbble --setup --intent update' (keeps data) or 'adbble --setup --intent reinstall --yes' (fresh).",
        "multiple_devices": "Pass --serial <serial> (from 'adb devices -l') to choose the phone, then retry.",
        "apk_missing": "Run 'make android', then 'make install'; then retry 'adbble --setup'.",
        "bad_signature": "Rebuild the bundled APK with the pinned release key: 'make android', then 'make install'.",
        "install_failed": "Check the phone connection and debugging approval, then retry 'adbble --setup'.",
        "signature_mismatch": "Run 'adbble --setup --intent reinstall --yes' to replace the differently signed app.",
        "pair_failed": "Check the pairing IP:port and 6-digit code on the phone's Wireless debugging screen, then retry.",
        "connect_failed": "Check the Wireless debugging IP:port and that phone and Mac share Wi-Fi, then retry.",
        "pair_token_failed": "Check the phone connection, then retry 'adbble --setup'.",
        "setup_failed": "Run 'adbble --setup' again; check 'adbble status' and 'adbble logs' for the cause.",
        "shizuku_download_failed": "Check the internet connection, then retry 'adbble shizuku'; or download the latest APK from thedjchi/Shizuku and install it over ADB.",
        "shizuku_install_failed": "Uninstall any other Shizuku build on the phone for moe.shizuku.privileged.api, then retry 'adbble shizuku'."
    ]

    public init(code: String, message: String, exitCode: Int32 = 1, retryable: Bool? = nil, hint: String? = nil) {
        self.code = code
        self.message = message
        self.exitCode = exitCode
        self.retryable = retryable ?? Self.retryableCodes.contains(code)
        self.hint = hint ?? Self.hintsByCode[code]
    }
}

public struct ControlMeta: Codable, Sendable {
    public let schemaVersion: String
    public let method: String
    /// Server-side handler latency; omitted on CLI-local envelopes.
    public let latencyMs: Int?

    public init(schemaVersion: String = ControlSocketConfig.schemaVersion, method: String, latencyMs: Int? = nil) {
        self.schemaVersion = schemaVersion
        self.method = method
        self.latencyMs = latencyMs
    }
}

public struct ControlResponse: Codable, Sendable {
    public let id: String
    public let ok: Bool
    public let result: [String: JSONValue]?
    public let error: ControlError?
    /// Suggested follow-up commands for the agent's likely next step.
    public let next: [String]?
    public let meta: ControlMeta

    public init(id: String, ok: Bool, result: [String: JSONValue]?, error: ControlError?, next: [String]? = nil, meta: ControlMeta) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
        self.next = next
        self.meta = meta
    }

    public static func success(
        id: String,
        method: String,
        result: [String: JSONValue],
        next: [String]? = nil
    ) -> ControlResponse {
        ControlResponse(
            id: id,
            ok: true,
            result: result,
            error: nil,
            next: next,
            meta: ControlMeta(method: method)
        )
    }

    public static func failure(
        id: String,
        method: String,
        code: String,
        message: String,
        exitCode: Int32 = 1,
        retryable: Bool? = nil,
        next: [String]? = nil
    ) -> ControlResponse {
        ControlResponse(
            id: id,
            ok: false,
            result: nil,
            error: ControlError(code: code, message: message, exitCode: exitCode, retryable: retryable),
            next: next,
            meta: ControlMeta(method: method)
        )
    }
}

public struct ControlCommandParam: Codable, Sendable {
    public let name: String
    public let type: String
    public let required: Bool
    public let summary: String
    /// Machine-readable constraints (additive; nil = unconstrained/unset).
    public let defaultValue: JSONValue?
    public let minValue: Int?
    public let maxValue: Int?
    public let enumValues: [String]?
    /// True when the handler clamps values above maxValue (and signals
    /// `clamped:true`) instead of rejecting them; false/nil = reject.
    public let clamps: Bool?
    /// Deprecation drift signals (additive; nil = current).
    public let deprecated: Bool?
    public let replacedBy: String?
    public let removedIn: String?

    public init(
        name: String, type: String, required: Bool, summary: String,
        defaultValue: JSONValue? = nil, minValue: Int? = nil, maxValue: Int? = nil,
        enumValues: [String]? = nil, clamps: Bool? = nil,
        deprecated: Bool? = nil, replacedBy: String? = nil, removedIn: String? = nil
    ) {
        self.name = name
        self.type = type
        self.required = required
        self.summary = summary
        self.defaultValue = defaultValue
        self.minValue = minValue
        self.maxValue = maxValue
        self.enumValues = enumValues
        self.clamps = clamps
        self.deprecated = deprecated
        self.replacedBy = replacedBy
        self.removedIn = removedIn
    }
}

public struct ControlCommandDescriptor: Codable, Sendable {
    public let method: String
    public let cli: String
    public let summary: String
    public let mutating: Bool
    /// Destructive methods need explicit `--yes` confirmation (server-enforced).
    public let destructive: Bool
    public let params: [ControlCommandParam]
    public let result: String
    /// Schema version that introduced this method (additive drift signal).
    public let since: String?
    /// True when the phone BLE link must be up (drives the shared
    /// `ble_disconnected` boundary check instead of per-handler copies).
    public let requiresBle: Bool

    public init(
        method: String,
        cli: String,
        summary: String,
        mutating: Bool,
        destructive: Bool = false,
        requiresBle: Bool = false,
        params: [ControlCommandParam] = [],
        result: String,
        since: String? = nil
    ) {
        self.method = method
        self.cli = cli
        self.summary = summary
        self.mutating = mutating
        self.destructive = destructive
        self.requiresBle = requiresBle
        self.params = params
        self.result = result
        self.since = since
    }
}

public enum ControlCommandSchema {
    public static let all: [ControlCommandDescriptor] = [
        ControlCommandDescriptor(
            method: "status",
            cli: "adbble status",
            summary: "Return BLE, ADB, storage mount, pending share, and phone screen/foreground-app state",
            mutating: false,
            result: "{bleConnected, adbConnected, serial?, mountPath?, caffeinateActive, screenOn?, foregroundApp?, previousApp?, transfer?, lastError?} — screenOn/foregroundApp/previousApp omitted while unknown (no telemetry yet / no phone Usage Access); foregroundApp = frontmost (last-resumed) package, previousApp = distinct package before it; not visible while screenOn=false"
        ),
        ControlCommandDescriptor(
            method: "doctor",
            cli: "adbble doctor",
            summary: "Setup check: CLI verifies socket file locally, then calls this method for app/BLE/ADB state (same payload as status)",
            mutating: false,
            result: "{bleConnected, adbConnected, serial?, mountPath?, caffeinateActive, screenOn?, foregroundApp?, previousApp?, transfer?, lastError?}",
            since: "0.0.58"
        ),
        ControlCommandDescriptor(
            method: "adb.fetch_port",
            cli: "adbble adb fetch-port",
            summary: "Wake wireless ADB via BLE and return phone IP and port",
            mutating: true,
            requiresBle: true,
            result: "{ip, port, serial}"
        ),
        ControlCommandDescriptor(
            method: "adb.connect",
            cli: "adbble adb connect",
            summary: "Idempotently fetch ADB port if needed and run adb connect",
            mutating: true,
            requiresBle: true,
            result: "{ip, port, serial, alreadyConnected}"
        ),
        ControlCommandDescriptor(
            method: "adb.disconnect",
            cli: "adbble adb disconnect",
            summary: "Disconnect ADB, stop local daemon, and disable phone wireless ADB",
            mutating: true,
            destructive: true,
            result: "{disconnected:true, adbState:\"idle\"}"
        ),
        ControlCommandDescriptor(
            method: "mount",
            cli: "adbble mount [--headless]",
            summary: "Mount phone /sdcard in Finder via WebDAV; waits for the mount and returns its path. With headless=true: start only the loopback WebDAV server (no Finder mount) and return its URL for rclone (:webdav:). State-idempotent: safe to retry without --idempotency-key.",
            mutating: true,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "headless", type: "bool", required: false, summary: "Skip the Finder mount; serve WebDAV on loopback only and return url+port")
            ],
            result: "{mounted, alreadyMounted, alreadyServing?, servingMode? (finder|headless|starting), path? (Finder), headless?, url?, port?}"
        ),
        ControlCommandDescriptor(
            method: "unmount",
            cli: "adbble unmount",
            summary: "Unmount phone storage from Finder. State-idempotent: safe to retry without --idempotency-key.",
            mutating: true,
            destructive: true,
            result: "{mounted:false}"
        ),
        ControlCommandDescriptor(
            method: "sync.list",
            cli: "adbble sync list",
            summary: "List registered folder sync rules and their live state",
            mutating: false,
            result: "{count, activeId?, registryPath, rules[]}"
        ),
        ControlCommandDescriptor(
            method: "sync.add",
            cli: "adbble sync add <mac-path> <phone-path> [--name N] [--mode copy|pull|bisync] [--every 3h] [--on-connect|--no-on-connect] [--read-only] [--no-visuals] [--dry-run]",
            summary: "Register a Mac<->Android folder sync rule (central registry, Finder Tag + icon, timer + on-connect triggers)",
            mutating: true,
            params: [
                ControlCommandParam(name: "macPath", type: "string", required: true, summary: "Local Mac folder path"),
                ControlCommandParam(name: "phonePath", type: "string", required: true, summary: "Android folder path under /sdcard"),
                ControlCommandParam(name: "name", type: "string", required: false, summary: "Optional rule slug id"),
                ControlCommandParam(name: "mode", type: "string", required: false, summary: "copy (Mac->phone), pull (phone->Mac), or bisync (default bisync)", defaultValue: .string("bisync"), enumValues: ["copy", "pull", "bisync"]),
                ControlCommandParam(name: "every", type: "string", required: false, summary: "Interval like 3d, 3h, 30m, or 0 for manual (default 3h)", defaultValue: .string("3h")),
                ControlCommandParam(name: "onConnect", type: "bool", required: false, summary: "Also sync automatically on BLE connect (default true)", defaultValue: .bool(true)),
                ControlCommandParam(name: "readOnly", type: "bool", required: false, summary: "Never delete or write back to Mac (forces copy)"),
                ControlCommandParam(name: "visuals", type: "bool", required: false, summary: "Apply colored Android Sync Finder Tag and folder icon (default true)", defaultValue: .bool(true)),
                ControlCommandParam(name: "dryRun", type: "bool", required: false, summary: "Validate paths and check iCloud evicted files without saving")
            ],
            result: "{rule, warnings[], evictedCloudFiles}"
        ),
        ControlCommandDescriptor(
            method: "sync.run",
            cli: "adbble sync run <name> [--dry-run] [--resync]",
            summary: "Run one folder sync rule through the serialized queue (reuses live WebDAV server if present)",
            mutating: true,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "name", type: "string", required: true, summary: "Rule id from `adbble sync list`"),
                ControlCommandParam(name: "dryRun", type: "bool", required: false, summary: "Preview changes without writing"),
                ControlCommandParam(name: "resync", type: "bool", required: false, summary: "Pass --resync for first-time bisync seed")
            ],
            result: "{id, ok, dryRun, status, detail, output?, rule?}"
        ),
        ControlCommandDescriptor(
            method: "sync.pause",
            cli: "adbble sync pause <name>",
            summary: "Pause scheduled and on-connect runs for a folder sync rule",
            mutating: true,
            params: [ControlCommandParam(name: "name", type: "string", required: true, summary: "Rule id")],
            result: "{rule}"
        ),
        ControlCommandDescriptor(
            method: "sync.resume",
            cli: "adbble sync resume <name>",
            summary: "Resume scheduled and on-connect runs for a folder sync rule",
            mutating: true,
            params: [ControlCommandParam(name: "name", type: "string", required: true, summary: "Rule id")],
            result: "{rule}"
        ),
        ControlCommandDescriptor(
            method: "sync.remove",
            cli: "adbble sync remove <name> [--keep-tag]",
            summary: "Remove a folder sync rule and strip Finder visuals (never deletes files)",
            mutating: true,
            destructive: true,
            params: [
                ControlCommandParam(name: "name", type: "string", required: true, summary: "Rule id"),
                ControlCommandParam(name: "keepTag", type: "bool", required: false, summary: "Keep Finder tag and icon on the Mac folder")
            ],
            result: "{removed, macPath, filesDeleted:false}"
        ),

        ControlCommandDescriptor(
            method: "logs",
            cli: "adbble logs [--tail N]",
            summary: "Return recent AdbBle log entries",
            mutating: false,
            params: [
                ControlCommandParam(name: "tail", type: "int", required: false, summary: "Entries to return (default 40, max 200, clamped with clamped:true)", defaultValue: .int(40), minValue: 1, maxValue: 200, clamps: true)
            ],
            result: "{count, lines[]}"
        ),
        ControlCommandDescriptor(
            method: "files.list",
            cli: "adbble files list <path>",
            summary: "List one phone directory (read-only; 5-min listing cache)",
            mutating: false,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "path", type: "string", required: true, summary: "Phone path relative to /sdcard, e.g. /Download"),
                ControlCommandParam(name: "refresh", type: "bool", required: false, summary: "Bypass the listing cache")
            ],
            result: "{path, count, entries[{path,name,size,modified,isDirectory}]}"
        ),
        ControlCommandDescriptor(
            method: "files.find",
            cli: "adbble files find [pattern] [--root P] [--ext a,b] [--type file|dir]",
            summary: "Bounded metadata search over phone storage (read-only; listings only, never file bytes)",
            mutating: false,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "pattern", type: "string", required: false, summary: "Case-insensitive name substring; omit to match all"),
                ControlCommandParam(name: "root", type: "string", required: false, summary: "Start directory (default /); prefer targeted roots like /Download"),
                ControlCommandParam(name: "ext", type: "[string]", required: false, summary: "Extensions without dot, e.g. [\"jpg\",\"pdf\"]; files only"),
                ControlCommandParam(name: "type", type: "string", required: false, summary: "file | dir | any (default any)", defaultValue: .string("any"), enumValues: ["file", "dir", "any"]),
                ControlCommandParam(name: "minSize", type: "int", required: false, summary: "Minimum size in bytes (files only)", minValue: 0),
                ControlCommandParam(name: "modifiedAfter", type: "string", required: false, summary: "ISO8601 date; entries modified at/after it"),
                ControlCommandParam(name: "maxDepth", type: "int", required: false, summary: "Descent depth from root (default 4, max 12)", defaultValue: .int(4), minValue: 1, maxValue: 12),
                ControlCommandParam(name: "maxResults", type: "int", required: false, summary: "Hit cap (default 50, max 1000); reaching it sets truncated", defaultValue: .int(50), minValue: 1, maxValue: 1000),
                ControlCommandParam(name: "timeout", type: "int", required: false, summary: "Seconds budget (default 15, max 60); expiry sets truncated", defaultValue: .int(15), minValue: 1, maxValue: 60),
                ControlCommandParam(name: "refresh", type: "bool", required: false, summary: "Bypass the listing cache")
            ],
            result: "{root, count, truncated, scannedDirs, scannedEntries, elapsedMs, errors[], entries[{path,name,size,modified,isDirectory}]}"
        ),
        ControlCommandDescriptor(
            method: "files.stat",
            cli: "adbble files stat <path>",
            summary: "Stat one phone path (size, modified, staged .part bytes; read-only)",
            mutating: false,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "path", type: "string", required: true, summary: "Phone path relative to /sdcard")
            ],
            result: "{path, name, isDirectory, size, modified, partSize}"
        ),
        ControlCommandDescriptor(
            method: "files.download",
            cli: "adbble files download <phone-path...> [--dest DIR] [--force] [--waiting] [--wait]",
            summary: "Download phone files/dirs to the Mac, waiting for completion (existing PhoneFs stream; per-path results, failures collected). Partial failure: ok:false + code partial_failure WITH result.downloaded valid — keep successes, retry only result.errors paths. --waiting pulls the phone Share Sheet batch instead (deletes phone copies on success); --wait applies there only",
            mutating: true,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "paths", type: "[string]", required: true, summary: "Phone file/dir paths relative to /sdcard (max 100); omit only with waiting=true"),
                ControlCommandParam(name: "dest", type: "string", required: false, summary: "Local dest: file path (single file only) or directory, created if missing (default ~/Downloads/<name>, or ~/Downloads for multi/dir). Ignored with waiting=true"),
                ControlCommandParam(name: "overwrite", type: "bool", required: false, summary: "Overwrite an existing dest (--force); default false -> per-path file_exists error"),
                ControlCommandParam(name: "waiting", type: "bool", required: false, summary: "Download the waiting Share Sheet batch from the phone slot to ~/Downloads, deleting phone copies on success; takes no paths/dest")
            ],
            result: "{count, downloaded[{path,name,size,bytesWritten,localPath}], errors[{path,code,message}]}; waiting: {waiting:true, started, pendingShares, transfer?, completed?}",
            since: "0.0.59"
        ),
        ControlCommandDescriptor(
            method: "files.upload",
            cli: "adbble files upload <path...> [--dest /sdcard/path] [--force] [--wait]",
            summary: "Upload local files/folders to the phone (default /sdcard/Download; multiple items land in one batch folder; async progress in transfer pill, --wait settles server-side)",
            mutating: true,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "paths", type: "[string]", required: true, summary: "Local file/folder paths; must exist (max 100)"),
                ControlCommandParam(name: "dest", type: "string", required: false, summary: "Phone destination folder relative to /sdcard (default /Download); existing same-name single file replaced only with overwrite=true"),
                ControlCommandParam(name: "overwrite", type: "bool", required: false, summary: "Replace an existing same-name dest file (--force); default false -> file_exists")
            ],
            result: "{started:true, count, dest, transferId?, transfer?}",
            since: "0.0.59"
        ),
        ControlCommandDescriptor(
            method: "caffeinate.on",
            cli: "adbble caffeinate [--ttl N]",
            summary: "Keep Mac display awake while BLE is connected",
            mutating: true,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "ttl", type: "int", required: false, summary: "Seconds (1...1800, default 600, clamped with clamped:true)", defaultValue: .int(600), minValue: 1, maxValue: 1800, clamps: true)
            ],
            result: "{active:true, expiresAt, ttlSeconds, clamped}"
        ),
        ControlCommandDescriptor(
            method: "caffeinate.off",
            cli: "adbble caffeinate off",
            summary: "Release display-awake assertion (idempotent)",
            mutating: true,
            result: "{active:false}"
        ),
        ControlCommandDescriptor(
            method: "stream",
            cli: "adbble stream <path> [--pos SEC]",
            summary: "Stream a local Mac video file (or web URL with mime=text/html) to the phone: local files get a token-guarded LAN HTTP Range server; web links open natively on the phone. Posts a tap-to-stream notification (zero copy)",
            mutating: true,
            requiresBle: true,
            params: [
                ControlCommandParam(name: "path", type: "string", required: true, summary: "Local Mac file path (video ext: mkv/mp4/mov/webm/avi/m4v) or an http(s) web URL"),
                ControlCommandParam(name: "posSec", type: "int", required: false, summary: "Resume position seconds (default 0)", defaultValue: .int(0), minValue: 0, maxValue: 86400)
            ],
            result: "{streaming:true, name, url, posSec}"
        ),
        ControlCommandDescriptor(
            method: "stream.stop",
            cli: "adbble stream stop",
            summary: "Stop the active Mac->phone video stream and dismiss the phone banner (idempotent)",
            mutating: true,
            result: "{streaming:false}"
        ),
        ControlCommandDescriptor(
            method: "mirror",
            cli: "adbble mirror [--app <pkg>] [--close]",
            summary: "Open the native phone mirror window (one click opens it; ADB connects first if needed). Trackpad scroll over the window drives the phone: two-finger up/down/left/right moves the phone content the same way; three-finger tap switches the panel's snap side, two-finger tap-or-hold long-presses the phone at the pointer. --app <pkg> opens only that app on a virtual display while the physical phone stays usable; omit for full-display mirror. --close stops the mirror",
            mutating: true,
            params: [
                ControlCommandParam(name: "open", type: "bool", required: false, summary: "true opens the window (default), false closes it", defaultValue: .bool(true)),
                ControlCommandParam(name: "app", type: "string", required: false, summary: "Android package name to show alone on a virtual display (e.g. com.whatsapp); omit for full-display mirror")
            ],
            result: "{open, adbConnected, targetPackage?}",
            since: "0.0.64"
        ),
        ControlCommandDescriptor(
            method: "setup",
            cli: "adbble --setup [--intent add|update|reinstall] [--serial S] [--pair ADDR --code CODE] [--connect ADDR] [--shizuku]",
            summary: "Set up, update, or reinstall the Android app over ADB: picks the phone, installs the bundled signed APK, grants permissions and starts the service, writes the Mac pair token, applies phone settings, and registers the phone. Default intent add skips an already-set-up phone; intent=reinstall is destructive (removes the app first, erases phone app settings, requires --yes). CLI shorthands: --add, --update, --reinstall, --suppress-copied-popup, --no-notifications, --no-battery-whitelist, --no-quick-tile. With shizuku:true/--shizuku it also installs and starts the recommended Shizuku fork (thedjchi). Missing phone or debugging approval returns next[] user guidance.",
            mutating: true,
            params: [
                ControlCommandParam(name: "intent", type: "string", required: false, summary: "add = set up a new phone; update = replace app, keep data; reinstall = uninstall then install (needs --yes)", defaultValue: .string("add"), enumValues: ["add", "update", "reinstall"]),
                ControlCommandParam(name: "serial", type: "string", required: false, summary: "ADB serial of the target phone when more than one is attached"),
                ControlCommandParam(name: "pair", type: "string", required: false, summary: "Wireless debugging pairing IP:port (use with code)"),
                ControlCommandParam(name: "code", type: "string", required: false, summary: "6-digit wireless debugging pairing code (use with pair)"),
                ControlCommandParam(name: "connect", type: "string", required: false, summary: "Wireless debugging IP:port to connect before setup"),
                ControlCommandParam(name: "suppressCopiedPopup", type: "bool", required: false, summary: "Silence Android's copied-toast (hides other System UI toasts too)", defaultValue: .bool(false)),
                ControlCommandParam(name: "notificationAccess", type: "bool", required: false, summary: "Grant notification listener access (default true)", defaultValue: .bool(true)),
                ControlCommandParam(name: "batteryWhitelist", type: "bool", required: false, summary: "Whitelist AdbBle from battery saver (default true)", defaultValue: .bool(true)),
                ControlCommandParam(name: "pinQuickTile", type: "bool", required: false, summary: "Add the AdbBle tile to Quick Settings (default true)", defaultValue: .bool(true)),
                ControlCommandParam(name: "shizuku", type: "bool", required: false, summary: "Also install and start the recommended Shizuku fork (thedjchi) for wireless ADB wake", defaultValue: .bool(false))
            ],
            result: "{completed, step, intent, device{serial,name,model,identity,registered}, installed, versionCode, versionName, permissionsFailed[], preferences{option:applied|already_pinned|skipped|failed}, shizuku?, warnings[], message, next[]}; failures carry error.code and next[] user steps",
            since: "0.0.67"
        ),
        ControlCommandDescriptor(
            method: "shizuku.setup",
            cli: "adbble shizuku [--serial S]",
            summary: "Install and start Shizuku on the phone over ADB. Uses the recommended thedjchi fork (Watchdog, start on boot, TCP mode) when Shizuku is missing, starts the service with Shizuku's ADB start command, and grants AdbBle access. Wireless ADB wake needs Shizuku; BLE works without it. ok:true with started:false means installed but the user must start it on the phone.",
            mutating: true,
            params: [
                ControlCommandParam(name: "serial", type: "string", required: false, summary: "ADB serial of the target phone when more than one is attached")
            ],
            result: "{installed, alreadyInstalled, started, version, message, next[]}; failures carry error.code and next[] user steps",
            since: "0.0.67"
        ),
        ControlCommandDescriptor(
            method: "schema",
            cli: "adbble schema [method]",
            summary: "Return the typed command schema (same contract the CLI emits offline)",
            mutating: false,
            params: [
                ControlCommandParam(name: "method", type: "string", required: false, summary: "Single method to describe; omit for all")
            ],
            result: "{schemaVersion, commands[]}"
        ),
    ]

    public static func descriptor(for method: String) -> ControlCommandDescriptor? {
        all.first { $0.method == method }
    }

    /// Descriptors as a JSON array value — the one encode/decode round-trip
    /// shared by the server `schema` method and the CLI schema/help emitters.
    public static func jsonArray(_ commands: [ControlCommandDescriptor]) -> JSONValue {
        guard let data = try? JSONEncoder().encode(commands),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .array([])
        }
        return value
    }
}

/// Shared `sockaddr_un` + stream helpers for server, CLI, and tests — one
/// implementation of bind/connect/read-line/write-all instead of three copies.
public enum ControlSocket {
    public static func makeAddress(path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = path.utf8CString
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                pathBytes.withUnsafeBufferPointer { src in
                    _ = strncpy(dst, src.baseAddress, maxLen - 1)
                }
            }
        }
        return addr
    }

    /// Connects to the Unix socket at `path`; returns -1 and sets `errno` on failure.
    public static func connect(path: String) -> Int32 {
        guard var addr = makeAddress(path: path) else { return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let result = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 {
            let err = errno
            close(fd)
            errno = err
            return -1
        }
        return fd
    }

    @discardableResult
    public static func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }

    /// Reads until newline (not included), EOF, `maxBytes`, or the deadline
    /// passes. The deadline keeps a wedged peer from hanging the caller
    /// forever (CLI default 600s covers the longest server op; the server
    /// passes its 5s request-read budget; doctor passes 5s).
    public static func readLine(fd: Int32, maxBytes: Int, timeoutSeconds: Int = 600) -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(0, timeoutSeconds))
        while buffer.count < maxBytes {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(min(remaining * 1000, Double(Int32.max)))
            if poll(&pfd, 1, waitMs) <= 0 { break }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            if chunk[0..<n].contains(0x0A) { break }
        }
        return buffer.split(separator: 0x0A, maxSplits: 1).first.map { Data($0) } ?? buffer
    }
}
