# Architecture

How the apps fit together. Payloads in [PROTOCOL.md](PROTOCOL.md), sequences in [FLOWS.md](FLOWS.md), ADB contract in [spec/adb-integration.md](../spec/adb-integration.md).

## Roles

| Side | Role | Owns |
|------|------|------|
| macOS (`AdbBle.app`, Swift) | BLE central | Scan, connect, keepalive, retry, clipboard policy, ADB lifecycle, stream offers, media mirror, UI |
| Android (`in.sj010.adbble`, Java) | BLE peripheral | Advertising, GATT server, clipboard, notifications, telemetry, asset servers, Mac media mirror session |

The Mac always connects. The phone advertises `0xADB0` until a client attaches, then stops.

## System graph

```mermaid
graph TD
    subgraph macOS
        UI["MenuBarView, 4 tabs"]
        Model["AppModel, SmartLink, Clipboard, Images, Notifs, Device, OnDemand"]
        BLE_Mac["BleLink, central, keepalive, 1-slot retry"]
        L2_Mac["L2capSession, HTTP over L2CAP"]
        Notif_Mac["MacNotificationHub, PhoneNotificationBanners, NowPlaying"]
        ADB_Run["AdbRunner, no shell strings"]

        UI --> Model
        Model --> BLE_Mac
        Model --> L2_Mac
        Model --> Notif_Mac
        Model --> ADB_Run
    end

    subgraph Android
        Boot["BootReceiver, RestartReceiver, AdbTileService"]
        Service["AdbBleService, foreground service"]
        Beacon["BleAdbServer, passive 0xADB0 and service burst"]
        GATT["BleClipboardServer, CB00 with CB01..CB07"]
        HTTP["ClipImageServer, MiniHttpServer, token auth"]
        L2_And["L2capAssetServer, BLE CoC fallback"]
        Assets["NotifAssets, AssetStore"]
        Monitors["ClipboardMonitor, NotificationForwarder, DeviceTelemetryMonitor"]

        Boot --> Service
        Service --> Beacon
        Service --> GATT
        Service --> HTTP
        Service --> L2_And
        Service --> Monitors
        HTTP --> Assets
        L2_And --> Assets
    end

    BLE_Mac <-->|"0xADB0 beacon, CB01 to CB07"| GATT
    BLE_Mac <-->|"0xADB0 scan"| Beacon
    Model <-->|"LAN HTTP, token auth"| HTTP
    L2_Mac <-->|"BLE L2CAP CoC, PSM"| L2_And
    ADB_Run -.->|"wireless ADB TCP, separate from BLE"| Android
```

## Connection gating

`AdbBleService` switches all optional work on GATT state.

On connect: start telemetry, mark the clipboard monitor Mac-connected, evaluate the image servers, ask for a fresh ADB endpoint when wanted. On disconnect or `BluetoothAdapter.STATE_OFF`: clear the Mac flags, stop forwarding, telemetry and L2CAP, stop HTTP through `syncImageServerState()`, and disable the clipboard monitor. Forced endpoint refreshes stop with no Mac attached.

[ADR-001](decisions/0001-passive-ble-beacon-and-lazy-connection-gating.md) holds: new Android work that runs while disconnected must opt out explicitly.

## Reliability and power

| Component | Behavior | Why |
|-----------|----------|-----|
| Keepalive | CB04 `0x06` every `12s`, `4s` deadline, `2` misses | Finds a half-open link in about `24s`. Any write resets the count |
| App Nap guard | `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)` while a link is wanted | Keeps reconnect and keepalive timers running. Idle system sleep still allowed |
| Single-slot retry | `pendingReconnectRetry`, 1 per drop | Parks one clipboard or image op, replays `0.8s` after GATT ready, drops it with the error on a second failure |
| Reconnect backoff | `[1, 2, 5, 10, 30, 60]s`, then `.sleeping` with a `60s` slow probe | Fast at the desk, reachable later, no wake-only dead end |
| Single connect path | Only `didDiscover` calls `connectPeripheral` | No duplicate connects or "found phone" logs |
| Connection gating | Start on `onConnected`, stop on `onDisconnected`, pools idle out after `60s` | Near-zero phone work while the Mac is away |
| Clipboard screen gate | One held clip while the gate is on and the screen is off, released on screen on or gate off | No CB03 write and no upload while the phone cannot paste |
| ADB independence | ADB starts on Auto ADB, a manual request or an on-demand task | No idle daemon, no surprise reconnect, no half-open ADB after a BLE drop |
| Battery warning | Battery saver on and battery at 20% or less appends one line to the ongoing notification | No receiver, no polling, no wakeup |
| Stream offer | One active offer at most; untapped dies at 2 min, tapped re-arms 5 min per GET; Mac resume cancels an untapped auto offer; `pos` carries the Mac playback position (explicit, else mirror match), launched via standard `position`/`title` intent extras + `#t=`. Device tab button stays shown (local = toggle Stop, web = send link) | A dead offer never keeps a LAN listener or a phone banner alive |
| Media mirror | MediaRemote change events only, helper runs only while mirror or auto-handover is on | No polling either direction; phone media is filtered out of forwarding so the mirror cannot echo, and bridge echoes in Mac Now Playing are gated out of mirror and handover edges |

Costs are measured in [PERFORMANCE.md](PERFORMANCE.md).

## Module map

### Android

```text
android/src/main/java/in/sj010/adbble/
├── adb/          AdbPortResolver, AdbWifi, ShizukuShell
├── ble/          BleAdbServer (0xADB0), BleClipboardServer (CB00..CB07)
├── clipboard/    ClipboardEchoGuard, ClipboardHistory, ClipboardMonitor, ClipboardSyncActivity
├── notify/       ActiveNotifRecord, AdbPortNotifications, HandoverNotifications,
│                 LinkPreview, MacMediaNotifier, MediaSessionRelay, InstalledNotifier,
│                 NotificationForwarder, NotificationMeta
├── protocol/     CborCodec
├── provider/     ClipFileProvider
├── receiver/     BootReceiver, RestartReceiver, SaveImageReceiver
├── service/      AdbBleService, AdbTileService, DeviceTelemetryMonitor
├── transfer/     AssetStore, ClipImageServer, HttpAuth, L2capAssetServer,
│                 LanAddress, MiniHttpServer, NotifAssets, TransferRoutes
└── usage/        UsageTracker
```

`ClipboardSyncActivity` is unexported. The share sheet entry is the `ShareToMacActivity` alias in `AndroidManifest.xml`. The tile starts the same activity for manual transfers.

### macOS

```text
mac/Sources/AdbBle/
├── App/
│   ├── AdbBleApp.swift, StatusDropView.swift, MenuBarView.swift, AlertsTabView.swift
│   ├── Tabs/        DeviceTab, ClipboardTab, SettingsTab
│   ├── Setup/       SetupFlowView, SetupStepViews, SetupComponents
│   ├── Components/  AppTabBar, AdbButton, ClipComponents, HeaderStatusControls,
│   │                PhoneUpdateTaskBanner, SettingsControls, shared glass,
│   │                scroll, tooltip and symbol helpers
│   └── Notify/      CallPillPanel, CallPillView, MediaWidgetView,
│                    NotifHistoryControls, NotifHistoryRow
└── Core/
    ├── Adb/         AdbDevice, AdbEndpointCache, AdbRunner, Endpoint
    ├── AppModel/    AppModel plus Clipboard, Device, Images, MacShare, MediaMirror,
    │                Notifications, OnDemand, SmartLink, Storage, Stream
    ├── Ble/         BleLink, BleProtocol, L2capSession
    ├── Model/       AppTab, ClipEntry, ClipFeed, DeviceTelemetry, SmartLinkPhase
    ├── Notify/      MacNotificationHub, MacNowPlayingBridge, MediaRemoteSource,
    │                PhoneNotificationBanners
    ├── Protocol/    CborCodec
    ├── Setup/       ApkSigner, SetupConfig, SetupCoordinator, SetupLinkStatus
    ├── Storage/     LocalMacFs, LocalMediaWatcher, MacStreamServer, PhoneFs,
    │                StorageMount, WebDavServer
    ├── Support/     LaunchAtLogin, Log
    └── Transfer/    IconCache, LinkPreviewCache, PhoneHttp
```

## Where state lives

| State | Lives in | Lifetime |
|-------|----------|----------|
| Pair token, phone registry, settings | Mac `UserDefaults` and the phone's `pair_token_v1` pref | Until app removal or reset |
| Held Mac clip | `AppModel.heldPhoneClip`, one slot | Screen on, gate off, or quit |
| Parked failed op | `AppModel.pendingReconnectRetry`, one slot | One replay after reconnect |
| Clipboard ring | Android `ClipboardHistory`, mirrored in the Mac feed | Service lifetime. Kill or reboot clears it |
| Offline tile or share item | `pendingOfflineClip`, `pendingOfflineImage`, newest wins, image in `cache/clip_images` | Reconnect or service death |
| Received images | Mac `~/Library/Caches`, thumbnails downscaled | Pruned by the image cache |
| Log | `LogStore.swift`, logcat tag `AdbBleService` | Per session |

## APK Quick Look, Finder icon, install

Files: `mac/APKQuickLook/{APKPreview,APKThumbnail}.swift`, `Core/APK/{ApkMetadata,ApkIconRenderer,ApkFinderIcons}.swift`.

- macOS 26: `.apk` = `public.archive.apk`, not `com.android.package-archive`; `public.zip-archive` conformance -> system archive previewer. Both QL extensions list `public.archive.apk`; app exports type as `public.data` only. Else QL never calls extension.
- Preview: card = subview of one container. Replace `view` after `loadView` -> Quick Look "extension failed during preview".
- Two `.appex` built by `scripts/mac-build.sh` like `AdbBleShare.appex` (sandbox entitlements, else PlugInKit rejects); signed individually before app; plists take app version at build.
- UTI `com.android.package-archive` in `mac/Resources/Info.plist` -> Finder reports `.apk` with no Android tooling. Card: icon, label, package, version, SDK levels, ABIs, signing schemes, size, DEX/permission counts.
- Icon: legacy = one bitmap edge-to-edge. Adaptive: keep `<background>` (image or `resources.arsc` colour) + `<foreground>` apart, stack launcher-style. Never crop to pixels (looks zoomed). Vector = render art. No usable/unreadable icon -> letter tile, colour from package name. Never blank.
- Finder icon: macOS 26 draws QL thumbnail inside document card -> art fills corner only. `ApkFinderIcons` stamps custom icon (`NSWorkspace.setIcon`) on every `.apk` in `~/Downloads` + `~/Desktop`; `ApkIconWatcher` (started in `AdbBleApp`) stamps new files. No menu/dialog. Thumbnail extension stays for unstamped folders.
- Parse bounded/read-only: manifest/arsc/icon/dex/lib names only. No extraction, network, Android SDK calls. `ZipArchive` caps entry count + per-entry compressed/uncompressed size before allocating.
- Default opener: `CFBundleDocumentTypes` (`LSHandlerRank Owner`, both `.apk` UTIs) + one-time `LSSetDefaultRoleHandlerForContentType` in `AdbBleApp` (`didClaimAPKDefaultHandler`; later Get Info choice sticks). Export-only loses: Keka wins `.apk` via `public.zip-archive`.
- Install: Finder double-click -> `application(_:open:)` file URL -> `AppModel.installAPK(_:)`, transfer-layer only, no ADB transport (on-demand ADB = AdbBle self-update only). Pill `Sending %` while share engine PUTs to `/Download`, then CB04 `0x0B` (`[0x0B][path]`, reply `[0x0B][0x00|0x01+err]`) -> phone `pm install -r -g` via Shizuku (`Installing…` spinner, no cancel, temp copy deleted phone-side) -> succeeded chip / failed row, Retry re-installs, never silent. Blocked while transfer active; works screen-off.
- Android confirm: transfer installs post `Installed`/`Updated` from `installApkFromTransfer` (handover channel, tap opens app). Shizuku `pm install` -> null installer, so `PACKAGE_ADDED/REPLACED` receiver accepts null/shell only; Play/manual silent; own package skipped.
- Preflight `ApkMetadata.requiredSplitTypes`: Play base APK requiring `__abi` splits but shipping no native libs -> fail fast in pill. Splits absent from file; no `.apks` install-multiple yet.

## Storage mount traps

Files: `Storage/{PhoneFs,WebDavServer,StorageMount}.swift`, `AppModel+Storage.swift`, `transfer/FsServer.java`. CB04 `0x08` start / `0x09` stop, reply `[0x08][port 2B][IPv4 4B][token]`. Why: [ADR-007](decisions/0007-native-mac-storage-mount-via-webdav-and-ble.md).

- Phone verbs only: `/fs/list|stat|raw(+Range)|mkdir|move` + `/dev/info` (capacity/model/OS/RAM). Sandboxed `/sdcard`, `Handler` idle-stop 5 min, stop on disconnect, no wake lock.
- Mac owns all WebDAV verbs/keep-alive/LOCK/`NetFSMountURLSync` (`guest:` in URL + `UIOption: NoUI`). Trap: `PUT CL:0` -> `LOCK` -> body `PUT` same socket unframed; socket must stay open + uploads retained, else stalls ~64 KB.
- PUT body -> temp via `write(2)` fd. Never `FileHandle.write(contentsOf:)` (retains slice backing; 128 MB upload +128 MB RSS). 256 KB socket buffer = only copy. Unmount on quit+sleep.
- UI: `DeviceStorageCard.swift` (not settings): glass mount/reveal/refresh, capacity ring, peak/RAM/root pills. `/Volumes/127.0.0.1` stays out of card.
- Wi-Fi pill: best throughput (`transferRate` >=512 KB & >=50 ms/direction around `fs.stream`/`fs.write`, loopback recv excluded). Max in `UserDefaults` by LAN IP+model. Refresh never reprices. No phone counters/polling.

## Agent search/control + share traps

Why: [ADR-009](decisions/0009-ai-agentic-local-cli-control.md) (control/CLI), [ADR-008](decisions/0008-bidirectional-share-flow.md) + [ADR-010](decisions/0010-phone-to-mac-webdav-share.md) (share). Usage: `skills/adbble/SKILL.md`.

- `files.list/find/stat`: Mac bounded BFS over `PhoneFs.list()`, no new Android verb/mount. Caps/pre-prune/cache rules -> ADR-009. Content questions = `SKILL.md` recipe (capped batch share -> local inspect), never phone OCR/scan. `fd` over mount = external accelerator only; app never spawns it.
- `control.sock` self-heal: `start()` rebinds if file unlinked/stolen under running listener (bind-time inode ID; Darwin fd `fstat` useless). Ensures: wake+activate+30 s periodic while ON. Foreign live listener -> stand down. `stop()` unlinks own inode only.
- Share: one phone slot; new batch replaces+deletes old. Metadata RAM, bytes disk (`/sdcard` zero-copy else cache). Phone->Mac: CB04 `0x0A`=`[0x0A][count]` only; `GET /share`, `GET /share/<id>` on existing `FsServer`; downloaded item deleted phone-side. Mac->phone: wake `FsServer` (`0x08`) -> `mkdir /Download` + `PUT /fs/raw`, folders recurse, no offline queue (error -> pill retry).
- Batch name both sides: `<adj>_<noun>_<yyyyMMdd_HHmmss>` snake (multi-item only; single keeps name; word lists `batchFolderName`/`ShareStore.defaultBatchName`). Image exception: one `image/*` <=12 MB -> `pushManualImage` clipboard; else transfer flow.

## Design records

- [ADR-001](decisions/0001-passive-ble-beacon-and-lazy-connection-gating.md) passive beacon, connection gating
- [ADR-002](decisions/0002-mac-side-clipboard-screen-gate.md) Mac clipboard screen gate
- [ADR-003](decisions/0003-adb-endpoint-over-ble-not-mdns.md) ADB endpoint over BLE, not mDNS
- [ADR-004](decisions/0004-mac-owned-adb-lifecycle.md) Mac-owned ADB lifecycle
- [ADR-005](decisions/0005-shizuku-for-wireless-adb.md) Shizuku for wireless ADB
- [ADR-006](decisions/0006-tiered-android-clipboard-sync.md) tiered clipboard sync, offline queue
- [ADR-007](decisions/0007-native-mac-storage-mount-via-webdav-and-ble.md) native storage mount via WebDAV and BLE
- [ADR-008](decisions/0008-bidirectional-share-flow.md) bidirectional share flow
- [ADR-009](decisions/0009-ai-agentic-local-cli-control.md) AI agentic local CLI control
- [ADR-010](decisions/0010-phone-to-mac-webdav-share.md) phone-to-Mac WebDAV share, BLE-gated LAN server
- [ADR-011](decisions/0011-mac-to-phone-stream-offer-and-media-mirror.md) Mac to phone stream offer and media mirror
- [ADR-012](decisions/0012-native-scrcpy-mirror-window.md) native scrcpy mirror window (video/audio foundation)
- [ADR-013](decisions/0013-scrcpy-control-input-and-uhid-keyboard.md) scrcpy control-socket input, UHID keyboard, universal Enter semantics
- [ADR-014](decisions/0014-native-scrcpy-clipboard-while-mirroring.md) native scrcpy clipboard while mirroring
