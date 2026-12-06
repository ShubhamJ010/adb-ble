# ADR-004: The Mac owns the ADB lifecycle and closes the daemon

## Status
Accepted

## Date
2026-11-30

## Context

Earlier builds treated ADB as part of the Bluetooth link. They connected at launch, kept the daemon and `track-devices` running, and left wireless debugging on after the app stopped using it. Two failures followed:

- A half-open ADB transport stayed in `adb devices` while installs failed with `device offline` or `abb_exec. Error: closed`.
- A long-lived adb daemon kept a dead route cached. `adb connect` returned `No route to host` even though `ping` and a raw TCP connect to the phone succeeded. Restarting the daemon fixed it.

Neither failure was fixed by retrying the connect. One needed a transport check, the other needed a daemon restart that was safe to do only after proving the phone was reachable.

Keeping the daemon alive also costs memory on a menu bar app that may not touch ADB for hours.

## Decision

ADB is an independent transport with a Mac-owned lifecycle.

1. **No ADB work at launch.** No `adb connect`, no `adb track-devices`, no daemon until a connect, an Auto ADB endpoint, or an on-demand task.
2. **Auto ADB is opt-in.** It is the only automatic connect. GATT connect and GATT drop never start or stop ADB.
3. **Manual flow is explicit.** `Fetch Port`, then `Connect`, then `Disconnect`. Fetch does not connect.
4. **On-demand for one task.** The Android app update reuses a live transport, otherwise opens one, runs the task, and closes it.
5. **Close means close.** Disconnect and on-demand close run `adb disconnect`, `adb kill-server`, stop the monitor, and send CB04 `0x03` so the phone turns wireless debugging off.
6. **Validate before reuse.** `adb get-state` must return `device`. An `offline` row is dropped and rebuilt. The cached `isAdbConnected` flag is not trusted.
7. **Restart the daemon only with proof.** On `No route to host`, probe the phone's TCP port for 1.5 seconds. Restart the daemon once only if the port answers. A missing phone never triggers a restart.
8. **Cool down after close.** Ignore auto connect for 5 seconds so a late phone snapshot with the old port cannot reopen the session being shut down.
9. **Clean up on drop and quit.** When an ADB transport disappears, stop the monitor and kill the daemon. On quit, kill the daemon synchronously if the app started tracking.

## Alternatives considered

### Keep the adb daemon and `track-devices` running

- **Pros**: Instant `adb devices` state and no startup cost.
- **Cons**: Holds memory and a cached route indefinitely. The stale route bug above is a direct result.
- **Rejected**: The app is idle most of the time. Starting adb on first use is fast enough.

### Connect ADB whenever GATT connects

- **Pros**: One less tap for the user.
- **Cons**: Repeatedly opens wireless debugging for users who only want clipboard or notifications. Leaves the phone port on when the Mac goes away.
- **Rejected**: ADB access is a separate permission and a separate battery cost.

### Leave the daemon running after disconnect

- **Pros**: The next connect is faster.
- **Cons**: The user asked to stop. An idle daemon still holds the route cache and memory.
- **Rejected**: Disconnect must mean stopped.

### Retry the install instead of validating the transport

- **Pros**: Fewer checks before the task.
- **Cons**: Replays work on a transport that was already dead. Installs are not always safe to repeat, and the error arrives later.
- **Rejected**: Check `get-state` first, reconnect once, then run the task.

### Put the lifecycle on the phone

- **Pros**: The phone knows its own wireless debugging state.
- **Cons**: Splits policy across two apps and lets the phone start ADB the user did not ask for. The Mac already owns retry and liveness.
- **Rejected**: The Mac is central.

## Consequences

- The first ADB use after launch pays the daemon start cost. Later uses reuse a live session.
- `adb kill-server` also stops adb for other clients on the Mac. This is accepted because the app owns the wireless ADB workflow and the user asked for no idle daemon.
- Disconnect while the BLE link is down cannot send CB04 `0x03`, so the phone keeps wireless debugging on. The log says so, and the next link can disable it.
- A transport that drops on its own is detected by `track-devices`, which then kills the daemon. Reconnect starts a new one.
- The manual flow has one extra tap when Auto ADB is off. That is the cost of not starting ADB unprompted.
