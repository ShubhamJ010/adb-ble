# Agent Instructions

Mac (`mac/`, Swift) = BLE central. Android (`android/`, Java) = peripheral. Clipboard/images/notifs/ADB-WiFi. ADRs: `docs/decisions/`. Arch: `docs/ARCHITECTURE.md`, `docs/PROTOCOL.md`. ADB contract: `spec/adb-integration.md`.

## Rules
- No backward compat. Ship both sides together. No shims/legacy paths.
- Reuse existing logic. No new characteristic/UUID/service/timer where one exists.
- Android cheap: no polling/wake-locks/extra threads/work in BLE callback. Mac owns retry+liveness; phone answers.
- Version trio must match: `android/src/main/AndroidManifest.xml`, `mac/Resources/Info.plist`, `mac/Sources/AdbBle/Core/Setup/SetupConfig.swift` (+`schemaVersion` in `ControlProtocol.swift`). Now `0.0.63` build `63`. Enforced: `scripts/check-version.sh`.

## Commands
| Task | Command |
|---|---|
| Mac tests | `swift test --package-path mac` (`--filter ControlServerTests`) |
| Lint | `swiftlint lint --strict --config .swiftlint.yml` |
| Mac app | `make mac` / `make install` (`scripts/mac-build.sh`) |
| Android APK | `make android` / `make android-release` |

## BLE link (Mac owns)
- Incident: half-open GATT died, CoreBluetooth said "connected", no retry -> stuck dead. Fixes below.
- Keepalive (`BleLink.swift`): reuse CB04 write char, ping `0x06` w/response, no payload. 12s interval, 4s deadline. Ack clears misses; 2 silent -> `invalidateDeadLink`. Start GATT-ready, stop disconnect/teardown. Never ping CB01 (triggers clipboard sync).
- Pending-op retry (`BleLink.swift`+`AppModel+Clipboard.swift`): failed write/push parks 1 op (single slot). GATT ready -> replay once normal path. 2nd fail -> drop+error. No silent queue.
- Recovery (`AppModel.swift`+`AppModel+SmartLink.swift`): backoff `[1,2,5,10,30,60]s`, then sleeping+60s slow probe (no wake-only exit). Success resets step=0. `scheduleSmartReconnect`+`probeSmartLink` own it.
- App Nap (`AppModel+SmartLink.swift`): hold `ProcessInfo` user-initiated activity while link wanted. Discovery skips `connectGatt`; only `didDiscover` connects.
- Android ping (`AdbBleService.java`+`BleClipboardServer.java`): explicit `0x06` branch before executor -> log+return. No thread hop/state change. Exception: 60s `staleLinkWatchdog` drops client only if Mac dies w/o disconnect -> `0xADB0` advertising resumes.
- Android battery (`AdbBleService.java`): reuse ongoing notif+`refreshSilentNotification`. Saver on + <=20% -> +1 warning line on existing refresh. No receiver/polling/priority call (Mac owns params).

## APK Quick Look + Finder icon (`mac/APKQuickLook/`)
- Files: `APKPreview.swift` (data-free QL preview card), `APKThumbnail.swift` (Finder thumbnail = the APK's own icon), `Core/APK/ApkMetadata.swift` (zip + binary manifest + `resources.arsc` reader, no `aapt`), `Core/APK/ApkIconRenderer.swift`.
- macOS 26+ gives `.apk` the system type `public.archive.apk`, not `com.android.package-archive`, and a `public.zip-archive` conformance sends files to the system archive previewer. Both extensions list `public.archive.apk`; the app exports the type as `public.data` only. Without this, Quick Look never calls the extension.
- The preview adds its card as a subview of one container view. Replacing `view` after `loadView` makes Quick Look report "extension failed during preview".
- Two `.appex` built by `scripts/mac-build.sh` like `AdbBleShare.appex` (sandbox entitlements or PlugInKit rejects); signed individually before the app. Their plists take the app version at build time.
- The `.apk` UTI `com.android.package-archive` is declared in `mac/Resources/Info.plist` so Finder reports it even with no Android tooling. Card shows icon, label, package, version, SDK levels, ABIs, signing schemes, size, DEX/permission counts.
- Icon: a legacy icon is one bitmap drawn edge to edge. An adaptive icon keeps its `<background>` (image or `resources.arsc` colour) and `<foreground>` apart, and the tile stacks them like a launcher. Do not crop the art to its pixels: it looks zoomed. Vector icons render as art; an APK with no usable icon (or an unreadable one) falls back to a letter tile whose colour comes from the package name, so no APK shows a blank tile.
- Quick Look cache is `$(getconf DARWIN_USER_CACHE_DIR)/com.apple.quicklook.ThumbnailsAgent/com.apple.QuickLook.thumbnailcache`; `~/Library/Caches/...` is wrong. After a renderer change remove it and `$(getconf DARWIN_USER_CACHE_DIR)/com.apple.iconservices/*`, then restart Finder.
- Finder icon: macOS 26 draws a Quick Look thumbnail inside a document card, so the APK art only fills a corner. To get an app-style icon, `Core/APK/ApkFinderIcons.swift` writes a custom icon (`NSWorkspace.setIcon`) for every `.apk` in `~/Downloads` and `~/Desktop`; `ApkIconWatcher` (started in `AdbBleApp`) stamps new files after a change. No menu, no dialog. The thumbnail extension stays for folders that are never stamped.
- Keep parsing read-only and bounded: only manifest/arsc/icon/dex/lib names, no extraction of other entries, no network, no Android SDK calls. `ZipArchive` caps entry count and per-entry compressed/uncompressed size before allocating.
- Default opener: `CFBundleDocumentTypes` (`LSHandlerRank Owner`, both `.apk` UTIs) + one-time `LSSetDefaultRoleHandlerForContentType` claim in `AdbBleApp` (`didClaimAPKDefaultHandler`, so a later Get Info choice sticks). Only exporting the UTI is not enough: Keka wins `.apk` via `public.zip-archive`. Finder double-click -> `application(_:open:)` file URL -> `AppModel.installAPK(_:)`: transfer-layer install, no adb transport — pill `Sending %` while the share engine PUTs to `/Download`, then CB04 `0x0B` (`[0x0B][path]`, reply `[0x0B][0x00|0x01+err]`) makes the phone `pm install -r -g` it via Shizuku (pill `Installing…` spinner, no cancel; temp copy deleted phone-side) -> succeeded chip / failed row whose Retry re-installs, never silent (blocked while a transfer is active; works screen-off). On-demand ADB remains only for the AdbBle self-update path. Android side confirms on-device: transfer installs post `Installed`/`Updated` directly from `installApkFromTransfer` (handover channel, tap opens the app; Shizuku `pm install` records a null installer so the PACKAGE_ADDED/REPLACED receiver accepts null/shell installers only — Play/manual installs stay silent; own package skipped). `installAPK` preflights `ApkMetadata.requiredSplitTypes`: a Play base APK requiring `__abi` splits but shipping no native libs fails fast in the pill (splits are simply not in the file; no `.apks` install-multiple yet).

## ADB transport (independent of BLE)
- Files: `Adb/AdbRunner.swift`, `AppModel+Device.swift`, `AppModel+OnDemand.swift`, `AdbBleService.java`. Contract: `spec/adb-integration.md`; why: ADR-003/004/005.
- GATT connect/drop never opens/closes ADB. Launch starts no `adb` daemon.
- `Auto ADB` opt-in = only auto-connect. Off -> header `Fetch Port`->`Connect`->`Disconnect`. Fetch: CB04 `0x01` (Shizuku/perm/Wi-Fi/`adb_wifi_enabled` check -> enable wireless ADB -> IP+port). Disconnect: `adb disconnect`+`kill-server`, stop monitor, CB04 `0x05`+`0x03`.
- On-demand (APK update): `get-state` -> reuse live or temp transport -> run -> close as `Disconnect`. Stale route restart <=1x only if `No route to host` + TCP probe to phone port succeeds.
- Auto-connect ignores snapshots 5s after close. Transport drop -> stop monitor+kill daemon.

## Mirror window (scrcpy, foundation + input)
- Files: `Core/Mirror/{ScrcpyInstall,ScrcpyStreamEngine,ScrcpyStreamParser,MirrorSession,MirrorKeyboard,MirrorScrollMapper,ScrcpyControlMessage}.swift`, `App/Mirror/{MirrorPanelController,MirrorWindowView}.swift`, `App/Components/{ScrcpyMark,ScrcpyLaunchTile}.swift`. Why: ADR-012 (video), ADR-013 (input).
- Minimal window: glass frame + video only. No title bar, buttons, PiP, media/quality chrome or gesture rails. Auto-starts on open (`startWhenReady`); ⌘Esc quits session (monitor pre-guard while visible; no menu equivalent exists so nothing to beat), ⌘R restarts, Esc=Back/⌘W=Home, ⌘Q = normal app quit. Panel activating (click activates app; nonactivating sent keys to app beneath). Always-on-top (`.floating` level) and draggable by grabbing the frame strip only (manual `mouseDown`/`mouseDragged` tracking in `MirrorHostingView`, `hitTest` claims the outer 12pt strip for self and passes the interior to SwiftUI; `mouseDownCanMoveWindow` was ignored through the hosting view, `isMovableByWindowBackground` off so they can't fight) — both default, no toggles. Interior input arrives via local monitors in `MirrorPanelController` (never hitTest), so strip-drag and phone input can't fight.
- ADB-gated: Device tab tile dimmed without `isAdbConnected` but always tappable — tap starts `enableAdb()` and the window auto-opens on connect (30s pending timeout in `AppDelegate.showMirrorWindow`). No Android code, no new characteristic, no polling.
- One mirror per window. Default engine runs the server itself (`ScrcpyInstall.serverJarPath`, reverse tunnel to a local listener, client-exact server args + `control=true`, `audio=true audio_codec=raw clipboard_autosync=false`) and decodes H.264 in-window via VideoToolbox, playing the audio socket's raw s16le 48kHz stereo PCM via `MirrorAudioPlayer` (AVAudioEngine); Stop on window close and quit (quit kills immediately); start/stop generation token; no automatic retry. Live end-to-end check is gated: `ADBLE_LIVE_MIRROR=1 swift test --filter MirrorStreamLiveTests`.
- Phone input (ADR-013): rides the 3rd (control) socket, fire-and-forget — input loss never kills a live stream. Touch/scroll in `ScrcpyControlMessage` (wire-verified vs server 5.0.1), coords = normalized point × exact decoded video size (server drops mismatched sizes). Click=tap, drag=one-pointer down/move/up, trackpad 2-finger = finger-swipe replay (6px slop), classic wheel = scroll units (`MirrorScrollMapper`). No pinch zoom (dropped).
- Keyboard = UHID HID reports (native `scrcpy -K`): boot descriptor created on control-connect, 8-byte report per change from held-key set; modifiers via flags + `flagsChanged` monitor (never keyDown); caps sync via usage-57 tap. ⌘C/V/X/A/Z(+⇧⌘Z redo) -> Ctrl bit, ⌘arrows -> Home/End (`MirrorKeyboard`). Enter universal: plain/⌘Enter -> Ctrl+Enter report (send signal), Shift+Enter -> plain Enter (newline) — no per-app gating, no adb lookup per key. System keys (monitor-consumed both edges): Esc -> Android Back KEYCODE 4, ⌘W -> phone Home KEYCODE 3 (inject-keycode revived for these two only; HID 74 = cursor Home), ⌘Esc -> quit session, ⌘Q -> normal app quit, ⌥↑/⌥↓ -> cmd statusbar expand/collapse (protocol types 5/7 silently ignored on OxygenOS — verified). Inject-keycode for regular keys stays dead (virtual device, IME never hides) — do not revive for typing.
- IME suppression: `show_ime_with_hard_keyboard` saved + set 0 at start, restored in scid-scoped cleanup. Latched IME (shown before launch) dismissed once at start: on-device grep for `mInputShown` (never full dumpsys through `AdbRunner` — >64KB deadlocks its pipe, drains only at exit), Back only while shown (policy consumes it, no navigation), max 3 tries. `wm size` fetched only to aspect-fit the panel (+ video pixel size from decoder for input coords).
- Video seam is `ScrcpyStreamEngine` + `onFrame`: the stream engine delivers decoded `CVPixelBuffer`s; frames render via `CIContext.createCGImage` layer contents (CIImage/IOSurface contents render black on this OS — verified). Wire format (server 5.0.1): 80-byte handshake (name/codec/width/height tail), then BE pts+flags/size packets (flag nibble 4=config, 2=key frame, 0=normal; µs timestamps masked). `scid` must fit a signed Java int. Panel is frameless, non-resizable, height 540 sized to the device aspect (`wm size`) on open so video fills it edge-to-edge.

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
- Files: android `transfer/{ShareStore,ShareRoutes}.java`, `ClipboardSyncActivity.java`, `AdbBleService.java`, `BleClipboardServer.java`; mac `AppModel+Share.swift`, `TransferState.swift`, `PhoneFs.swift`, `BleLink.swift`, `Notify/TransferPill*.swift`, `AdbBleApp.swift`, `ShareExtension/*`.
- One phone slot; new batch replaces+deletes old. Metadata RAM, bytes disk (`/sdcard` zero-copy else cache). Phone->Mac: CB04 `0x0A`=`[0x0A][count]` only; manifest `GET /share`, bytes `GET /share/<id>` (existing `FsServer` port/token); downloaded item deleted on phone. Mac->phone: wake `FsServer` (`0x08`)->`mkdir /Download`+`PUT /fs/raw`, folders recurse, no offline queue (error -> pill retry).
- Batch name both sides: `<adj>_<noun>_<yyyyMMdd_HHmmss>` snake (multi-item only; single keeps name; shared word lists `batchFolderName`/`ShareStore.defaultBatchName`). Image exception: one `image/*` <=12MB -> `pushManualImage` clipboard; else transfer flow.
- Mac pill: progresses+red Cancel; received -> green-tick `Saved to Downloads`+Finder reveal (`revealTransferInFinder`); sent -> symbol chip+tick (no Finder btn); fail -> red Retry/Dismiss. Off-Mac batch -> accept/reject; live -> auto-accept. Drag on icon (`StatusDropView`, `Release to send` hint) + Finder ext (`AdbBleShare.appex`, `adbble://share?paths=<b64 JSON>`, sheet=hand-off, closes on app ownership). Pill placed via `MenuBarPillPlacement` (same as call pill).
- Android notif: `Sending · N%`+Cancel (pull), `Receiving · N%`+own Cancel (push; `FsServer` counts >=256KB/250ms, `cancelIncoming()` aborts). Received banner only w/`X-AdbBle-Share: 1` (Finder mount never banners): 1.2s quiet gap -> `postReceived` -> DocumentsUI Open, no FileProvider. Ext = real `.appex` (`scripts/mac-build.sh`, sandbox entitlements or PlugInKit rejects). `adbble://download-shares` = drain slot.

## Verify (must hold)
- Kill phone app mid-sync -> redetect ~24s+replay. Reinstall -> same. Screen-off+saver -> holds. Out-of-range 5m -> reconnect <1m. Sleep 1h -> wake returns no click.
- Auto ADB off launch -> 0 `adb`. Fetch->Connect->Disconnect -> `device` then 0 `adb`+wireless off. APK update temp/reuse rule holds. Quit connected -> no orphan `adb`/`track-devices`.
- Mount -> real `/sdcard`; 128MiB `dd` ~10MB/s md5-same; quit -> no mount/port closed. Drag->pill->`/sdcard/Download` md5-same, Cancel stops. Share live -> auto-accept->tick->`~/Downloads` md5-same, slot empty. Share off -> accept/reject, Reject empties. Multi -> 1 batch folder. Finder Share -> `Send to Android` works. Done -> tick+Finder reveal.
- Spacebar on an APK in Finder -> card with icon, package, versions, SDKs, ABIs, size; icon preview shows the APK's own icon. No Android SDK needed.
- `files find pan --ext jpg,pdf` unmounted -> hits+`truncated`, no mount; repeat=cache; `--refresh` finds phone-side adds. `doctor` quit -> bounded nonzero naming socket; up+on -> `ready:true`.
- `download <hit>` md5-same; rerun w/o `--force` -> `file_exists`; `--force` overwrites. Mixed -> exit1 `partial_failure` split result/errors. `--waiting` drains slot. `upload --wait` exit0 only post-settle; kill phone mid-transfer -> `transfer_failed` exit1.
- `control.sock` externally deleted -> rebound <=30s (wake/activate sooner), no Settings toggle needed.

## Do not
- Compat branches older builds. BLE work on phone UI thread. Second keepalive (beyond 60s guard). Change CB04 layout/UUIDs. ADB at launch/GATT-connect.
- Scratch WebDAV mount w/o `trap` cleanup. Dead-mount incident: crashed probe left `/Volumes/TestIcon` (127.0.0.1:55223 dead) -> Finder+apps froze; `umount -f` blocks -> kill `webdavfs_agent`. Run `scripts/mount-doctor.sh --fix` after mount experiments.
- `NetFSMountURLSync`/unbounded `umount`/`waitUntilExit` on main thread. Removing `StorageMountDoctor` sweep. Unguarded crashes/leaked listeners in mount paths — dead mounts freeze Finder system-wide.
