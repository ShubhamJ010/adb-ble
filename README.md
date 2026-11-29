<p align="center">
  <img src="docs/assets/icon.png" alt="ADB BLE" width="112" height="112" />
</p>

<h1 align="center">adb-ble</h1>

<p align="center">
  Headless Android BLE GATT daemon + macOS menubar app: clipboard, images, notifications, media/calls, telemetry, on-demand wireless ADB.
</p>

## Core Flow (TL;DR)

* **Central-only Mac (`0xADB0`)**: Phone passively advertises `0xADB0` (`0.0.0.0:0`) while disconnected; Mac scans + owns GATT connect, keepalive, and reconnect.
* **Connection-gated phone**: When Mac disconnects, Android stops telemetry, notification receivers, screenshot observer, HTTP/L2CAP servers, and Shizuku refreshes.
* **Self-healing link**: `12s` `CB04` `0x06` keepalive catches half-open drops in ~24s -> backoff `1s -> 2s -> 5s -> 10s -> 30s -> 60s` -> `60s` slow probe -> replays 1 parked op on reconnect.
* **Screen-gated Mac -> phone clips**: With `Copy Only When Screen On` (off by default), the Mac holds the newest clip in one slot while the phone screen is off, so no `CB03` write and no image upload happen. The clip goes out the moment the phone reports its screen awake over `CB07` telemetry.
* **Dual asset transport**: Images & notification assets stream over LAN HTTP with auth token, or **BLE L2CAP CoC** when Wi-Fi is unavailable.
* **On-demand ADB**: `CB04` `0x01` wakes Shizuku -> resolves dynamic `adb_wifi` port -> Mac runs `adb connect`.

---

## Flows & Diagrams

### 1. Discovery, GATT Handshake & Keepalive Recovery

```mermaid
sequenceDiagram
    participant M as macOS AppModel + BleHandshake
    participant P as Android AdbPortService + BleAdbServer
    participant G as Android BleClipboardServer (GATT)

    Note over M,P: 1. Passive Discovery (Phone stays cheap)
    P->>P: Low-power TX 0xADB0 (0.0.0.0:0)
    M->>M: Scan 0xADB0 (ProcessInfo App Nap off)
    M->>G: didDiscover -> connectGatt()
    G-->>P: onConnected -> stop 0xADB0, start telemetry/monitors
    M->>G: Discover CB00 (CB01..CB07), subscribe notify
    M->>G: CB06 0x17 {"name": MacName}
    G-->>M: CB04 [status, port, ip] + CB07 telemetry

    Note over M,G: 2. Liveness Keepalive (12s interval, 4s deadline)
    loop Every 12s while GATT ready
        M->>G: Write CB04 [0x06] (withResponse)
        alt Link alive
            G-->>M: ATT Write Response (misses = 0)
        else 2 silent misses (~24s)
            M->>M: invalidateDeadLink("keepalive timeout")
        end
    end

    Note over M,G: 3. Failed Op + Half-Open Recovery
    M->>G: Write CB03 / Image Port fails
    M->>M: Park 1 op in pendingReconnectRetry
    M->>M: Backoff 1,2,5,10,30,60s -> 60s slow probe
    P-->>M: 0xADB0 beacon returns
    M->>G: Reconnect GATT ready
    M->>G: Replay parked op once (2nd fail -> show error)
```

### 2. Smart Link & Keepalive State Machine

```mermaid
stateDiagram-v2
    [*] --> Probing : wantsLiveLink & BT on
    Probing --> Connected : didDiscover -> CB01..CB07 ready
    Probing --> Backoff : 10s probe timeout
    Connected --> Connected : CB04 0x06 ack / GATT write ok (misses=0)
    Connected --> Reconnecting : 2 keepalive misses / disconnect / write timeout
    Reconnecting --> Backoff : Park failed op (max 1 slot)
    Backoff --> Probing : Wait 1s, 2s, 5s, 10s, 30s, 60s
    Backoff --> Sleeping : Chain exhausted
    Sleeping --> Probing : Slow probe every 60s
    Probing --> Connected : Reconnected -> reset step=0 + replay parked op
```

### 3. Clipboard, Image (HTTP / L2CAP), Notifications & ADB

```mermaid
sequenceDiagram
    participant M as macOS App
    participant G as Android GATT (CB01..CB07)
    participant H as ClipImageServer (HTTP)
    participant L as L2capAssetServer (BLE CoC)
    participant S as Shizuku / AdbWifi

    Note over M,G: Clipboard Text
    G-->>M: Notify CB01 (Phone copy -> Mac pasteboard)
    alt Gate on & phone screen off (CB07 scr=false)
        M->>M: Hold newest clip in one slot (no CB03, no upload)
    else Gate off or screen on
        M->>G: Write CB03 (Mac copy -> Phone stage/handover)
    end
    G-->>M: CB07 telemetry scr=true -> Mac sends the held clip
    M->>G: Read CB02 (History ring, RS \x1E delimited)

    Note over M,L: Images & Notification Assets
    G-->>M: Notify CB05 [0x01, port, size, sha256, psm]
    alt LAN Wi-Fi reachable
        M->>H: GET /clip/image or /app/* (Bearer token)
    else Wi-Fi unavailable
        M->>L: BLE L2CAP CoC (psm) GET /clip/image or /app/*
    end
    M->>G: Write CB05 [0x02] -> Notify [0x03, port, psm, token]
    M->>H: POST /clip/image (or L2CAP fallback)

    Note over M,S: Notifications, Media & On-Demand ADB
    G-->>M: Notify CB06 (Notifs, calls, media, screen, low battery)
    M->>G: Write CB06 (Reply, mark read, dismiss, media cmd, app config)
    M->>G: Write CB04 [0x01] -> Enable wireless ADB via Shizuku
    S-->>G: IP + dynamic port -> Notify CB04 -> Mac runs adb connect
```

---

## Architecture

```mermaid
graph TD
    subgraph macOS ["macOS (SwiftUI MenuBarExtra - 4 Tabs)"]
        UI["MenuBarView (Device, Alerts, Clip, Settings)"]
        Model["AppModel (SmartLink, Clipboard, Images, Notifs, Device)"]
        BLE_Mac["BleHandshake (Central-only, Keepalive, 1-slot Retry)"]
        L2_Mac["L2capClient (BLE CoC HTTP-over-L2CAP)"]
        Notif_Mac["ClipboardNotifier + NotificationForwarder + MacNowPlayingBridge"]
        ADB_Run["AdbRunner (Non-shell adb process)"]

        UI --> Model
        Model --> BLE_Mac
        Model --> L2_Mac
        Model --> Notif_Mac
        Model --> ADB_Run
    end

    subgraph Android ["Android (Headless Daemon - Gated on Mac Link)"]
        Boot["BootReceiver + RestartReceiver + AdbTileService"]
        Service["AdbPortService (Foreground Service)"]
        Beacon["BleAdbServer (Passive 0xADB0 + Tile Burst)"]
        GATT["BleClipboardServer (GATT CB00: CB01-CB07)"]
        HTTP["ClipImageServer + MiniHttpServer (Token Auth)"]
        L2_And["L2capAssetServer (BLE CoC Fallback)"]
        Assets["NotifAssets + AssetStore (Lazy Decode, No Icon LRU)"]
        Monitors["ClipboardMonitor + NotificationForwarder + DeviceTelemetryMonitor"]

        Boot --> Service
        Service --> Beacon
        Service --> GATT
        Service --> HTTP
        Service --> L2_And
        Service --> Monitors
        HTTP --> Assets
        L2_And --> Assets
    end

    BLE_Mac <-->|"0xADB0 Beacon / GATT CB01-CB07"| GATT
    BLE_Mac <-->|"0xADB0 Scan"| Beacon
    Model <-->|"LAN HTTP (Token Auth)"| HTTP
    L2_Mac <-->|"BLE L2CAP CoC (PSM)"| L2_And
    ADB_Run -.->|"Wireless ADB TCP"| Android
```

---

## Wire Protocol

### Discovery & GATT Characteristics (`ADBB0000-CB00-4400-8000-ADB0CB000001`)

| Type | Dir | UUID / ID | Payload | Notes |
|------|-----|-----------|---------|-------|
| **Beacon** | Phone -> Mac | `0xADB0` | 6B `[IPv4(4B)][Port(2B BE)]` | Passive `LOW_POWER` advertises `0.0.0.0:0` when disconnected; stops on GATT connect; QS tile tap triggers brief `BALANCED`/`HIGH` burst |
| **Latest Clip** | Phone -> Mac | `…CB01…` | UTF-8 | Read / Notify on phone copy (clamped 2000B with `…`) |
| **History** | Phone -> Mac | `…CB02…` | `\x1E`-delimited UTF-8 | Top 10 items from RAM ring (`<=2000B` each); `\x1E` preserves multiline clips (`\n` fallback) |
| **Write Clip** | Mac -> Phone | `…CB03…` | UTF-8 | Write with response; stages handover banner on disconnect |
| **ADB Control** | Bidir | `…CB04…` | Byte cmd / 7B status | Write ops below; Read/Notify `[status(1B)][port(2B BE)][ip(4B)]` |
| **Image Sync** | Bidir | `…CB05…` | Binary frame | Notify `0x01` `[port(2B)][size(4B)][sha256(32B)][psm(2B)]`; `0x03` `[port(2B)][psm(2B)][token]` |
| **Notif / Media / Name** | Bidir | `…CB06…` | CBOR / `[0x80][seq][idx][total]` | Chunked above ATT MTU; direct read returns raw CBOR config map (`0xA0..0xBF`) |
| **Telemetry** | Phone -> Mac | `…CB07…` | CBOR map | Battery %, charging, ringer mode, active notif count, screen awake (`scr`, drives the clipboard screen gate), app version (`vc`, `ver`), access flags (`perm`: `bt`, `notif`, `listener`, `usage`, `shizuku`, `battery`, `media`) |

### Control Opcodes (`CB04`, `CB05`, `CB06`)

| Char | Opcode | Direction | Action |
|------|--------|-----------|--------|
| `CB04` | `0x01` | Mac -> Phone | Enable/resolve wireless ADB via Shizuku |
| `CB04` | `0x02` | Mac -> Phone | Refresh ADB capability + Wi-Fi IP/port |
| `CB04` | `0x03` | Mac -> Phone | Disable wireless ADB |
| `CB04` | `0x04` / `0x05` | Mac -> Phone | Mac ADB connected / disconnected feedback (updates Android notification & QS tile) |
| `CB04` | `0x06` | Mac -> Phone | **Keepalive ping** (`12s` interval, `4s` timeout, `2` misses -> link reset); phone logs debug & returns immediately |
| `CB04` | `0x07` | Mac -> Phone | **Pair proof**: 8-byte token written over ADB at setup; sent first on every GATT ready, phone ignores other control opcodes until it matches |
| `CB05` | `0x02` | Mac -> Phone | Request HTTP + L2CAP push port & auth token (`0x03` reply) |
| `CB05` | `0x04` / `0x05` | Mac -> Phone | Toggle Auto-Sync Screenshots / Sync Clipboard Images (`[op, 0\|1]`) |
| `CB06` | `0x03`–`0x06` | Mac -> Phone | Refresh top-N apps (`0x03`), toggle app (`0x04`), pin app (`0x05`), config flags (`0x06`) |
| `CB06` | `0x14`–`0x17` | Mac -> Phone | Grant perms (`0x14`), clear notifs (`0x15`), query screen (`0x16`), send Mac name (`0x17`) |
| `CB06` | `0x01`, `0x06`–`0x0C`, `0x20` | Phone -> Mac | Notif (`0x01`), batch (`0x06`), delta (`0x07`), remove (`0x08`), call (`0x09`), media (`0x0A`), screen (`0x0B`), low battery (`0x0C`), config (`0x20`) |

---

## Link Reliability & Android Power Rules

| Component | Behavior | Purpose |
|-----------|----------|---------|
| **Keepalive (`BleHandshake`)** | `CB04` `0x06` every `12s`, `4s` timeout, `2` misses | Catches half-open GATT in ~24s; any ok GATT write resets `keepaliveMisses = 0` |
| **App Nap Guard (`AppModel+SmartLink`)** | `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)` while `wantsLiveLink` | Stops macOS throttling reconnect/keepalive timers; still allows idle system sleep |
| **Single-slot Retry (`AppModel`)** | `pendingReconnectRetry` (budget `1` per drop) | Parks 1 failed clipboard/image op -> replays `0.8s` after GATT ready -> drops w/ error on 2nd fail |
| **Reconnect Backoff** | `[1, 2, 5, 10, 30, 60]s` -> `.sleeping` w/ `60s` slow probe | Fast recovery at desk; stays reachable forever without wake-only dead end |
| **Single Connect Path** | Only `didDiscover` calls `connectPeripheral` | Eliminates duplicate `connectGatt()` calls & duplicate logs |
| **Connection Gating (ADR-001)** | Subsystems start on `onConnected`, stop on `onDisconnected`; thread pools `60s` idle timeout | Cuts idle Android battery drain to near zero when Mac disconnected |
| **Clipboard Screen Gate (ADR-002)** | `AppModel.heldPhoneClip` (one slot) while `Copy Only When Screen On` is on and `isPhoneScreenOn == false`; released on the screen-off -> on edge or when the setting is turned off | Skips the `CB03` write and any image upload while the phone cannot paste; keeps the phone clipboard clean |

---

## Monorepo Layout

```text
.
├── Makefile
├── README.md
├── docs/
│   ├── PERFORMANCE.md
│   ├── assets/
│   └── decisions/
│       ├── 0001-passive-ble-beacon-and-lazy-connection-gating.md
│       └── 0002-mac-side-clipboard-screen-gate.md
├── android/src/main/java/in/sj010/adbble/
│   ├── adb/          # AdbPortResolver, AdbWifi
│   ├── ble/          # BleAdbServer (0xADB0), BleClipboardServer (CB00..CB07)
│   ├── clipboard/    # ClipboardHistory, ClipboardMonitor
│   ├── notify/       # AdbPortNotifications, HandoverNotifications, NotificationForwarder
│   ├── protocol/     # CborCodec
│   ├── provider/     # ClipFileProvider
│   ├── receiver/     # BootReceiver, RestartReceiver, SaveImageReceiver
│   ├── service/      # AdbPortService, AdbTileService, DeviceTelemetryMonitor
│   ├── transfer/     # ClipImageServer, MiniHttpServer, L2capAssetServer, AssetStore, NotifAssets, HttpAuth, LanAddress
│   └── usage/        # UsageTracker
├── mac/Sources/AdbBle/
│   ├── App/
│   │   ├── AdbBleApp.swift, MenuBarView.swift, AlertsTabView.swift
│   │   ├── Tabs/        # DeviceTab, ClipboardTab, SettingsTab
│   │   ├── Components/  # AppTabBar, AdbButton, ClipComponents, ForwardedAppsSection, HeaderStatusControls, SettingsControls, ...
│   │   └── Notify/      # MediaWidgetView, NotifHistoryControls, NotifHistoryRow
│   └── Core/
│       ├── Adb/         # AdbRunner, Endpoint
│       ├── AppModel/    # AppModel + Clipboard, Device, Images, Notifications, SmartLink
│       ├── Ble/         # BleHandshake, BleProtocol, L2capClient
│       ├── Model/       # AppTab, ClipEntry, DeviceTelemetry, SmartLinkPhase
│       ├── Notify/      # ClipboardNotifier, NotificationForwarder, MacNowPlayingBridge
│       ├── Protocol/    # CborCodec
│       ├── Support/     # LaunchAtLogin, Log
│       └── Transfer/    # IconCache, PhoneHttp
└── scripts/
    ├── android-build.sh
    ├── mac-build.sh
    ├── mac-install.sh
    └── mac-setup-cert.sh
```

---

## Build & Install

| Target | Command | Output / Notes |
|--------|---------|----------------|
| **Both** | `make all` | `build/android/adb-ble.apk` + `build/mac/AdbBle.app` |
| **Android** | `make android` + `adb install -r build/android/adb-ble.apk` | Headless daemon; grant perms + start service below |
| **macOS** | `make install` | Builds release `.app`, signs (`AdbBle Signing`), installs `/Applications/AdbBle.app` |

### Android Bootstrap Commands

```bash
# Permissions (Android 13+ needs READ_MEDIA_IMAGES for screenshot sync)
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_CONNECT"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_SCAN"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_ADVERTISE"
adb shell "pm grant in.sj010.adbble android.permission.POST_NOTIFICATIONS"
adb shell "pm grant in.sj010.adbble android.permission.READ_MEDIA_IMAGES"

# Start headless service + add Quick Settings tile
adb shell "am start-foreground-service in.sj010.adbble/.service.AdbPortService"
adb shell "cmd statusbar add-tile in.sj010.adbble/.service.AdbTileService"

# Optional: hide Android 12+ clipboard access toast
adb shell settings put secure clipboard_show_access_notifications 0
```

---

## macOS 4-Tab UI (`MenuBarView`)

| Tab | Controls & Features |
|-----|---------------------|
| **Device** | Phone status, RSSI/ADB badge, `Connect ADB` (`⌘K`), battery/charging/ringer telemetry, active media widget + playback controls |
| **Alerts** | Live forwarded notifications, inline reply / mark read / dismiss, incoming call actions, notification history |
| **Clip** | `Pull` / `Push`, `Auto Sync` state (`Holding` + `?` popover while the screen gate waits), `ImageClipCard` preview/Save/Copy, link cards, `\x1E` multiline history, pull-to-refresh (`CB02`) |
| **Settings** | Auto ADB, probe timeout (`2s`–`15s`), Smart Auto Sync, copy-only-when-screen-on, clip/link alerts, image/screenshot sync, forwarded app list (hide/restore), Quiet Hours, DND/screen gate, launch at login, diagnostics (`~/Library/Logs/AdbBle/app.log`) |

See [docs/PERFORMANCE.md](docs/PERFORMANCE.md), [ADR-001](docs/decisions/0001-passive-ble-beacon-and-lazy-connection-gating.md) and [ADR-002](docs/decisions/0002-mac-side-clipboard-screen-gate.md) for profiling data, lazy-asset design, and the clipboard screen gate.
