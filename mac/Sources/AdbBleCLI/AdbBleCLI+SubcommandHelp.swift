import AdbBleControl
import Darwin
import Foundation

extension AdbBleCLI {
    static func printSubcommandHelp(_ group: String, format: OutputFormat) {
        if group == "version" {
            emitVersion(format: format)
            return
        }
        if format == .json {
            printJSONGroupHelp(group, format: format)
            return
        }
        if printGeneralHelp(group) { return }
        if printFeatureHelp(group) { return }
        printTopLevelHelp(format: format)
    }
    private static func printJSONGroupHelp(_ group: String, format: OutputFormat) {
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
    }

    private static func printGeneralHelp(_ group: String) -> Bool {
        switch group {
        case "doctor":
            print("""
            USAGE:
              adbble doctor   Check socket file/perms locally, then app reachability, BLE, ADB, adb binary, and bundled APK (exit 0 iff control plane ready)
            """)
            return true
        case "adb.fetch_port":
            print("USAGE:\n  adbble adb fetch-port   Wake wireless ADB via BLE and return {ip, port, serial}")
            return true
        case "adb.connect":
            print("USAGE:\n  adbble adb connect      Fetch port if needed and run adb connect (idempotent); result.next shows the adb -s command")
            return true
        case "adb.disconnect":
            print("USAGE:\n  adbble adb disconnect [--yes]   Disconnect ADB, stop daemon, disable phone wireless ADB (destructive)")
            return true
        case "files.upload":
            print("USAGE:\n  adbble files upload <path...> [--dest /sdcard/path] [--force] [--wait]   Upload files/folders to phone (default /sdcard/Download); --wait waits server-side until settled")
            return true
        case "files.list":
            print("USAGE:\n  adbble files list <path> [--refresh]   List one phone directory (read-only, 5-min cache)")
            return true
        case "files.find":
            print("""
            USAGE:
              adbble files find [pattern] [options]     Metadata search (listings only, no file bytes)
                --root P --ext jpg,pdf --type file|dir|any --min-size N[KB|MB|GB]
                --modified-after ISO --depth N --max-results N --timeout SECS --refresh
            """)
            return true
        case "files.stat":
            print("USAGE:\n  adbble files stat <path>   Stat one phone path (size, modified, staged .part bytes)")
            return true
        case "files.download":
            print("USAGE:\n  adbble files download <phone-path...> [--dest DIR] [--force]   Download phone files/dirs (default ~/Downloads; --force overwrites)\n  adbble files download --waiting [--wait]   Pull waiting Share Sheet batch to ~/Downloads (deletes phone copies)")
            return true
        case "adb":
            print("""
            USAGE:
              adbble adb fetch-port   Wake wireless ADB via BLE and return IP + port
              adbble adb connect      Fetch port if needed and run adb connect (idempotent)
              adbble adb disconnect   Disconnect ADB, stop daemon, disable phone wireless ADB (destructive: --yes)
            """)
            return true
        case "caffeinate":
            print("""
            USAGE:
              adbble caffeinate [--ttl N]   Keep display awake while BLE is connected (default 600s, max 1800s)
              adbble caffeinate off         Release display-awake assertion
            """)
            return true
        case "files":
            printFilesHelp()
            return true
        case "mount":
            print("""
            USAGE:
              adbble mount [--headless]   Mount phone /sdcard in Finder; waits for the mount, returns path. --headless: no Finder mount, returns loopback WebDAV url+port for rclone (:webdav:)
            """)
            return true
        case "unmount":
            print("""
            USAGE:
              adbble unmount [--yes]   Unmount phone storage from Finder (destructive)
            """)
            return true
        case "sync":
            printSyncHelp()
            return true
        default:
            return false
        }
    }

    private static func printSyncHelp() {
        print("""
        USAGE:
          adbble sync list                                   List registered folder sync rules
          adbble sync add <mac-path> <phone-path> [options]  Register folder sync (default: bisync, every 3h, on-connect)
            --name ID --mode copy|bisync --every 3h|30m|0
            --read-only --no-visuals --dry-run
          adbble sync run <id> [--dry-run] [--resync]        Run one folder sync (--dry-run runs rclone preview)
          adbble sync pause <id>                             Pause scheduled + on-connect sync
          adbble sync resume <id>                            Resume scheduled + on-connect sync
          adbble sync remove <id> [--keep-tag] [--yes]       Remove rule + Finder tag/icon (keeps files)
        """)
    }

    private static func printFilesHelp() {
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
    }

    private static func printFeatureHelp(_ group: String) -> Bool {
        switch group {
        case "status":
            print("""
            USAGE:
              adbble status   BLE, ADB, mount, caffeinate, and pending-share state (serial for adb -s)
            """)
            return true
        case "logs":
            print("""
            USAGE:
              adbble logs [--tail N]   Recent AdbBle log entries (default 40, max 200)
            """)
            return true
        case "schema":
            print("""
            USAGE:
              adbble schema [method]   Typed command schema; method e.g. adb.connect, files.upload
            """)
            return true
        case "stream":
            print("""
            USAGE:
              adbble stream <path> [--pos SEC]   Stream a local video file to the phone (tap phone notification to play; zero copy)
              adbble stream stop                 Stop the active stream
            """)
            return true
        case "mirror":
            print("""
            USAGE:
              adbble mirror [--app <pkg>] [--close]   Open the native phone mirror window (ADB connects first if needed).
                                        Two-finger scroll over the window scrolls the phone like a thumb swipe;
                                        --app <pkg> shows only that app on a virtual display while the phone stays usable;
                                        omit --app for full-display mirror; --close stops the mirror.
            """)
            return true
        case "setup", "--setup":
            printSetupHelp()
            return true
        case "shizuku":
            printShizukuHelp()
            return true
        case "prompt":
            print(ControlSocketConfig.cavemanPrompt)
            return true
        default:
            return false
        }
    }

    private static func printSetupHelp() {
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
    }

    private static func printShizukuHelp() {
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
    }
}
