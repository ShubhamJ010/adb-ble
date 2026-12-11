# Agent Instructions

Mac (`mac/`, Swift) = BLE central. Android (`android/`, Java) = peripheral. Clipboard/images/notifs/ADB-WiFi. ADRs: `docs/decisions/`. Arch: `docs/ARCHITECTURE.md`, `docs/PROTOCOL.md`. ADB contract: `spec/adb-integration.md`.

## Rules
- No backward compat. Ship both sides together. No shims/legacy paths.
- Reuse existing logic. No new characteristic/UUID/service/timer where one exists.
- Android cheap: no polling/wake-locks/extra threads/work in BLE callback. Mac owns retry+liveness; phone answers.
- Version trio must match: `android/src/main/AndroidManifest.xml`, `mac/Resources/Info.plist`, `mac/Sources/AdbBle/Core/Setup/SetupConfig.swift` (+`schemaVersion` in `ControlProtocol.swift`). Now `0.0.60` build `60`. Enforced: `scripts/check-version.sh`.

## Commands
| Task | Command |
|---|---|
| Mac tests | `swift test --package-path mac` (`--filter ControlServerTests`) |
| Lint | `swiftlint lint --strict --config .swiftlint.yml` |
| Mac app | `make mac` / `make install` (`scripts/mac-build.sh`) |
| Android APK | `make android` / `make android-release` |

## BLE link (Mac owns)
- Incident: half-open GATT died, CoreBluetooth said "connected", no retry -> stuck dead. Fixes below.
- Keepalive (`BleHandshake.swift`): reuse CB04 write char, ping `0x06` w/response, no payload. 12s interval, 4s deadline. Ack clears misses; 2 silent -> `invalidateDeadLink`. Start GATT-ready, stop disconnect/teardown. Never ping CB01 (triggers clipboard sync).
- Pending-op retry (`BleHandshake.swift`+`AppModel+Clipboard.swift`): failed write/push parks 1 op (single slot). GATT ready -> replay once normal path. 2nd fail -> drop+error. No silent queue.
- Recovery (`AppModel.swift`+`AppModel+SmartLink.swift`): backoff `[1,2,5,10,30,60]s`, then sleeping+60s slow probe (no wake-only exit). Success resets step=0. `scheduleSmartReconnect`+`probeSmartLink` own it.
- App Nap (`AppModel+SmartLink.swift`): hold `ProcessInfo` user-initiated activity while link wanted. Discovery skips `connectGatt`; only `didDiscover` connects.
- Android ping (`AdbPortService.java`+`BleClipboardServer.java`): explicit `0x06` branch before executor -> log+return. No thread hop/state change. Exception: 60s `staleLinkWatchdog` drops client only if Mac dies w/o disconnect -> `0xADB0` advertising resumes.
- Android battery (`AdbPortService.java`): reuse ongoing notif+`refreshSilentNotification`. Saver on + <=20% -> +1 warning line on existing refresh. No receiver/polling/priority call (Mac owns params).

## ADB transport (independent of BLE)
- Files: `Adb/AdbRunner.swift`, `AppModel+Device.swift`, `AppModel+OnDemand.swift`, `AdbPortService.java`. Contract: `spec/adb-integration.md`; why: ADR-003/004/005.
- GATT connect/drop never opens/closes ADB. Launch starts no `adb` daemon.
- `Auto ADB` opt-in = only auto-connect. Off -> header `Fetch Port`->`Connect`->`Disconnect`. Fetch: CB04 `0x01` (Shizuku/perm/Wi-Fi/`adb_wifi_enabled` check -> enable wireless ADB -> IP+port). Disconnect: `adb disconnect`+`kill-server`, stop monitor, CB04 `0x05`+`0x03`.
- On-demand (APK update): `get-state` -> reuse live or temp transport -> run -> close as `Disconnect`. Stale route restart <=1x only if `No route to host` + TCP probe to phone port succeeds.
- Auto-connect ignores snapshots 5s after close. Transport drop -> stop monitor+kill daemon.

## Storage mount (`/sdcard` in Finder)
- Files: `Storage/{PhoneFs,WebDavServer,StorageMount}.swift`, `AppModel+Storage.swift`, `transfer/FsServer.java`. CB04 `0x08` start/`0x09` stop, reply `[0x08][port 2B][IPv4 4B][token]`. Opcodes untouched else.
- Phone: verbs only `/fs/list|stat|raw(+Range)|mkdir|move` + `/dev/info` (capacity/model/OS/RAM). Sandboxed `/sdcard`, `Handler` idle-stop 5min, stop on disconnect, no wake lock.
- Mac owns all WebDAV verbs/keep-alive/LOCK/`NetFSMountURLSync` (`guest:` in URL + `UIOption: NoUI`). WebDAVFS trap: `PUT CL:0`->`LOCK`->body `PUT` same socket unframed; socket must stay open+uploads retained else stalls ~64KB.
- PUT body -> temp via `write(2)` fd. Never `FileHandle.write(contentsOf:)` (retains slice backing; 128MB upload +128MB RSS). 256KB socket buffer only copy. Unmount quit+sleep.
- UI: Device card `DeviceStorageCard.swift` (not settings): glass mount/reveal/refresh, capacity ring, peak/RAM/root pills. `/Volumes/127.0.0.1` stays out of card.
- Wi-Fi pill: best throughput (`transferRate` >=512KB & >=50ms/direction around `fs.stream`/`fs.write`, loopback recv excluded). Max in `UserDefaults` by LAN IP+model. Refresh never reprices. No phone counters/polling.

## Agent search + control (`adbble files.*`, `control.sock`)
- Files: `PhoneFs.swift` (walk+`FsListingCache`), `AppModel+Control{,Files}.swift`, `ControlProtocol.swift`, `AdbBleCLI.swift`, `Core/Support/ControlServer.swift`. ADR-009.
- `files.list/find/stat`: Mac bounded BFS over `PhoneFs.list()`, no new Android verb/mount. Root sequential (fail-fast), deeper concurrency 4. Caps depth 4(max12)/results 50(max1000)/timeout 15s(max60). Prune `Android/data|obb`,`.trash`,`.cache`. Subdir fail -> `errors[]`+`truncated`.
- Cache 5min lock-guarded; invalidate write/mkdir/move/delete (parent+path); errors never cached. Search=metadata only.
- `files.download`: `stream()`->`write(2)` dest (default `~/Downloads`, `--force`, per-path `errors[]`/`partial_failure`, partial deleted). `--waiting`=Share Sheet batch. `files.upload`: dest default `/Download`, `--force` precheck, `--wait` settle, pill engine.
- Content Qs = `SKILL.md` recipe (capped batch share->local inspect), never phone OCR/scan. `fd` over mount = external accelerator only, app never spawns it.
- CLI hardening (additive only): `doctor` exit0 iff ready, `--version`, help/schema split, constraints in schema, `hint`/`next[]`, `--wait` settle (`transfer_failed/timeout/busy`), idempotency key=param-bound 10min TTL, read deadlines 600s/5s, UTC ISO8601 logs.
- Control socket: opt-in persisted (`Local Agent Control`), init auto-starts when ON. Path `~/Library/Application Support/AdbBle/control.sock` 0600, dir 0700, same-UID verified. Missing -> CLI `control_disabled` exit2.
- Self-heal: `start()` rebinds if file unlinked/stolen under running listener (bind-time inode ID; Darwin fd `fstat` useless). Ensures: wake+activate+30s periodic while ON. Foreign live listener -> stand down. `stop()` unlinks own inode only.

## Share both ways (ADR-008)
- Files: android `transfer/{ShareStore,ShareRoutes}.java`, `ClipboardSyncActivity.java`, `AdbPortService.java`, `BleClipboardServer.java`; mac `AppModel+Share.swift`, `TransferState.swift`, `PhoneFs.swift`, `BleHandshake.swift`, `Notify/TransferPill*.swift`, `AdbBleApp.swift`, `ShareExtension/*`.
- One phone slot; new batch replaces+deletes old. Metadata RAM, bytes disk (`/sdcard` zero-copy else cache). Phone->Mac: CB04 `0x0A`=`[0x0A][count]` only; manifest `GET /share`, bytes `GET /share/<id>` (existing `FsServer` port/token); downloaded item deleted on phone. Mac->phone: wake `FsServer` (`0x08`)->`mkdir /Download`+`PUT /fs/raw`, folders recurse, no offline queue (error -> pill retry).
- Batch name both sides: `<adj>_<noun>_<yyyyMMdd_HHmmss>` snake (multi-item only; single keeps name; shared word lists `batchFolderName`/`ShareStore.defaultBatchName`). Image exception: one `image/*` <=12MB -> `pushManualImage` clipboard; else transfer flow.
- Mac pill: progresses+red Cancel; received -> green-tick `Saved to Downloads`+Finder reveal (`revealTransferInFinder`); sent -> symbol chip+tick (no Finder btn); fail -> red Retry/Dismiss. Off-Mac batch -> accept/reject; live -> auto-accept. Drag on icon (`StatusDropView`, `Release to send` hint) + Finder ext (`AdbBleShare.appex`, `adbble://share?paths=<b64 JSON>`, sheet=hand-off, closes on app ownership). Pill placed via `MenuBarPillPlacement` (same as call pill).
- Android notif: `Sending · N%`+Cancel (pull), `Receiving · N%`+own Cancel (push; `FsServer` counts >=256KB/250ms, `cancelIncoming()` aborts). Received banner only w/`X-AdbBle-Share: 1` (Finder mount never banners): 1.2s quiet gap -> `postReceived` -> DocumentsUI Open, no FileProvider. Ext = real `.appex` (`scripts/mac-build.sh`, sandbox entitlements or PlugInKit rejects). `adbble://download-shares` = drain slot.

## Stream offer + media mirror (ADR-010)
- Files: mac `AppModel+Stream.swift`, `AppModel+MediaMirror.swift`, `Storage/MacStreamServer.swift`, `Storage/LocalMediaWatcher.swift`, `Notify/MediaRemoteSource.swift`; android `notify/MacMediaNotifier.java`, `HandoverNotifications` stream banner, `AdbPortService` CB06 0x18/0x19/0x1A inbound + 0x0E/0x0F outbound. Protocol: `docs/PROTOCOL.md` CB06 rows + `/stream` route.
- CB06 `0x18` offer (`url/title/pos/mime`; local file = LAN URL, web = `mime=text/html`), `0x19` cancel, `0x1A` Mac media (`track/artist/playing/pos/dur`, pos extrapolated Mac-side at reported rate, clamped to dur). Phone->Mac `0x0E` transport cmd, `0x0F` opened (`{dismissed:true}` on Copy -> Mac cancels + stops server).
- Phone: every stream tap routes via service (`ACTION_STREAM_OPEN` sends 0x0F before VIEW); banner/mirror posting + outbound frames run on existing `handoverExecutor`, never BLE binder/UI thread. Mac mirror session filtered out of phone->Mac media forwarding (echo loop).
- Mac: `MediaRemoteSource` event-only `/usr/bin/swift` helper (change notifications -> JSON lines, cmds on stdin), runs only while mirror or auto-handover on, respawn <=1/5s, `refresh()` retries a dead helper once. `LocalMediaWatcher` pause detection = CoreAudio flip + screen sleep, debounce 1.5s, one `lsof`/tab scan per event, literal AppleScript strings. Call sites/titles excluded both paths.
- Lifecycle: one offer max; untapped TTL 2 min, tapped re-arms 5 min per GET (`onFirstStream`). Resume cancels untapped auto offer. Auto offers recheck enabled/still-paused/not-opened/no-manual-offer at scan landing; `offerInFlight` blocks re-entry. Toggle on arms one-shot paused check on next helper emit; toggle Auto off withdraws untapped auto offer. UI: `MacMediaCard` on Device tab next to stream button (Settings pointer comment only); stream button shown only when Mac media known (`hasMedia`: helper-reported title or active stream), stops any active offer (local or web).
- CLI: `adbble stream <path|url> [--pos SEC]` / `stream stop` (`stream`/`stream.stop` control methods, schema in `ControlProtocol.swift`).

## Verify (must hold)
- Kill phone app mid-sync -> redetect ~24s+replay. Reinstall -> same. Screen-off+saver -> holds. Out-of-range 5m -> reconnect <1m. Sleep 1h -> wake returns no click.
- Auto ADB off launch -> 0 `adb`. Fetch->Connect->Disconnect -> `device` then 0 `adb`+wireless off. APK update temp/reuse rule holds. Quit connected -> no orphan `adb`/`track-devices`.
- Mount -> real `/sdcard`; 128MiB `dd` ~10MB/s md5-same; quit -> no mount/port closed. Drag->pill->`/sdcard/Download` md5-same, Cancel stops. Share live -> auto-accept->tick->`~/Downloads` md5-same, slot empty. Share off -> accept/reject, Reject empties. Multi -> 1 batch folder. Finder Share -> `Send to Android` works. Done -> tick+Finder reveal.
- `files find pan --ext jpg,pdf` unmounted -> hits+`truncated`, no mount; repeat=cache; `--refresh` finds phone-side adds. `doctor` quit -> bounded nonzero naming socket; up+on -> `ready:true`.
- `download <hit>` md5-same; rerun w/o `--force` -> `file_exists`; `--force` overwrites. Mixed -> exit1 `partial_failure` split result/errors. `--waiting` drains slot. `upload --wait` exit0 only post-settle; kill phone mid-transfer -> `transfer_failed` exit1.
- `control.sock` externally deleted -> rebound <=30s (wake/activate sooner), no Settings toggle needed.
- Stream: Mac media playing/paused -> stream button appears in notif row -> tap -> banner on phone -> tap plays from pos, Range GET 206 md5-same; Copy -> banner gone + Mac server stopped; untapped -> gone at 2 min; resume Mac mid-scan -> no auto offer lands. Auto on + already paused -> offer without new pause. Mirror on -> phone media notif w/ controls driving Mac app; phone's own media does not echo.

## Do not
- Compat branches older builds. BLE work on phone UI thread. Second keepalive (beyond 60s guard). Change CB04 layout/UUIDs. ADB at launch/GATT-connect.
- Scratch WebDAV mount w/o `trap` cleanup. Dead-mount incident: crashed probe left `/Volumes/TestIcon` (127.0.0.1:55223 dead) -> Finder+apps froze; `umount -f` blocks -> kill `webdavfs_agent`. Run `scripts/mount-doctor.sh --fix` after mount experiments.
- `NetFSMountURLSync`/unbounded `umount`/`waitUntilExit` on main thread. Removing `StorageMountDoctor` sweep. Unguarded crashes/leaked listeners in mount paths — dead mounts freeze Finder system-wide.
