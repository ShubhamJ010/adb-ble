# 0019 — Generic event bridge over CB06

- Status: Accepted
- Date: 2026-12-30
- Related: [ADR-009](0009-ai-agentic-local-cli-control.md) (`control.sock`, `adbble` CLI, exit codes, caffeinate), [ARCHITECTURE.md](../ARCHITECTURE.md), [PROTOCOL.md](../PROTOCOL.md)

## Context

Users want phone-to-Mac and Mac-to-phone automation triggers without hard-coding per-feature opcodes or locking into closed-source automation apps (Tasker, MacroDroid, Automate):

- Example 1 (Phone → Mac): arriving home triggers Mac CLI retry logic or `adb.connect`.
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
{ "t": "<domain>.<entity>.<event>", "d": <optional JSON string> }
```

- Typical payloads fit in one ATT MTU; hard ceiling 2048 bytes UTF-8.
- **Config push** reuses existing `CB06` Mac→Phone `0x06` (update-config flags) to carry:
  - `eventEnabled` (bool, default `false`)
  - `eventToken` (random 16 hex byte secret via `SecRandomCopyBytes`, separate from BLE `pairToken` and HTTP `X-Phone-Token`)
  - `eventTargetPkg` (optional Android package name for scoped outbound broadcasts)
- **Event opcodes** use free direction-scoped `CB06` slots:
  - Phone → Mac: `0x10` (`MSG_EVENT_EMIT` / `BleProtocol.eventFrame`, next free after `0x0F` before `0x20` config map).
  - Mac → Phone: `0x1D` (`EventBridge.OP_EVENT_FROM_MAC` / `BleProtocol.eventOpSend`, next free after `0x1C`).
- No offline queue and no Android SQLite event history. Events emitted while BLE is disconnected are dropped immediately.

### 2. Dumb Android Intent bridge with sync ack and latest-wins coalescing

Add `EventBridge.java` + exported `EventBridgeReceiver` (`android/src/main/java/in/sj010/adbble/receiver/`):

- **Inbound (`EVENT_EMIT`)**: action `in.sj010.adbble.EVENT_EMIT`, extras `token` (String), `topic` (String), optional `payload` (JSON String).
  - Callers send explicit package-targeted intents (`setPackage("in.sj010.adbble")`).
  - `onReceive()` reads an in-memory cache of `{eventEnabled, eventToken, eventTargetPkg}` (lazily loaded once from prefs and updated only on `0x06` config push) — zero disk I/O per event.
  - Gate order: `eventEnabled` → constant-time token check (`MessageDigest.isEqual`) → topic regex (`^[a-z0-9][a-z0-9._-]{0,63}$`) → 2048-byte UTF-8 cap → `AdbBleService.getInstance()` live check → per-topic 1s rate limit.
  - **Latest-wins 1-slot coalescing**: rapid bursts within the 1s window overwrite a single per-topic pending slot (bounded to 16 topics) and flush once on the main looper when the window expires — zero extra threads, zero polling, zero wake-locks — so rapid state transitions (`home` → `away`) never lose the final state.
  - **Synchronous ack via `setResultData()`**: when `isOrderedBroadcast()` is true (default for `am broadcast` in Termux/shell), sets `RESULT_OK`/`RESULT_CANCELED` and a compact non-secret JSON ack (`{"ok":true,"connected":true,"coalesced":false}` or `{"ok":false,"error":"disabled|bad_token|invalid_topic|payload_too_large|ble_disconnected"}`). Eliminates the need for a `ContentProvider` for script feedback.
- **Outbound (`EVENT_RECEIVED`)**: action `in.sj010.adbble.EVENT_RECEIVED`, extras `topic` (String), optional `payload` (String).
  - Never includes `eventToken`.
  - If `eventTargetPkg` is set, scopes delivery via `setPackage(eventTargetPkg)` to avoid waking unrelated dynamic receivers.

### 3. Unified Mac event router (`EventStore`) with synthesized CB04/CB07 events

All configuration, routing, TTLs, and programmability live on the Mac in `EventStore` (`mac/Sources/AdbBle/Core/Support/EventStore.swift`) backed by `EventBridgeContract` (`mac/Sources/AdbBleControl/EventBridgeContract.swift`):

- **Synthesized system events (zero extra BLE traffic):** `EventStore` maps edge transitions from existing `CB04`/`GATT` link state and `CB07` telemetry into the same event bus and watch stream (`dir: "sys"`):
  - `ble.connected` / `ble.disconnected` (also cancels and expires active rule TTL timers on disconnect)
  - `phone.fg.changed` (`{pkg, prev}`)
  - `phone.screen.on` / `phone.screen.off`
  - `phone.locked` / `phone.unlocked`
  - `phone.battery` (`{pct, chg}`)
  Foreground-app automations (such as caffeinate while a target app is open) therefore need no MacroDroid polling or extra BLE frames.
- **In-process built-in actions (zero subprocess fork):** rules accept `--action <method>` to dispatch directly into `ControlStore` (`caffeinate.on`, `caffeinate.off`, `adb.connect`, `adb.disconnect`, `mount`, `unmount`), reusing `ADR-009` safety and TTL handling in-process.
- **External argv execution:** rules also accept `--exec <cmd>` invoked via `Process` argv (never shell-interpolated) with `ADBBLE_EVENT_TOPIC`, `ADBBLE_EVENT_PAYLOAD`, and `ADBBLE_EVENT_DIR` env vars.
- **Edge-triggered TTL safety:** rules support `--ttl <sec>` plus `--on-expire-action` / `--on-expire-exec`. Active TTL timers re-arm on repeated match, expire cleanly if a close event is missed, and are cancelled/expired on `ble.disconnected`.
- **Rule persistence:** rules persist in `UserDefaults` (`Keys.eventBridgeRules`) across app relaunches; active TTL timers are runtime-only and cleared on disconnect.
- **Explicit subscriptions only:** no wildcard `*` rule is installed by default.

### 4. Agent-native CLI contract (`adbble event`)

Inherits `ADR-009` stdout/stderr/exit-code rules (`0` ok, `1` command error, `2` disabled/unreachable, `3` BLE disconnected):

- **Discovery (read):** `adbble event --help`, `adbble event schema`, `adbble event ls`, `adbble event watch [glob] [--since SEQ]`, `adbble event config get` (token redacted).
- **Mutate (`--dry-run`):** `adbble event emit <topic> [--json JSON]`, `adbble event test`, `adbble event sub <glob> [--action METHOD | --exec CMD] [--ttl SEC] [--on-expire-action METHOD] [--id ID]`, `adbble event unsub <id>`, `adbble event config set [--enabled true|false] [--target-pkg PKG]`.
- **Sensitive:** `adbble event token [--rotate --yes]` (`--yes` required when rotating), `adbble event snippet [--topic T] [--payload JSON]` (explicit reveal of pre-filled `am broadcast` command).
- **Single source of truth:** `EventBridgeContract` defines intent actions, extras, topic regex, byte cap, rate limit, `builtinActions`, `systemTopics`, and `amBroadcastSnippet`.

### 5. Security boundaries

- Disabled by default (`eventEnabled = false`).
- Separate revocable `eventToken` pushed over the authenticated BLE link; rotating it never affects pairing or HTTP transfers.
- `eventToken` is redacted from `event.config.get`, `event.ls`, `event.watch`, and logs; revealed only by explicit `adbble event token` or `event.snippet`.
- Outbound `EVENT_RECEIVED` and `setResultData()` acks never carry `eventToken`.
- Only explicitly subscribed Mac rules run on incoming topics; payloads remain untrusted data passed via env vars.

## Alternatives considered

- **Tasker/MacroDroid Plugin API (`taskerpluginlibrary`)**: Rejected. Adds a closed-source third-party dependency, config Activities, and maintenance. Standard Intents work everywhere including Termux and FOSS apps.
- **Read-only `ContentProvider` in v1**: Deferred. Ordered-broadcast `setResultData()` provides synchronous script ack without cursor boilerplate or a new exported provider surface.
- **Ping-looping over BLE for app-open detection**: Rejected. `CB07` already reports `fg`, `prev`, `scr`, `lck`, `bat`, and `chg`; synthesizing edge events on Mac uses zero extra BLE bytes.
- **Spawning a shell/subprocess for every rule**: Rejected as the only path. Built-in `--action` dispatches into `ControlServer` in-process with zero fork overhead.
- **Blindly dropping rate-limited bursts**: Rejected. A 1-slot latest-wins coalesce guarantees the final state arrives within 1s without adding threads or polling.
- **Android-side rules engine, Settings UI, or event history DB**: Rejected. Violates the cheap-Android and headless-app design.

## Consequences

- Zero Android UI, zero new BLE UUIDs/services/characteristics, zero new Android threads/wake-locks, zero third-party SDK dependencies.
- Both external Intent triggers (`EVENT_EMIT` / `EVENT_RECEIVED`) and existing `CB04`/`CB07` transitions share one Mac router, one rule format, and one `adbble event watch` stream.
- Any app that obtains `eventToken` while the bridge is enabled can trigger subscribed Mac rules; mitigation relies on off-by-default gating, constant-time token checks, 1s coalescing rate limit, argv-only execution, explicit `sub` rules, and `token --rotate --yes`.
