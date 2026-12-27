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
    let wait: Bool
    let force: Bool
    let quiet: Bool
    let idempotencyKey: String?
    /// First invalid `--format` value, if any (validated in `main`).
    let invalidFormat: String?
}

@main
struct AdbBleCLI {
    static func main() {
        let parsed = parseGlobalFlags(Array(CommandLine.arguments.dropFirst()))

        if let bad = parsed.invalidFormat {
            failLocal(code: "invalid_params", message: "Unknown --format '\(bad)' (use json or text)", format: .json, exitCode: 1)
        }

        if let first = parsed.args.first, first == "--version" || first == "-V" || first == "version" {
            emitVersion(format: parsed.format)
            exit(0)
        }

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
        case "doctor":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("doctor", format: parsed.format)
                exit(0)
            }
            rejectUnexpectedArgs(Array(parsed.args.dropFirst()), usage: "adbble doctor", format: parsed.format)
            runDoctor(parsed: parsed)

        case "schema":
            rejectUnexpectedArgs(Array(parsed.args.dropFirst(2)), usage: "adbble schema [method]", format: parsed.format)
            emitSchema(format: parsed.format, method: parsed.args.dropFirst().first)
            exit(0)

        case "prompt":
            rejectUnexpectedArgs(Array(parsed.args.dropFirst()), usage: "adbble prompt", format: parsed.format)
            emitPrompt(format: parsed.format)
            exit(0)

        case "status":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("status", format: parsed.format)
                exit(0)
            }
            rejectUnexpectedArgs(Array(parsed.args.dropFirst()), usage: "adbble status", format: parsed.format)
            runRequest(ControlRequest(method: "status"), parsed: parsed)

        case "adb":
            let sub = parsed.args.dropFirst().first
            if sub == nil || sub == "--help" || sub == "-h" {
                printSubcommandHelp("adb", format: parsed.format)
                exit(0)
            }
            if wantsHelp(parsed.args), let sub {
                let topic = ["fetch-port": "adb.fetch_port", "connect": "adb.connect", "disconnect": "adb.disconnect"][sub] ?? "adb"
                printSubcommandHelp(topic, format: parsed.format)
                exit(0)
            }
            switch sub {
            case "fetch-port":
                rejectUnexpectedArgs(Array(parsed.args.dropFirst(2)), usage: "adbble adb fetch-port", format: parsed.format)
                runRequest(ControlRequest(method: "adb.fetch_port"), parsed: parsed)
            case "connect":
                rejectUnexpectedArgs(Array(parsed.args.dropFirst(2)), usage: "adbble adb connect", format: parsed.format)
                runRequest(ControlRequest(method: "adb.connect"), parsed: parsed)
            case "disconnect":
                rejectUnexpectedArgs(Array(parsed.args.dropFirst(2)), usage: "adbble adb disconnect", format: parsed.format)
                runRequest(ControlRequest(method: "adb.disconnect"), parsed: parsed)
            default:
                failLocal(code: "unknown_command", message: "Unknown adb subcommand '\(sub!)'", format: parsed.format, exitCode: 1)
            }

        case "mount":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("mount", format: parsed.format)
                exit(0)
            }
            let rest = Array(parsed.args.dropFirst())
            let headless = rest.contains("--headless")
            rejectUnexpectedArgs(rest.filter { $0 != "--headless" }, usage: "adbble mount [--headless]", format: parsed.format)
            runRequest(ControlRequest(method: "mount", params: headless ? ["headless": .bool(true)] : [:]), parsed: parsed)

        case "unmount":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("unmount", format: parsed.format)
                exit(0)
            }
            rejectUnexpectedArgs(Array(parsed.args.dropFirst()), usage: "adbble unmount", format: parsed.format)
            runRequest(ControlRequest(method: "unmount"), parsed: parsed)

        case "sync":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("sync", format: parsed.format)
                exit(0)
            }
            handleSyncCommand(parsed)

        case "logs":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("logs", format: parsed.format)
                exit(0)
            }
            var tail = 40
            let rest = Array(parsed.args.dropFirst())
            var idx = 0
            while idx < rest.count {
                guard rest[idx] == "--tail" else {
                    failLocal(code: "invalid_params", message: "Unexpected argument '\(rest[idx])'. Usage: adbble logs [--tail N]", format: parsed.format, exitCode: 1)
                }
                guard idx + 1 < rest.count, let n = Int(rest[idx + 1]), n >= 1 else {
                    failLocal(code: "invalid_params", message: "--tail requires a positive integer value", format: parsed.format, exitCode: 1)
                }
                tail = n
                idx += 2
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
                    printSubcommandHelp("files.list", format: parsed.format)
                    exit(0)
                }
                let positional = filesPositionals(rest, allowedFlags: ["--refresh"], usage: "adbble files list <path> [--refresh]", format: parsed.format)
                guard let path = positional.first else {
                    failLocal(code: "missing_path", message: "Usage: adbble files list <path>", format: parsed.format, exitCode: 1)
                }
                guard positional.count == 1 else {
                    failLocal(code: "invalid_params", message: "Unexpected extra argument '\(positional[1])'. Usage: adbble files list <path> [--refresh]", format: parsed.format, exitCode: 1)
                }
                var params: [String: JSONValue] = ["path": .string(path)]
                if rest.contains("--refresh") { params["refresh"] = .bool(true) }
                runRequest(ControlRequest(method: "files.list", params: params), parsed: parsed)
            case "stat":
                let rest = Array(parsed.args.dropFirst(2))
                if wantsHelp(rest) {
                    printSubcommandHelp("files.stat", format: parsed.format)
                    exit(0)
                }
                let positional = filesPositionals(rest, allowedFlags: [], usage: "adbble files stat <path>", format: parsed.format)
                guard let path = positional.first else {
                    failLocal(code: "missing_path", message: "Usage: adbble files stat <path>", format: parsed.format, exitCode: 1)
                }
                guard positional.count == 1 else {
                    failLocal(code: "invalid_params", message: "Unexpected extra argument '\(positional[1])'. Usage: adbble files stat <path>", format: parsed.format, exitCode: 1)
                }
                runRequest(ControlRequest(method: "files.stat", params: ["path": .string(path)]), parsed: parsed)
            case "download":
                let downloadUsage = "adbble files download <phone-path...> [--dest DIR] [--force] [--waiting] [--wait]"
                var rest = Array(parsed.args.dropFirst(2))
                if wantsHelp(rest) {
                    printSubcommandHelp("files.download", format: parsed.format)
                    exit(0)
                }
                let destExtract = valueFlag(rest, name: "--dest", usage: downloadUsage, format: parsed.format)
                rest = destExtract.rest
                let waiting = rest.contains("--waiting")
                rest.removeAll { $0 == "--waiting" }
                let positional = filesPositionals(rest, allowedFlags: [], usage: downloadUsage, format: parsed.format)
                if waiting && !positional.isEmpty {
                    failLocal(code: "invalid_params", message: "--waiting takes no paths. Usage: \(downloadUsage)", format: parsed.format, exitCode: 1)
                }
                guard waiting || !positional.isEmpty else {
                    failLocal(code: "missing_path", message: "Usage: \(downloadUsage)", format: parsed.format, exitCode: 1)
                }
                var params: [String: JSONValue] = [:]
                if waiting {
                    params["waiting"] = .bool(true)
                } else {
                    params["paths"] = .array(positional.map(JSONValue.string))
                }
                if let dest = destExtract.value {
                    params["dest"] = .string((dest as NSString).expandingTildeInPath)
                }
                if parsed.force { params["overwrite"] = .bool(true) }
                runRequest(ControlRequest(method: "files.download", params: params), parsed: parsed)
            case "upload":
                let uploadUsage = "adbble files upload <path...> [--dest /sdcard/path] [--force] [--wait]"
                var rest = Array(parsed.args.dropFirst(2))
                if wantsHelp(rest) {
                    printSubcommandHelp("files.upload", format: parsed.format)
                    exit(0)
                }
                let destExtract = valueFlag(rest, name: "--dest", usage: uploadUsage, format: parsed.format)
                rest = destExtract.rest
                let positional = filesPositionals(rest, allowedFlags: [], usage: uploadUsage, format: parsed.format)
                guard !positional.isEmpty else {
                    failLocal(code: "missing_paths", message: "Usage: \(uploadUsage)", format: parsed.format, exitCode: 1)
                }
                let absPaths = positional.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).path }
                var params: [String: JSONValue] = ["paths": .array(absPaths.map(JSONValue.string))]
                if let dest = destExtract.value {
                    params["dest"] = .string(dest)
                }
                if parsed.force { params["overwrite"] = .bool(true) }
                runRequest(ControlRequest(method: "files.upload", params: params), parsed: parsed)
            case "find":
                runFilesFind(Array(parsed.args.dropFirst(2)), parsed: parsed)
            default:
                failLocal(code: "unknown_command", message: "Unknown files subcommand '\(sub!)'", format: parsed.format, exitCode: 1)
            }

        case "stream":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("stream", format: parsed.format)
                exit(0)
            }
            let rest = Array(parsed.args.dropFirst())
            if rest.first == "stop" {
                guard rest.count == 1 else {
                    failLocal(code: "invalid_params", message: "Usage: adbble stream stop", format: parsed.format, exitCode: 1)
                }
                runRequest(ControlRequest(method: "stream.stop"), parsed: parsed)
            }
            var posSec = 0
            var positional: [String] = []
            var i = 0
            while i < rest.count {
                if rest[i] == "--pos" {
                    guard i + 1 < rest.count, let n = Int(rest[i + 1]), n >= 0 else {
                        failLocal(code: "invalid_params", message: "--pos requires a non-negative integer (seconds)", format: parsed.format, exitCode: 1)
                    }
                    posSec = n
                    i += 2
                } else if rest[i].hasPrefix("--pos=") {
                    guard let n = Int(rest[i].dropFirst("--pos=".count)), n >= 0 else {
                        failLocal(code: "invalid_params", message: "--pos requires a non-negative integer (seconds)", format: parsed.format, exitCode: 1)
                    }
                    posSec = n
                    i += 1
                } else if rest[i].hasPrefix("--") {
                    failLocal(code: "invalid_params", message: "Unknown flag '\(rest[i])'. Usage: adbble stream <path> [--pos SEC]", format: parsed.format, exitCode: 1)
                } else {
                    positional.append(rest[i])
                    i += 1
                }
            }
            guard positional.count == 1 else {
                failLocal(code: "missing_path", message: "Usage: adbble stream <path> [--pos SEC]  |  adbble stream stop", format: parsed.format, exitCode: 1)
            }
            let target = (positional[0].hasPrefix("http://") || positional[0].hasPrefix("https://"))
                ? positional[0]
                : URL(fileURLWithPath: (positional[0] as NSString).expandingTildeInPath).path
            runRequest(ControlRequest(method: "stream", params: ["path": .string(target), "posSec": .int(posSec)]), parsed: parsed)

        case "mirror":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("mirror", format: parsed.format)
                exit(0)
            }
            let mirrorUsage = "adbble mirror [--app <pkg>] [--close]"
            var mirrorRest = Array(parsed.args.dropFirst())
            let appExtract = valueFlag(mirrorRest, name: "--app", usage: mirrorUsage, format: parsed.format)
            mirrorRest = appExtract.rest
            let close = mirrorRest.contains("--close")
            rejectUnexpectedArgs(mirrorRest.filter { $0 != "--close" }, usage: mirrorUsage, format: parsed.format)
            if close && appExtract.value != nil {
                failLocal(code: "invalid_params", message: "Use either --app or --close. Usage: \(mirrorUsage)", format: parsed.format, exitCode: 1)
            }
            var params: [String: JSONValue] = ["open": .bool(!close)]
            if let app = appExtract.value { params["app"] = .string(app) }
            runRequest(ControlRequest(method: "mirror", params: params), parsed: parsed)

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
                guard idx == 0, rest.count == 2, let ttl = Int(rest[1]), ttl > 0 else {
                    failLocal(code: "invalid_params", message: "--ttl requires a positive integer (seconds, max 1800) and no other arguments", format: parsed.format, exitCode: 1)
                }
                params["ttl"] = .int(ttl)
            } else if let extra = rest.first {
                failLocal(code: "unknown_command", message: "Unknown caffeinate argument '\(extra)'. Use 'adbble caffeinate [--ttl N]' or 'adbble caffeinate off'.", format: parsed.format, exitCode: 1)
            }
            runRequest(ControlRequest(method: "caffeinate.on", params: params), parsed: parsed)

        case "--setup", "setup":
            runSetup(Array(parsed.args.dropFirst()), parsed: parsed)

        case "shizuku":
            if wantsHelp(parsed.args) {
                printSubcommandHelp("shizuku", format: parsed.format)
                exit(0)
            }
            let shizukuUsage = "adbble shizuku [--serial S]"
            var shizukuRest = Array(parsed.args.dropFirst())
            let serialExtract = valueFlag(shizukuRest, name: "--serial", usage: shizukuUsage, format: parsed.format)
            shizukuRest = serialExtract.rest
            rejectUnexpectedArgs(shizukuRest, usage: shizukuUsage, format: parsed.format)
            var shizukuParams: [String: JSONValue] = [:]
            if let serial = serialExtract.value, !serial.isEmpty { shizukuParams["serial"] = .string(serial) }
            runRequest(ControlRequest(method: "shizuku.setup", params: shizukuParams), parsed: parsed)

        default:
            failLocal(code: "unknown_command", message: "Unknown command '\(first)'. Run 'adbble --help'.", format: parsed.format, exitCode: 1)
        }
    }

    /// `adbble --setup` / `adbble setup`: headless Setup wizard for agents.
    private static func runSetup(_ args: [String], parsed: ParsedCLI) {
        if wantsHelp(args) {
            printSubcommandHelp("setup", format: parsed.format)
            exit(0)
        }
        let usage = "adbble --setup [--intent add|update|reinstall] [--serial S] [--pair ADDR --code CODE] [--connect ADDR] [--shizuku]"
        var intent = "add"
        var serial: String?
        var pair: String?
        var code: String?
        var connect: String?
        var suppressCopiedPopup = false
        var notificationAccess = true
        var batteryWhitelist = true
        var pinQuickTile = true
        var withShizuku = false
        var index = 0
        while index < args.count {
            let arg = args[index]
            func value(_ flag: String) -> String {
                if arg.hasPrefix(flag + "=") {
                    return String(arg.dropFirst(flag.count + 1))
                }
                guard index + 1 < args.count else {
                    failLocal(code: "invalid_params", message: "\(flag) requires a value. Usage: \(usage)", format: parsed.format, exitCode: 1)
                }
                index += 1
                return args[index]
            }
            if arg == "--intent" || arg.hasPrefix("--intent=") {
                let raw = value("--intent")
                guard ["add", "update", "reinstall"].contains(raw) else {
                    failLocal(code: "invalid_params", message: "--intent must be add, update, or reinstall. Usage: \(usage)", format: parsed.format, exitCode: 1)
                }
                intent = raw
            } else if arg == "--update" {
                intent = "update"
            } else if arg == "--reinstall" {
                intent = "reinstall"
            } else if arg == "--add" {
                intent = "add"
            } else if arg == "--serial" || arg.hasPrefix("--serial=") {
                serial = value("--serial")
            } else if arg == "--pair" || arg.hasPrefix("--pair=") {
                pair = value("--pair")
            } else if arg == "--code" || arg.hasPrefix("--code=") {
                code = value("--code")
            } else if arg == "--connect" || arg.hasPrefix("--connect=") {
                connect = value("--connect")
            } else if arg == "--suppress-copied-popup" {
                suppressCopiedPopup = true
            } else if arg == "--no-notifications" {
                notificationAccess = false
            } else if arg == "--no-battery-whitelist" {
                batteryWhitelist = false
            } else if arg == "--no-quick-tile" {
                pinQuickTile = false
            } else if arg == "--shizuku" {
                withShizuku = true
            } else {
                failLocal(code: "invalid_params", message: "Unexpected argument '\(arg)'. Usage: \(usage)", format: parsed.format, exitCode: 1)
            }
            index += 1
        }
        if (pair == nil) != (code == nil) {
            failLocal(code: "invalid_params", message: "--pair and --code must be given together. Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        if intent == "reinstall" && !parsed.yes && !parsed.dryRun {
            failLocal(
                code: "confirmation_required",
                message: "'setup --intent reinstall' removes the phone app before reinstalling — retry with --yes to confirm",
                format: parsed.format,
                exitCode: 1,
                retryable: false
            )
        }
        var params: [String: JSONValue] = [
            "intent": .string(intent),
            "suppressCopiedPopup": .bool(suppressCopiedPopup),
            "notificationAccess": .bool(notificationAccess),
            "batteryWhitelist": .bool(batteryWhitelist),
            "pinQuickTile": .bool(pinQuickTile),
            "shizuku": .bool(withShizuku)
        ]
        if let serial, !serial.isEmpty { params["serial"] = .string(serial) }
        if let pair { params["pair"] = .string(pair) }
        if let code { params["code"] = .string(code) }
        if let connect, !connect.isEmpty { params["connect"] = .string(connect) }
        runRequest(ControlRequest(method: "setup", params: params), parsed: parsed)
    }

    private static func wantsHelp(_ args: [String]) -> Bool {
        args.contains("--help") || args.contains("-h")
    }

    /// No-arg commands reject stray positionals instead of ignoring them.
    private static func rejectUnexpectedArgs(_ extra: [String], usage: String, format: OutputFormat) {
        guard let first = extra.first else { return }
        failLocal(code: "invalid_params", message: "Unexpected argument '\(first)'. Usage: \(usage)", format: format, exitCode: 1)
    }

    /// files.* positional extraction: unknown --flags are errors, not drops.
    private static func filesPositionals(
        _ rest: [String], allowedFlags: Set<String>, usage: String, format: OutputFormat
    ) -> [String] {
        for token in rest where token.hasPrefix("--") && !allowedFlags.contains(token) {
            failLocal(code: "invalid_params", message: "Unknown flag '\(token)'. Usage: \(usage)", format: format, exitCode: 1)
        }
        return rest.filter { !$0.hasPrefix("--") }
    }

    /// Extracts one `--name value` / `--name=value` flag; the rest passes through.
    private static func valueFlag(
        _ rest: [String], name: String, usage: String, format: OutputFormat
    ) -> (value: String?, rest: [String]) {
        var value: String?
        var out: [String] = []
        var idx = 0
        while idx < rest.count {
            let token = rest[idx]
            if token == name {
                guard idx + 1 < rest.count else {
                    failLocal(code: "invalid_params", message: "\(name) requires a value. Usage: \(usage)", format: format, exitCode: 1)
                }
                value = rest[idx + 1]
                idx += 2
            } else if token.hasPrefix(name + "=") {
                value = String(token.dropFirst(name.count + 1))
                idx += 1
            } else {
                out.append(token)
                idx += 1
            }
        }
        return (value, out)
    }

    // MARK: - Flag Parsing

    private static func parseGlobalFlags(_ raw: [String]) -> ParsedCLI {
        var format: OutputFormat = isatty(STDOUT_FILENO) == 0 ? .json : .text
        var dryRun = false
        var yes = false
        var wait = false
        var force = false
        var quiet = false
        var invalidFormat: String?
        var idempotencyKey: String?
        var remaining: [String] = []
        var i = 0
        while i < raw.count {
            let arg = raw[i]
            if arg == "--json" {
                format = .json
            } else if arg == "--quiet" || arg == "-q" {
                quiet = true
            } else if arg == "--no-color" {
                // No-op: this CLI never emits ANSI color (honors NO_COLOR by
                // construction); accepted so agent harnesses can pass it.
            } else if arg == "--no-input" {
                // No-op: this CLI never prompts (destructive w/o --yes is a
                // structured error on any TTY state); accepted for agents.
            } else if (arg == "--format" || arg == "--output"), i + 1 < raw.count {
                if raw[i + 1] == "text" || raw[i + 1] == "table" {
                    format = .text
                } else if raw[i + 1] == "json" {
                    format = .json
                } else if invalidFormat == nil {
                    invalidFormat = raw[i + 1]
                }
                i += 1
            } else if arg.hasPrefix("--format=") || arg.hasPrefix("--output=") {
                let value = arg.contains("=") ? String(arg.split(separator: "=", maxSplits: 1).last!) : ""
                if value == "text" || value == "table" {
                    format = .text
                } else if value == "json" {
                    format = .json
                } else if invalidFormat == nil {
                    invalidFormat = value
                }
            } else if arg == "--dry-run" {
                dryRun = true
            } else if arg == "--yes" || arg == "--confirm" {
                yes = true
            } else if arg == "--wait" {
                wait = true
            } else if arg == "--force" {
                force = true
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
        return ParsedCLI(
            args: remaining, format: format, dryRun: dryRun, yes: yes,
            wait: wait, force: force, quiet: quiet, idempotencyKey: idempotencyKey, invalidFormat: invalidFormat
        )
    }

    // MARK: - Socket Transport

    private static func handleSyncCommand(_ parsed: ParsedCLI) {
        let args = Array(parsed.args.dropFirst())
        guard let sub = args.first else {
            runRequest(ControlRequest(method: "sync.list"), parsed: parsed)
            return
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list":
            rejectUnexpectedArgs(rest, usage: "adbble sync list", format: parsed.format)
            runRequest(ControlRequest(method: "sync.list"), parsed: parsed)
        case "add":
            var positionals: [String] = []
            var params: [String: JSONValue] = [:]
            var idx = 0
            while idx < rest.count {
                let arg = rest[idx]
                switch arg {
                case "--name":
                    guard idx + 1 < rest.count else {
                        failLocal(code: "invalid_params", message: "--name requires a value", format: parsed.format, exitCode: 1)
                    }
                    params["name"] = .string(rest[idx + 1]); idx += 2
                case "--mode":
                    guard idx + 1 < rest.count else {
                        failLocal(code: "invalid_params", message: "--mode requires 'copy' or 'bisync'", format: parsed.format, exitCode: 1)
                    }
                    params["mode"] = .string(rest[idx + 1]); idx += 2
                case "--every":
                    guard idx + 1 < rest.count else {
                        failLocal(code: "invalid_params", message: "--every requires an interval like 3h, 30m, or 0", format: parsed.format, exitCode: 1)
                    }
                    params["every"] = .string(rest[idx + 1]); idx += 2
                case "--on-connect":
                    params["onConnect"] = .bool(true); idx += 1
                case "--no-on-connect":
                    params["onConnect"] = .bool(false); idx += 1
                case "--read-only":
                    params["readOnly"] = .bool(true); idx += 1
                case "--no-visuals":
                    params["visuals"] = .bool(false); idx += 1
                case "--dry-run":
                    params["dryRun"] = .bool(true); idx += 1
                default:
                    if arg.hasPrefix("-") {
                        failLocal(code: "invalid_params", message: "Unknown flag '\(arg)'", format: parsed.format, exitCode: 1)
                    }
                    positionals.append(arg); idx += 1
                }
            }
            guard positionals.count == 2 else {
                failLocal(
                    code: "invalid_params",
                    message: "Usage: adbble sync add <mac-path> <phone-path> [--name ID] [--mode copy|bisync] [--every 3h] [--on-connect|--no-on-connect] [--read-only] [--no-visuals] [--dry-run]",
                    format: parsed.format,
                    exitCode: 1
                )
            }
            params["macPath"] = .string(positionals[0])
            params["phonePath"] = .string(positionals[1])
            runRequest(ControlRequest(method: "sync.add", params: params), parsed: parsed)
        case "run":
            var name: String?
            var params: [String: JSONValue] = [:]
            for arg in rest {
                if arg == "--dry-run" {
                    params["dryRun"] = .bool(true)
                } else if arg == "--resync" {
                    params["resync"] = .bool(true)
                } else if arg.hasPrefix("-") {
                    failLocal(code: "invalid_params", message: "Unknown flag '\(arg)'", format: parsed.format, exitCode: 1)
                } else if name == nil {
                    name = arg
                } else {
                    failLocal(code: "invalid_params", message: "Unexpected argument '\(arg)'", format: parsed.format, exitCode: 1)
                }
            }
            guard let name else {
                failLocal(code: "invalid_params", message: "Usage: adbble sync run <id> [--dry-run] [--resync]", format: parsed.format, exitCode: 1)
            }
            params["name"] = .string(name)
            runRequest(ControlRequest(method: "sync.run", params: params), parsed: parsed)
        case "pause", "resume":
            guard rest.count == 1 else {
                failLocal(code: "invalid_params", message: "Usage: adbble sync \(sub) <id>", format: parsed.format, exitCode: 1)
            }
            runRequest(ControlRequest(method: "sync.\(sub)", params: ["name": .string(rest[0])]), parsed: parsed)
        case "remove":
            var name: String?
            var keepTag = false
            for arg in rest {
                if arg == "--keep-tag" {
                    keepTag = true
                } else if arg.hasPrefix("-") {
                    failLocal(code: "invalid_params", message: "Unknown flag '\(arg)'", format: parsed.format, exitCode: 1)
                } else if name == nil {
                    name = arg
                } else {
                    failLocal(code: "invalid_params", message: "Unexpected argument '\(arg)'", format: parsed.format, exitCode: 1)
                }
            }
            guard let name else {
                failLocal(code: "invalid_params", message: "Usage: adbble sync remove <id> [--keep-tag] [--yes]", format: parsed.format, exitCode: 1)
            }
            var params: [String: JSONValue] = ["name": .string(name)]
            if keepTag { params["keepTag"] = .bool(true) }
            runRequest(ControlRequest(method: "sync.remove", params: params), parsed: parsed)
        default:
            failLocal(code: "unknown_command", message: "Unknown sync subcommand '\(sub)'. Run 'adbble sync --help'.", format: parsed.format, exitCode: 1)
        }
    }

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

        // `--wait` is server-side for files.upload / files.download
        // --waiting: the handler captures the transfer identity at start
        // (so a stale pill state can never latch the wait) and returns its
        // terminal phase. The read deadline must outlast the server's
        // 1800s settle cap. Plain files.download is synchronous and
        // ignores it.
        let waits = parsed.wait && !parsed.dryRun
            && (base.method == "files.upload" || base.method == "files.download")
        let request = ControlRequest(
            id: base.id,
            method: base.method,
            params: base.params,
            dryRun: parsed.dryRun,
            wait: waits,
            idempotencyKey: parsed.idempotencyKey,
            confirm: parsed.yes
        )

        let response = exchange(request, format: parsed.format, timeoutSeconds: waits ? 1830 : 600)

        if parsed.format == .json {
            printJSON(response)
        } else {
            printHumanResponse(response, quiet: parsed.quiet)
        }

        if response.ok {
            exit(0)
        } else {
            exit(response.error?.exitCode ?? 1)
        }
    }

    /// One socket round-trip. Transport failures exit locally with the same
    /// codes as before; a wedged app hits the read deadline instead of
    /// hanging forever.
    private static func exchange(_ request: ControlRequest, format: OutputFormat, timeoutSeconds: Int = 600) -> ControlResponse {
        let sockPath = ControlSocketConfig.socketURL.path
        guard FileManager.default.fileExists(atPath: sockPath) else {
            failLocal(
                code: "control_disabled",
                message: "Control socket missing at \(sockPath). Launch AdbBle and enable 'Local Agent Control' in Settings -> AI Agentic.",
                format: format,
                exitCode: 2
            )
        }

        let fd = ControlSocket.connect(path: sockPath)
        guard fd >= 0 else {
            failLocal(code: "app_unreachable", message: "Cannot connect to AdbBle control socket (errno \(errno)). Ensure AdbBle is running.", format: format, exitCode: 2)
        }
        defer { close(fd) }

        guard var payload = try? JSONEncoder().encode(request) else {
            failLocal(code: "encode_error", message: "Failed to encode request", format: format, exitCode: 1)
        }
        payload.append(0x0A)
        guard ControlSocket.writeAll(fd: fd, data: payload) else {
            failLocal(code: "write_error", message: "Failed to write request to socket", format: format, exitCode: 2)
        }

        let line = ControlSocket.readLine(fd: fd, maxBytes: 1024 * 1024, timeoutSeconds: timeoutSeconds)
        guard let response = try? JSONDecoder().decode(ControlResponse.self, from: line) else {
            failLocal(code: "invalid_response", message: "Malformed response from AdbBle (or read timed out after \(timeoutSeconds)s)", format: format, exitCode: 2)
        }
        return response
    }

    /// `files find` flag parsing — boundary validation for the typed params;
    /// the server re-validates ranges for raw socket callers.
    private static func runFilesFind(_ args: [String], parsed: ParsedCLI) {
        if wantsHelp(args) {
            printSubcommandHelp("files.find", format: parsed.format)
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
                if pattern == nil {
                    pattern = arg
                } else {
                    failLocal(code: "invalid_params", message: "Unexpected extra argument '\(arg)'. Usage: adbble files find [pattern] [options]", format: parsed.format, exitCode: 1)
                }
            }
            i += 1
        }
        if let pattern { params["pattern"] = .string(pattern) }
        runRequest(ControlRequest(method: "files.find", params: params), parsed: parsed)
    }

    private static func parseByteSize(_ raw: String) -> Int64? {
        var text = raw.trimmingCharacters(in: .whitespaces).uppercased()
        var multiplier: Int64 = 1
        for (suffix, factor) in [("GB", 1024 * 1024 * 1024), ("MB", 1024 * 1024), ("KB", 1024)] where text.hasSuffix(suffix) {
            multiplier = Int64(factor)
            text = String(text.dropLast(suffix.count))
            break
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

    private static func printHumanResponse(_ response: ControlResponse, quiet: Bool = false) {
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
                if !quiet, let errors = result["errors"]?.arrayValue, !errors.isEmpty {
                    for item in errors {
                        if let s = item.stringValue {
                            FileHandle.standardError.write(Data("warn: \(s)\n".utf8))
                        }
                    }
                }
                if !quiet, result["truncated"]?.boolValue == true {
                    FileHandle.standardError.write(Data("note: results truncated (limit, deadline, or unreadable folders)\n".utf8))
                }
                return
            }
            for key in result.keys.sorted() {
                print("\(key): \(renderValue(result[key]!))")
            }
            printNext(response.next)
        } else if let err = response.error {
            let hint = err.retryable ? " (retryable)" : ""
            let recovery = err.hint.map { "\nhint: \($0)" } ?? ""
            FileHandle.standardError.write(Data("error [\(err.code)]: \(err.message)\(hint)\(recovery)\n".utf8))
            printNext(response.next)
        }
    }

    private static func printNext(_ next: [String]?) {
        guard let next, !next.isEmpty else { return }
        for line in next {
            print("next: \(line)")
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
        let failure = ControlResponse.failure(id: "cli", method: "cli", code: code, message: message, exitCode: exitCode, retryable: retryable)
        if format == .json {
            printJSON(failure)
        } else {
            let recovery = failure.error?.hint.map { "\nhint: \($0)" } ?? ""
            FileHandle.standardError.write(Data("error [\(code)]: \(message)\(recovery)\n".utf8))
        }
        exit(exitCode)
    }

    private static func emitVersion(format: OutputFormat) {
        let result: [String: JSONValue] = [
            "schemaVersion": .string(ControlSocketConfig.schemaVersion),
            "cliVersion": .string(ControlSocketConfig.schemaVersion)
        ]
        if format == .json {
            printJSON(cliSuccess(method: "version", result: result))
        } else {
            print("adbble \(ControlSocketConfig.schemaVersion) (schema \(ControlSocketConfig.schemaVersion))")
        }
    }

    /// `doctor`: socket-file checks run locally (works with the app down);
    /// reachability/BLE/ADB come from one short-deadline `status` call when
    /// the socket answers. Exit 0 iff ready (socket present+0600+answered).
    private static func runDoctor(parsed: ParsedCLI) {
        struct Check { var name: String; var ok: Bool; var detail: String }
        var checks: [Check] = []
        let sockURL = ControlSocketConfig.socketURL
        let dirURL = ControlSocketConfig.directoryURL

        func perms(of url: URL) -> Int? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let number = attrs[.posixPermissions] as? NSNumber else { return nil }
            return number.intValue
        }

        let socketExists = FileManager.default.fileExists(atPath: sockURL.path)
        checks.append(Check(
            name: "socketExists", ok: socketExists,
            detail: socketExists ? sockURL.path : "missing at \(sockURL.path) — launch AdbBle"
        ))
        let socketPerms = perms(of: sockURL)
        checks.append(Check(
            name: "socketPerms0600", ok: socketPerms == 0o600,
            detail: socketPerms.map { String(format: "%04o", $0) } ?? "unreadable"
        ))
        let dirPerms = perms(of: dirURL)
        checks.append(Check(
            name: "dirPerms0700", ok: dirPerms == 0o700,
            detail: dirPerms.map { String(format: "%04o", $0) } ?? "unreadable"
        ))

        var statusResult: [String: JSONValue]?
        if socketExists {
            if let fd = Optional(ControlSocket.connect(path: sockURL.path)), fd >= 0 {
                defer { close(fd) }
                if var payload = try? JSONEncoder().encode(ControlRequest(method: "doctor")) {
                    payload.append(0x0A)
                    if ControlSocket.writeAll(fd: fd, data: payload) {
                        let line = ControlSocket.readLine(fd: fd, maxBytes: 1024 * 1024, timeoutSeconds: 5)
                        statusResult = (try? JSONDecoder().decode(ControlResponse.self, from: line))?.result
                    }
                }
            }
        }
        let reachable = statusResult != nil
        checks.append(Check(
            name: "appReachable", ok: reachable,
            detail: reachable ? "AdbBle answered doctor" : "no answer within 5s — app down or Local Agent Control off"
        ))
        let bleConnected = statusResult?["bleConnected"]?.boolValue ?? false
        checks.append(Check(
            name: "bleConnected", ok: bleConnected,
            detail: reachable ? (bleConnected ? "phone BLE link up" : "phone BLE link down") : "unknown (app unreachable)"
        ))
        let adbConnected = statusResult?["adbConnected"]?.boolValue ?? false
        checks.append(Check(
            name: "adbConnected", ok: adbConnected,
            detail: reachable ? (adbConnected ? "wireless ADB connected" : "ADB idle (use 'adbble adb connect')") : "unknown (app unreachable)"
        ))

        let adbCandidates = [
            ProcessInfo.processInfo.environment["ADB"],
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "/opt/local/bin/adb",
            NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"
        ].compactMap { $0 }
        let adbPath = adbCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
        checks.append(Check(
            name: "adbAvailable", ok: adbPath != nil,
            detail: adbPath ?? "adb not found — install platform-tools ('brew install --cask android-platform-tools') or set $ADB"
        ))

        let bundledApkPath = "/Applications/AdbBle.app/Contents/Resources/adb-ble.apk"
        let hasBundledApk = FileManager.default.fileExists(atPath: bundledApkPath)
        checks.append(Check(
            name: "bundledApkPresent", ok: hasBundledApk,
            detail: hasBundledApk ? bundledApkPath : "missing at \(bundledApkPath) — install AdbBle.app or run 'make android && make install'"
        ))

        let ready = socketExists && socketPerms == 0o600 && dirPerms == 0o700 && reachable
        var result: [String: JSONValue] = [
            "ready": .bool(ready),
            "controlEnabled": .bool(reachable),
            "schemaVersion": .string(ControlSocketConfig.schemaVersion),
            "socketPath": .string(sockURL.path),
            "bleConnected": .bool(bleConnected),
            "adbConnected": .bool(adbConnected),
            "storageMounted": .bool(statusResult?["storageMounted"]?.boolValue ?? false),
            "checks": .array(checks.map {
                .object(["name": .string($0.name), "ok": .bool($0.ok), "detail": .string($0.detail)])
            })
        ]
        if let serial = statusResult?["serial"]?.stringValue {
            result["serial"] = .string(serial)
        }
        let response = ControlResponse.success(
            id: "cli", method: "doctor", result: result,
            next: ready ? nil : ["Ask the user to launch AdbBle and enable Local Agent Control (Settings -> AI Agentic), then re-run 'adbble doctor'"]
        )
        if parsed.format == .json {
            printJSON(response)
        } else {
            printHumanResponse(response)
        }
        exit(ready ? 0 : 2)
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
            var result: [String: JSONValue] = [
                "schemaVersion": .string(ControlSocketConfig.schemaVersion),
                "commands": ControlCommandSchema.jsonArray(selected)
            ]
            if method == nil {
                var codes: [String: JSONValue] = [:]
                for (code, name) in ControlSocketConfig.exitCodes {
                    codes["\(code)"] = .string(name)
                }
                result["exitCodes"] = .object(codes)
            }
            printJSON(cliSuccess(method: "schema", result: result))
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

    /// Piped `--help`: command index only (method/cli/summary/tier). The
    /// full typed schema stays one `adbble schema` call away, so agents do
    /// not pay the whole schema on every discovery call.
    private static func emitHelpIndex() {
        var index = ControlCommandSchema.all.map { cmd -> JSONValue in
            .object([
                "method": .string(cmd.method),
                "cli": .string(cmd.cli),
                "summary": .string(cmd.summary),
                "tier": .string(cmd.destructive ? "destructive" : (cmd.mutating ? "mutating" : "read"))
            ])
        }
        index.append(.object([
            "method": .string("version"),
            "cli": .string("adbble -V"),
            "summary": .string("Print CLI + schema version (-V, --version)"),
            "tier": .string("read")
        ]))
        let flags: [JSONValue] = [
            ("--json", "Force JSON output (default when piped)", "true"),
            ("--output format", "Output format: json or text (table = text)", "json when piped, text on a TTY"),
            ("--format text|json", "Alias of --output", "json when piped, text on a TTY"),
            ("-q, --quiet", "Suppress text-mode warnings/notes on stderr", "false"),
            ("-V, --version", "Print CLI + schema version", nil),
            ("--no-color", "Accepted no-op (never emits ANSI color)", nil),
            ("--no-input", "Accepted no-op (never prompts)", nil),
            ("--dry-run", "Validate without executing (mutating commands)", "false"),
            ("--yes", "Confirm destructive commands", "false"),
            ("--wait", "Wait server-side for transfer settle (files upload/download)", "false"),
            ("--force", "Overwrite existing dest (files download/upload)", "false"),
            ("--idempotency-key KEY", "Replay-safe retries: same key+params returns first result", nil)
        ].map { name, summary, fallback in
            var object: [String: JSONValue] = ["name": .string(name), "summary": .string(summary)]
            if let fallback { object["default"] = .string(fallback) }
            return .object(object)
        }
        let examples: [JSONValue] = [
            "adbble status",
            "adbble status --output json",
            "adbble files find pan --ext jpg,pdf",
            "adbble files download /Download/report.pdf",
            "adbble mount --headless",
            "adbble mount --headless --output json"
        ].map { .string($0) }
        printJSON(cliSuccess(method: "help", result: [
            "schemaVersion": .string(ControlSocketConfig.schemaVersion),
            "commands": .array(index),
            "flags": .array(flags),
            "examples": .array(examples)
        ]))
    }

    private static func printTopLevelHelp(format: OutputFormat) {
        if format == .json {
            emitHelpIndex()
            return
        }
        print("""
        adbble — local AI-agent & CLI controller for AdbBle.app

        USAGE:
          adbble <command> [options]

        COMMANDS:
          status          BLE, ADB, mount, and share status
          adb             Manage wireless ADB (fetch-port, connect, disconnect)
          mount           Mount phone /sdcard in Finder (waits, returns path); --headless = loopback WebDAV URL only, for rclone
          unmount         Unmount phone storage (destructive: --yes)
          files           List, search, stat, download, upload phone storage (list, find, stat, download, upload)
          logs            Read recent AdbBle logs (--tail N [default: 40, max: 200])
          caffeinate      Keep display awake while BLE connected (--ttl N [default: 600, max: 1800] | off)
          stream          Stream a local Mac video to the phone (--pos SEC; `stream stop` ends it)
          mirror          Open the native phone mirror window; trackpad scroll over it drives the phone (`--app <pkg>` shows only that app on a virtual display; `mirror --close` stops it)
          --setup         Set up, update, or reinstall the Android app over ADB (alias: `setup`); guides with next[] when the phone needs connection or approval (`--shizuku` also installs and starts Shizuku)
          shizuku         Install and start Shizuku on the phone over ADB (recommended thedjchi fork); needed for wireless ADB wake
          doctor          Check socket/app/BLE/ADB readiness, adb binary, and bundled APK (works with the app down)
          version         Print CLI + schema version (-V, --version)
          schema          Print machine-readable command schema (schema <method> for one)
          prompt          Print terse setup/usage prompt for AI agents

        EXAMPLES:
          adbble status                                     # machine-readable state (JSON when piped)
          adbble files find pan --ext jpg,pdf               # search phone photos by name/extension
          adbble files download /Download/report.pdf        # -> ~/Downloads/report.pdf
          adbble mount --headless                           # loopback WebDAV URL for rclone, no Finder mount
          adbble sync add "~/MySyncFolder" /MySyncFolder --every 3h --on-connect
          adbble --setup                                    # install + link the attached phone (default intent add)
          adbble --setup --intent reinstall --yes           # fresh phone app install (erases phone app settings)
          adbble shizuku                                    # install/start Shizuku for wireless ADB wake
          SERIAL=$(adbble adb connect | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['serial'])"); adb -s "$SERIAL" shell ...

        GLOBAL FLAGS:
          --json                  Force JSON output (auto-enabled when stdout is not a TTY)
          --format text|json      Force human-readable or JSON output (--output is an alias; table = text) [default: json piped, text TTY]
          -q, --quiet             Suppress text-mode warnings/notes on stderr (errors still shown)
          --no-color              Accepted no-op: this CLI never emits ANSI color
          --no-input              Accepted no-op: this CLI never prompts (destructive commands need --yes)
          --dry-run               Validate on the server without executing (mutating commands)
          --yes                   Confirm destructive commands (adb disconnect, unmount, setup reinstall)
          --wait                  files upload / download --waiting: wait server-side until the transfer settles
          --force                 files download/upload: overwrite an existing dest
          --idempotency-key KEY   Replay-safe retries: same key+params returns the first result
          --help                  Show help

        EXIT CODES:
          0 ok · 1 command error · 2 control disabled/unreachable · 3 BLE disconnected
        Errors carry code/message/exitCode/retryable; retry only when retryable.
        """)
    }

    private static func printSubcommandHelp(_ group: String, format: OutputFormat) {
        if group == "version" {
            emitVersion(format: format)
            return
        }
        if format == .json {
            if group == "prompt" {
                emitPrompt(format: .json)
                return
            }
            let filtered: [ControlCommandDescriptor]
            if group.contains(".") {
                filtered = ControlCommandSchema.all.filter { $0.method == group }
            } else {
            switch group {
            case "doctor":
                filtered = ControlCommandSchema.all.filter { $0.method == "doctor" }
            case "adb":
                filtered = ControlCommandSchema.all.filter { $0.method.hasPrefix("adb.") }
            case "caffeinate":
                filtered = ControlCommandSchema.all.filter { $0.method.hasPrefix("caffeinate.") }
            case "files":
                filtered = ControlCommandSchema.all.filter { $0.method.hasPrefix("files.") }
            case "sync":
                filtered = ControlCommandSchema.all.filter { $0.method.hasPrefix("sync.") }
            case "mount", "unmount", "status", "logs", "schema", "stream", "mirror", "setup", "--setup", "shizuku":
                let method = group == "--setup" ? "setup" : (group == "shizuku" ? "shizuku.setup" : group)
                filtered = ControlCommandSchema.all.filter { $0.method == method }
            default:
                filtered = []
            }
            }
            guard !filtered.isEmpty else {
                failLocal(code: "unknown_command", message: "Unknown help topic '\(group)'. Run 'adbble --help'.", format: format, exitCode: 1)
            }
            printJSON(cliSuccess(method: "schema", result: [
                "schemaVersion": .string(ControlSocketConfig.schemaVersion),
                "commands": ControlCommandSchema.jsonArray(filtered)
            ]))
            return
        }
        switch group {
        case "doctor":
            print("""
            USAGE:
              adbble doctor   Check socket file/perms locally, then app reachability, BLE, ADB, adb binary, and bundled APK (exit 0 iff control plane ready)
            """)
        case "adb.fetch_port":
            print("USAGE:\n  adbble adb fetch-port   Wake wireless ADB via BLE and return {ip, port, serial}")
        case "adb.connect":
            print("USAGE:\n  adbble adb connect      Fetch port if needed and run adb connect (idempotent); result.next shows the adb -s command")
        case "adb.disconnect":
            print("USAGE:\n  adbble adb disconnect [--yes]   Disconnect ADB, stop daemon, disable phone wireless ADB (destructive)")
        case "files.upload":
            print("USAGE:\n  adbble files upload <path...> [--dest /sdcard/path] [--force] [--wait]   Upload files/folders to phone (default /sdcard/Download); --wait waits server-side until settled")
        case "files.list":
            print("USAGE:\n  adbble files list <path> [--refresh]   List one phone directory (read-only, 5-min cache)")
        case "files.find":
            print("""
            USAGE:
              adbble files find [pattern] [options]     Metadata search (listings only, no file bytes)
                --root P --ext jpg,pdf --type file|dir|any --min-size N[KB|MB|GB]
                --modified-after ISO --depth N --max-results N --timeout SECS --refresh
            """)
        case "files.stat":
            print("USAGE:\n  adbble files stat <path>   Stat one phone path (size, modified, staged .part bytes)")
        case "files.download":
            print("USAGE:\n  adbble files download <phone-path...> [--dest DIR] [--force]   Download phone files/dirs (default ~/Downloads; --force overwrites)\n  adbble files download --waiting [--wait]   Pull waiting Share Sheet batch to ~/Downloads (deletes phone copies)")
        case "adb":
            print("""
            USAGE:
              adbble adb fetch-port   Wake wireless ADB via BLE and return IP + port
              adbble adb connect      Fetch port if needed and run adb connect (idempotent)
              adbble adb disconnect   Disconnect ADB, stop daemon, disable phone wireless ADB (destructive: --yes)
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
              adbble files download <path...> [--dest DIR] [--force] [--waiting] [--wait]
                                                      Download phone files/dirs, or --waiting pulls the Share Sheet batch
              adbble files upload <path...> [--dest /sdcard/path] [--force] [--wait]
                                                      Upload local files/folders to the phone
              adbble files stat <path>                  Stat one phone path
              adbble files find [pattern] [options]     Metadata search (listings only, no file bytes)
                --root P --ext jpg,pdf --type file|dir|any --min-size N[KB|MB|GB]
                --modified-after ISO --depth N --max-results N --timeout SECS --refresh
            """)
        case "mount":
            print("""
            USAGE:
              adbble mount [--headless]   Mount phone /sdcard in Finder; waits for the mount, returns path. --headless: no Finder mount, returns loopback WebDAV url+port for rclone (:webdav:)
            """)
        case "unmount":
            print("""
            USAGE:
              adbble unmount [--yes]   Unmount phone storage from Finder (destructive)
            """)
        case "sync":
            print("""
            USAGE:
              adbble sync list                                   List registered folder sync rules
              adbble sync add <mac-path> <phone-path> [options]  Register folder sync (default: bisync, every 3h, on-connect)
                --name ID --mode copy|bisync --every 3h|30m|0
                --on-connect | --no-on-connect --read-only --no-visuals --dry-run
              adbble sync run <id> [--dry-run] [--resync]        Run one folder sync (--dry-run runs rclone preview)
              adbble sync pause <id>                             Pause scheduled + on-connect sync
              adbble sync resume <id>                            Resume scheduled + on-connect sync
              adbble sync remove <id> [--keep-tag] [--yes]       Remove rule + Finder tag/icon (keeps files)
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
              adbble schema [method]   Typed command schema; method e.g. adb.connect, files.upload
            """)
        case "stream":
            print("""
            USAGE:
              adbble stream <path> [--pos SEC]   Stream a local video file to the phone (tap phone notification to play; zero copy)
              adbble stream stop                 Stop the active stream
            """)
        case "mirror":
            print("""
            USAGE:
              adbble mirror [--app <pkg>] [--close]   Open the native phone mirror window (ADB connects first if needed).
                                        Two-finger scroll over the window scrolls the phone like a thumb swipe;
                                        --app <pkg> shows only that app on a virtual display while the phone stays usable;
                                        omit --app for full-display mirror; --close stops the mirror.
            """)
        case "setup", "--setup":
            print("""
            USAGE:
              adbble --setup [--intent add|update|reinstall] [--serial S] [--pair ADDR --code CODE] [--connect ADDR] [--shizuku]

              CLI version of the app's Setup wizard. Works over USB ADB (no BLE needed).
              Default intent add: installs the bundled signed Android app on the attached phone, grants
              permissions and starts the service, writes the Mac pair token, applies phone settings,
              and registers the phone.

              --intent add         Set up a new unregistered phone (shorthand: --add).
              --intent update      Replace the app in place, keeping phone app data (shorthand: --update).
              --intent reinstall   Destructive: remove then install the app (needs --yes; erases phone app data; shorthand: --reinstall).
              --serial S           Target phone when more than one is attached.
              --pair ADDR --code C Wireless debugging pairing (first time), then --connect ADDR.
              --connect ADDR       Wireless debugging IP:port to connect before setup.
              --shizuku            Also install and start Shizuku (recommended thedjchi fork) for wireless ADB wake.

              Phone settings (defaults on): notifications, battery whitelist, quick tile.
              Flags: --suppress-copied-popup, --no-notifications, --no-battery-whitelist, --no-quick-tile.

              If the phone is missing or waits for debugging approval, the error's next[] lists the
              user steps to relay; rerun after the user acts.
            """)
        case "shizuku":
            print("""
            USAGE:
              adbble shizuku [--serial S]

              Install and start Shizuku on the attached phone over ADB. Needed for wireless ADB wake
              (the phone asks Shizuku to turn Wireless debugging on and report the ADB port).

              When Shizuku is missing, downloads the recommended thedjchi fork
              (https://github.com/thedjchi/Shizuku/releases/latest: Watchdog, start on boot, TCP mode)
              and installs it. Then runs Shizuku's ADB start command and grants AdbBle access.

              --serial S   Target phone when more than one is attached.

              If the service does not start, the result has started:false and next[] lists the
              phone steps to relay (open Shizuku, start via Wireless/USB debugging, allow AdbBle).
              BLE works without Shizuku; only wireless ADB wake needs it.
            """)
        case "prompt":
            print(ControlSocketConfig.cavemanPrompt)
        default:
            printTopLevelHelp(format: format)
        }
    }
}
