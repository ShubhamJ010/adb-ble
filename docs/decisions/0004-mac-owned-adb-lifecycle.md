# ADR-004: The Mac owns the ADB lifecycle and closes the daemon

## Status
Accepted

## Date
2026-11-30

## Context

Earlier builds tied ADB to Bluetooth: connect at launch, constant daemon/`track-devices`, wireless debugging left on. Failures:

- Half-open transport in `adb devices`, installs fail `device offline`, `abb_exec. Error: closed`.
- Long-lived daemon cached dead route. `adb connect` gave `No route to host` despite successful `ping` and raw TCP to phone. Daemon restart fixed it.

Retry fixed neither. One needed transport check, other daemon restart safe only after proving phone reachable. Constant daemon also wastes memory in menu bar app idle for hours.

## Decision

ADB is independent, Mac-owned lifecycle.

1. Launch: no ADB. No `adb connect`, `adb track-devices`, or daemon until connect, Auto ADB endpoint, or on-demand task.
2. Auto ADB opt-in, sole automatic connect. GATT connect/drop never start/stop ADB.
3. Manual: `Fetch Port`, `Connect`, `Disconnect`. Fetch does not connect.
4. On-demand (one task): Android app update reuses live transport, else opens, runs, closes.
5. Close = `adb disconnect` + `adb kill-server` + stop monitor + CB04 `0x03` (phone disables wireless debugging). Applies to disconnect and on-demand close.
6. Validate reuse: `adb get-state` must return `device`. Drop/rebuild `offline`. Never trust cached `isAdbConnected`.
7. Daemon restart only with proof: on `No route to host`, probe phone TCP port 1.5 seconds, restart once only if it answers. Missing phone never restarts.
8. Post-close cooldown: ignore auto connect 5 seconds, so late snapshot with old port cannot reopen shutting-down session.
9. Drop/quit cleanup: transport disappears, stop monitor, kill daemon. Quit kills daemon synchronously if app started tracking.

## Alternatives considered

### Keep the adb daemon and `track-devices` running

Instant `adb devices`, no startup cost. Holds memory/cached route indefinitely, direct cause of stale-route bug. Rejected: app idle most time, first-use startup is fast enough.

### Connect ADB whenever GATT connects

Saves one tap. Repeatedly opens wireless debugging for clipboard/notifications-only users, leaves port on after Mac leaves. Rejected: ADB is separate permission/battery cost.

### Leave the daemon running after disconnect

Faster next connect. User asked stop. Idle daemon still holds route cache/memory. Rejected: disconnect means stopped.

### Retry the install instead of validating the transport

Fewer prechecks. Replays work on dead transport. Installs not always repeat-safe, error arrives later. Rejected: check `get-state`, reconnect once, then task.

### Put the lifecycle on the phone

Phone knows wireless debugging state. Splits policy, phone can start ADB unrequested. Mac owns retry/liveness. Rejected: Mac is central.

## Consequences

- First post-launch ADB use pays daemon start. Later uses reuse live session.
- `adb kill-server` also stops other Mac adb clients. Accepted: app owns wireless ADB workflow, user wants no idle daemon.
- Disconnect with BLE down cannot send CB04 `0x03`. Phone keeps wireless debugging on, log says so, next link can disable.
- Self-dropped transport detected by `track-devices`, which kills daemon. Reconnect starts new.
- Manual flow gains one tap with Auto ADB off. Cost of not starting ADB unprompted.
