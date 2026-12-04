<p align="center">
  <img src="docs/assets/icon.png" alt="ADB BLE" width="112" height="112" />
</p>

<h1 align="center">adb-ble</h1>

<p align="center">
  Headless Android BLE daemon plus macOS menubar app. Clipboard, images, notifications, media and calls, telemetry, ADB on demand.
</p>

## What it does

- Mac is central. Phone is peripheral. Phone advertises `0xADB0` while idle. Mac scans, connects, keeps the link alive, retries.
- Phone works only while the link is up. Mac disconnect stops telemetry, notification work, screenshot observer, HTTP and L2CAP servers, and Shizuku refresh.
- Link recovers alone. `12s` CB04 `0x06` ping catches half-open links in about `24s`. Backoff runs `1, 2, 5, 10, 30, 60s`, then a slow probe every `60s`. One parked op replays on reconnect.
- Clipboard stays local while the phone screen is off, if `Copy Only When Screen On` is on. The Mac holds one clip, no CB03 write, no image upload. It sends when CB07 reports the screen on.
- Images and notification assets go over LAN HTTP with a token, or over BLE L2CAP when Wi-Fi is not available.
- ADB is independent of the BLE link. See the next section.
- The phone's ongoing card adds one warning line when battery saver is on and the battery is at 20% or less. It refreshes with the card, with no receiver and no polling.

## ADB lifecycle

ADB is a separate transport. The BLE link never starts it, stops it, or restarts it. The full contract is in [spec/adb-integration.md](spec/adb-integration.md).

| Event | What happens |
|-------|--------------|
| GATT connects | Nothing. GATT up does not touch ADB. |
| GATT drops | Nothing. A live ADB session stays up. |
| `Auto ADB` on, phone endpoint arrives | Mac runs `adb connect ip:port`. This is the only automatic connect. |
| User taps Connect | CB04 `0x01`. Phone checks Shizuku, Wi-Fi transport, and `adb_wifi_enabled`, turns wireless debugging on, returns IP and port. Mac runs `adb connect`. |
| User taps Disconnect | Mac runs `adb disconnect`, then `adb kill-server`, then sends CB04 `0x03` so Shizuku turns wireless debugging off. The monitor stops. |
| APK update needed | On-demand session only. Reuses a live ADB connection, otherwise opens one, installs, then closes it. |

Header ADB button, with `Auto ADB` off: `Fetch Port` asks the phone for IP and port over CB04 `0x01`, `Connect` runs `adb connect`, `Disconnect` stops both sides. When Auto ADB is on, the phone endpoint arrives on its own and the button goes straight to Connect or Disconnect.

Rules the code enforces:

- No `adb connect` at launch. No `adb track-devices` at launch. The daemon starts on first use.
- A failed connect returns the reason. The daemon restarts once only when its cached route is dead: adb says `No route to host` but a direct TCP probe to the phone's port succeeds. That is a stale daemon, not a missing phone.
- On-demand session closes the same way as Disconnect. Wireless debugging off, transport dropped, daemon stopped.
- An APK update never opens a second session when ADB is already connected. It checks `get-state` first and reconnects if that transport is offline.
- After any close, auto-connect ignores late phone snapshots for 5 seconds so the port being shut down is not reopened. When a transport disappears on its own, the monitor stops and the daemon is killed.
- Port and IP are re-requested once if the first `adb connect` fails. That covers a port that changed after an app restart.
- Phone reports `STATUS_NO_WIFI` when `adb_wifi` turned on but there is no reachable Wi-Fi address. The Mac never uses `0.0.0.0`.

### ADB recovery rules

- Connect failure with `Auto ADB` off: show the error and stop. No retry loop.
- Connect failure with `Auto ADB` on: the normal BLE probe can ask for a fresh endpoint.
- Phone out of Wi-Fi range: `adb connect` fails with a same-network message. The next manual connect or on-demand task asks again.
- Disconnect while the BLE link is down: the local transport and daemon stop, but the phone keeps wireless debugging on because the CB04 write cannot land. The log says so.
- Phone screen off: a manual ADB request may wait for the screen, then retries once.

---

## Flows

### Discovery, GATT handshake, keepalive recovery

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

### Smart link state machine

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

### ADB on demand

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

### Clipboard, images, notifications

```mermaid
sequenceDiagram
    participant M as macOS App
    participant G as Android GATT (CB01..CB07)
    participant H as ClipImageServer (HTTP)
    participant L as L2capAssetServer (BLE CoC)

    Note over M,G: Clipboard text
    G-->>M: Notify CB01, phone copy to Mac pasteboard
    alt Gate on and phone screen off (CB07 scr=false)
        M->>M: Hold newest clip in one slot, no CB03, no upload
    else Gate off or screen on
        M->>G: Write CB03, Mac copy to phone stage or handover
    end
    G-->>M: CB07 scr=true, Mac sends the held clip
    M->>G: Read CB02, history ring, RS 0x1E delimited

    Note over M,L: Images and notification assets
    G-->>M: Notify CB05 [0x01, port, size, sha256, psm]
    alt LAN Wi-Fi reachable
        M->>H: GET /clip/image or /app/* with bearer token
    else Wi-Fi unavailable
        M->>L: BLE L2CAP CoC GET /clip/image or /app/*
    end
    M->>G: Write CB05 [0x02], notify [0x03, port, psm, token]
    M->>H: POST /clip/image, or L2CAP fallback
```

---

## Architecture

```mermaid
graph TD
    subgraph macOS
        UI["MenuBarView, 4 tabs"]
        Model["AppModel, SmartLink, Clipboard, Images, Notifs, Device, OnDemand"]
        BLE_Mac["BleHandshake, central, keepalive, 1-slot retry"]
        L2_Mac["L2capClient, HTTP over L2CAP"]
        Notif_Mac["ClipboardNotifier, NotificationForwarder, NowPlaying"]
        ADB_Run["AdbRunner, no shell strings"]

        UI --> Model
        Model --> BLE_Mac
        Model --> L2_Mac
        Model --> Notif_Mac
        Model --> ADB_Run
    end

    subgraph Android
        Boot["BootReceiver, RestartReceiver, AdbTileService"]
        Service["AdbPortService, foreground service"]
        Beacon["BleAdbServer, passive 0xADB0 and tile burst"]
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

---

## Wire protocol

Service UUID: `ADBB0000-CB00-4400-8000-ADB0CB000001`.

| Type | Dir | UUID / ID | Payload | Notes |
|------|-----|-----------|---------|-------|
| Beacon | Phone to Mac | `0xADB0` | 6B `[IPv4 4B][port 2B BE]` | `LOW_POWER` advertises `0.0.0.0:0` while disconnected. Stops on GATT connect. A tile tap sends a short `BALANCED` or `HIGH` burst |
| Latest clip | Phone to Mac | CB01 | UTF-8 | Read, or notify on phone copy. Clamped to 2000B with an ellipsis |
| History | Phone to Mac | CB02 | `0x1E` delimited UTF-8 | Top 10 from the RAM ring, 2000B each. `0x1E` keeps multiline clips |
| Write clip | Mac to Phone | CB03 | UTF-8 | Write with response. Stages a handover banner on disconnect |
| ADB control | Both | CB04 | Command byte, 7B status | Ops below. Read or notify `[status 1B][port 2B BE][ip 4B]` |
| Image sync | Both | CB05 | Binary frame | Notify `0x01` `[port 2B][size 4B][sha256 32B][psm 2B]`. `0x03` `[port 2B][psm 2B][token]` |
| Notif, media, name | Both | CB06 | CBOR, or `[0x80][seq][idx][total]` | Chunked above ATT MTU. A direct read returns the raw CBOR config map |
| Telemetry | Phone to Mac | CB07 | CBOR map | Battery, charging, ringer, notification count, screen state (`scr`), app version (`vc`, `ver`), access flags (`perm`) |

### Control opcodes

| Char | Opcode | Direction | Action |
|------|--------|-----------|--------|
| CB04 | `0x01` | Mac to Phone | Enable and resolve wireless ADB through Shizuku |
| CB04 | `0x02` | Mac to Phone | Refresh ADB status, Wi-Fi IP, and port |
| CB04 | `0x03` | Mac to Phone | Turn wireless ADB off through Shizuku |
| CB04 | `0x04` / `0x05` | Mac to Phone | Mac ADB connected or disconnected feedback. Updates the Android notification and tile |
| CB04 | `0x06` | Mac to Phone | Keepalive ping. `12s` interval, `4s` timeout, `2` misses resets the link |
| CB04 | `0x07` | Mac to Phone | Pair proof. 8 bytes written over ADB at setup, sent first on every GATT ready. Other control ops are ignored until it matches |
| CB05 | `0x02` | Mac to Phone | Request HTTP and L2CAP push port plus auth token. `0x03` replies |
| CB05 | `0x04` / `0x05` | Mac to Phone | Toggle screenshot sync or clipboard image sync, `[op, 0 or 1]` |
| CB06 | `0x03` to `0x06` | Mac to Phone | Refresh top apps (`0x03`), toggle app (`0x04`), pin app (`0x05`), config flags (`0x06`) |
| CB06 | `0x14` to `0x17` | Mac to Phone | Grant perms (`0x14`), clear notifs (`0x15`), query screen (`0x16`), send Mac name (`0x17`) |
| CB06 | `0x01`, `0x06` to `0x0C`, `0x20` | Phone to Mac | Notif (`0x01`), batch (`0x06`), delta (`0x07`), remove (`0x08`), call (`0x09`), media (`0x0A`), screen (`0x0B`), low battery (`0x0C`), config (`0x20`) |

---

## Reliability and power

| Component | Behavior | Why |
|-----------|----------|-----|
| Keepalive | CB04 `0x06` every `12s`, `4s` deadline, `2` misses | Catches a half-open GATT link in about `24s`. Any successful write resets the miss count |
| App Nap guard | `ProcessInfo.beginActivity(.userInitiatedAllowingIdleSystemSleep)` while a live link is wanted | Stops macOS throttling reconnect and keepalive timers. Still allows idle system sleep |
| Single-slot retry | `pendingReconnectRetry`, budget 1 per drop | Parks one failed clipboard or image op, replays `0.8s` after GATT ready, drops it with the error on a second failure |
| Reconnect backoff | `[1, 2, 5, 10, 30, 60]s`, then `.sleeping` with a `60s` slow probe | Fast recovery at the desk, still reachable later, no wake-only dead end |
| Single connect path | Only `didDiscover` calls `connectPeripheral` | No duplicate connects and no duplicate "found phone" logs |
| Connection gating | Subsystems start on `onConnected` and stop on `onDisconnected`. Thread pools idle out after `60s` | Near-zero Android work while the Mac is away |
| Clipboard screen gate | One held clip while `Copy Only When Screen On` is on and the phone screen is off. Released on screen on or when the setting turns off | No CB03 write and no image upload while the phone cannot paste |
| ADB independence | ADB starts only on Auto ADB or a manual or on-demand request. Disconnect stops the phone port and the Mac daemon | No idle adb server, no surprise reconnects, no half-open ADB after a BLE drop |

---

## Monorepo layout

```text
.
├── Makefile
├── README.md
├── docs/
│   ├── PERFORMANCE.md
│   ├── assets/
│   └── decisions/
│       ├── 0001-passive-ble-beacon-and-lazy-connection-gating.md
│       ├── 0002-mac-side-clipboard-screen-gate.md
│       ├── 0003-adb-endpoint-over-ble-not-mdns.md
│       ├── 0004-mac-owned-adb-lifecycle.md
│       └── 0005-shizuku-for-wireless-adb.md
├── spec/
│   └── adb-integration.md
├── android/src/main/java/in/sj010/adbble/
│   ├── adb/          AdbPortResolver, AdbWifi
│   ├── ble/          BleAdbServer (0xADB0), BleClipboardServer (CB00..CB07)
│   ├── clipboard/    ClipboardHistory, ClipboardMonitor
│   ├── notify/       AdbPortNotifications, HandoverNotifications, NotificationForwarder
│   ├── protocol/     CborCodec
│   ├── provider/     ClipFileProvider
│   ├── receiver/     BootReceiver, RestartReceiver, SaveImageReceiver
│   ├── service/      AdbPortService, AdbTileService, DeviceTelemetryMonitor
│   ├── transfer/     ClipImageServer, MiniHttpServer, L2capAssetServer, AssetStore, NotifAssets, HttpAuth, LanAddress
│   └── usage/        UsageTracker
├── mac/Sources/AdbBle/
│   ├── App/
│   │   ├── AdbBleApp.swift, MenuBarView.swift, AlertsTabView.swift
│   │   ├── Tabs/        DeviceTab, ClipboardTab, SettingsTab
│   │   ├── Setup/       SetupFlowView, SetupStepViews, SetupComponents
│   │   ├── Components/  AppTabBar, AdbButton, ClipComponents, HeaderStatusControls, PhoneUpdateTaskBanner, SettingsControls
│   │   └── Notify/      MediaWidgetView, NotifHistoryControls, NotifHistoryRow
│   └── Core/
│       ├── Adb/         AdbRunner, AdbDevice, Endpoint
│       ├── AppModel/    AppModel plus Clipboard, Device, Images, Notifications, OnDemand, SmartLink
│       ├── Ble/         BleHandshake, BleProtocol, L2capClient
│       ├── Model/       AppTab, ClipEntry, DeviceTelemetry, SmartLinkPhase
│       ├── Notify/      ClipboardNotifier, NotificationForwarder, MacNowPlayingBridge
│       ├── Protocol/    CborCodec
│       ├── Setup/       SetupConfig, SetupCoordinator, ApkSigner, SetupLinkStatus
│       ├── Support/     LaunchAtLogin, Log
│       └── Transfer/    IconCache, LinkPreviewCache, PhoneHttp
└── scripts/
    ├── android-build.sh
    ├── android-keystore.sh
    ├── mac-build.sh
    ├── mac-install.sh
    └── mac-setup-cert.sh
```

---

## Build and install

| Target | Command | Output |
|--------|---------|--------|
| Both | `make android` then `make install` | `build/android/adb-ble.apk` plus the installed Mac `.app` |
| Android | `make android` | `build/android/adb-ble.apk`, versioned `0.0.50` |
| macOS | `make install` | Builds, signs, installs `/Applications/AdbBle.app`, relaunches it |

`make install` refuses an APK whose signer is not the pinned release key, and refuses any version mismatch. Build the APK before the Mac app.

### Versioning

Both apps carry one version: `0.0.50`, build `50`.

| File | Fields |
|------|--------|
| `android/src/main/AndroidManifest.xml` | `versionName="0.0.50"`, `versionCode="50"` |
| `mac/Resources/Info.plist` | `CFBundleShortVersionString` `0.0.50`, `CFBundleVersion` `50` |
| `mac/Sources/AdbBle/Core/Setup/SetupConfig.swift` | `bundledAppVersionName` `"0.0.50"`, `bundledAppVersionCode` `50` |

`scripts/mac-build.sh` fails when any of these differ, so the Mac cannot ship an app or APK with a half-updated version. The phone updates only when its `versionCode` is lower than the bundled one, so bump all fields together.

### Android bootstrap

```bash
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_CONNECT"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_SCAN"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_ADVERTISE"
adb shell "pm grant in.sj010.adbble android.permission.POST_NOTIFICATIONS"
adb shell "pm grant in.sj010.adbble android.permission.READ_MEDIA_IMAGES"

adb shell "am start-foreground-service in.sj010.adbble/.service.AdbPortService"
adb shell "cmd statusbar add-tile in.sj010.adbble/.service.AdbTileService"
adb shell "cmd notification allow_listener in.sj010.adbble/.notify.NotificationForwarder"
adb shell "cmd deviceidle whitelist +in.sj010.adbble"
adb shell "appops set in.sj010.adbble GET_USAGE_STATS allow"
adb shell "appops set com.android.systemui TOAST_WINDOW deny"
```

The setup wizard and on-demand phone updates run the matching grants and toggles over ADB. The Mac app ships the signed release APK and offers the update when `Automatically update Android app` is on and the phone reports an older version.

---

## macOS UI

| Surface | Controls |
|---------|----------|
| Header | ADB button (`Fetch Port` / `Connect` / `Disconnect`), Phone Bluetooth popover (Android version, missing permissions, manual `Update`), Quit |
| Device | Battery, charging, ringer, notification count + clear button; disconnected 3-stage link status (`Bluetooth`, `ADB over Wi-Fi`, `Clipboard`) |
| Alerts | Forwarded notifications, inline reply, mark read, dismiss, active media widget, floating call pill, history |
| Clip | Pull, Push, Auto Sync, held-clip popover, image card with preview, save, copy, link cards, multiline history, pull to refresh over CB02 |
| Settings | Phones (add, update, re-set up, forget), ADB (`Auto-connect ADB`, `Automatically update Android app`), Notification Forwarding, Apps & Sounds, Clipboard Sync, Launch at Login |

## Running without Shizuku

If Shizuku is disabled or stopped on the phone, core BLE features keep working while privileged shell actions degrade or stop:

### Breaks without Shizuku

- **Wireless ADB (`Fetch Port` / `Connect` / `Disconnect` / APK auto-update)**: `AdbWifi` cannot toggle `adb_wifi_enabled` or query the live wireless ADB port, and reports `SHIZUKU_STOPPED`.
- **Automatic background Phone -> Mac clipboard**: Android 10+ blocks background `ClipboardManager` reads, so `ClipboardMonitor` loses its `IClipboard` listener and phone copies no longer auto-push live.
- **Locked-screen clipboard pull/push**: Tier-2 fallback (`ClipboardSyncActivity` with `SYSTEM_ALERT_WINDOW`) requires window focus, so while locked, Mac pulls fall back to cached `ClipboardHistory` and Mac -> phone writes wait until unlock.
- **Silent permission grant (`0x14`) & shell restart**: Permission grant falls back to opening Android Settings screens manually; service restart falls back to an `AlarmManager` relaunch.

### Still works without Shizuku

- **BLE link & notifications**: Phone notifications, native/in-app inline reply, mark read, dismiss, calls, and media controls.
- **Screenshot auto-sync (Phone -> Mac)**: Uses `MediaStore` with `READ_MEDIA_IMAGES`.
- **Unlocked clipboard (with Overlay / `SYSTEM_ALERT_WINDOW`)**: Mac pulls (`CB01`) and Mac -> phone text/image pushes via `ClipboardSyncActivity` brief focus.
- **Manual Phone -> Mac clip/image**: Quick Settings Tile and Android Share Sheet (`ShareToMacActivity`), including offline queueing until reconnect.

## Docs

- [spec/adb-integration.md](spec/adb-integration.md)
- [docs/PERFORMANCE.md](docs/PERFORMANCE.md)
- [ADR-001: passive beacon and connection gating](docs/decisions/0001-passive-ble-beacon-and-lazy-connection-gating.md)
- [ADR-002: Mac clipboard screen gate](docs/decisions/0002-mac-side-clipboard-screen-gate.md)
- [ADR-003: ADB endpoint over BLE, not mDNS](docs/decisions/0003-adb-endpoint-over-ble-not-mdns.md)
- [ADR-004: Mac-owned ADB lifecycle](docs/decisions/0004-mac-owned-adb-lifecycle.md)
- [ADR-005: Shizuku for wireless ADB](docs/decisions/0005-shizuku-for-wireless-adb.md)
