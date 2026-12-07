# AGENTS.md

## What this is
2 apps, 1 BLE link. Mac (`mac`, Swift) = central; Android (`android`, Java) = peripheral. Clipboard, images, notifs, ADB over Wi-Fi.

## Incident
Half-open GATT link died. CoreBluetooth reported "connected". Mac never retried -> app stuck dead until manual retry.

## Rules
- No backward compat. Ship both sides together. No version shims or legacy paths.
- Reuse existing logic. No new characteristic, UUID, service, or timer where one exists.
- Android stays cheap: no polling loops, wake locks, extra threads, or work in BLE callback.
- Mac owns retry + liveness. Phone only answers.

## Implemented behavior

### Mac: keepalive
File: `mac/Sources/AdbBle/Core/Ble/BleHandshake.swift`
- Reuse CB04 write char. No new channel.
- Ping `0x06`, write with response, no payload. 12s interval, 4s deadline.
- Ack clears miss count. 2 silent pings -> `invalidateDeadLink`.
- Start on GATT ready; stop on disconnect + teardown. Never ping CB01 (triggers clipboard sync).

### Mac: pending-op retry
Files: `mac/Sources/AdbBle/Core/Ble/BleHandshake.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+Clipboard.swift`
- Failed write/push (timeout or disconnect) parks 1 op in single slot.
- On GATT ready -> replay once via normal path. 2nd fail drops + shows error. No silent queue.

### Mac: recovery timing
Files: `mac/Sources/AdbBle/Core/AppModel/AppModel.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+SmartLink.swift`
- `backoffDelays` = `[1, 2, 5, 10, 30, 60]s`.
- After last step -> stay in sleeping + 60s slow probe (no wake-only exit).
- Any success resets step = 0. Owned by `scheduleSmartReconnect` + `probeSmartLink`.

### Mac: App Nap
File: `mac/Sources/AdbBle/Core/AppModel/AppModel+SmartLink.swift`
- Hold `ProcessInfo` user-initiated activity while link wanted (prevents timer throttle).
- Discovery endpoint skips `connectGatt`; only `didDiscover` connects (no duplicate "found phone" logs).

### Android: ping ack
Files: `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`, `android/src/main/java/in/sj010/adbble/ble/BleClipboardServer.java`
- Explicit `0x06` branch in `handleAdbCommandFromMac` before executor: debug log + return. No work, no thread hop, no state change.
- Exception (`BleClipboardServer.java`): 60s silence guard (`staleLinkWatchdog`) drops client only if Mac dies without disconnecting so `0xADB0` advertising resumes.

### Android: battery warning
File: `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`
- Reuse ongoing notif + `refreshSilentNotification`.
- Battery saver on + battery <=20% -> append 1 warning line on existing refresh only (no new receiver/polling).
- No connection priority call (Mac owns connection params).

### ADB: independent transport
Files: `mac/Sources/AdbBle/Core/Adb/AdbRunner.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+Device.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+OnDemand.swift`, `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`
- BLE + ADB independent: GATT connect/drop never opens/closes ADB; launch starts no `adb` daemon.
- `Auto ADB` opt-in = only auto-connect. When off, header cycles `Fetch Port` -> `Connect` -> `Disconnect`.
- `Fetch Port` sends CB04 `0x01`: phone checks Shizuku, perm, Wi-Fi, `adb_wifi_enabled` -> enables wireless ADB -> returns IP + live port.
- `Disconnect`: `adb disconnect`, `adb kill-server`, stop monitor, send CB04 `0x05` + `0x03` (wireless ADB off).
- On-demand ADB (Android APK update): checks `adb get-state`, reuses live transport or opens temp one, runs task, closes same as `Disconnect`.
- Stale daemon route restarts <=1x, only when `No route to host` + direct TCP probe to phone port succeeds.
- Auto-connect ignores snapshots 5s after close. Transport drop -> stop monitor + kill daemon.
- Contract: `spec/adb-integration.md`. Rationale: ADR-003 (BLE > mDNS), ADR-004 (Mac-owned lifecycle), ADR-005 (Shizuku).

### Storage mount: `/sdcard` in Finder
Files: `mac/Sources/AdbBle/Core/Storage/{PhoneFs,WebDavServer,StorageMount}.swift`, `mac/Sources/AdbBle/Core/AppModel/AppModel+Storage.swift`, `android/src/main/java/in/sj010/adbble/transfer/FsServer.java`, `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`
- CB04 `0x08` start / `0x09` stop, reply `[0x08][port 2B][IPv4 4B][token UTF-8]`. Existing opcodes untouched.
- Phone: plain verbs only (`/fs/list`, `/fs/stat`, `/fs/raw` + Range, `/fs/mkdir`, `/fs/move`) plus `/dev/info` (capacity, model, OS, RAM), sandboxed to `/sdcard`, single `Handler` idle stop at 5 min, stopped on disconnect. No wake lock.
- Mac: owns every WebDAV verb, keep-alive, LOCK token and the `NetFSMountURLSync` mount (`guest:` creds in URL + `UIOption: NoUI`).
- WebDAVFS shape: `PUT` with `Content-Length: 0` -> `LOCK` -> body `PUT` on the same socket, unframed for large files. Connections must stay open and live uploads must be retained, or the body stalls at ~64 KB.
- Unmounts on quit and on Mac sleep.
- A PUT body streams to a temp file through `write(2)` on the file descriptor. `FileHandle.write(contentsOf:)` keeps the backing store of every slice it is handed, which made a 128 MB upload cost +128 MB RSS; the socket buffer is the only copy held (256 KB cap).
- UI is the Device tab card (`App/Components/DeviceStorageCard.swift`), not a settings row: liquid-glass mount/reveal/refresh buttons, capacity ring, and WebDAV peak/RAM/root-count pills. Finder names the volume after the loopback host, so `/Volumes/127.0.0.1` stays out of the card.
- Wi-Fi pill: best WebDAV throughput seen on the link (`WebDavServer.transferRate`: ≥512 KB and ≥50 ms, per direction, timed around `fs.stream`/`fs.write` so loopback receive never counts), kept as a max in `UserDefaults` keyed by LAN IP + model. Refresh never re-prices it, and the phone sends no counters; nothing polls.

### Versioning
Both apps: `0.0.56` build `56`. `AndroidManifest.xml`, `mac/Resources/Info.plist`, `SetupConfig` must match (`scripts/mac-build.sh` fails on mismatch).

## Verify
- Kill phone app mid-sync -> Mac re-detects ~24s, replays parked op.
- Reinstall phone app -> same recovery.
- Screen off + battery saver -> link holds; ping catches real drop.
- Phone out of range 5m -> reconnects <1m on return.
- Mac sleep 1h + wake -> link returns without click.
- Auto ADB off, fresh launch -> no `adb` process.
- `Fetch Port` -> `Connect` -> `Disconnect` -> reaches `device`, then 0 `adb` process + phone wireless ADB off.
- APK update: ADB off -> 1 temp session + close; ADB on -> reuses live session.
- Quit while connected -> no orphan `adb` or `track-devices`.
- `Mount Phone Storage` -> Finder lists real `/sdcard`; 128 MiB `dd` writes at ~10 MB/s and reads back md5-identical; quit -> no mount, phone port closed.

## Do not
- Add compat branches for older builds.
- Move BLE work onto phone UI thread.
- Add second keepalive mechanism (beyond 60s crashed-Mac guard in `BleClipboardServer.java`).
- Change CB04 opcode layout or characteristic UUIDs.
- Start ADB at launch or on GATT connect.
- Mount a WebDAV/NetFS volume in a scratch test without `trap`-based cleanup. A `swift -e` probe that crashed on a fatal error left a dead `/Volumes/TestIcon` (webdav -> 127.0.0.1:55223, no listener); every `getattrlist` on it blocked in the kernel and froze Finder plus another app's main thread. `umount -f` blocks too — kill the `webdavfs_agent` holding the dead origin. Run `scripts/mount-doctor.sh --fix` after any mount experiment.
- Run `NetFSMountURLSync` or unbounded `umount`/`waitUntilExit` on the main thread, remove `StorageMountDoctor` launch sweep, or leave unguarded crashes/leaked listeners in storage mount/unmount paths — dead mounts freeze Finder system-wide.
