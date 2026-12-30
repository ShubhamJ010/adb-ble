# 0019 — Generic event bridge over CB06

- Status: Proposed
- Date: 2026-12-30
- Related: [ADR-009](0009-ai-agentic-local-cli-control.md) (`control.sock`, `adbble` CLI, exit codes, caffeinate), [ARCHITECTURE.md](../ARCHITECTURE.md), [PROTOCOL.md](../PROTOCOL.md)

## Context

Users want phone-to-Mac and Mac-to-phone automation triggers without hard-coding per-feature opcodes or locking into closed-source automation apps (Tasker, MacroDroid, Automate):

- Example 1 (Phone → Mac): arriving home triggers Mac CLI retry logic.
- Example 2 (Mac → Phone): Bluetooth earbuds disconnect on Mac triggers phone automation to reconnect them.
- Example 3 (Phone → Mac, stateful): opening a specific app on Android keeps the Mac caffeinated while active, releasing automatically if the close event is missed or BLE drops.

Constraints from this repository:

- `android/src/main/AndroidManifest.xml` (`in.sj010.adbble`, `minSdk=26`, `targetSdk=34`) has zero launcher/settings UI. All user controls belong on the Mac.
- Android must stay cheap: no polling, no wake-locks, no extra threads, no BLE-callback work, and no rules engine on device.
- No new BLE service, characteristic, or UUID; `CB04` layout is fixed.
- Mac owns retry, liveness, rules, TTLs, and programmability (including AI agents via `adbble`).
- `ADR-009` already defines `control.sock`, `adbble` exit codes (`0` ok, `1` command error, `2` disabled/unreachable, `3` BLE disconnected), JSON non-TTY stdout, `--dry-run`, `schema`, and `hint`/`next[]`.

## Decision

### 1. Generic topic event bus over existing `CB06`

Reuse `CB06` (CBOR-encoded, `[0x80][seq][idx][total]` chunking, subscribed even when notification forwarding is off) with a single flat envelope:

```text
{ "t": "<domain>.<entity>.<event>", "d": <optional JSON string or map> }
```

- Typical payloads should fit in one ATT MTU; hard ceiling 2 KiB default (4 KiB max before rejecting).
- **Config push** reuses existing `CB06` Mac→Phone `0x06` (update-config flags) to carry:
  - `eventEnabled` (bool, default `false`)
  - `eventToken` (random 16–32 hex byte secret, separate from BLE `pairToken` and HTTP `X-Phone-Token`)
  - `eventTargetPkg` (optional Android package name for scoped outbound broadcasts)
- **Event opcodes** use free `CB06` slots (`0x1C` is last used Mac→Phone; `0x0F` is last used Phone→Mac before `0x20` config map). Final choice (`0x1D` both directions vs `0x10` up / `0x1D` down) is listed under Open questions below.
- No offline queue and no Android SQLite event history. Events sent while BLE is disconnected are dropped.

### 2. Dumb Android Intent bridge (zero new UI)

Add one exported `BroadcastReceiver` (proposed: `.receiver.EventBridgeReceiver`; existing receivers are `BootReceiver`, `RestartReceiver`, `SaveImageReceiver`, `MacShareCopyReceiver`):

- **Inbound (`EVENT_EMIT`)**: action `in.sj010.adbble.EVENT_EMIT`, extras `token` (String), `topic` (String), optional `payload` (JSON String).
  - Because Android 8+ blocks implicit manifest broadcasts, callers send explicit package-targeted intents (`setPackage("in.sj010.adbble")`).
  - `onReceive()` reads an in-memory cache of `{eventEnabled, eventToken, eventTargetPkg}` (updated only on `0x06` config push and persisted to prefs) — zero disk I/O per event.
  - Gate order: `eventEnabled` → constant-time token check (`MessageDigest.isEqual`) → topic/size validation → per-topic hard rate limit (proposed: 1/s per topic) → send on `CB06`. Silent drop on failure or disconnect.
- **Outbound (`EVENT_RECEIVED`)**: action `in.sj010.adbble.EVENT_RECEIVED`, extras `topic` (String), optional `payload` (String).
  - Calls `sendBroadcast()`. Never includes `eventToken`.
  - If `eventTargetPkg` is set, scopes delivery via `setPackage(eventTargetPkg)` to avoid waking unrelated dynamic receivers.
- Works identically with FOSS tools (Termux `am broadcast`, Easer, Home Assistant Companion) and closed-source apps (Tasker, MacroDroid, Automate) with zero third-party SDKs.

### 3. Mac control plane & agent-native CLI (`adbble event`)

All configuration, routing, TTLs, and programmability live on the Mac via Settings UI and `adbble event` over `ADR-009` `control.sock`:

- **Settings UI (Mac)**: enable toggle, token (copy / rotate), optional target package, copyable `am broadcast` snippet, 1-click test button, and a 1-line `Last in` / `Last out` status indicator.
- **CLI contract** (inherits `ADR-009` stdout/stderr/exit-code rules):
  - `stdout` is JSON when non-TTY (`--format json|table` override); `stderr` carries human errors/hints.
  - Reuses `ADR-009` exit codes (`0` ok, `1` command error, `2` disabled/unreachable, `3` BLE disconnected) with machine-readable error codes (`event_disabled`, `bad_token`, `invalid_payload`, `rate_limited`) and `hint`.
  - **Discovery (read):** `adbble event --help` (index only, not full dump), `adbble event schema` (canonical `action_in`, `action_out`, `extras`, `max_bytes`, `rate_limit`, `schema_version`), `adbble event ls`, `adbble event watch [glob]`, `adbble event config get` (token redacted).
  - **Mutate (`--dry-run`):** `adbble event emit <topic> [--json <obj>]`, `adbble event sub <glob> --exec <cmd> [--ttl <s> --on-expire <cmd>]`, `adbble event unsub <id>`, `adbble event config set [--enabled bool] [--target-pkg pkg]`, `adbble event test`.
  - **Sensitive:** `adbble event token [--rotate --yes]` (`--yes` required when non-TTY because rotation invalidates existing callers), `adbble event snippet [--shell|--json]` (explicit reveal of pre-filled `am broadcast` command).
- **Rule execution safety:** invoke `exec` via argv only; pass `ADBBLE_EVENT_TOPIC` and `ADBBLE_EVENT_PAYLOAD` as environment variables. Never shell-interpolate untrusted payloads.
- **Stateful safety:** rules support `--ttl` and `--on-expire` and clear active timers on BLE disconnect so missed close events cannot leave the Mac stuck awake.
- **Single source of truth:** Android intent constants, Mac validation, `--help`, `snippet`, and `schema` JSON derive from one shared contract with `schema_version`.
- **Boundary validation:** validate topic format, JSON shape, byte cap, and `targetPkg` once at CLI entry and once in Android `onReceive()`.

### 4. Security boundaries

- Disabled by default (`eventEnabled = false`).
- Separate revocable `eventToken` pushed over the already-authenticated BLE link; rotating it never affects pairing or HTTP transfers.
- Redact `eventToken` from default CLI output (`config get`, `ls`, `watch`) and logs; reveal only via explicit `adbble event token` or `snippet`.
- Outbound `EVENT_RECEIVED` never carries `eventToken`.
- Only explicitly subscribed Mac rules run on incoming topics; event payloads remain untrusted data.

## Alternatives considered

- **Tasker/MacroDroid Plugin API (`taskerpluginlibrary`)**: Rejected. Adds a closed-source third-party dependency, config Activities, and maintenance for UX that only benefits two apps. Standard Intents work everywhere including Termux and FOSS apps; a thin plugin wrapper could sit on top later if ever demanded.
- **Read-only `ContentProvider` in v1**: Deferred. Pull endpoints (`/state`, `/mac`, `/clipboard/*`, `/events/last`, etc.) add cursor boilerplate and auth surface that push-only triggers do not need. If Termux or scripts later need sync pull, expose a single `/state` JSON row or `call()` method behind the same opt-in toggle and token.
- **Android-side rules engine or event history DB**: Rejected. Violates the cheap-Android rule, duplicates Termux/automation apps, and hides state from Mac-side agents.
- **Per-feature `CB06` opcodes or new BLE characteristic/UUID**: Rejected. Violates the repo invariant against adding UUIDs/opcodes when existing `CB06` chunked CBOR carries generic topics cleanly.
- **Localhost HTTP server on Android (`127.0.0.1`)**: Rejected for v1. Intents need no listening port, no extra HTTP route auth surface, and work directly with `am broadcast` and automation apps.
- **AIDL / bound `Service`**: Rejected. Overkill; automation apps and shell scripts cannot bind custom AIDL.
- **Android Settings UI**: Rejected. The Android app is intentionally headless; Mac Settings + CLI already own configuration.

## Open questions before implementation

1. **Opcode slot**: reuse `0x1D` in both directions (no collision) vs `0x10` (Phone→Mac) + `0x1D` (Mac→Phone)?
2. **Limits**: confirm default 2 KiB payload cap (4 KiB max) and 1/s per-topic inbound rate limit on Android.
3. **Built-in phone triggers**: v1 strictly relays external `EVENT_EMIT` + Mac `emit`, or also emits `EVENT_RECEIVED` for `mac.connected` / `mac.disconnected`?
4. **Rule persistence**: persist `sub` rules in Mac config JSON across relaunches while clearing active TTL timers on BLE disconnect?
5. **Topic allowlist**: require explicit `sub` rules only (no default `*` wildcard subscription)?

## Consequences

- Zero Android UI, zero new BLE UUIDs/services/characteristics, zero new Android threads/timers/wake-locks, zero third-party SDK dependencies.
- One generic pipe supports current and future automation workflows from both closed-source apps and AI-scripted FOSS tools (Termux).
- Mac agents can discover, preview (`--dry-run`), subscribe, watch, and test events using the same `ADR-009` CLI conventions already used for ADB, storage, and files.
- Any app that obtains `eventToken` while the bridge is enabled can trigger subscribed Mac commands; mitigation relies on off-by-default gating, constant-time token checks, rate limiting, argv-only execution, explicit `sub` rules, and `token --rotate`.
- Documentation-only decision for now; no code, manifest, `PROTOCOL.md` opcode table, or `CHANGELOG.md` changes ship with this ADR.
