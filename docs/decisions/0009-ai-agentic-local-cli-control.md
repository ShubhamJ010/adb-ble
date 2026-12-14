# ADR-009: AI Agentic Local CLI Control over Unix Domain Socket

## Status
Accepted

## Date
2026-12-11

## Context
`AdbBle` has `adbble://` URLs + `DistributedNotificationCenter` hooks (`AdbBleApp.swift`), fire-and-forget, unauthenticated:
- Agents/terminals get no returns (wireless ADB `ip:port` serial), structured errors (`ble_disconnected`, `wifi_ip_missing`), logs.
- Expanding `adbble://` to ADB/files lets any webpage/local process trigger device actions.
- Always-on MCP schemas burn context every turn, phone task or not.

## Decision

### 1. Local Unix Domain Socket (`ControlServer`)
- `AdbBle.app` POSIX `AF_UNIX` server, `~/Library/Application Support/AdbBle/control.sock`, `0700` dir, `0600` socket.
- Kernel verify per connection: `getpeereid()` = `getuid()`. Log caller via `LOCAL_PEERPID` + `proc_pidpath`.
- Opt-in only: **Settings -> AI Agentic -> Local Agent Control** (`aiAgentControlEnabled`, default `false`). Disable/termination unlinks `control.sock`.

### 2. Agent-Native CLI (`adbble`) + Shared `AdbBleControl` Contract
- SwiftPM `AdbBleControl`: `ControlRequest`, `ControlResponse`, `ControlSocketConfig`, `ControlCommandSchema`. One truth, app+CLI.
- `adbble` (`AdbBleCLI`) at `AdbBle.app/Contents/Helpers/adbble`. Non-TTY `stdout` auto-JSON (`--json`/`--format text` override). `--dry-run` mutating. Exits: `0` ok, `1` command error, `2` disabled/unreachable, `3` BLE disconnected.
- Idempotent typed ops: `adb connect` returns active `serial` if connected. `mount` returns active path if mounted. Never arbitrary shell.

### 3. Minimal Agent-Dependent Settings UI + Global Skill Flow
- **Settings -> AI Agentic**: top, distinct minimal card. One toggle (**Local Agent Control**), one **Copy Agent Prompt**.
- Prompt (ultra-compressed Caveman): link `~/.local/bin/adbble` no `sudo`, verify `control.sock` `0600`, install bundled `SKILL.md` → `~/.agents/skills/adbble/SKILL.md`, symlink into existing agent skill dirs.

## Alternatives considered

### Localhost HTTP Server + Bearer Token
Easy `curl`. Port conflicts, firewall/DNS-rebinding, token lifecycle. Rejected: socket `0600` + `getpeereid`, OS isolation, zero token management.

### Direct MCP Server
Native GUI MCP discovery. Schemas every prompt turn. Hard shell compose (`adbble adb connect` → `adb -s <serial>`). Rejected primary: thin MCP wrapper can invoke `adbble` later.

### Extending `adbble://` URL Scheme
Minimal code. No returns/errors, any app/browser link invokes. Rejected.

## Consequences
- Agents wake wireless ADB, get `ip:port` serial, mount, transfer, logs. One composable shell interface, zero idle context cost.
- `scripts/mac-build.sh` builds/signs `AdbBle` + `adbble`. Bundles `skills/adbble/SKILL.md` → `Contents/Resources/SKILL.md`.
- User-owned boundary: opt-in, local UID only.

## Revision (2026-12-11, ship hardening)

- **Caffeinate** (`caffeinate.on/off`, `AppModel+Caffeinate.swift`): IOPM display-awake while BLE up (default 600 s, max 1800 s, clamped). Release: TTL expiry, BLE drop, Mac/display sleep, screen lock, session resign, quit, control disable. Banner countdown rides existing SwiftUI `TimelineView` periodic pattern (15s, UI-only active). No timer/poll/wake lock added. Long agent tasks (APK installs, transfers) survive display sleep. Phone untouched.
- **`schema` + `prompt` CLI-local:** offline from `AdbBleControl` (plus server-side `schema` method, typed schema). Settings pill (`0600`/`Off`) display-only, beside toggle + Copy prompt.
- **Exit codes narrowed:** `3` BLE disconnected only. `wifi_ip_missing`, others `1`. `retryable` on errors: transient link/app retry, validation/confirmation no.
- **Safety + replay:** `adb.disconnect`, `unmount` need `--yes` (`confirm` server-enforced, else `confirmation_required`). `--dry-run` server-validates (schema params, BLE state, paths), executes nothing. `--idempotency-key` replays stored terminal response, no re-execute.
- **Mount waits:** fresh `mount` waits settle, returns real path or `mount_failed`. Never premature success.
- **Socket hardening:** `0700` enforced pre-existing dirs. Umask `077` bind, born `0600`. Log every accepted connection, verified or rejected.
- **Version lockstep:** `ControlSocketConfig.schemaVersion` = app trio. `scripts/check-version.sh` enforces. `mac-build.sh` fails missing `skills/adbble/SKILL.md`, no silent skip.
- **Phone storage search (`files.list/find/stat`, read-tier):** Mac bounded BFS over `PhoneFs.list()` (`GET /fs/list`). No new Android verb/opcode/mount. Root sequential first (one wake, fail-fast), deeper concurrency 4 (= `FsServer` pool). Bounds: deadlines, `maxResults`, junk pruning (`Android/data`, `.trash`, …), early exit. Result `truncated`/`errors[]`, no silent partials. `PhoneFs` lock-guarded 5-min listing cache (invalidate write/mkdir/move/delete): repeats free. Metadata-only. Content questions ("photo containing X", "PDF about Y"): skill recipe, batch-share capped shortlist, inspect locally (contact-sheet vision / PDF text rank). No app code/phone OCR. External `fd` over Finder mount: human/agent accelerator only. CLI never spawns/requires.
- **Agent-native hardening (ship follow-up, additive only):** `files.download` single file via `PhoneFs.stream()`, dest `~/Downloads` default, `--force` overwrite, waits completion. Supersedes metadata-only stance above for single known files. Batch/content still Share. Read-tier `doctor` (CLI socket checks + `doctor` probe) closes find→download, bootstrap. No new opcode/Android verb. `share.* --wait` polls `status.transfer` until pill settles (`transfer_failed`/`transfer_timeout`). Errors: code-derived `hint`. Successes: `next[]` predictable follow-up. Schema params: machine-readable `default/min/max/enum`. Piped `--help`: command index, not full schema. Idempotency keys param-bound (`idempotency_conflict`, 10-min TTL, oldest-evicted 128). Socket read deadlines: 600s default, 5s `doctor`/server reads. Wedged app → `app_unreachable`, no hang. `--version`, per-action help, strict `--format`/flag validation, UTC ISO8601 `logs` timestamps. Additive JSON fields/commands except three documented breaks: `logs` local→UTC ISO8601, same-key/different-params → `idempotency_conflict`, piped `--help` full-schema→index (`schema` unchanged). No method removed. No exit code/opcode meaning changed.
