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

### Agent storage search: `adbble files.*`
Files: `mac/Sources/AdbBle/Core/Storage/PhoneFs.swift` (walk + `FsListingCache`), `mac/Sources/AdbBle/Core/AppModel/AppModel+Control{,Files}.swift`, `mac/Sources/AdbBleControl/ControlProtocol.swift`, `mac/Sources/AdbBleCLI/AdbBleCLI.swift`
- Read-tier `files.list/find/stat` (ADR-009): Mac-side bounded BFS over existing `PhoneFs.list()`; no new Android verb/opcode, no mount required (shared client reuses mounted `phoneFs`, else share client).
- Root lists sequentially first (one wake, fail-fast); deeper levels fan out at concurrency 4 (= phone `FsServer` pool). Caps: depth 4 (max 12), results 50 (max 1000), timeout 15s (max 60); junk trees pruned (`Android/data|obb`, `.trash`, `.cache`). Subdir failures land in `errors[]` + `truncated`, never read as empty.
- 5-min lock-guarded listing cache in `PhoneFs`; invalidated on write/mkdir/move/delete (parent + path). Errors never cached.
- Search stays metadata-only; known files/dirs download via mutating `files.download` (existing `PhoneFs.stream()` -> `write(2)` to dest, default `~/Downloads`, `--force` overwrites, per-path `errors[]` + `partial_failure` on mixed results, partial dest deleted on failure); `--waiting` pulls the Share Sheet slot batch. Local files upload via `files.upload` (dest folder param, default `/Download`, single-item `--force` overwrite precheck, `--wait` settle) through the same pill engine as drag-drop. Content questions are a `SKILL.md` recipe (capped batch share → local inspection), never phone-side OCR/scan. `fd` over the mount is an external accelerator only; app code never spawns or requires it.
- Agent-native contract (ADR-009 hardening): `doctor` (CLI-local socket checks + `doctor` probe method, exit 0 iff ready), `--version`, per-action help, piped `--help` = command index (full schema via `schema`), machine-readable param constraints in schema, error `hint` + success `next[]`, `--wait` on `files.upload` / `files.download --waiting` waits server-side for the started transfer's identity to settle (`status.transfer` snapshot of `TransferState` for polling; `transfer_failed`/`transfer_timeout`/`transfer_busy` on settle failure), idempotency keys bound to params (10-min TTL), CLI socket read deadlines (600s / 5s doctor+server), UTC ISO8601 `logs` lines. Additive only — no method/field/exit-code meaning changed.

### Share: files both ways
Files: `android/src/main/java/in/sj010/adbble/transfer/{ShareStore,ShareRoutes}.java`, `android/src/main/java/in/sj010/adbble/clipboard/ClipboardSyncActivity.java`, `android/src/main/java/in/sj010/adbble/service/AdbPortService.java`, `android/src/main/java/in/sj010/adbble/ble/BleClipboardServer.java`, `mac/Sources/AdbBle/Core/AppModel/{AppModel+Share,TransferState}.swift`, `mac/Sources/AdbBle/Core/Storage/PhoneFs.swift`, `mac/Sources/AdbBle/Core/Ble/BleHandshake.swift`, `mac/Sources/AdbBle/App/Notify/{TransferPillView,TransferPillPanel}.swift`, `mac/Sources/AdbBle/App/AdbBleApp.swift`, `mac/ShareExtension/*`
- ADR-008. One `ShareStore` slot on the phone; a new batch replaces and deletes the old one. Metadata in RAM, bytes on disk (`/sdcard` path is zero-copy, else app cache).
- Phone -> Mac: CB04 `0x0A` carries only `[0x0A][count]`; the manifest is `GET /share` JSON (`batch` folder name + `live` flag) and bytes are `GET /share/<id>` on the existing `FsServer` port/token. A downloaded item is deleted on the phone.
- Mac -> phone: wake `FsServer` (CB04 `0x08`), then `mkdir /Download` + `PUT /fs/raw`. Folders recurse. No offline queue: one error, retry from the pill.
- Multi-item batches land in one `<adjective>_<noun>_<timestamp>` folder on either side (e.g. `calm_heron_20261208_143005`; lowercase snake_case, `yyyyMMdd_HHmmss`, no other punctuation); single files and single folders keep their own names. The phone shares the same batch name in the manifest. Both generators keep the same word lists (`batchFolderName` / `ShareStore.defaultBatchName`).
- Image exception: one `image/*` <= 12 MB still uses `pushManualImage` -> clipboard. Batches and larger files use the transfer flow.
- Mac UX is the floating transfer pill (`TransferPillView`), same glass capsule as the call pill: long pill with progress and a red Cancel while bytes move; a received transfer ends as a result capsule with a green tick, `Saved to Downloads` and a Finder-icon button (`revealTransferInFinder` -> `TransferState.savedURL`), while a sent one ends as a small chip of the item's own SF Symbol plus a green tick (nothing local to reveal, so no Finder button); red-tinted capsule with Retry + Dismiss on failure. No tick/cross badges on the file tile. A batch shared while the Mac was off opens as accept/reject, otherwise live shares auto-accept. Both pills place themselves through `MenuBarPillPlacement`, so the call and transfer capsules are centred on the status item with the same gap and clamping in every phase. While a Finder drag hovers the menu bar icon, the same capsule shows the held item as a `Release to send` drop hint (`TransferDropHint`) and morphs into the live transfer on drop. Drag onto the menu bar icon (`StatusDropView`) or use Finder's Share extension (`AdbBleShare.appex`, sandboxed, paths in `adbble://share?paths=<base64 JSON>`); the popover stays closed. macOS always shows a share extension's sheet, so the extension's sheet is the hand-off itself: item symbol, name, size/kind and a status line (`Sending to Android…` → `Handed to AdbBle`, or a red `Couldn't open AdbBle`), closing as soon as the app owns the transfer. The pill stays the only progress UI.
- Android notification: the ongoing service card shows live `Sending · N%` progress with a Cancel action while the Mac pulls, instead of only "Waiting for Mac"; a multi-item batch names its folder. The same card shows `Receiving · N%` (state in the title, since SystemUI hides the text line behind a progress bar) with its own Cancel while the Mac pushes: `FsServer` counts `PUT /fs/raw` bytes (>=256 KB, 250 ms throttle) and `cancelIncoming()` aborts the body, so the Mac's pill turns into Retry.
- Android received banner: `PUT /fs/raw` with `X-AdbBle-Share: 1` (set only by `PhoneFs.write(share: true)`) counts as a share, so a Finder mount copy never banners. After a 1.2 s quiet gap (one PUT per file), `HandoverNotifications.postReceived` posts `note.txt` / `2 files received` with `Saved to <folder>` and an Open action that targets DocumentsUI (no FileProvider, no new channel).
- Share extension is a real `.appex` built by `scripts/mac-build.sh` (SwiftPM cannot produce one) and signed with sandbox entitlements; PlugInKit rejects it otherwise.
- `adbble://share?paths=<base64 JSON>` is the extension hand-off; `adbble://download-shares` accepts and downloads every waiting share (same automation style as `pull`/`push`/`mount`).

### Versioning
Both apps: `0.0.59` build `59`. `AndroidManifest.xml`, `mac/Resources/Info.plist`, `SetupConfig` must match (`scripts/mac-build.sh` fails on mismatch).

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
- Drag a file/folder onto the menu bar icon -> transfer pill shows progress -> lands in `/sdcard/Download`, md5-identical; Cancel stops it.
- Share from the phone Share Sheet while the Mac is live -> pill auto-accepts and shows progress -> compact tick -> file in `~/Downloads`, md5-identical, phone slot empty.
- Share while the Mac is off, then open the Mac -> pill asks accept/reject; Reject empties the phone slot.
- Share two or more items -> both sides name one `<adjective>_<noun>_<timestamp>` folder; no loose generated names.
- Finder Share menu on a file and on a folder -> `Send to Android` is listed and lands in `/sdcard/Download`.
- Finish a transfer -> green tick capsule with a Finder button that reveals the file or batch folder.
- `adbble files find pan --ext jpg,pdf` with storage unmounted -> hits with `truncated`/counts, no Finder mount appears; repeat call served from cache; `--refresh` after a phone-side add finds the new file.
- `adbble doctor` with the app quit -> bounded non-zero exit naming the missing socket, no hang; with the app up + control on -> `ready:true` checks.
- `adbble files download <hit-path>` -> file lands in `~/Downloads` md5-identical; second run without `--force` -> `file_exists`; with `--force` -> overwrites.
- `adbble files upload <path> --wait` -> exits 0 only after the pill transfer settles; killing the phone app mid-transfer -> `transfer_failed` exit 1, not a silent `started:true`.
- `adbble files download <missing> <good> --force` -> exit 1 `partial_failure` with the good file in `result.downloaded` and the miss in `result.errors[]`; `adbble files download --waiting` pulls a Share Sheet batch and empties the phone slot.

## Do not
- Add compat branches for older builds.
- Move BLE work onto phone UI thread.
- Add second keepalive mechanism (beyond 60s crashed-Mac guard in `BleClipboardServer.java`).
- Change CB04 opcode layout or characteristic UUIDs.
- Start ADB at launch or on GATT connect.
- Mount a WebDAV/NetFS volume in a scratch test without `trap`-based cleanup. A `swift -e` probe that crashed on a fatal error left a dead `/Volumes/TestIcon` (webdav -> 127.0.0.1:55223, no listener); every `getattrlist` on it blocked in the kernel and froze Finder plus another app's main thread. `umount -f` blocks too — kill the `webdavfs_agent` holding the dead origin. Run `scripts/mount-doctor.sh --fix` after any mount experiment.
- Run `NetFSMountURLSync` or unbounded `umount`/`waitUntilExit` on the main thread, remove `StorageMountDoctor` launch sweep, or leave unguarded crashes/leaked listeners in storage mount/unmount paths — dead mounts freeze Finder system-wide.
