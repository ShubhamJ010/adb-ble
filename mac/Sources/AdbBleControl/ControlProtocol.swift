import Darwin
import Foundation

/// Shared IPC contract between `AdbBle.app` (`ControlServer`) and `adbble` CLI.
public enum ControlSocketConfig {
    /// Must match the app version trio (AndroidManifest/Info.plist/SetupConfig);
    /// `scripts/check-version.sh` enforces it so the schema can never drift.
    public static let schemaVersion = "0.0.58"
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
    Use: `adbble adb connect` -> get `serial` -> `adb -s <serial> ...`. Run `adbble --help` or `adbble schema` for all commands.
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
        idempotencyKey: String? = nil,
        confirm: Bool = false
    ) {
        self.id = id
        self.method = method
        self.params = params
        self.dryRun = dryRun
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

    private static let retryableCodes: Set<String> = [
        "ble_disconnected", "app_unreachable", "app_terminating",
        "fetch_port_failed", "adb_connect_failed", "mount_failed", "socket_error"
    ]

    public init(code: String, message: String, exitCode: Int32 = 1, retryable: Bool? = nil) {
        self.code = code
        self.message = message
        self.exitCode = exitCode
        self.retryable = retryable ?? Self.retryableCodes.contains(code)
    }
}

public struct ControlMeta: Codable, Sendable {
    public let schemaVersion: String
    public let method: String

    public init(schemaVersion: String = ControlSocketConfig.schemaVersion, method: String) {
        self.schemaVersion = schemaVersion
        self.method = method
    }
}

public struct ControlResponse: Codable, Sendable {
    public let id: String
    public let ok: Bool
    public let result: [String: JSONValue]?
    public let error: ControlError?
    public let meta: ControlMeta

    public init(id: String, ok: Bool, result: [String: JSONValue]?, error: ControlError?, meta: ControlMeta) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
        self.meta = meta
    }

    public static func success(
        id: String,
        method: String,
        result: [String: JSONValue]
    ) -> ControlResponse {
        ControlResponse(
            id: id,
            ok: true,
            result: result,
            error: nil,
            meta: ControlMeta(method: method)
        )
    }

    public static func failure(
        id: String,
        method: String,
        code: String,
        message: String,
        exitCode: Int32 = 1,
        retryable: Bool? = nil
    ) -> ControlResponse {
        ControlResponse(
            id: id,
            ok: false,
            result: nil,
            error: ControlError(code: code, message: message, exitCode: exitCode, retryable: retryable),
            meta: ControlMeta(method: method)
        )
    }
}

public struct ControlCommandParam: Codable, Sendable {
    public let name: String
    public let type: String
    public let required: Bool
    public let summary: String

    public init(name: String, type: String, required: Bool, summary: String) {
        self.name = name
        self.type = type
        self.required = required
        self.summary = summary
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

    public init(
        method: String,
        cli: String,
        summary: String,
        mutating: Bool,
        destructive: Bool = false,
        params: [ControlCommandParam] = [],
        result: String
    ) {
        self.method = method
        self.cli = cli
        self.summary = summary
        self.mutating = mutating
        self.destructive = destructive
        self.params = params
        self.result = result
    }
}

public enum ControlCommandSchema {
    public static let all: [ControlCommandDescriptor] = [
        ControlCommandDescriptor(
            method: "status",
            cli: "adbble status",
            summary: "Return BLE, ADB, storage mount, and pending share state",
            mutating: false,
            result: "{bleConnected, adbConnected, serial?, mountPath?, caffeinateActive, lastError?}"
        ),
        ControlCommandDescriptor(
            method: "adb.fetch_port",
            cli: "adbble adb fetch-port",
            summary: "Wake wireless ADB via BLE and return phone IP and port",
            mutating: true,
            result: "{ip, port, serial}"
        ),
        ControlCommandDescriptor(
            method: "adb.connect",
            cli: "adbble adb connect",
            summary: "Idempotently fetch ADB port if needed and run adb connect",
            mutating: true,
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
            cli: "adbble mount",
            summary: "Mount phone /sdcard in Finder via WebDAV; waits for the mount and returns its path",
            mutating: true,
            result: "{mounted:true, alreadyMounted, path}"
        ),
        ControlCommandDescriptor(
            method: "unmount",
            cli: "adbble unmount",
            summary: "Unmount phone storage from Finder",
            mutating: true,
            destructive: true,
            result: "{mounted:false}"
        ),
        ControlCommandDescriptor(
            method: "share.send",
            cli: "adbble share send <path...>",
            summary: "Send files or folders to phone /sdcard/Download (async; progress in the transfer pill)",
            mutating: true,
            params: [
                ControlCommandParam(name: "paths", type: "[string]", required: true, summary: "Local file/folder paths; must exist")
            ],
            result: "{started:true, count}"
        ),
        ControlCommandDescriptor(
            method: "share.download",
            cli: "adbble share download",
            summary: "Download all waiting shares from phone to ~/Downloads (async)",
            mutating: true,
            result: "{started:true, pendingShares}"
        ),
        ControlCommandDescriptor(
            method: "logs",
            cli: "adbble logs [--tail N]",
            summary: "Return recent AdbBle log entries",
            mutating: false,
            params: [
                ControlCommandParam(name: "tail", type: "int", required: false, summary: "Entries to return (default 40, max 200)")
            ],
            result: "{count, lines[]}"
        ),
        ControlCommandDescriptor(
            method: "files.list",
            cli: "adbble files list <path>",
            summary: "List one phone directory (read-only; 5-min listing cache)",
            mutating: false,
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
            params: [
                ControlCommandParam(name: "pattern", type: "string", required: false, summary: "Case-insensitive name substring; omit to match all"),
                ControlCommandParam(name: "root", type: "string", required: false, summary: "Start directory (default /); prefer targeted roots like /Download"),
                ControlCommandParam(name: "ext", type: "[string]", required: false, summary: "Extensions without dot, e.g. [\"jpg\",\"pdf\"]; files only"),
                ControlCommandParam(name: "type", type: "string", required: false, summary: "file | dir | any (default any)"),
                ControlCommandParam(name: "minSize", type: "int", required: false, summary: "Minimum size in bytes (files only)"),
                ControlCommandParam(name: "modifiedAfter", type: "string", required: false, summary: "ISO8601 date; entries modified at/after it"),
                ControlCommandParam(name: "maxDepth", type: "int", required: false, summary: "Descent depth from root (default 4, max 12)"),
                ControlCommandParam(name: "maxResults", type: "int", required: false, summary: "Hit cap (default 50, max 1000); reaching it sets truncated"),
                ControlCommandParam(name: "timeout", type: "int", required: false, summary: "Seconds budget (default 15, max 60); expiry sets truncated"),
                ControlCommandParam(name: "refresh", type: "bool", required: false, summary: "Bypass the listing cache")
            ],
            result: "{root, count, truncated, scannedDirs, scannedEntries, elapsedMs, errors[], entries[{path,name,size,modified,isDirectory}]}"
        ),
        ControlCommandDescriptor(
            method: "files.stat",
            cli: "adbble files stat <path>",
            summary: "Stat one phone path (size, modified, staged .part bytes; read-only)",
            mutating: false,
            params: [
                ControlCommandParam(name: "path", type: "string", required: true, summary: "Phone path relative to /sdcard")
            ],
            result: "{path, name, isDirectory, size, modified, partSize}"
        ),
        ControlCommandDescriptor(
            method: "caffeinate.on",
            cli: "adbble caffeinate [--ttl N]",
            summary: "Keep Mac display awake while BLE is connected",
            mutating: true,
            params: [
                ControlCommandParam(name: "ttl", type: "int", required: false, summary: "Seconds (1...1800, default 600, clamped)")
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

    /// Reads until newline (not included), EOF, or `maxBytes`.
    public static func readLine(fd: Int32, maxBytes: Int) -> Data {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < maxBytes {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(chunk, count: n)
            if chunk[0..<n].contains(0x0A) { break }
        }
        return buffer.split(separator: 0x0A, maxSplits: 1).first.map { Data($0) } ?? buffer
    }
}
