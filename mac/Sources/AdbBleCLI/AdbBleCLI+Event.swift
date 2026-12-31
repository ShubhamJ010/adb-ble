import AdbBleControl
import Darwin
import Foundation

extension AdbBleCLI {
    static func handleEventCommand(_ parsed: ParsedCLI) {
        let rest = Array(parsed.args.dropFirst())
        guard let sub = rest.first, sub != "--help", sub != "-h" else {
            printSubcommandHelp("event", format: parsed.format)
            exit(0)
        }
        let tail = Array(rest.dropFirst())
        switch sub {
        case "schema":
            rejectUnexpectedArgs(tail, usage: "adbble event schema", format: parsed.format)
            if parsed.format == .json {
                printJSON(cliSuccess(method: "event.schema", result: EventBridgeContract.schemaJSON()))
            } else {
                printHumanResponse(cliSuccess(method: "event.schema", result: EventBridgeContract.schemaJSON()))
            }
            exit(0)

        case "config":
            handleEventConfig(tail, parsed: parsed)

        case "token":
            let rotate = tail.contains("--rotate")
            let extra = tail.filter { $0 != "--rotate" }
            rejectUnexpectedArgs(extra, usage: "adbble event token [--rotate --yes]", format: parsed.format)
            let params: [String: JSONValue] = rotate ? ["rotate": .bool(true)] : [:]
            runRequest(ControlRequest(method: "event.token", params: params, dryRun: parsed.dryRun, confirm: parsed.yes), parsed: parsed)

        case "snippet":
            let usage = "adbble event snippet [--topic T] [--payload JSON]"
            let (topic, r1) = valueFlag(tail, name: "--topic", usage: usage, format: parsed.format)
            let (payload, r2) = valueFlag(r1, name: "--payload", usage: usage, format: parsed.format)
            rejectUnexpectedArgs(r2, usage: usage, format: parsed.format)
            var params: [String: JSONValue] = [:]
            if let topic { params["topic"] = .string(topic) }
            if let payload { params["payload"] = .string(payload) }
            runRequest(ControlRequest(method: "event.snippet", params: params, dryRun: parsed.dryRun), parsed: parsed)

        case "emit":
            let usage = "adbble event emit <topic> [--payload JSON]"
            let (payload, r1) = valueFlag(tail, name: "--payload", usage: usage, format: parsed.format)
            guard let topic = r1.first else {
                failLocal(code: "invalid_params", message: "Missing topic. Usage: \(usage)", format: parsed.format, exitCode: 1)
            }
            rejectUnexpectedArgs(Array(r1.dropFirst()), usage: usage, format: parsed.format)
            var params: [String: JSONValue] = ["topic": .string(topic)]
            if let payload { params["payload"] = .string(payload) }
            runRequest(ControlRequest(method: "event.emit", params: params, dryRun: parsed.dryRun, idempotencyKey: parsed.idempotencyKey), parsed: parsed)

        case "test":
            rejectUnexpectedArgs(tail, usage: "adbble event test", format: parsed.format)
            runRequest(ControlRequest(method: "event.test", dryRun: parsed.dryRun), parsed: parsed)

        case "sub":
            handleEventSub(tail, parsed: parsed)

        case "unsub":
            let usage = "adbble event unsub <id>"
            guard let id = tail.first else {
                failLocal(code: "invalid_params", message: "Missing rule id. Usage: \(usage)", format: parsed.format, exitCode: 1)
            }
            rejectUnexpectedArgs(Array(tail.dropFirst()), usage: usage, format: parsed.format)
            runRequest(ControlRequest(method: "event.unsub", params: ["id": .string(id)], dryRun: parsed.dryRun), parsed: parsed)

        case "ls":
            rejectUnexpectedArgs(tail, usage: "adbble event ls", format: parsed.format)
            runRequest(ControlRequest(method: "event.ls"), parsed: parsed)

        case "watch":
            let usage = "adbble event watch [glob] [--since SEQ]"
            let (sinceStr, r1) = valueFlag(tail, name: "--since", usage: usage, format: parsed.format)
            var params: [String: JSONValue] = [:]
            if let sinceStr {
                guard let since = Int(sinceStr), since >= 0 else {
                    failLocal(code: "invalid_params", message: "--since must be a non-negative integer", format: parsed.format, exitCode: 1)
                }
                params["since"] = .int(since)
            }
            if let glob = r1.first {
                params["glob"] = .string(glob)
                rejectUnexpectedArgs(Array(r1.dropFirst()), usage: usage, format: parsed.format)
            }
            runRequest(ControlRequest(method: "event.watch", params: params), parsed: parsed)

        default:
            failLocal(code: "unknown_command", message: "Unknown event subcommand '\(sub)'. Run 'adbble event --help'.", format: parsed.format, exitCode: 1)
        }
    }

    private static func handleEventConfig(_ tail: [String], parsed: ParsedCLI) {
        let usage = "adbble event config get | set [--enabled true|false] [--target-pkg PKG]"
        guard let action = tail.first else {
            failLocal(code: "invalid_params", message: "Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        let rest = Array(tail.dropFirst())
        switch action {
        case "get":
            rejectUnexpectedArgs(rest, usage: usage, format: parsed.format)
            runRequest(ControlRequest(method: "event.config.get"), parsed: parsed)
        case "set":
            let (enabledStr, r1) = valueFlag(rest, name: "--enabled", usage: usage, format: parsed.format)
            let (targetPkg, r2) = valueFlag(r1, name: "--target-pkg", usage: usage, format: parsed.format)
            rejectUnexpectedArgs(r2, usage: usage, format: parsed.format)
            var params: [String: JSONValue] = [:]
            if let enabledStr {
                switch enabledStr.lowercased() {
                case "true", "1", "on": params["enabled"] = .bool(true)
                case "false", "0", "off": params["enabled"] = .bool(false)
                default:
                    failLocal(code: "invalid_params", message: "--enabled must be true or false", format: parsed.format, exitCode: 1)
                }
            }
            if let targetPkg { params["targetPkg"] = .string(targetPkg) }
            runRequest(ControlRequest(method: "event.config.set", params: params, dryRun: parsed.dryRun), parsed: parsed)
        default:
            failLocal(code: "invalid_params", message: "Unknown event config action '\(action)'. Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
    }

    private static func handleEventSub(_ tail: [String], parsed: ParsedCLI) {
        let usage = "adbble event sub <glob> [--action METHOD | --exec CMD] [--ttl SEC] [--on-expire-action METHOD] [--id ID]"
        let (action, r1) = valueFlag(tail, name: "--action", usage: usage, format: parsed.format)
        let (execCmd, r2) = valueFlag(r1, name: "--exec", usage: usage, format: parsed.format)
        let (ttlStr, r3) = valueFlag(r2, name: "--ttl", usage: usage, format: parsed.format)
        let (onExpireAction, r4) = valueFlag(r3, name: "--on-expire-action", usage: usage, format: parsed.format)
        let (id, r5) = valueFlag(r4, name: "--id", usage: usage, format: parsed.format)
        guard let glob = r5.first else {
            failLocal(code: "invalid_params", message: "Missing topic/glob. Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        rejectUnexpectedArgs(Array(r5.dropFirst()), usage: usage, format: parsed.format)
        var params: [String: JSONValue] = ["glob": .string(glob)]
        if let id { params["id"] = .string(id) }
        if let action { params["action"] = .string(action) }
        if let execCmd {
            let argv = splitArgv(execCmd)
            if !argv.isEmpty { params["exec"] = .array(argv.map(JSONValue.string)) }
        }
        if let ttlStr {
            guard let ttl = Int(ttlStr), ttl >= 1 else {
                failLocal(code: "invalid_params", message: "--ttl must be a positive integer", format: parsed.format, exitCode: 1)
            }
            params["ttl"] = .int(ttl)
        }
        if let onExpireAction { params["onExpireAction"] = .string(onExpireAction) }
        runRequest(ControlRequest(method: "event.sub", params: params, dryRun: parsed.dryRun), parsed: parsed)
    }

    /// Splits a command string into argv tokens respecting single/double quotes and backslash escapes.
    private static func splitArgv(_ raw: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        for ch in raw {
            if escaped { current.append(ch); escaped = false; continue }
            if ch == "\\" && !inSingle { escaped = true; continue }
            if ch == "'" && !inDouble { inSingle.toggle(); continue }
            if ch == "\"" && !inSingle { inDouble.toggle(); continue }
            if ch.isWhitespace && !inSingle && !inDouble {
                if !current.isEmpty { result.append(current); current = "" }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
