import Darwin
import Foundation

/// Shared IPC contract between `AdbBle.app` (`ControlServer`) and `adbble` CLI.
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
            cli: "adbble sync add <mac-path> <phone-path> [--name N] [--mode copy|pull|bisync] [--every 3h|3d|0] [--read-only] [--no-visuals] [--dry-run]",
            summary: "Register a Mac<->Android folder sync rule (central registry, Finder Tag + icon, every-connect or scheduled)",
            mutating: true,
            params: [
                ControlCommandParam(name: "macPath", type: "string", required: true, summary: "Local Mac folder path"),
                ControlCommandParam(name: "phonePath", type: "string", required: true, summary: "Android folder path under /sdcard"),
                ControlCommandParam(name: "name", type: "string", required: false, summary: "Optional rule slug id"),
                ControlCommandParam(name: "mode", type: "string", required: false, summary: "copy (Mac->phone), pull (phone->Mac), or bisync (default bisync)", defaultValue: .string("bisync"), enumValues: ["copy", "pull", "bisync"]),
                ControlCommandParam(name: "every", type: "string", required: false, summary: "Interval like 3d, 3h, 30m, or 0 for every connect (default 3h)", defaultValue: .string("3h")),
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
                ControlCommandParam(name: "topic", type: "string", required: false, summary: "Example topic name", defaultValue: .string("location.home")),
                ControlCommandParam(name: "payload", type: "string", required: false, summary: "Optional JSON payload string")
            ],
            result: "{command, action, package, topic}"
        ),
        ControlCommandDescriptor(
            method: "event.emit",
            cli: "adbble event emit <topic> [--json JSON]",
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
                ControlCommandParam(name: "glob", type: "string", required: true, summary: "Topic or glob pattern (e.g. app.*, phone.fg.changed, location.home)"),
                ControlCommandParam(name: "action", type: "string", required: false, summary: "In-process ControlServer action (no subprocess fork)", enumValues: EventBridgeContract.builtinActions),
                ControlCommandParam(name: "exec", type: "[string]", required: false, summary: "Argv array executed via Process with ADBBLE_EVENT_TOPIC/PAYLOAD env vars"),
                ControlCommandParam(name: "ttl", type: "int", required: false, summary: "Optional TTL seconds (passed to caffeinate.on or rule expiry timer)", minValue: 1, maxValue: 86400),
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
