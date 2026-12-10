import AdbBleControl
import Darwin
import Foundation

enum OutputFormat {
    case json
    case text
}

struct ParsedCLI {
    let args: [String]
    let format: OutputFormat
    let dryRun: Bool
    let yes: Bool
    let idempotencyKey: String?
}

@main
struct AdbBleCLI {
    static func main() {
        let parsed = parseGlobalFlags(Array(CommandLine.arguments.dropFirst()))

        guard let first = parsed.args.first else {
            printTopLevelHelp(format: parsed.format)
            exit(0)
        }

        if first == "--help" || first == "-h" || first == "help" {
            if parsed.args.count > 1 {
                printSubcommandHelp(parsed.args[1], format: parsed.format)
            } else {
                printTopLevelHelp(format: parsed.format)
            }
            exit(0)
        }

        switch first {
        case "schema":
            emitSchema(format: parsed.format, method: parsed.args.dropFirst().first)
            exit(0)

        case "prompt":
            emitPrompt(format: parsed.format)
            exit(0)

        case "status":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("status", format: parsed.format)
                exit(0)
            }
            runRequest(ControlRequest(method: "status"), parsed: parsed)

        case "adb":
            let sub = parsed.args.dropFirst().first
            if sub == nil || sub == "--help" || sub == "-h" {
                printSubcommandHelp("adb", format: parsed.format)
                exit(0)
            }
            switch sub {
            case "fetch-port":
                runRequest(ControlRequest(method: "adb.fetch_port"), parsed: parsed)
            case "connect":
                runRequest(ControlRequest(method: "adb.connect"), parsed: parsed)
            case "disconnect":
                runRequest(ControlRequest(method: "adb.disconnect"), parsed: parsed)
            default:
                failLocal(code: "unknown_command", message: "Unknown adb subcommand '\(sub!)'", format: parsed.format, exitCode: 1)
            }

        case "mount":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("mount", format: parsed.format)
                exit(0)
            }
            runRequest(ControlRequest(method: "mount"), parsed: parsed)

        case "unmount":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("unmount", format: parsed.format)
                exit(0)
            }
            runRequest(ControlRequest(method: "unmount"), parsed: parsed)

        case "share":
            let sub = parsed.args.dropFirst().first
            if sub == nil || sub == "--help" || sub == "-h" {
                printSubcommandHelp("share", format: parsed.format)
                exit(0)
            }
            switch sub {
            case "send":
                let paths = Array(parsed.args.dropFirst(2))
                guard !paths.isEmpty else {
                    failLocal(code: "missing_paths", message: "Usage: adbble share send <path...>", format: parsed.format, exitCode: 1)
                }
                let absPaths = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).path }
                runRequest(
                    ControlRequest(method: "share.send", params: ["paths": .array(absPaths.map(JSONValue.string))]),
                    parsed: parsed
                )
            case "download":
                runRequest(ControlRequest(method: "share.download"), parsed: parsed)
            default:
                failLocal(code: "unknown_command", message: "Unknown share subcommand '\(sub!)'", format: parsed.format, exitCode: 1)
            }

        case "logs":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("logs", format: parsed.format)
                exit(0)
            }
            var tail = 40
            let rest = Array(parsed.args.dropFirst())
            if let idx = rest.firstIndex(of: "--tail"), idx + 1 < rest.count, let n = Int(rest[idx + 1]) {
                tail = n
            }
            runRequest(ControlRequest(method: "logs", params: ["tail": .int(tail)]), parsed: parsed)

        case "files":
            let sub = parsed.args.dropFirst().first
            if sub == nil || sub == "--help" || sub == "-h" {
                printSubcommandHelp("files", format: parsed.format)
                exit(0)
            }
            switch sub {
            case "list":
                let rest = Array(parsed.args.dropFirst(2))
                if wantsHelp(rest) {
                    printSubcommandHelp("files", format: parsed.format)
                    exit(0)
                }
                guard let path = rest.first(where: { !$0.hasPrefix("--") }) else {
                    failLocal(code: "missing_path", message: "Usage: adbble files list <path>", format: parsed.format, exitCode: 1)
                }
                var params: [String: JSONValue] = ["path": .string(path)]
                if rest.contains("--refresh") { params["refresh"] = .bool(true) }
                runRequest(ControlRequest(method: "files.list", params: params), parsed: parsed)
            case "stat":
                let rest = Array(parsed.args.dropFirst(2))
                if wantsHelp(rest) {
                    printSubcommandHelp("files", format: parsed.format)
                    exit(0)
                }
                guard let path = rest.first(where: { !$0.hasPrefix("--") }) else {
                    failLocal(code: "missing_path", message: "Usage: adbble files stat <path>", format: parsed.format, exitCode: 1)
                }
                runRequest(ControlRequest(method: "files.stat", params: ["path": .string(path)]), parsed: parsed)
            case "find":
                runFilesFind(Array(parsed.args.dropFirst(2)), parsed: parsed)
            default:
                failLocal(code: "unknown_command", message: "Unknown files subcommand '\(sub!)'", format: parsed.format, exitCode: 1)
            }

        case "caffeinate":
            let rest = Array(parsed.args.dropFirst())
            if let firstSub = rest.first, firstSub == "--help" || firstSub == "-h" {
                printSubcommandHelp("caffeinate", format: parsed.format)
                exit(0)
            }
            if rest.first == "off" {
                runRequest(ControlRequest(method: "caffeinate.off"), parsed: parsed)
            }
            var params: [String: JSONValue] = [:]
            if let idx = rest.firstIndex(of: "--ttl") {
                guard idx + 1 < rest.count, let ttl = Int(rest[idx + 1]), ttl > 0 else {
                    failLocal(code: "invalid_params", message: "--ttl requires a positive integer (seconds, max 1800)", format: parsed.format, exitCode: 1)
                }
                params["ttl"] = .int(ttl)
            } else if let extra = rest.first {
                failLocal(code: "unknown_command", message: "Unknown caffeinate argument '\(extra)'. Use 'adbble caffeinate [--ttl N]' or 'adbble caffeinate off'.", format: parsed.format, exitCode: 1)
            }
            runRequest(ControlRequest(method: "caffeinate.on", params: params), parsed: parsed)

        default:
            failLocal(code: "unknown_command", message: "Unknown command '\(first)'. Run 'adbble --help'.", format: parsed.format, exitCode: 1)
        }
    }

    private static func wantsHelp(_ args: [String]) -> Bool {
        args.contains("--help") || args.contains("-h")
    }

    // MARK: - Flag Parsing

    private static func parseGlobalFlags(_ raw: [String]) -> ParsedCLI {
        var format: OutputFormat = isatty(STDOUT_FILENO) == 0 ? .json : .text
        var dryRun = false
        var yes = false
        var idempotencyKey: String?
        var remaining: [String] = []
        var i = 0
        while i < raw.count {
            let arg = raw[i]
            if arg == "--json" {
                format = .json
            } else if arg == "--format", i + 1 < raw.count {
                format = raw[i + 1] == "text" ? .text : .json
                i += 1
            } else if arg == "--dry-run" {
                dryRun = true
            } else if arg == "--yes" || arg == "--confirm" {
                yes = true
            } else if arg == "--idempotency-key", i + 1 < raw.count {
                idempotencyKey = raw[i + 1]
                i += 1
            } else if arg.hasPrefix("--idempotency-key=") {
                idempotencyKey = String(arg.dropFirst("--idempotency-key=".count))
            } else {
                remaining.append(arg)
            }
            i += 1
        }
        return ParsedCLI(args: remaining, format: format, dryRun: dryRun, yes: yes, idempotencyKey: idempotencyKey)
    }

    // MARK: - Socket Transport

    private static func runRequest(_ base: ControlRequest, parsed: ParsedCLI) {
        let descriptor = ControlCommandSchema.descriptor(for: base.method)
        // Destructive gate (CLI-fast-fail; server enforces independently for
        // raw socket callers). Dry-run never needs confirmation.
        if descriptor?.destructive == true, !parsed.yes, !parsed.dryRun {
            failLocal(
                code: "confirmation_required",
                message: "'\(base.method)' is destructive — retry with --yes to confirm",
                format: parsed.format,
                exitCode: 1,
                retryable: false
            )
        }

        let request = ControlRequest(
            id: base.id,
            method: base.method,
            params: base.params,
            dryRun: parsed.dryRun,
            idempotencyKey: parsed.idempotencyKey,
            confirm: parsed.yes
        )

        let sockPath = ControlSocketConfig.socketURL.path
        guard FileManager.default.fileExists(atPath: sockPath) else {
            failLocal(
                code: "control_disabled",
                message: "Control socket missing at \(sockPath). Launch AdbBle and enable 'Local Agent Control' in Settings -> AI Agentic.",
                format: parsed.format,
                exitCode: 2
            )
        }

        let fd = ControlSocket.connect(path: sockPath)
        guard fd >= 0 else {
            failLocal(code: "app_unreachable", message: "Cannot connect to AdbBle control socket (errno \(errno)). Ensure AdbBle is running.", format: parsed.format, exitCode: 2)
        }
        defer { close(fd) }

        guard var payload = try? JSONEncoder().encode(request) else {
            failLocal(code: "encode_error", message: "Failed to encode request", format: parsed.format, exitCode: 1)
        }
        payload.append(0x0A)
        guard ControlSocket.writeAll(fd: fd, data: payload) else {
            failLocal(code: "write_error", message: "Failed to write request to socket", format: parsed.format, exitCode: 2)
        }

        let line = ControlSocket.readLine(fd: fd, maxBytes: 1024 * 1024)
        guard let response = try? JSONDecoder().decode(ControlResponse.self, from: line) else {
            failLocal(code: "invalid_response", message: "Malformed response from AdbBle", format: parsed.format, exitCode: 1)
        }

        if parsed.format == .json {
            printJSON(response)
        } else {
            printHumanResponse(response)
        }

        if response.ok {
            exit(0)
        } else {
            exit(response.error?.exitCode ?? 1)
        }
    }

    /// `files find` flag parsing — boundary validation for the typed params;
    /// the server re-validates ranges for raw socket callers.
    private static func runFilesFind(_ args: [String], parsed: ParsedCLI) {
        if wantsHelp(args) {
            printSubcommandHelp("files", format: parsed.format)
            exit(0)
        }
        var params: [String: JSONValue] = [:]
        var pattern: String?
        var i = 0
        func value(after flag: String) -> String {
            guard i + 1 < args.count else {
                failLocal(code: "invalid_params", message: "\(flag) requires a value", format: parsed.format, exitCode: 1)
            }
            i += 1
            return args[i]
        }
        func intValue(after flag: String) -> Int {
            let raw = value(after: flag)
            guard let n = Int(raw) else {
                failLocal(code: "invalid_params", message: "\(flag) requires an integer, got '\(raw)'", format: parsed.format, exitCode: 1)
            }
            return n
        }
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--root": params["root"] = .string(value(after: arg))
            case "--ext":
                let raw = value(after: arg)
                params["ext"] = .array(raw.split(separator: ",").map { .string(String($0)) })
            case "--type": params["type"] = .string(value(after: arg))
            case "--modified-after": params["modifiedAfter"] = .string(value(after: arg))
            case "--min-size":
                let raw = value(after: arg)
                guard let bytes = parseByteSize(raw) else {
                    failLocal(code: "invalid_params", message: "--min-size expects bytes or KB/MB/GB, got '\(raw)'", format: parsed.format, exitCode: 1)
                }
                params["minSize"] = .int(Int(bytes))
            case "--depth": params["maxDepth"] = .int(intValue(after: arg))
            case "--max-results": params["maxResults"] = .int(intValue(after: arg))
            case "--timeout": params["timeout"] = .int(intValue(after: arg))
            case "--refresh": params["refresh"] = .bool(true)
            default:
                if arg.hasPrefix("--") {
                    failLocal(code: "invalid_params", message: "Unknown flag '\(arg)'. Run 'adbble files --help'.", format: parsed.format, exitCode: 1)
                }
                if pattern == nil { pattern = arg }
            }
            i += 1
        }
        if let pattern { params["pattern"] = .string(pattern) }
        runRequest(ControlRequest(method: "files.find", params: params), parsed: parsed)
    }

    private static func parseByteSize(_ raw: String) -> Int64? {
        var text = raw.trimmingCharacters(in: .whitespaces).uppercased()
        var multiplier: Int64 = 1
        for (suffix, factor) in [("GB", 1024 * 1024 * 1024), ("MB", 1024 * 1024), ("KB", 1024)] {
            if text.hasSuffix(suffix) {
                multiplier = Int64(factor)
                text = String(text.dropLast(suffix.count))
                break
            }
        }
        guard let n = Int64(text), n >= 0 else { return nil }
        return n * multiplier
    }

    // MARK: - Formatting & Help

    private static func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    /// Local (offline) success envelope — same shape as server responses so
    /// piped stdout is always one parseable JSON object.
    private static func cliSuccess(method: String, result: [String: JSONValue]) -> ControlResponse {
        .success(id: "cli", method: method, result: result)
    }

    private static func printHumanResponse(_ response: ControlResponse) {
        if response.ok {
            guard let result = response.result else {
                print("ok")
                return
            }
            if let lines = result["lines"]?.arrayValue {
                for item in lines {
                    if let s = item.stringValue { print(s) }
                }
                return
            }
            if let entries = result["entries"]?.arrayValue {
                for entry in entries {
                    guard let path = entry.objectValue?["path"]?.stringValue else { continue }
                    if entry.objectValue?["isDirectory"]?.boolValue == true {
                        print("\(path)/")
                    } else if let size = entry.objectValue?["size"]?.intValue {
                        print("\(path)  (\(size) B)")
                    } else {
                        print(path)
                    }
                }
                if let errors = result["errors"]?.arrayValue, !errors.isEmpty {
                    for item in errors {
                        if let s = item.stringValue {
                            FileHandle.standardError.write(Data("warn: \(s)\n".utf8))
                        }
                    }
                }
                if result["truncated"]?.boolValue == true {
                    FileHandle.standardError.write(Data("note: results truncated (limit, deadline, or unreadable folders)\n".utf8))
                }
                return
            }
            for key in result.keys.sorted() {
                print("\(key): \(renderValue(result[key]!))")
            }
        } else if let err = response.error {
            let hint = err.retryable ? " (retryable)" : ""
            FileHandle.standardError.write(Data("error [\(err.code)]: \(err.message)\(hint)\n".utf8))
        }
    }

    private static func renderValue(_ val: JSONValue) -> String {
        switch val {
        case .null: return "null"
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return "\(i)"
        case .double(let d): return "\(d)"
        case .string(let s): return s
        case .array(let a): return "[\(a.map(renderValue).joined(separator: ", "))]"
        case .object(let o): return "{\(o.keys.sorted().map { "\($0): \(renderValue(o[$0]!))" }.joined(separator: ", "))}"
        }
    }

    private static func failLocal(code: String, message: String, format: OutputFormat, exitCode: Int32, retryable: Bool? = nil) -> Never {
        if format == .json {
            printJSON(ControlResponse.failure(id: "cli", method: "cli", code: code, message: message, exitCode: exitCode, retryable: retryable))
        } else {
            FileHandle.standardError.write(Data("error [\(code)]: \(message)\n".utf8))
        }
        exit(exitCode)
    }

    private static func emitPrompt(format: OutputFormat) {
        if format == .json {
            printJSON(cliSuccess(method: "prompt", result: ["prompt": .string(ControlSocketConfig.cavemanPrompt)]))
        } else {
            print(ControlSocketConfig.cavemanPrompt)
        }
    }

    private static func emitSchema(format: OutputFormat, method: String? = nil) {
        let selected: [ControlCommandDescriptor]
        if let method {
            selected = ControlCommandSchema.all.filter {
                $0.method == method || $0.cli == "adbble \(method)"
            }
            guard !selected.isEmpty else {
                failLocal(code: "unknown_command", message: "Unknown method '\(method)'. Run 'adbble schema'.", format: format, exitCode: 1)
            }
        } else {
            selected = ControlCommandSchema.all
        }

        if format == .json {
            let encoder = JSONEncoder()
            if let data = try? encoder.encode(selected),
               let items = try? JSONDecoder().decode(JSONValue.self, from: data) {
                var result: [String: JSONValue] = [
                    "schemaVersion": .string(ControlSocketConfig.schemaVersion),
                    "commands": items
                ]
                if method == nil {
                    var codes: [String: JSONValue] = [:]
                    for (code, name) in ControlSocketConfig.exitCodes {
                        codes["\(code)"] = .string(name)
                    }
                    result["exitCodes"] = .object(codes)
                }
                printJSON(cliSuccess(method: "schema", result: result))
            }
            return
        }
        for cmd in selected {
            let tier = cmd.destructive ? "destructive" : (cmd.mutating ? "mutating" : "read")
            print("\(cmd.cli)  [\(tier), method=\(cmd.method)]\n  \(cmd.summary)")
            for param in cmd.params {
                print("  \(param.name) (\(param.type)\(param.required ? ", required" : ", optional")): \(param.summary)")
            }
            print("  -> \(cmd.result)")
        }
        if method == nil {
            print("\nEXIT CODES: 0 ok · 1 command error · 2 disabled/unreachable · 3 BLE disconnected")
        }
    }

    private static func printTopLevelHelp(format: OutputFormat) {
        if format == .json {
            emitSchema(format: .json)
            return
        }
        print("""
        adbble — local AI-agent & CLI controller for AdbBle.app

        USAGE:
          adbble <command> [options]

        COMMANDS:
          status          BLE, ADB, mount, and share status
          adb             Manage wireless ADB (fetch-port, connect, disconnect)
          mount           Mount phone /sdcard in Finder (waits, returns path)
          unmount         Unmount phone storage (destructive: --yes)
          share           Send or download files (send, download)
          files           List, search, and stat phone storage (list, find, stat)
          logs            Read recent AdbBle logs (--tail N)
          caffeinate      Keep display awake while BLE connected ([--ttl N] | off)
          schema          Print machine-readable command schema (schema <method> for one)
          prompt          Print terse setup/usage prompt for AI agents

        GLOBAL FLAGS:
          --json                  Force JSON output (auto-enabled when stdout is not a TTY)
          --format text           Force human-readable output
          --dry-run               Validate on the server without executing (mutating commands)
          --yes                   Confirm destructive commands (adb disconnect, unmount)
          --idempotency-key KEY   Replay-safe retries: same key returns the first result
          --help                  Show help

        EXIT CODES:
          0 ok · 1 command error · 2 control disabled/unreachable · 3 BLE disconnected
        Errors carry code/message/exitCode/retryable; retry only when retryable.
        """)
    }

    private static func printSubcommandHelp(_ group: String, format: OutputFormat) {
        if format == .json {
            if group == "prompt" {
                emitPrompt(format: .json)
                return
            }
            let filtered: [ControlCommandDescriptor]
            switch group {
            case "adb":
                filtered = ControlCommandSchema.all.filter { $0.method.hasPrefix("adb.") }
            case "share":
                filtered = ControlCommandSchema.all.filter { $0.method.hasPrefix("share.") }
            case "caffeinate":
                filtered = ControlCommandSchema.all.filter { $0.method.hasPrefix("caffeinate.") }
            case "files":
                filtered = ControlCommandSchema.all.filter { $0.method.hasPrefix("files.") }
            case "mount", "unmount", "status", "logs", "schema":
                filtered = ControlCommandSchema.all.filter { $0.method == group }
            default:
                filtered = []
            }
            guard !filtered.isEmpty else {
                failLocal(code: "unknown_command", message: "Unknown help topic '\(group)'. Run 'adbble --help'.", format: format, exitCode: 1)
            }
            let encoder = JSONEncoder()
            if let data = try? encoder.encode(filtered),
               let items = try? JSONDecoder().decode(JSONValue.self, from: data) {
                printJSON(cliSuccess(method: "schema", result: [
                    "schemaVersion": .string(ControlSocketConfig.schemaVersion),
                    "commands": items
                ]))
            }
            return
        }
        switch group {
        case "adb":
            print("""
            USAGE:
              adbble adb fetch-port   Wake wireless ADB via BLE and return IP + port
              adbble adb connect      Fetch port if needed and run adb connect (idempotent)
              adbble adb disconnect   Disconnect ADB, stop daemon, disable phone wireless ADB (destructive: --yes)
            """)
        case "share":
            print("""
            USAGE:
              adbble share send <path...>   Send files or folders to /sdcard/Download (async)
              adbble share download         Download all waiting phone shares to ~/Downloads (async)
            """)
        case "caffeinate":
            print("""
            USAGE:
              adbble caffeinate [--ttl N]   Keep display awake while BLE is connected (default 600s, max 1800s)
              adbble caffeinate off         Release display-awake assertion
            """)
        case "files":
            print("""
            USAGE:
              adbble files list <path> [--refresh]      List one phone directory
              adbble files stat <path>                  Stat one phone path
              adbble files find [pattern] [options]     Metadata search (listings only, no file bytes)
                --root P --ext jpg,pdf --type file|dir|any --min-size N[KB|MB|GB]
                --modified-after ISO --depth N --max-results N --timeout SECS --refresh
            """)
        case "mount":
            print("""
            USAGE:
              adbble mount    Mount phone /sdcard in Finder; waits for the mount, returns path
            """)
        case "unmount":
            print("""
            USAGE:
              adbble unmount [--yes]   Unmount phone storage from Finder (destructive)
            """)
        case "status":
            print("""
            USAGE:
              adbble status   BLE, ADB, mount, caffeinate, and pending-share state (serial for adb -s)
            """)
        case "logs":
            print("""
            USAGE:
              adbble logs [--tail N]   Recent AdbBle log entries (default 40, max 200)
            """)
        case "schema":
            print("""
            USAGE:
              adbble schema [method]   Typed command schema; method e.g. adb.connect, share.send
            """)
        case "prompt":
            print(ControlSocketConfig.cavemanPrompt)
        default:
            printTopLevelHelp(format: format)
        }
    }
}
