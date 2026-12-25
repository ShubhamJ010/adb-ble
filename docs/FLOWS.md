# Flows

Payloads: [PROTOCOL.md](PROTOCOL.md). Modules: [ARCHITECTURE.md](ARCHITECTURE.md).

## Discovery, handshake, keepalive recovery

```mermaid
sequenceDiagram
    participant M as macOS AppModel + BleLink
    participant P as Android AdbBleService + BleAdbServer
    participant G as Android BleClipboardServer (GATT)

    Note over M,P: 1. Passive discovery. Phone stays cheap
    P->>P: Low-power TX 0xADB0 (0.0.0.0:0)
    M->>M: Scan 0xADB0, App Nap held off
    M->>G: didDiscover -> connectGatt()
    G-->>P: onConnected -> stop 0xADB0, start telemetry and monitors
    M->>G: Discover CB00 (CB01..CB07), subscribe notify
    M->>G: CB06 0x17 {name: MacName}
    G-->>M: CB04 [status, port, ip] + CB07 telemetry

    Note over M,G: 2. Liveness. 12s interval, 10s deadline
    loop Every 12s while GATT ready
        M->>G: Write CB04 [0x06] withResponse
        alt Link alive
            G-->>M: ATT write response. Misses reset to 0
        else 3 silent misses, about 35s
            M->>M: invalidateDeadLink("keepalive timeout")
        end
    end

    Note over M,G: 3. Failed op and half-open recovery
    M->>G: Write CB03 or image port fails
    M->>M: Park 1 op in pendingReconnectRetry
    M->>M: Backoff 1, 2, 5, 10, 30, 60s, then 60s slow probe
    P-->>M: 0xADB0 beacon returns
    M->>G: GATT ready
    M->>G: Replay parked op once. Second fail shows the error
```

## Link state machine

```mermaid
stateDiagram-v2
    [*] --> Probing : wantsLiveLink and Bluetooth on
    Probing --> Connected : didDiscover, CB01..CB07 ready
    Probing --> Backoff : probe timeout
    Connected --> Connected : CB04 0x06 ack or GATT write ok
    Connected --> Reconnecting : 3 keepalive misses, disconnect, or write timeout
    Reconnecting --> Backoff : Park failed op, max 1 slot
    Backoff --> Probing : Wait 1s, 2s, 5s, 10s, 30s, 60s
    Backoff --> Sleeping : Chain exhausted
    Sleeping --> Probing : Slow probe every 60s
    Probing --> Connected : Reconnected, reset step, replay parked op
```

## ADB on demand

```mermaid
sequenceDiagram
    participant M as macOS AppModel
    participant G as Android GATT (CB04)
    participant S as Shizuku / AdbWifi
    participant A as Mac adb server

    Note over M: Task needs ADB, for example an APK update
    alt ADB already connected
        M->>A: Reuse the live transport
    else ADB not connected
        M->>G: CB04 [0x01]
        G->>S: Check Shizuku, Wi-Fi transport, adb_wifi_enabled
        S->>S: Enable wireless debugging
        S-->>G: IP and dynamic port
        G-->>M: CB04 [status, port, ip]
        M->>A: adb connect ip:port
        opt First connect fails
            M->>G: CB04 [0x01] again for a fresh port
            M->>A: adb connect once more
        end
    end
    M->>A: Run one task on the serial
    M->>A: adb disconnect
    M->>A: adb kill-server
    M->>G: CB04 [0x03], disable wireless debugging
```

## Clipboard, images, notifications

```mermaid
sequenceDiagram
    participant M as macOS App
    participant G as Android GATT (CB01..CB07)
    participant H as ClipImageServer (HTTP)
    participant L as L2capAssetServer (BLE CoC)

    Note over M,G: Clipboard text
    G-->>M: Notify CB01, phone copy reaches the Mac pasteboard
    alt Gate on and phone screen off (CB07 scr=false)
        M->>M: Hold newest clip in one slot, no CB03, no upload
    else Gate off or screen on
        M->>G: Write CB03, Mac copy to phone (handover if link down)
    end
    G-->>M: CB07 scr=true, Mac sends the held clip
    M->>H: GET /clip/history?sinceSeq&sinceTs&limit (CBOR delta page, L2CAP fallback)

    Note over M,L: Images and notification assets
    G-->>M: Notify CB05 [0x01, port, size, sha256, psm, seq, last_copied_at_ms]
    alt LAN Wi-Fi reachable
        M->>H: GET /clip/image or /app/* with X-Phone-Token
    else Wi-Fi unavailable
        M->>L: BLE L2CAP CoC GET /clip/image or /app/*
    end
    M->>G: Write CB05 [0x02], notify [0x03, port, psm, token]
    M->>H: POST /clip/image, or L2CAP fallback
```

## Stream offer and media mirror

```mermaid
sequenceDiagram
    participant M as macOS AppModel + MacStreamServer
    participant G as Android AdbBleService (CB06)
    participant P as Phone player / browser

    Note over M,P: Manual: Device tab stream button (local players), or adbble stream
    M->>M: Scan running local players (lsof)
    alt Local file
        M->>M: Start MacStreamServer, token in path
        M->>M: pos = explicit, else mirror posSec when title matches file
        M->>G: CB06 0x18 {url, title, pos, mime=video/*}
        G->>G: Post STREAM_ID banner on handoverExecutor (never BLE thread)
        P->>G: Tap banner
        G->>M: CB06 0x0F opened
        G->>P: ACTION_VIEW + position Int ms + title extras, #t= fragment
        P->>M: GET /stream/<token>/<name> with Range
        M->>M: First GET marks opened, re-arms idle (streamIdleMinutes) per GET
    else Copied browser video link (Mac -> phone)
        M->>M: stampCopiedLinkIfPlaying (YouTube ?t=s; other sites via 0x18 hint)
        M->>G: CB03 text + optional CB06 0x18 {url, title, pos, mime=text/html}
        G->>G: Cancel STREAM_ID, update LINK_ID ("Resume m:ss" / "Open · m:ss" + preview)
    end
    Note over M,G: Untapped local offer dies at streamOfferTTLMinutes. Mac resume
    Note over M,G: cancels an untapped auto offer (0x19) when streamCancelOnResume is on.

    Note over M,P: Mirror: MediaRemote change events only, no polling
    M->>M: Helper emits info; posSec extrapolated at reported rate
    M->>G: CB06 0x1A {track, artist, playing, pos, dur} on change
    G->>P: MacMediaNotifier media notification
    P->>G: Play/pause/next/prev on the mirror session
    G->>M: CB06 0x0E {cmd}
    M->>M: MediaRemote command to the Mac app
```

Auto-handover: play-to-pause/CoreAudio watcher scans paused player/tab, offers it. Toggle-on arms one-shot check on helper's next emit: already-paused offers immediately. Echoes (phone media in Mac Now Playing via `MacNowPlayingBridge`, matching title+artist) gated nil at entry: never stashed as Mac media, re-mirrored, handover-driving.

[ADR-011](decisions/0011-mac-to-phone-stream-offer-and-media-mirror.md).

## Clipboard routing

Android 10+ blocks background clipboard access. `AdbBleService` tries three paths in order: [ADR-006](decisions/0006-tiered-android-clipboard-sync.md).

| Tier | Condition | Phone to Mac | Mac to phone |
|------|-----------|--------------|--------------|
| 1 | Shizuku hooked | Watch updates history; `CB01` pull live | Direct/Shizuku write |
| 2 | No Shizuku, overlay granted | `ClipboardSyncActivity`: focus, read, parked `CB01` answered <=2.5 s | Same activity writes focused; image via `ClipFileProvider` |
| 3 | Neither | `CB01`: history-cache answer; notification hints Shizuku/overlay | Write waits; later manual copy unsuppressed |

Manual doors skip tiers: tile/share call `ClipboardSyncActivity` (no permission needed), queue newest while Mac away.

Echo suppressed once: `ClipboardEchoGuard` 1 text + 1 SHA-256 slot, 3000 ms. Mac-pushed clip never bounces.

## Activity widgets, notices, and popover modes

[ADR-018](decisions/0018-activity-widgets-notices-and-popover-modes.md).

```mermaid
sequenceDiagram
    participant P as Phone events / user
    participant M as macOS AppModel
    participant W as ActivityWidgetPanel
    participant A as AppDelegate popover

    Note over M: ActivityWidget.all order: call, transfer, headlessSync, media, noticeCaffeinate, noticePhoneUpdate, noticeError
    P->>M: call / transfer / headless sync / notice state changes
    M->>M: diff active IDs vs previousActiveWidgetIDs (baselined at launch)
    alt autoOpen widget enters (call, transfer, headlessSync)
        A->>A: widgetFocus.requestedWidgetID = id
        alt popover closed
            A->>A: wasAutoOpenedPopover = true; showPopover(mode: .widgets)
        else popover already open
            W->>W: jump carousel to focused widget without rebuild
        end
    end
    alt auto-opened .widgets and active widget set becomes empty
        A->>A: closePopover()
    end
    Note over A: PopoverMode: .full header+shade, .mount DeviceStorageCard, .widgets ActivityWidgetPanel only
    Note over A: ⌃⌘M toggles mount and shows .mount; ⌃⌘W toggles .widgets closed/opens; close resets .full + auto-open flag + notifications (auto-opened close clears pending widget focus first)
    W->>W: one active card alone; multiple -> horizontal carousel (scroll monitor, axis lock, edge damping 0.25)
    W->>M: call Answer/Decline/End, transfer Cancel/Accept/Reject/Install/Finder/Retry/Dismiss, caffeinate Stop
    M-->>W: state update; notice TTL starts unless hovered (hover pauses, leaving restarts full delay)
    W->>M: TTL expiry / dismiss clears owning state (update idle, error nil, dismissTransfer)
```

| Widget | Auto-dismiss |
|--------|--------------|
| Phone app update in flight | None |
| Phone app update succeeded / failed | 5 s / 8 s |
| Error notice | 8 s |
| Transfer progress, installing, awaiting acceptance | None |
| Transfer succeeded | 5 s; 10 s when `installURL != nil` |
| Transfer failed | 8 s |
| Caffeinate notice | None (15 s countdown tick, Stop button) |

- Auto-open only for `call`, `transfer`, and `headlessSync`; media/caffeinate/phone-update/error notices never auto-open. User-opened `.widgets` stays open with `No active widgets` when nothing is active.
- Carousel: single active widget renders alone; multiple use horizontal viewport, local two-finger/trackpad scroll monitor on the hit view, axis lock, edge damping 0.25, commit 54 pt or 220 velocity, spring response 0.30 / damping 0.84, scale/opacity/blur transforms; Reduce Motion skips transforms/blur/gradient; index change plays `.levelChange` haptic.
- Live Activities: `usesLiveActivities` true suppresses call/transfer widget cards. Settings > General > System `Live Activities for calls & transfers` default on, only shown on macOS 27.3+, compiled out under `NO_LIVE_ACTIVITIES`. Turning it off ends activities and widgets take over. On 27.3+ with the toggle on, disabling system Live Activities ends the current activity without a pill or widget fallback (re-enabling can start it again for the same feature); a refused start or user-hidden activity stays latched with no fallback until that feature instance ends (toggle off to use widgets). Manager terminal ends are 6 s (succeeded, no install), 60 s (succeeded with install), 60 s (failed), separate from widget TTLs.
- Headless sync: `headlessSync` active while GATT + headless + (`storageSyncActive || storageSyncDone`); `recordStorageSync` marks Done after 5 s quiet (default) and clears 10 s later. `DeviceStorageCard` no longer morphs.

## Notifications All tab and pins

```mermaid
sequenceDiagram
    participant M as macOS AppModel + NotificationsTabView
    participant U as Android UsageTracker
    participant G as Android AdbBleService / NotificationForwarder
    participant H as ClipImageServer (HTTP) / L2CAP CoC

    Note over M: Settings > Notifications & Media forwarded-app pin/unpin
    M->>G: CB06 0x05 {h, pkg, pin}
    G->>U: setPackagePinned(pkg, pin) + rerank
    U-->>G: pinned apps allowed outside top-N
    G-->>M: config refresh (topApps with pin flag; pinned sorted first)

    Note over M: Notifications tab app strip last chip "All"
    M->>M: setNotifShowAll(true) clears app filter, starts one-shot fetch
    M->>H: GET /notif/active (X-Phone-Token; HTTP then L2CAP fallback)
    H->>G: snapshotNonAllowedActiveCbor()
    G-->>H: visible non-ongoing, non-summary rows, newest first, cap 40
    H-->>M: CBOR array (nk,pkg,h,app,t,b,ts,sn; no images/reply/read)
    M->>M: merge notifHistory + otherActiveNotifs, dedupe notifKey, newest first
    M->>M: rows view-only/muted (0.80 opacity, eye; no swipe/drag/reply/read)
    Note over M,G: All off, tab disappear, or GATT disconnect clears otherActiveNotifs
```
