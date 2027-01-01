# Architecture

Payloads: [PROTOCOL.md](PROTOCOL.md). Sequences: [FLOWS.md](FLOWS.md). ADB contract: [spec/adb-integration.md](../spec/adb-integration.md).

## Roles

| Side | Role | Owns |
|------|------|------|
| macOS (`AdbBle.app`, Swift) | BLE central | Scan, connect, keepalive, retry, clipboard policy, ADB lifecycle, stream offers, media mirror, UI |
| Android (`in.sj010.adbble`, Java) | BLE peripheral | Advertising, GATT server, clipboard, notifications, telemetry, asset servers, Mac media mirror session |

Mac always connects. Phone advertises `0xADB0` until attach.

## System graph

```mermaid
graph TD
    subgraph macOS
        UI["MenuBarView popover, on-demand Settings window"]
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

`AdbBleService` switches optional work on GATT state.

Connect: telemetry on, clipboard monitor Mac-connected, image servers evaluated, fresh endpoint requested if wanted. Disconnect/`BluetoothAdapter.STATE_OFF`: Mac flags cleared; forwarding/telemetry/L2CAP stopped. HTTP stopped via `syncImageServerState()`. Monitor disabled. Forced refresh stops, no Mac.

[ADR-001](decisions/0001-passive-ble-beacon-and-lazy-connection-gating.md): disconnected Android work opts out explicitly.

## Reliability and power

| Component | Behavior | Why |
|-----------|----------|-----|
| Keepalive | CB04 `0x06` every `12s`, `10s` deadline, `3` misses | Detected ~`35s`; write resets count |
| App Nap guard | `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)` while link wanted | Timers run; idle sleep allowed |
| Single-slot retry | `pendingReconnectRetry`, 1 per drop | 1 parked clipboard/image op; `0.8s` replay post-GATT-ready; 2nd failure: drop+error |
| Reconnect backoff | `[1, 2, 5, 10, 30, 60]s`, then `.sleeping`, `60s` slow probe | Fast/reachable later; no wake-only dead end |
| Single connect path | Only `didDiscover` calls `connectPeripheral` | No duplicates/"found phone" logs |
| Connection gating | Start on `onConnected`, stop on `onDisconnected`; pools idle out after `60s` | Near-zero phone work off-link |
| Clipboard screen gate | 1 held clip (gate on/screen off); release screen-on/gate-off | No CB03/upload; paste impossible |
| ADB independence | Auto ADB, manual request, on-demand task only | No idle daemon/reconnect; no half-open ADB post-BLE-drop |
| Battery warning | Saver on, battery <=20%: 1 line added to ongoing notification | No receiver/polling/wakeup |
| Stream offer | 1 max (local video files only); TTL/idle/resume/timestamp configurable (`streamOfferTTLMinutes`, `streamIdleMinutes`, `streamCancelOnResume`, `streamSendResumePos`). `pos`: playback (explicit/mirror), `position`/`title` extras + `#t=`. Device button shown for local players only (`isLocalMediaPlaying` / `isLocalStreamActive`). Copied browser video links use `LINK_ID` notifications (`0x18` `mime=text/html` carries `playing.title` + `posSec`; Android verifies against Open Graph title before showing `"Resume m:ss"` / `"Open · m:ss"` / YouTube `?t=Ns`). No AppleScript — works on Safari, Chromium, and Gecko (Firefox/Zen/LibreWolf/Waterfox) | No listener/banner post-death |
| Media mirror | MediaRemote events only; helper on iff mirror/auto-handover | No polling. Phone media unforwarded (no echo). Bridge echoes gated from mirror/handover |

Costs: [PERFORMANCE_V2.md](PERFORMANCE_V2.md).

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
├── mirror/       MicInjector (shell-run Mac-mic AudioPolicy injector)
├── transfer/     AssetStore, ClipImageServer, HttpAuth, L2capAssetServer,
│                 LanAddress, MiniHttpServer, NotifAssets, TransferRoutes
└── usage/        UsageTracker
```

`ClipboardSyncActivity` unexported. Share sheet: `ShareToMacActivity` alias (`AndroidManifest.xml`). Tile: same activity, manual.

### macOS

```text
mac/Sources/AdbBle/
├── App/
│   ├── AdbBleApp.swift, StatusDropView.swift, MenuBarView.swift, MenuBarPanelController.swift,
│   │   NotificationsTabView.swift
│   ├── Clipboard/   SpotlightClipboardController, SpotlightClipboardView
│   ├── SettingsWindowController.swift  (on-demand Settings window; nil'd on close)
│   ├── Tabs/        DeviceTab, SwipeRefreshSupport, SettingsTab (SettingsWindowView)
│   ├── Setup/       SetupWindowController, SetupWizardView, SetupWizardSteps, SetupWizardComponents
│   ├── Components/  ActivityWidgetPanel, AdbButton, AppAllowPopover, ClipComponents,
│   │                DeviceClipboardCard, DeviceLatestClipCard, DeviceShadeGlassBlur,
│   │                DeviceStorageCard, ForwardedAppsSection, HeaderStatusControls,
│   │                SettingsControls, ShortcutRecorderView, shared glass, scroll,
│   │                tooltip and symbol helpers
│   └── Notify/      LiveActivityShowcase, MediaWidgetView, NotifHistoryControls,
│                    NotifHistoryRow
└── Core/
    ├── Adb/         AdbDevice, AdbEndpointCache, AdbRunner, Endpoint
    ├── AppModel/    AppModel plus Clipboard, Control, ControlFiles, ControlSync, Device,
    │                FolderSync, Images, MacShare, MediaMirror, Notifications,
    │                OnDemand, SmartLink, Storage, Stream
    ├── Ble/         BleLink, BleProtocol, L2capSession
    ├── Model/       ClipFeed, ClipWire, MacClipStore
    ├── Transfer/    ..., SpotlightAppIndexer
    ├── LiveActivity/ LiveActivityAttributes,
    │                LiveActivityManager, LiveActivityViews (macOS 27.3+)
    ├── Model/       AppTab, ClipEntry, ClipFeed, DeviceTelemetry, SmartLinkPhase
    ├── Notify/      MacNotificationHub, MacNowPlayingBridge, MediaRemoteSource,
    │                PhoneNotificationBanners
    ├── Protocol/    CborCodec
    ├── Setup/       ApkSigner, SetupConfig, SetupCoordinator, SetupLinkStatus
    ├── Storage/     FolderSync, LocalMacFs, LocalMediaWatcher, MacStreamServer,
    │                PhoneFs, StorageMount, WebDavServer
    ├── Support/     LaunchAtLogin, Log, ShortcutStore
    └── Transfer/    IconCache, LinkPreviewCache, PhoneHttp
```

## Where state lives

| State | Lives in | Lifetime |
|-------|----------|----------|
| Pair token, phone registry, settings | Mac `UserDefaults`; phone `pair_token_v1` | Removal/reset |
| Global shortcut bindings | `ShortcutStore` in Mac `UserDefaults` (`shortcuts.v1`) | Live; each change re-registers Carbon hotkeys |
| Held Mac clip | `AppModel.heldPhoneClip` (1 slot) | Screen on, gate off, quit |
| Parked failed op | `AppModel.pendingReconnectRetry`, one slot | One replay after reconnect |
| Clipboard history | Android SQLite `ClipboardHistory` (`clip_items`); Mac SQLite `MacClipStore` (`clip_items`, `sync_cursors`) | 1–7 d TTL (default 24 h), pinned exempt, survives kill/reboot |
| Offline tile/share item | `pendingOfflineClip`, `pendingOfflineImage` (newest wins; image `cache/clip_images`) | Reconnect/service death |
| Received images | Mac `~/Library/Caches`, thumbnails downscaled | Cache-pruned |
| Log | `LogStore.swift`; logcat `AdbBleService` | Per session |

## Settings window and global hotkeys

- Settings is not in the menu bar popover. `AppDelegate` creates `SettingsWindowController` on first open (`⌘,` or the header gear) and drops it on close: the hosting view and window are nilled, the app returns to `.accessory` unless a single-app mirror with its Dock icon is visible. No Settings view tree exists at launch.
- `SettingsWindowView` is a sidebar split view: only the selected pane is built. `SettingsWindowController.show()` sets `.regular`; `windowWillClose` clears `isRecording` and calls back with its own identity so a stale close cannot drop a reopened window.
- All seven global hotkeys live in `AppDelegate` and read from the shared `ShortcutStore` (`⌃⌘W` is the widgets popover). `revision` changes trigger an immediate unregister/register pass (no polling); while a recorder is listening (`isRecording`), all hotkeys are unregistered so the pressed chord reaches the recorder. The Spotlight clipboard controller has no hotkey of its own.
- The mirror's `⌃⌘S` phone screenshot stays local to the mirror panel; the global Stream hotkey is ignored while the mirror panel is key.

## Live Activities (macOS 27.3+)

Files: `mac/LiveActivityExtension/`, `Core/LiveActivity/`, `App/Notify/LiveActivityShowcase.swift`.

- Call and transfer only. One activity per feature; the manager mirrors `AppModel.activeCall` / `AppModel.transfer` into content updates and ends the activity when the feature ends. While `usesLiveActivities` is true the call/transfer widget cards are absent; below 27.3, with the Settings toggle off, or under `NO_LIVE_ACTIVITIES`, `usesLiveActivities` is false and the widgets own that UI. On 27.3+ with the toggle on there is no pill or widget fallback: disabled system Live Activities end the current activity without a fallback (re-enabling can start it again for that feature); a refused start or a user-hidden activity leaves that call/transfer with no transient card for the rest of the feature instance (latched until the feature ends). Turn the toggle off to use widgets.
- Views: `ActivityConfiguration` content = menu bar expanded card; `dynamicIsland` = compact/minimal/expanded for Dynamic Island Macs. Shared views in `Core/LiveActivity/LiveActivityViews.swift` (same file in the app and the extension). Both cards use native macOS controls only: SF Symbols without containers, `ProgressView`, circular icon buttons (Answer/Decline, End, Cancel) and small bordered transfer buttons (Accept/Reject, Show in Finder, Install, Retry/Dismiss) and semantic text styles, so they sit in the system-drawn menu bar surface like a built-in app. The call card shows the contact photo when one is cached, else caller initials on a disc. `AdbBle --snapshot-live-activity <png>` renders the design board.
- Buttons are `adbble://call|transfer?action=…` links dispatched by `AppDelegate`'s open-url handler. They cannot be App Intents: releases are ad-hoc/self-signed with no teamId, and linkd rejects AppIntents registration from unvalidated bundles (`requiresValidatedBundle`), so intent buttons never reach the app process.
- Starting needs the app in the foreground: `LiveActivityManager.requestInForeground` borrows focus for the synchronous `Activity.request`, restores the previous app and activation policy, tries accessory policy first and regular only if the system still refuses. A refused start is not retried for that call/transfer; while the toggle stays on there is no fallback card. `.targetMaximumExceeded` ends stale activities of that type and retries once.
- Caller photo: extension has no network; app writes a 96 px PNG atomically into `~/Library/Containers/in.sj010.adbble.mac.liveactivities/Data/Library/Application Support/LiveActivityArt/call-<hash>.png`. Content state carries the hash + `hasArt`; container exists only after the extension ran once, so the write retries while the call is live.
- Build: `scripts/mac-build.sh` picks an installed Xcode whose SDK has macOS 27.3 ActivityKit when the default toolchain is older; extension is a swiftc-built appex (`com.apple.widgetkit-extension`), sandboxed and signed before the app.

## Activity widgets, notices, and popover modes

Files: `App/Components/ActivityWidgetPanel.swift`, `App/Components/DeviceStorageCard.swift`, `App/MenuBarView.swift`, `App/AdbBleApp.swift`, `Core/LiveActivity/LiveActivityManager.swift`. Design: [ADR-0018](decisions/0018-activity-widgets-notices-and-popover-modes.md).

- `PopoverMode`: `.full` is the header plus notifications/device shade; `.mount` is `DeviceStorageCard` only; `.widgets` is `ActivityWidgetPanel(showsEmptyState: true)` only. `⌃⌘M` toggles storage mount and shows `.mount` (stays open when already `.mount` so the card can morph); `⌃⌘W` toggles `.widgets` closed/opens. Closing resets `.full`, the auto-opened flag, and notification presentation; it does not directly clear widget focus (an auto-opened `.widgets` close clears the pending focus request first, and the carousel consumes a request when applied or emptied). Battery flight animation runs only in `.full` without notifications.
- Device shade order: `ActivityWidgetPanel` → `telemetryCard` → `deviceClipboardCard` + `DeviceStorageCard`. Headless sync no longer morphs the storage card.
- `ActivityWidget.all` order: `call`, `transfer`, `headlessSync`, `media`, `noticeCaffeinate`, `noticePhoneUpdate`, `noticeError`. Each has a cheap `isActive` predicate, tint, and lazy view builder. Call/transfer active only while `!usesLiveActivities`; `headlessSync` active when `folderSyncBatch != nil` or GATT + headless + (`storageSyncActive || storageSyncDone`); `media` when GATT + `mediaState != nil`; caffeinate while `caffeinateExpiresAt != nil`; phone update unless `.idle`; error while `errorPresentation != nil`.
- Auto-open watcher: `previousActiveWidgetIDs` is baselined at launch (no launch popup). Only `autoOpen: true` widgets (`call`, `transfer`, `headlessSync`) open the popover on an inactive→active transition: closed popover sets `wasAutoOpenedPopover = true` and opens `.widgets` focusing the widget; already-open popover only sets `widgetFocus.requestedWidgetID` to jump the carousel without rebuilding. Auto-opened `.widgets` closes when the active set becomes empty; user-opened `.widgets` stays with `NoticeCard` `No active widgets` / `Calls, transfers, sync, media & notices appear here`. Media, caffeinate, phone-update, and error notices never auto-open.
- Carousel: single active widget renders alone; multiple use a horizontal viewport with a local scroll monitor on the hit view (two-finger/trackpad), axis lock, edge damping `0.25`, commit at `54` pt or `220` velocity, spring `response: 0.30, dampingFraction: 0.84`, scale `1 - dist * 0.032`, opacity `1 - dist * 0.35`, blur `dist * 1.6`, and a 44×2.5 elastic sliver indicator that cycles to the next widget on tap. Reduced Motion skips transforms/blur/gradient motion; index changes play a `.levelChange` haptic.
- Notices/TTLs: `AutoDismissModifier` pauses while hovered and restarts the full delay on exit; key/delay changes reset the task. Phone-update success 5 s (`Done`), failure 8 s (`Retry` only); transfer success 5 s (10 s when `installURL != nil` so `Install` remains), failure 8 s (`Retry` only); error notice 8 s (close button); in-flight update/transfer, awaiting-acceptance, and caffeinate notices have no TTL (caffeinate uses a 15 s `TimelineView` tick + `Stop`). Explicit dismiss and TTL expiry clear the owning state (`phoneUpdateState = .idle`, `errorText = nil`, `dismissTransfer()`).
- Transfer widget actions: progress/installing `Cancel`; awaiting acceptance `Accept` + `Reject`; succeeded `Install` (APK), `Finder` (incoming), or `Dismiss` (outgoing); failed `Retry`. Call widget: ringing green `Answer`/`Decline`, active red `End`, cached contact avatar by `contactHash`.
- Live Activities setting: `Settings > General > System` shows `Live Activities for calls & transfers` on macOS 27.3+ (default on; subtitle `Off uses the built-in widgets popover (⌃⌘W)`); compiled out under `NO_LIVE_ACTIVITIES`. `usesLiveActivities` is false pre-27.3 or under `NO_LIVE_ACTIVITIES`, else the toggle. While true, call/transfer widgets are suppressed; toggling off ends activities and widgets take over. Manager requires `activitiesEnabled && useLiveActivitiesForPills`. With the toggle on, disabling system Live Activities ends the current activity without a fallback and re-enabling can start it again for the same feature; a refused start or user-hidden activity stays latched (no pill/widget fallback) until that feature instance ends. Manager terminal self-end timings (succeeded no-install 6 s, succeeded install 60 s, failed 60 s) are separate from widget TTLs.
- Removed old UI: `AppNoticeBanner`, `CallPillPanel`, `CallPillShowcase`, `CallPillView`, `MenuBarPillPlacement`, `TransferPillPanel`, `TransferPillShowcase`, `TransferPillView`, drop-hint callbacks/beam in `StatusDropView`, and `--snapshot-pill`/`--snapshot-transfer` flags. `LiveActivityShowcase.swift` and `--snapshot-live-activity` remain.

## Notifications All tab and pins

Files: `Core/AppModel/AppModel+Notifications.swift`, `App/NotificationsTabView.swift`, `App/Components/ForwardedAppsSection.swift`, `App/Components/AppAllowPopover.swift`, `android/.../notify/NotificationForwarder.java`, `android/.../usage/UsageTracker.java`.

- The notifications tab's app filter strip ends with an `All` chip. Turning it on clears `notifFilterAppHash` and performs a lazy one-shot `GET /notif/active` (header spinner while loading); turning it off clears the list. `filteredNotifHistory` merges `notifHistory` + `otherActiveNotifs`, deduped by `notifKey`, newest first.
- All-view rows are view-only/muted (`isOtherActiveNotif`: opacity 0.80, eye indicator, no drag/swipe/context menu/reply/read). The route returns only visible non-ongoing, non-summary notifications for apps outside allowed/pinned forwarding, sorted newest, cap 40, with fields `nk,pkg,h,app,t,b,ts,sn` only (no images or reply/read metadata). HTTP falls back to L2CAP. Cleared when `All` turns off, the tab disappears, or GATT disconnects.
- Pinned apps: `topApps` sorts pinned first. Settings > Notifications & Media forwarded-app rows have pin/unpin buttons; `pinAppNotifications(pkg:allow:)` writes CB06 `0x05` `{h, pkg, pin}`, and Android `UsageTracker.setPackagePinned` allows pinned apps outside top-N (`isAppAllowed`). Subtitles prefix `Pinned · …`; filter chips show a pin glyph; `PinPhoneAppRow`/`AppAllowPopover` distinguish pinned (`Pinned`), auto-included top apps (checkmark `Allowed`), and unpinned (`Allow`). The media bar is removed from `NotificationsTabView`.

## Shared image auto-copy and clip Quick Look

- `autoCopySharedImage` (`Settings > Files > Incoming Shares > Auto-copy shared images`, subtitle `Single image ≤ 12 MB goes to clipboard`) defaults off, persists in Mac `UserDefaults`, syncs via CB06 `0x06`, and stores on Android as `adbble_prefs` `auto_copy_shared_image`. `ClipboardSyncActivity` uses the clipboard fast path only for a single `image/*` ≤ 12 MB when opted in; batches, larger images, and unknown-size URIs transfer normally. Mac→Android shares always go to `/sdcard/Download`. See [ADR-008](decisions/0008-bidirectional-share-flow.md).
- `DeviceLatestClipCard`'s specimen tile is a button calling `model.previewClipItem(item)` (help/accessibility `Quick Look`). Temp preview files live under `temporaryDirectory/adbble-ql` (`.webloc` for a single link, `.txt` otherwise; images use the file URL directly, fetching a missing image first). The Spotlight clipboard controller reuses `quickLookURL(for:)`. The card's radial glow and border, plus link/image action glass tints, use the thumbnail or link-preview image's `dominantBleedColor` when available; copied/saved confirmation states still use green.

## APK Quick Look, Finder icon, install

Files: `mac/APKQuickLook/{APKPreview,APKThumbnail}.swift`, `Core/APK/{ApkMetadata,ApkIconRenderer,ApkFinderIcons}.swift`.

- macOS 26: `.apk`=`public.archive.apk` (not `com.android.package-archive`; `public.zip-archive` conformance -> system previewer). QL extensions list `public.archive.apk`; app exports `public.data` only, else QL skipped.
- Preview: card subview of container. Replace `view` post-`loadView` -> "extension failed during preview".
- Two `.appex` via `scripts/mac-build.sh` like `AdbBleShare.appex` (sandbox entitlements; else PlugInKit rejects), individually signed pre-app; plists use app version.
- UTI `com.android.package-archive` (`mac/Resources/Info.plist`) -> Finder shows `.apk`, no Android tooling. Card: icon, label, package, version, SDK levels, ABIs, signing schemes, size, DEX/permission counts.
- Icon: legacy: 1 bitmap edge-to-edge. Adaptive: `<background>` (image/`resources.arsc` colour) + `<foreground>` separate, launcher-stacked. Never pixel-crop. Vector: render art. No usable/unreadable icon -> letter tile (colour: package name). Never blank.
- Finder icon: macOS 26 QL thumbnail in card -> corner-only art. `ApkFinderIcons` stamps custom icon (`NSWorkspace.setIcon`) on all `.apk` in `~/Downloads`+`~/Desktop`; `ApkIconWatcher` (`AdbBleApp`) stamps new files. No menu/dialog. Thumbnail extension: unstamped folders only.
- Parse bounded/read-only, names only (manifest/arsc/icon/dex/lib). No extraction/network/Android SDK. `ZipArchive` caps entry count + per-entry compressed/uncompressed sizes pre-allocation.
- Default opener: `CFBundleDocumentTypes` (`LSHandlerRank Owner`, both `.apk` UTIs) + one-time `LSSetDefaultRoleHandlerForContentType` (`AdbBleApp`, `didClaimAPKDefaultHandler`; Get Info choice sticks). Export-only loses: Keka wins via `public.zip-archive`.
- Install: double-click/Open With -> `application(_:open:)` URL -> `AppModel.installAPK(_:)`. ADB pre-check (`dumpsys package` installed `versionCode`): same-or-newer already on phone flashes the succeeded card (auto-clears; activity widget or Live Activity depending on `usesLiveActivities`) with no Sending/Installing, then opens single-app mirror; absent/older/unknown/ADB-down runs the full flow. Widget/Live Activity `Sending` during share-engine PUT `/Download`; CB04 `0x0B` (`[0x0B][path]`, reply `[0x0B][0x00|0x01+err]`) -> Shizuku `pm install -r -g` (`Installing…`, no cancel, phone temp deleted) -> succeeded/failed card -> app opens in single-app mirror. Retry reinstalls; never silent. Blocked during transfer; screen-off OK.
- Confirm (Android): `installApkFromTransfer` posts `Installed`/`Updated` (handover; tap opens app). Shizuku `pm install` -> null installer; `PACKAGE_ADDED/REPLACED` accepts null/shell only. Play/manual silent; own package skipped.
- Preflight `ApkMetadata.requiredSplitTypes`: Play base requiring `__abi` splits, no native libs -> widget/Live Activity fail-fast. Splits absent; no `.apks` multi-install yet.

## Storage mount traps

Files: `Storage/{PhoneFs,WebDavServer,StorageMount}.swift`, `AppModel+Storage.swift`, `transfer/FsServer.java`. CB04 `0x08`/`0x09` start/stop, reply `[0x08][port 2B][IPv4 4B][token]`. [ADR-007](decisions/0007-native-mac-storage-mount-via-webdav-and-ble.md).

- Phone verbs only: `/fs/list|stat|raw(+Range)|mkdir|move`, `/dev/info` (capacity/model/OS/RAM); sandboxed `/sdcard`. `Handler` idle-stops 5 min/on disconnect, no wake lock.
- Mac: WebDAV verbs/keep-alive/LOCK/`NetFSMountURLSync` (`guest:` URL + `UIOption: NoUI`). Trap: `PUT CL:0` -> `LOCK` -> body `PUT`, same socket unframed; stay open + retain uploads, else ~64 KB stall.
- PUT body -> temp/file `write(2)`. Never `FileHandle.write(contentsOf:)` (slice backing retained: 128 MB upload = +128 MB RSS). 256 KB buffer = sole copy. Unmount quit/sleep.
- UI `DeviceStorageCard.swift` (not settings): glass mount/reveal/refresh, capacity ring, peak/RAM/root pills. `/Volumes/127.0.0.1` excluded.
- Wi-Fi pill: best throughput (`transferRate` >=512 KB, >=50 ms/direction at `fs.stream`/`fs.write`; loopback excluded). Max in `UserDefaults` (LAN IP+model). Refresh never reprices; no phone counters/polling.

## Agent search/control + share traps

[ADR-009](decisions/0009-ai-agentic-local-cli-control.md) (control/CLI), [ADR-008](decisions/0008-bidirectional-share-flow.md) + [ADR-010](decisions/0010-phone-to-mac-webdav-share.md) (share). Usage: `skills/adbble/SKILL.md`.

- `files.list/find/stat`: bounded Mac BFS over `PhoneFs.list()`, no new verb/mount. Caps/pre-prune/cache: ADR-009. Content: `SKILL.md` recipe (capped share -> local inspect); never phone OCR/scan. `fd` on mount: external only, app never spawns.
- `control.sock`: `start()` rebinds on unlink/theft (live listener; bind-time inode ID, Darwin fd `fstat` useless). Wake+activate+30 s periodic while ON. Foreign listener: stand down. `stop()`: own inode only.
- Share: 1 phone slot; new batch replaces+deletes old. Metadata RAM, bytes disk (`/sdcard` zero-copy else cache). Phone->Mac: CB04 `0x0A`=`[0x0A][count]` only; `GET /share`, `GET /share/<id>` via existing `FsServer`; download deletes phone-side. Mac->phone: wake `FsServer` (`0x08`), `mkdir /Download` + `PUT /fs/raw`, folders recurse. No offline queue; error -> widget/Live Activity retry.
- Batch (both sides): snake `<adj>_<noun>_<yyyyMMdd_HHmmss>` (multi only; single unchanged; lists in `batchFolderName`/`ShareStore.defaultBatchName`). Only clipboard copies sync images; single shared `image/*` <=12 MB uses `pushManualImage` only when `autoCopySharedImage` is ON (default OFF), else transfer.

## Design records

- [ADR-001](decisions/0001-passive-ble-beacon-and-lazy-connection-gating.md) passive beacon/gating
- [ADR-002](decisions/0002-mac-side-clipboard-screen-gate.md) screen gate
- [ADR-003](decisions/0003-adb-endpoint-over-ble-not-mdns.md) BLE endpoint, not mDNS
- [ADR-004](decisions/0004-mac-owned-adb-lifecycle.md) Mac-owned ADB lifecycle
- [ADR-005](decisions/0005-shizuku-for-wireless-adb.md) Shizuku for wireless ADB
- [ADR-006](decisions/0006-tiered-android-clipboard-sync.md) tiered sync, offline queue
- [ADR-007](decisions/0007-native-mac-storage-mount-via-webdav-and-ble.md) WebDAV/BLE mount
- [ADR-008](decisions/0008-bidirectional-share-flow.md) bidirectional share
- [ADR-009](decisions/0009-ai-agentic-local-cli-control.md) agentic CLI control
- [ADR-010](decisions/0010-phone-to-mac-webdav-share.md) phone->Mac WebDAV/LAN
- [ADR-011](decisions/0011-mac-to-phone-stream-offer-and-media-mirror.md) stream/mirror
- [ADR-012](decisions/0012-native-scrcpy-mirror-window.md) scrcpy mirror
- [ADR-013](decisions/0013-scrcpy-control-input-and-uhid-keyboard.md) UHID input/Enter
- [ADR-014](decisions/0014-native-scrcpy-clipboard-while-mirroring.md) scrcpy clipboard
- [ADR-015](decisions/0015-mirror-mic-forwarding-and-demand-gating.md) mirror mic forwarding + demand gating
- [ADR-016](decisions/0016-single-app-mirror-on-virtual-display.md) single-app mirror on virtual display
- [ADR-017](decisions/0017-browser-link-timestamps-without-applescript.md) browser link timestamps without AppleScript
- [ADR-018](decisions/0018-activity-widgets-notices-and-popover-modes.md) activity widgets, notices, popover modes
