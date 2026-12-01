# AGENTS.md

## What this is
Two apps, one BLE link. Mac app in `mac` (Swift), Android app in `android` (Java). Mac is central, phone is peripheral. Clipboard, images, notifications, ADB over WiFi.

## Incident
GATT link died half-open. CoreBluetooth still said "connected". Mac never retried. App sat dead until manual retry.

## Rules
- No backward compatibility. Ship both sides together. No version shims, no legacy paths.
- Reuse existing logic. No new characteristic, no new UUID, no new service, no new timer where one exists.
- Android stays cheap: no polling loops, no wake locks, no extra threads, no work in the BLE callback.
- Mac owns retry and liveness. Phone answers, nothing more.

## Implemented behavior

### Mac: keepalive
File: `mac/Sources/AdbBle/Core/Ble/BleHandshake.swift`

- Reuses the existing CB04 write characteristic. No new channel.
- Ping opcode `0x06`, write with response, no payload.
- Interval 12s, reply deadline 4s.
- Ack clears the miss count. Two silent pings mean the link is dead, then the existing `invalidateDeadLink` runs.
- Starts on GATT ready, stops on disconnect and on teardown.
- CB01 is not used for the ping. A read there echoes into clipboard sync.

### Mac: pending-op retry
Files: `mac/Sources/AdbBle/Core/Ble/BleHandshake.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+Clipboard.swift`

- A write or push that fails with timeout or disconnect parks the op in one slot.
- On GATT ready the parked op is replayed once through the normal path.
- A second failure drops it and shows the error. No silent queue.

### Mac: recovery timing
Files: `mac/Sources/AdbBle/Core/AppModel/AppModel.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+SmartLink.swift`

- Backoff is 1, 2, 5, 10, 30, 60 seconds in the existing `backoffDelays`.
- After the last step the link stays in sleeping and keeps a slow probe every 60s. There is no wake-only exit.
- Any success resets the step to zero. `scheduleSmartReconnect` and `probeSmartLink` own this flow.

### Mac: App Nap
File: `mac/Sources/AdbBle/Core/AppModel/AppModel+SmartLink.swift`

- A `ProcessInfo` user-initiated activity is held while the link is wanted, so App Nap cannot delay timers.
- The discovery endpoint no longer calls `connectGatt`. Only the `didDiscover` path connects, so there are no duplicate "found phone" logs.

### Android: ping ack
File: `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`

- Explicit `0x06` branch in `handleAdbCommandFromMac`, before the executor.
- Logs the ping at debug level and returns. No work, no thread hop, no state change.

### Android: battery warning
File: `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`

- Reuses the existing ongoing notification and `refreshSilentNotification`.
- Battery saver on and battery at 20% or less adds one warning line. It updates on the existing refresh only. No new receiver, no polling.
- No connection priority call. The GATT server cannot set it, the Mac side owns connection parameters.

### ADB: independent transport
Files: `mac/Sources/AdbBle/Core/Adb/AdbRunner.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+Device.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+OnDemand.swift`, `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`

- BLE and ADB are independent. GATT connect never opens ADB, GATT drop never closes it, and launch starts no adb daemon.
- `Auto ADB` is opt-in and is the only automatic connect. With it off, the header button steps through `Fetch Port`, `Connect`, `Disconnect`.
- `Fetch Port` sends CB04 `0x01`. The phone checks Shizuku, permission, Wi-Fi, and `adb_wifi_enabled`, enables wireless debugging, resolves the live port, and returns IP and port.
- `Disconnect` runs `adb disconnect`, `adb kill-server`, stops the monitor, sends CB04 `0x05`, and sends CB04 `0x03` so the phone turns wireless debugging off.
- On-demand ADB (used by the Android app update) reuses a live transport or opens one, runs the task, then closes it the same way as `Disconnect`. It checks `adb get-state` before reuse.
- A stale daemon route is restarted at most once, and only when adb says `No route to host` while a direct TCP probe to the phone port succeeds.
- Auto connect ignores late phone snapshots for 5 seconds after any close. When a transport disappears, the monitor stops and the daemon is killed.
- Full contract: `spec/adb-integration.md`. Rationale: ADR-003 (BLE, not mDNS), ADR-004 (Mac-owned lifecycle), ADR-005 (Shizuku).

### Versioning
Both apps carry one version: `0.0.50` build `50`. `AndroidManifest.xml`, `mac/Resources/Info.plist`, and `SetupConfig` must match. `scripts/mac-build.sh` fails on any mismatch.

## Verify

- Kill phone app mid-sync. Mac re-detects in about 24s and replays the op.
- Reinstall phone app. Same recovery.
- Screen off plus battery saver. Link survives, ping catches a real drop.
- Phone out of range 5 min. Back on link under a minute after return.
- Mac asleep 1h, wake. Link returns without manual click.
- Auto ADB off, fresh launch: no adb process exists.
- `Fetch Port` to `Connect` to `Disconnect`: transport reaches `device`, then no adb process remains and phone wireless debugging is off.
- APK update with ADB off opens one temporary session and closes it. With ADB on it reuses the live session.
- Quit while connected: no orphan `adb` or `track-devices` process.

## Do not
- Add compat branches for older builds.
- Move BLE work onto the phone's UI thread.
- Add a second keepalive mechanism.
- Change the CB04 opcode layout or the existing characteristic UUIDs.
- Start ADB at launch or on GATT connect.
