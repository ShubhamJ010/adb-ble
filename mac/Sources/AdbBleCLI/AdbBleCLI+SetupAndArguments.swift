import AdbBleControl
import Darwin
import Foundation

extension AdbBleCLI {
    static func runSetup(_ args: [String], parsed: ParsedCLI) {
        if wantsHelp(args) {
            printSubcommandHelp("setup", format: parsed.format)
            exit(0)
        }
        let usage = "adbble --setup [--intent add|update|reinstall] [--serial S] [--pair ADDR --code CODE] [--connect ADDR] [--shizuku]"
        let options = parseSetupOptions(args, usage: usage, format: parsed.format)
        if (options.pair == nil) != (options.code == nil) {
            failLocal(code: "invalid_params", message: "--pair and --code must be given together. Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        if options.intent == "reinstall" && !parsed.yes && !parsed.dryRun {
            failLocal(
                code: "confirmation_required",
                message: "'setup --intent reinstall' removes the phone app before reinstalling — retry with --yes to confirm",
                format: parsed.format,
                exitCode: 1,
                retryable: false
            )
        }
        var params: [String: JSONValue] = [
            "intent": .string(options.intent),
            "suppressCopiedPopup": .bool(options.suppressCopiedPopup),
            "notificationAccess": .bool(options.notificationAccess),
            "batteryWhitelist": .bool(options.batteryWhitelist),
            "pinQuickTile": .bool(options.pinQuickTile),
            "shizuku": .bool(options.withShizuku)
        ]
        if let serial = options.serial, !serial.isEmpty { params["serial"] = .string(serial) }
        if let pair = options.pair { params["pair"] = .string(pair) }
        if let code = options.code { params["code"] = .string(code) }
        if let connect = options.connect, !connect.isEmpty { params["connect"] = .string(connect) }
        runRequest(ControlRequest(method: "setup", params: params), parsed: parsed)
    }

    private struct SetupOptions {
        var intent = "add"
        var serial: String?
        var pair: String?
        var code: String?
        var connect: String?
        var suppressCopiedPopup = false
        var notificationAccess = true
        var batteryWhitelist = true
        var pinQuickTile = false
        var withShizuku = false
    }

    private static func parseSetupOptions(_ args: [String], usage: String, format: OutputFormat) -> SetupOptions {
        var options = SetupOptions()
        var index = 0
        while index < args.count {
            let arg = args[index]
            func nextValue(_ flag: String) -> String {
                if arg.hasPrefix(flag + "=") { return String(arg.dropFirst(flag.count + 1)) }
                guard index + 1 < args.count else {
                    failLocal(code: "invalid_params", message: "\(flag) requires a value. Usage: \(usage)", format: format, exitCode: 1)
                }
                index += 1
                return args[index]
            }
            if !applySetupFlag(arg, value: nextValue, to: &options, usage: usage, format: format) {
                failLocal(code: "invalid_params", message: "Unexpected argument '\(arg)'. Usage: \(usage)", format: format, exitCode: 1)
            }
            index += 1
        }
        return options
    }

    private static func applySetupFlag(
        _ arg: String,
        value: (String) -> String,
        to options: inout SetupOptions,
        usage: String,
        format: OutputFormat
    ) -> Bool {
        if arg == "--intent" || arg.hasPrefix("--intent=") {
            let raw = value("--intent")
            guard ["add", "update", "reinstall"].contains(raw) else {
                failLocal(code: "invalid_params", message: "--intent must be add, update, or reinstall. Usage: \(usage)", format: format, exitCode: 1)
            }
            options.intent = raw
            return true
        }
        if arg == "--serial" || arg.hasPrefix("--serial=") { options.serial = value("--serial"); return true }
        if arg == "--pair" || arg.hasPrefix("--pair=") { options.pair = value("--pair"); return true }
        if arg == "--code" || arg.hasPrefix("--code=") { options.code = value("--code"); return true }
        if arg == "--connect" || arg.hasPrefix("--connect=") { options.connect = value("--connect"); return true }
        return applySetupToggle(arg, to: &options)
    }

    private static func applySetupToggle(_ arg: String, to options: inout SetupOptions) -> Bool {
        switch arg {
        case "--update": options.intent = "update"
        case "--reinstall": options.intent = "reinstall"
        case "--add": options.intent = "add"
        case "--suppress-copied-popup": options.suppressCopiedPopup = true
        case "--no-notifications": options.notificationAccess = false
        case "--no-battery-whitelist": options.batteryWhitelist = false
        case "--quick-tile": options.pinQuickTile = true
        case "--no-quick-tile": options.pinQuickTile = false
        case "--shizuku": options.withShizuku = true
        default: return false
        }
        return true
    }

    static func wantsHelp(_ args: [String]) -> Bool {
        args.contains("--help") || args.contains("-h")
    }

    /// No-arg commands reject stray positionals instead of ignoring them.
    static func rejectUnexpectedArgs(_ extra: [String], usage: String, format: OutputFormat) {
        guard let first = extra.first else { return }
        failLocal(code: "invalid_params", message: "Unexpected argument '\(first)'. Usage: \(usage)", format: format, exitCode: 1)
    }

    /// files.* positional extraction: unknown --flags are errors, not drops.
    static func filesPositionals(
        _ rest: [String], allowedFlags: Set<String>, usage: String, format: OutputFormat
    ) -> [String] {
        for token in rest where token.hasPrefix("--") && !allowedFlags.contains(token) {
            failLocal(code: "invalid_params", message: "Unknown flag '\(token)'. Usage: \(usage)", format: format, exitCode: 1)
        }
        return rest.filter { !$0.hasPrefix("--") }
    }

    /// Extracts one `--name value` / `--name=value` flag; the rest passes through.
    static func valueFlag(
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

    static func parseGlobalFlags(_ raw: [String]) -> ParsedCLI {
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
                applyFormatValue(raw[i + 1], format: &format, invalidFormat: &invalidFormat)
                i += 1
            } else if arg.hasPrefix("--format=") || arg.hasPrefix("--output=") {
                let value = arg.contains("=") ? String(arg.split(separator: "=", maxSplits: 1).last!) : ""
                applyFormatValue(value, format: &format, invalidFormat: &invalidFormat)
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


    private static func applyFormatValue(
        _ value: String, format: inout OutputFormat, invalidFormat: inout String?
    ) {
        if value == "text" || value == "table" {
            format = .text
        } else if value == "json" {
            format = .json
        } else if invalidFormat == nil {
            invalidFormat = value
        }
    }

    // MARK: - Socket Transport

    static func handleSyncCommand(_ parsed: ParsedCLI) {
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
            handleSyncAdd(rest, parsed: parsed)
        case "run":
            handleSyncRun(rest, parsed: parsed)
        case "pause", "resume":
            guard rest.count == 1 else {
                failLocal(code: "invalid_params", message: "Usage: adbble sync \(sub) <id>", format: parsed.format, exitCode: 1)
            }
            runRequest(ControlRequest(method: "sync.\(sub)", params: ["name": .string(rest[0])]), parsed: parsed)
        case "remove":
            handleSyncRemove(rest, parsed: parsed)
        default:
            failLocal(code: "unknown_command", message: "Unknown sync subcommand '\(sub)'. Run 'adbble sync --help'.", format: parsed.format, exitCode: 1)
        }
    }
    private static func handleSyncAdd(_ rest: [String], parsed: ParsedCLI) {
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
                    failLocal(code: "invalid_params", message: "--every requires an interval like 3d, 3h, 30m, or 0", format: parsed.format, exitCode: 1)
                }
                params["every"] = .string(rest[idx + 1]); idx += 2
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
                message: "Usage: adbble sync add <mac-path> <phone-path> [--name ID] [--mode copy|pull|bisync] [--every 3h|3d|0] [--read-only] [--no-visuals] [--dry-run]",
                format: parsed.format,
                exitCode: 1
            )
        }
        params["macPath"] = .string(positionals[0])
        params["phonePath"] = .string(positionals[1])
        runRequest(ControlRequest(method: "sync.add", params: params), parsed: parsed)
    }

    private static func handleSyncRun(_ rest: [String], parsed: ParsedCLI) {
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
    }

    private static func handleSyncRemove(_ rest: [String], parsed: ParsedCLI) {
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
    }


}
