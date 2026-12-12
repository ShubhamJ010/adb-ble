# Flows

Sequences behind the link. Payloads in [PROTOCOL.md](PROTOCOL.md), modules in [ARCHITECTURE.md](ARCHITECTURE.md).

## Discovery, handshake, keepalive recovery

```mermaid
sequenceDiagram
    participant M as macOS AppModel + BleHandshake
    participant P as Android AdbPortService + BleAdbServer
    participant G as Android BleClipboardServer (GATT)

    Note over M,P: 1. Passive discovery. Phone stays cheap
    P->>P: Low-power TX 0xADB0 (0.0.0.0:0)
    M->>M: Scan 0xADB0, App Nap held off
    M->>G: didDiscover -> connectGatt()
    G-->>P: onConnected -> stop 0xADB0, start telemetry and monitors
    M->>G: Discover CB00 (CB01..CB07), subscribe notify
    M->>G: CB06 0x17 {name: MacName}
    G-->>M: CB04 [status, port, ip] + CB07 telemetry

    Note over M,G: 2. Liveness. 12s interval, 4s deadline
    loop Every 12s while GATT ready
        M->>G: Write CB04 [0x06] withResponse
        alt Link alive
            G-->>M: ATT write response. Misses reset to 0
        else 2 silent misses, about 24s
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
    Connected --> Reconnecting : 2 keepalive misses, disconnect, or write timeout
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
    M->>G: Read CB02, history ring, RS 0x1E delimited

    Note over M,L: Images and notification assets
    G-->>M: Notify CB05 [0x01, port, size, sha256, psm]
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
    participant G as Android AdbPortService (CB06)
    participant P as Phone player / browser

    Note over M,P: Manual: Device tab stream button, or adbble stream
    M->>M: Scan running players (lsof), else active browser tab
    alt Local file
        M->>M: Start MacStreamServer, token in path
        M->>M: pos = explicit, else mirror posSec when title matches file
        M->>G: CB06 0x18 {url, title, pos, mime=video/*}
    else Web page
        M->>G: CB06 0x18 {url, title, pos, mime=text/html}
    end
    G->>G: Post banner on handoverExecutor (never the BLE thread)
    P->>G: Tap banner (or Copy, web offers only)
    G->>M: CB06 0x0F opened, or {dismissed:true} on Copy
    G->>P: ACTION_VIEW + position Int ms + title extras, #t= fragment
    opt Local file
        P->>M: GET /stream/<token>/<name> with Range
        M->>M: First GET marks opened, re-arms idle 5 min per GET
    end
    Note over M,G: Untapped offer dies at 2 min. Mac resume cancels
    Note over M,G: an untapped auto offer (0x19). Copy cancels at once.

    Note over M,P: Mirror: MediaRemote change events only, no polling
    M->>M: Helper emits info; posSec extrapolated at reported rate
    M->>G: CB06 0x1A {track, artist, playing, pos, dur} on change
    G->>P: MacMediaNotifier media notification
    P->>G: Play/pause/next/prev on the mirror session
    G->>M: CB06 0x0E {cmd}
    M->>M: MediaRemote command to the Mac app
```

Auto-handover watches the same edges: a play-to-pause transition (or the
CoreAudio watcher) scans for a paused player/tab and offers it. Enabling the
toggle arms a one-shot check against the helper's next emit, so toggling on
while already paused offers without waiting for the next pause. Helper
emits that are echoes of phone media mirrored into Mac Now Playing by
`MacNowPlayingBridge` (matching phone media title + artist) are gated to
nil at entry: they never stash as Mac media, re-mirror, show the stream
button, or drive handover edges.

Source: [ADR-011](decisions/0011-mac-to-phone-stream-offer-and-media-mirror.md).

## Clipboard routing

Android 10 and later block background clipboard access, so `AdbPortService` tries three paths in order. Source: [ADR-006](decisions/0006-tiered-android-clipboard-sync.md).

| Tier | Condition | Phone to Mac | Mac to phone |
|------|-----------|--------------|--------------|
| 1 | Shizuku hooked | Background watch updates history, `CB01` pull reads live | Direct or Shizuku write |
| 2 | No Shizuku, overlay granted | `ClipboardSyncActivity` takes focus, reads, answers the parked `CB01` within 2.5 s | Same activity writes while focused, image clip through `ClipFileProvider` |
| 3 | Neither | `CB01` answers from history cache, notification hints at Shizuku or overlay | Write waits. A later manual copy is not suppressed |

Manual doors skip the tiers. Tile and share sheet call `ClipboardSyncActivity`, need no special permission, and queue the newest item while the Mac is away.

Echoes are suppressed once. `ClipboardEchoGuard` holds one text slot and one SHA-256 slot for 3000 ms, so a Mac-pushed clip never bounces back.
