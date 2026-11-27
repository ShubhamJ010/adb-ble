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

## Changes

### Mac: keepalive (fixes the outage)
File: `mac/Sources/AdbBle/Core/Ble/BleHandshake.swift`

- Reuse existing CB04 write characteristic. No new channel.
- Ping opcode `0x06`, write with response. Phone already ignores unknown opcodes, so no payload.
- Interval 12s, reply deadline 4s.
- Ack clears miss count. Two silent pings mean the link is dead, then call the existing `invalidateDeadLink`.
- Start on GATT ready, stop on disconnect and on teardown.
- Do not use CB01 for the ping. A read there echoes into clipboard sync.

### Mac: auto retry pending operation
Files: `mac/Sources/AdbBle/Core/Ble/BleHandshake.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+Clipboard.swift`

- Write or push fails with timeout or disconnect, park the op in one slot.
- GATT ready again, replay the parked op once through the normal path.
- Second failure, drop it and show the error. No silent queue.

### Mac: recovery timing
Files: `mac/Sources/AdbBle/Core/AppModel/AppModel.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+SmartLink.swift`

- Backoff becomes 1, 2, 5, 10, 30, 60 seconds. Change the existing `backoffDelays`.
- After the last step, stay in sleeping but keep a slow probe every 60s. Drop the wake-only exit.
- Any success resets the step to zero. Existing `scheduleSmartReconnect` and `probeSmartLink` already own this flow.

### Mac: App Nap
File: `mac/Sources/AdbBle/Core/AppModel/AppModel+SmartLink.swift`

- Hold a `ProcessInfo` user-initiated activity while the link is wanted. App Nap was delaying timers.
- Remove the extra `connectGatt` from the discovery endpoint. Only the `didDiscover` path connects. Kills duplicate "found phone" logs.

### Android: ping ack
File: `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`

- Add explicit `0x06` branch in `handleAdbCommandFromMac`, before the executor.
- Log the ping at debug level and return. No work, no thread hop, no state change.

### Android: battery warning
File: `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`

- Reuse the existing ongoing notification and `refreshSilentNotification`.
- Battery saver on and battery low, add one warning line. Update on the existing refresh only. No new receiver, no polling.
- Do not call connection priority. The GATT server cannot set it, the Mac side owns connection parameters.

## Order
1. Mac keepalive and pending-op retry. Ship.
2. Mac backoff and App Nap.
3. Android ping ack and battery line.

## Test
- Kill phone app mid-sync. Mac re-detects in about 24s and replays the op.
- Reinstall phone app. Same recovery.
- Screen off plus battery saver. Link survives, ping catches a real drop.
- Phone out of range 5 min. Back on link under a minute after return.
- Mac asleep 1h, wake. Link returns without manual click.

## Do not
- Add compat branches for older builds.
- Move BLE work onto the phone's UI thread.
- Add a second keepalive mechanism.
- Change the CB04 opcode layout or the existing characteristic UUIDs.
