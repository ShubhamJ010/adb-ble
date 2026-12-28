import AdbBleControl
import Darwin
import Foundation

extension AdbBleCLI {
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
        case "doctor", "schema", "prompt", "status", "adb":
            handleBasicCommand(first, parsed)
        case "mount", "unmount", "sync", "logs":
            handleLinkCommand(first, parsed)
        case "files":
            handleFilesCommand(parsed)
        case "stream", "mirror":
            handleStreamCommand(first, parsed)
        case "caffeinate", "--setup", "setup", "shizuku":
            handleFeatureCommand(first, parsed)
        default:
            failLocal(code: "unknown_command", message: "Unknown command '\(first)'. Run 'adbble --help'.", format: parsed.format, exitCode: 1)
        }
    }
    private static func handleBasicCommand(_ first: String, _ parsed: ParsedCLI) {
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
        default:
            break
        }
    }

    private static func handleLinkCommand(_ first: String, _ parsed: ParsedCLI) {
        switch first {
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
        default:
            break
        }
    }

    private static func handleFilesCommand(_ parsed: ParsedCLI) {
        let sub = parsed.args.dropFirst().first
        if sub == nil || sub == "--help" || sub == "-h" {
            printSubcommandHelp("files", format: parsed.format)
            exit(0)
        }
        let rest = Array(parsed.args.dropFirst(2))
        switch sub {
        case "list": handleFilesList(rest, parsed: parsed)
        case "stat": handleFilesStat(rest, parsed: parsed)
        case "download": handleFilesDownload(rest, parsed: parsed)
        case "upload": handleFilesUpload(rest, parsed: parsed)
        case "find": runFilesFind(rest, parsed: parsed)
        default:
            failLocal(code: "unknown_command", message: "Unknown files subcommand '\(sub!)'", format: parsed.format, exitCode: 1)
        }
    }

    private static func handleFilesList(_ rest: [String], parsed: ParsedCLI) {
        if wantsHelp(rest) { printSubcommandHelp("files.list", format: parsed.format); exit(0) }
        let usage = "adbble files list <path> [--refresh]"
        let positional = filesPositionals(rest, allowedFlags: ["--refresh"], usage: usage, format: parsed.format)
        guard let path = positional.first else {
            failLocal(code: "missing_path", message: "Usage: adbble files list <path>", format: parsed.format, exitCode: 1)
        }
        guard positional.count == 1 else {
            failLocal(code: "invalid_params", message: "Unexpected extra argument '\(positional[1])'. Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        var params: [String: JSONValue] = ["path": .string(path)]
        if rest.contains("--refresh") { params["refresh"] = .bool(true) }
        runRequest(ControlRequest(method: "files.list", params: params), parsed: parsed)
    }

    private static func handleFilesStat(_ rest: [String], parsed: ParsedCLI) {
        if wantsHelp(rest) { printSubcommandHelp("files.stat", format: parsed.format); exit(0) }
        let usage = "adbble files stat <path>"
        let positional = filesPositionals(rest, allowedFlags: [], usage: usage, format: parsed.format)
        guard let path = positional.first else {
            failLocal(code: "missing_path", message: "Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        guard positional.count == 1 else {
            failLocal(code: "invalid_params", message: "Unexpected extra argument '\(positional[1])'. Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        runRequest(ControlRequest(method: "files.stat", params: ["path": .string(path)]), parsed: parsed)
    }

    private static func handleFilesDownload(_ rawRest: [String], parsed: ParsedCLI) {
        let usage = "adbble files download <phone-path...> [--dest DIR] [--force] [--waiting] [--wait]"
        var rest = rawRest
        if wantsHelp(rest) { printSubcommandHelp("files.download", format: parsed.format); exit(0) }
        let destExtract = valueFlag(rest, name: "--dest", usage: usage, format: parsed.format)
        rest = destExtract.rest
        let waiting = rest.contains("--waiting")
        rest.removeAll { $0 == "--waiting" }
        let positional = filesPositionals(rest, allowedFlags: [], usage: usage, format: parsed.format)
        if waiting && !positional.isEmpty {
            failLocal(code: "invalid_params", message: "--waiting takes no paths. Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        guard waiting || !positional.isEmpty else {
            failLocal(code: "missing_path", message: "Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        var params: [String: JSONValue] = waiting
            ? ["waiting": .bool(true)]
            : ["paths": .array(positional.map(JSONValue.string))]
        if let dest = destExtract.value {
            params["dest"] = .string((dest as NSString).expandingTildeInPath)
        }
        if parsed.force { params["overwrite"] = .bool(true) }
        runRequest(ControlRequest(method: "files.download", params: params), parsed: parsed)
    }

    private static func handleFilesUpload(_ rawRest: [String], parsed: ParsedCLI) {
        let usage = "adbble files upload <path...> [--dest /sdcard/path] [--force] [--wait]"
        var rest = rawRest
        if wantsHelp(rest) { printSubcommandHelp("files.upload", format: parsed.format); exit(0) }
        let destExtract = valueFlag(rest, name: "--dest", usage: usage, format: parsed.format)
        rest = destExtract.rest
        let positional = filesPositionals(rest, allowedFlags: [], usage: usage, format: parsed.format)
        guard !positional.isEmpty else {
            failLocal(code: "missing_paths", message: "Usage: \(usage)", format: parsed.format, exitCode: 1)
        }
        let absPaths = positional.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).path }
        var params: [String: JSONValue] = ["paths": .array(absPaths.map(JSONValue.string))]
        if let dest = destExtract.value { params["dest"] = .string(dest) }
        if parsed.force { params["overwrite"] = .bool(true) }
        runRequest(ControlRequest(method: "files.upload", params: params), parsed: parsed)
    }

    private static func handleStreamCommand(_ first: String, _ parsed: ParsedCLI) {
        switch first {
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
        default:
            break
        }
    }

    private static func handleFeatureCommand(_ first: String, _ parsed: ParsedCLI) {
        switch first {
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
            break
        }
    }


    /// `adbble --setup` / `adbble setup`: headless Setup wizard for agents.
}
