# ADR-009: AI Agentic Local CLI Control over Unix Domain Socket

## Status
Accepted

## Date
2026-12-11

## Context
`AdbBle` already exposes `adbble://` URLs and `DistributedNotificationCenter` hooks in `AdbBleApp.swift`, but both are fire-and-forget and unauthenticated:
- AI coding agents and terminal workflows cannot read return values (such as the fetched wireless ADB `ip:port` serial), structured errors (`ble_disconnected`, `wifi_ip_missing`), or recent logs.
- Expanding `adbble://` to cover ADB lifecycle or file operations would let any webpage or unprivileged process trigger local device actions.
- Always-on MCP schemas consume context tokens on every turn even when no phone task is active.

## Decision

### 1. Local Unix Domain Socket (`ControlServer`)
- `AdbBle.app` hosts a POSIX `AF_UNIX` stream server at `~/Library/Application Support/AdbBle/control.sock` inside a `0700` directory with `0600` socket permissions.
- Every accepted connection is verified at the kernel boundary with `getpeereid()` (must match `getuid()`) and logged with caller process identity via `LOCAL_PEERPID` + `proc_pidpath`.
- The server only starts when the user explicitly opts in via **Settings -> AI Agentic -> Local Agent Control** (`aiAgentControlEnabled`, default `false`), and unlinks `control.sock` on disable or app termination.

### 2. Agent-Native CLI (`adbble`) + Shared `AdbBleControl` Contract
- A shared SwiftPM target `AdbBleControl` defines `ControlRequest`, `ControlResponse`, `ControlSocketConfig`, and `ControlCommandSchema` so the app and CLI share one source of truth.
- `adbble` (`AdbBleCLI`) is bundled at `AdbBle.app/Contents/Helpers/adbble`, auto-detects non-TTY `stdout` to emit JSON by default (`--json` / `--format text` override), supports `--dry-run` on mutating commands, and uses deterministic exit codes (`0` ok, `1` command error, `2` disabled/unreachable app, `3` BLE disconnected).
- Operations are idempotent (`adb connect` returns the active `serial` if already connected; `mount` returns the active mount path if already mounted) and strictly typed — `AdbBle` never exposes arbitrary shell execution.

### 3. Minimal Agent-Dependent Settings UI + Global Skill Flow
- **Settings -> AI Agentic** sits at the top of Settings as a visually distinct, minimal card with one user toggle (**Local Agent Control**) and one **Copy Agent Prompt** button.
- The copied prompt uses ultra-compressed Caveman phrasing to instruct the user's agent how to link `~/.local/bin/adbble` (without `sudo`), verify `control.sock` is `0600`, install the bundled `SKILL.md` into `~/.agents/skills/adbble/SKILL.md`, and symlink it into any existing agent skill directories.

## Alternatives considered

### Localhost HTTP Server + Bearer Token
- **Pros:** Easy to `curl`.
- **Cons:** Port conflicts, firewall/DNS-rebinding surface, and token lifecycle management.
- **Rejected:** Unix socket `0600` + `getpeereid` provides stronger OS-enforced isolation with zero token management.

### Direct MCP Server
- **Pros:** Native tool discovery in GUI MCP clients.
- **Cons:** Injects tool schemas into every prompt turn; harder to compose in shell pipelines (`adbble adb connect` -> `adb -s <serial>`).
- **Rejected as primary:** A thin MCP wrapper can still invoke `adbble` later if needed.

### Extending `adbble://` URL Scheme
- **Pros:** Minimal code.
- **Cons:** No return values/errors; any local app or browser link can invoke it.
- **Rejected.**

## Consequences
- AI agents can reliably wake wireless ADB, obtain the `ip:port` serial, mount storage, transfer files, and inspect logs in one composable shell interface with zero idle context cost.
- `scripts/mac-build.sh` now builds and signs both `AdbBle` and `adbble`, and bundles `skills/adbble/SKILL.md` into `Contents/Resources/SKILL.md`.
- Security boundary remains user-owned: CLI control is opt-in and restricted to the local user's UID.

## Revision (2026-12-11, ship hardening)

- **Caffeinate** (`caffeinate.on/off`, `AppModel+Caffeinate.swift`): IOPM display-awake assertion while the BLE link is up (default 600 s, max 1800 s, clamped), released on TTL expiry, BLE drop, Mac/display sleep, screen lock, session resign, quit, or control disable. Exists so long agent tasks (APK installs, transfers) do not stall on display sleep; the phone side is untouched.
- **`schema` + `prompt` are CLI-local surfaces** served offline from the shared `AdbBleControl` contract (plus a server-side `schema` method in the typed schema); the Settings header status pill (`0600`/`Off`) is display-only next to the one toggle + Copy prompt button.
- **Exit codes narrowed:** `3` means BLE disconnected only; `wifi_ip_missing` and other command failures are `1`. Errors carry `retryable` (transient link/app errors retry, validation/confirmation errors do not).
- **Safety + replay:** destructive methods (`adb.disconnect`, `unmount`) require `--yes` (`confirm` enforced server-side, `confirmation_required` otherwise); `--dry-run` validates on the server (schema params, BLE state, path existence) without executing; `--idempotency-key` replays the stored terminal response for retried mutating calls instead of re-executing.
- **Mount waits:** fresh `mount` waits for the async mount to settle and returns the real path or `mount_failed`, never a premature success.
- **Socket hardening:** the `0700` directory mode is enforced on pre-existing dirs, the socket binds under umask `077` so it is born `0600`, and every accepted connection (verified or rejected) is logged.
- **Version lockstep:** `ControlSocketConfig.schemaVersion` must match the app version trio; `scripts/check-version.sh` enforces it. `mac-build.sh` fails if `skills/adbble/SKILL.md` is missing instead of silently skipping the bundle.
- **Phone storage search (`files.list/find/stat`, read-tier):** Mac-side bounded BFS over the existing `PhoneFs.list()` (`GET /fs/list`) — no new Android verb, opcode, or mount requirement. Root lists sequentially first (one wake, fail-fast), deeper levels fan out at concurrency 4 (= the phone `FsServer` pool); deadlines, `maxResults`, junk-tree pruning (`Android/data`, `.trash`, …), and early exit bound network/battery cost, with `truncated`/`errors[]` in the result instead of silent partial answers. A lock-guarded 5-min listing cache in `PhoneFs` (invalidated on write/mkdir/move/delete) makes repeated agent searches free; results are metadata-only, so delivery of a found file stays the existing Share flow (ADR-008) rather than a new pull command. Content-based questions ("photo containing X", "PDF about Y") are a skill-level recipe — batch-share a capped shortlist, inspect locally (contact-sheet vision / PDF text rank) — not app code or phone-side OCR. Optional external `fd` over the Finder mount remains a human/agent accelerator only; the CLI never spawns or requires it.
