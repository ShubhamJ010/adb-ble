<p align="center">
  <img src="docs/assets/icon.png" alt="ADB BLE" width="112" height="112" />
</p>

<h1 align="center">adb-ble</h1>

<p align="center">
  Zero-click BLE GATT clipboard synchronization with on-demand wireless ADB.
</p>

Android 11+ randomizes the wireless ADB port every time Wi-Fi reconnects. `adb-ble` runs a 100% headless background daemon on the phone and a lightweight SwiftUI menu bar app on macOS:
* **Basic Mode (Default)**: Auto-connects over BLE GATT on launch. ADB is OFF by default. Works 100% without Shizuku and without wireless ADB. Phone advertises port 0; clipboard sync and smart handover work immediately.
* **ADB Mode (On-Demand)**: User clicks "Connect" on Mac -> Mac asks phone over BLE characteristic `CB04` -> phone activates wireless ADB via Shizuku -> returns dynamic port -> Mac connects ADB socket (`:41929`).
* **Auto-Fallback**: If ADB socket disconnects (Wi-Fi drop, sleep), Mac falls back to Basic BLE link. GATT connection and clipboard sync stay alive.

### 1. Basic & Image Modes (`CB01`–`CB05`)
```mermaid
sequenceDiagram
    participant M as macOS Menubar App
    participant P as Android Headless Daemon
    participant H as ClipImageServer (HTTP :port)
    participant S as Shizuku (Optional)
    participant A as adb binary

    Note over M,P: 1. Basic Mode (Default — Auto BLE Connect)
    M->>P: BLE Probe (0xADB2, Mac computer name)
    P-->>M: BLE Beacon (0xADB0 [IP: 4B, Port: 0x0000])
    M->>P: Connect GATT (ADBB…CB00)
    P-->>M: Notify CB01 (Phone copy -> Mac pasteboard)
    M->>P: Write CB03 (Mac copy -> Phone pasteboard)

    Note over M,H: 2. Bidirectional Image & Screenshot Sync (CB05 + HTTP)
    P-->>M: Notify CB05 (0x01 + port + size + sha256)
    M->>H: GET /clip/image (LAN Wi-Fi, or adb forward fallback)
    H-->>M: Streamed image bytes -> pasteboard + macOS notification
    M->>P: Write CB05 (0x02: Request HTTP push port)
    P-->>M: Notify CB05 (0x03 + port)
    M->>H: POST /clip/image (Mac copy -> Phone notification & clipboard)

    Note over M,P: 3. On-Demand ADB via CB04
    M->>P: Write CB04 (0x01: Request ADB Port)
    P->>S: Check & enable adb_wifi
    P->>S: Query /proc/net/tcp6 for listening port
    S-->>P: Dynamic Port: 41929
    P-->>M: Notify CB04 (Status: OK, Port: 41929)
    M->>A: adb connect 192.168.1.80:41929
    A-->>M: connected
```

---

## Architecture

```mermaid
graph TD
    subgraph macOS ["macOS (SwiftUI Menubar Extra)"]
        UI["MenuBarView (Tabs: ADB, Clipboard, Settings)"]
        Model["AppModel (@Observable)"]
        BLE_Mac["BleHandshake (Central + Peripheral)"]
        Notif["ClipboardNotifier (Links & Stacked Images)"]
        ADB_Run["AdbRunner (Async Process)"]

        UI --> Model
        Model --> BLE_Mac
        Model --> Notif
        Model --> ADB_Run
    end

    subgraph Android ["Android (100% Headless Daemon)"]
        Boot["BootReceiver (Auto-start on boot)"]
        Tile["AdbTileService (Quick Settings)"]
        Service["AdbPortService (Foreground Service)"]
        BLE_Serv["BleAdbServer (Scanner + Beacon Advertiser)"]
        GATT["BleClipboardServer (GATT ADBB…CB00)"]
        ImgServ["ClipImageServer (Streaming HTTP :port)"]
        ClipMon["ClipboardMonitor (Shizuku + OEM Screenshot Observer)"]
        ClipHist["ClipboardHistory (RAM Ring Buffer)"]
        FileProv["ClipFileProvider & SaveImageReceiver"]

        Boot --> Service
        Tile --> Service
        Service --> BLE_Serv
        Service --> GATT
        Service --> ImgServ
        Service --> ClipMon
        Service --> FileProv
        ClipMon --> ClipHist
        GATT --> ClipHist
    end

    BLE_Mac <-->|"Probe 0xADB2 / Beacon 0xADB0"| BLE_Serv
    BLE_Mac <-->|"GATT: CB01–CB05"| GATT
    Model <-->|"LAN HTTP /clip/image (or adb forward)"| ImgServ
    ADB_Run -.->|"TCP Socket Connection (ADB Mode)"| Android
```

---

## Wire Protocol

| Type | Direction | Identifier | Payload | Notes |
|------|-----------|------------|---------|-------|
| **Probe** | Mac -> Phone | `0xADB2` | None | Service UUID `ADB2`, with the Mac's computer name as the local name (clamped to 20 UTF-8 bytes). |
| **Response** | Phone -> Mac | `0xADB0` | 6 bytes: `[IPv4 (4B)][Port (2B BE)]` | Advertised by phone for 5s upon receiving probe or tile tap. Port is `0x0000` when ADB is inactive. |
| **Latest Clip** | Phone -> Mac | `ADBB0000-CB01-4400-8000-ADB0CB000001` | UTF-8 String | Read, or notify on phone clipboard copy once subscribed. Truncated to 500 bytes with `…`. |
| **History** | Phone -> Mac | `ADBB0000-CB02-4400-8000-ADB0CB000001` | Newline-delimited UTF-8 | Read the top 10 recent items from phone RAM buffer, each truncated to 500 bytes. |
| **Write Clip** | Mac -> Phone | `ADBB0000-CB03-4400-8000-ADB0CB000001` | UTF-8 String | Write with or without response; long writes assembled per device. Triggers handover notification on disconnect. |
| **ADB Control** | Bidirectional | `ADBB0000-CB04-4400-8000-ADB0CB000001` | Byte command / result | Mac writes `0x01` (Request ADB) or `0x02` (Stop ADB). Phone notifies `[status (1B)][port (2B BE)]` (`0x01`=OK, `0x02`=No Shizuku, `0x03`=Error). |
| **Image Sync** | Bidirectional | `ADBB0000-CB05-4400-8000-ADB0CB000001` | Binary frame / opcodes | Phone notifies `0x01` + `[port (2B BE)][size (4B BE)][sha256 (32B)]` for `GET /clip/image`, or `0x03` + `[port (2B BE)]` after Mac writes `0x02` to push via `POST /clip/image`. Mac writes `[0x04, 0\|1]` (Auto-Sync Screenshots) and `[0x05, 0\|1]` (Sync Clipboard Images). |
| **Mac Name** | Mac -> Phone | `ADBB0000-CB06-4400-8000-ADB0CB000001` opcode `0x17` | CBOR map `{"name": "<computer name>"}` | Sent once per GATT connection after characteristic discovery. Phone uses it for the quick tile label and ongoing notification title. |

All seven characteristics live in the primary GATT service `ADBB0000-CB00-4400-8000-ADB0CB000001`. Large image binaries never traverse BLE GATT — `CB05` carries compact metadata while pixels stream over raw LAN HTTP (`ClipImageServer`, capped at 12 MB) with automatic `adb forward` fallback.

Circular sync loops are prevented through in-memory deduplication (text values + SHA-256 image digests) on both platforms.

Handover is behaviour on the Write Clip path, not a separate characteristic: the phone stages the last clip it received over `CB03` and posts a "From Mac" notification when the Mac disconnects or sleeps. A link that arrives while the Mac link is live is surfaced immediately, and is tappable.

The GATT service and local `ClipImageServer` HTTP socket are unauthenticated: any central that connects can write `CB03`/`CB05`. The bridge assumes a trusted nearby device and local Wi-Fi network, shipping no pairing or auth layer.

---

## Monorepo Layout

```
.
├── Makefile                # Build targets: all, android, mac, install, cert, clean
├── README.md               # Architecture and protocol reference
├── docs/
│   ├── PERFORMANCE.md      # Benchmarks, live meminfo/batterystats & safeguards
│   └── assets/             # README icon PNG & Android source SVGs
├── .gitignore              # Ignores build artifacts and local tooling
├── android/                # Android background service & QS tile
│   ├── build.gradle        # Standalone Gradle configuration
│   ├── libs/               # Shizuku runtime dependencies
│   └── src/main/           # Manifest, Java source, resources
│       └── java/in/sj010/adbble/
│           ├── service/       # AdbPortService (silent daemon), AdbTileService (QS tile)
│           ├── ble/           # BleAdbServer (beacon), BleClipboardServer (GATT ADBB…CB00–CB05)
│           ├── clipboard/     # ClipboardHistory (10-item ring), ClipboardMonitor
│           ├── transfer/      # HTTP/L2CAP asset servers, NotifAssets, HttpAuth, LanAddress
│           ├── notify/        # NotificationForwarder, handover banners, notification meta
│           ├── adb/           # AdbWifi (Shizuku wireless ADB bridge)
│           ├── usage/         # UsageTracker (top-app ranking)
│           ├── protocol/      # CborCodec
│           ├── provider/      # ClipFileProvider (in.sj010.adbble.clipfiles)
│           └── receiver/      # Boot, Restart & SaveImage (MediaStore Downloads) receivers
├── mac/                    # macOS SwiftUI menubar application
│   ├── Package.swift       # Swift package manifest
│   ├── Resources/          # Info.plist, AppIcon.icon (Icon Composer), AppIcon.icns
│   └── Sources/AdbBle/
│       ├── App/
│       │   ├── AdbBleApp.swift           # MenuBarExtra entry point
│       │   └── MenuBarView.swift         # 3-tab UI layout (ADB, Clipboard, Settings)
│       └── Core/
│           ├── AdbRunner.swift           # Non-shell adb process & forward wrapper
│           ├── AppModel.swift            # Observable state, image sync & pasteboard
│           ├── BleHandshake.swift        # CoreBluetooth central & peripheral
│           ├── BleProtocol.swift         # UUID definitions (ADB0/ADB2, CB01–CB05)
│           ├── ClipboardNotifier.swift   # macOS banners (links & stacked image previews)
│           ├── DeviceMetrics.swift       # Optional ADB device battery/status metrics
│           ├── Endpoint.swift            # IPv4 + Port binary decoder
│           ├── LaunchAtLogin.swift       # SMAppService helper
│           └── Log.swift                 # In-app logging buffer
└── scripts/
    ├── android-build.sh    # Direct SDK toolchain (aapt2 + d8 + apksigner)
    ├── mac-build.sh        # Swift release build, icon compile, bundle & signing
    ├── mac-install.sh      # Installs app to /Applications and relaunches
    └── mac-setup-cert.sh   # Creates & trusts local "AdbBle Signing" certificate
```

---

## Build & Install

### Requirements
- **macOS**: Xcode Command Line Tools (`swift build`, `codesign`), plus optional Xcode (`actool`) to recompile `AppIcon.icon` (falls back to `AppIcon.icns`).
- **Android**: Android SDK (`build-tools`, `platforms`), Shizuku installed on test device.

### 1. Build Both Targets
```bash
make all
# Outputs:
#   build/android/adb-ble.apk
#   build/mac/AdbBle.app
```

### 2. Install & Setup Android

The Android app is **100% headless** (daemon only, zero UI activities). It auto-starts on device startup via `BootReceiver` and runs silently in the background.

```bash
# 1. Install APK
adb install -r build/android/adb-ble.apk

# 2. Grant Bluetooth, notification & media image permissions
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_CONNECT"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_SCAN"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_ADVERTISE"
adb shell "pm grant in.sj010.adbble android.permission.POST_NOTIFICATIONS"
adb shell "pm grant in.sj010.adbble android.permission.READ_MEDIA_IMAGES"   # Required on Android 13+ for screenshot auto-sync

# 3. (Optional) Enable Shizuku for wireless ADB
# Shizuku v11+ keeps its own per-app grant, so `pm grant ...API_V23` does NOT authorize the app.
# Phone UI: Open Shizuku -> Authorized applications -> Toggle "ADB BLE" ON.
# Zero-UI: add the ADB BLE Quick Settings tile and tap it once — the Shizuku prompt appears.

# 4. Start the background service (first install bootstrap)
adb shell "am start-foreground-service in.sj010.adbble/.service.AdbPortService"

# 5. Optional: Add Quick Settings tile to status bar
adb shell "cmd statusbar add-tile in.sj010.adbble/.service.AdbTileService"

# 6. Optional: Disable "Shell pasted from your clipboard" privacy toast (Android 12+)
adb shell settings put secure clipboard_show_access_notifications 0
```

#### Disable "Shell pasted from your clipboard" Toast (Android 12+)
- **Kill toast completely?** Yes. Native Android toggle via ADB:
  ```bash
  adb shell settings put secure clipboard_show_access_notifications 0
  ```
  *(Or Phone UI: **Settings → Security & privacy → More privacy → Show clipboard access → OFF**)*.

  Toast gone. Background clipboard sync stays 100% working.

### 3. Install macOS App
```bash
# Build and copy AdbBle.app to /Applications
make install
```

---

## macOS Features

Everything is accessible from the menubar icon popover (`⚡ ADB`, `📋 Clipboard`, `⚙ Settings`):

- **⚡ ADB Tab**:
  - Displays device name (extracted over BLE / ADB), connection status, and endpoint `IP:port` badge.
  - One-click `Connect ADB` (⌘K) action that smoothly animates into green `✓ Connected` tick.
  - Direct disconnect/reconnect control.
- **📋 Clipboard Tab**:
  - Two minimal Liquid Glass buttons with SF Symbols only — `Pull` (`arrow.down.doc.fill`, phone → Mac) and `Push` (`arrow.up.doc.fill`, Mac → phone), plus live `Auto Sync` lane indicator when Smart Auto Sync is active.
  - **Synced Image Card (`ImageClipCard`)**: When an image is synced between phone and Mac, displays a clickable `44×44` thumbnail preview (opens full resolution in macOS **Preview**), byte size & dimensions metadata, and icon buttons to **Save to Downloads** (`arrow.down.circle`) or **Copy to Clipboard** (`doc.on.doc`).
  - Dynamic entry cards, one per clipboard entry (`×N` count in the header). Long clips truncate to two lines with an ellipsis.
  - The newest entry sits above the scrolling history container, unnumbered and marked with a `heart.text.clipboard.fill` symbol on the right.
  - History cards are numbered and carry an interactive copy button that copies that entry to the Mac pasteboard, animating the symbol to `checkmark.seal.fill` (`.symbolEffect(.replace)`).
  - **Link cards**: history entries that are `http(s)` URLs render with a parsed title (humanised domain/path) and the link itself as subtext, with primary click opening in browser and copy button beside it.
  - **Pull to refresh**: two-finger pull down anywhere in the popover refreshes phone history via `CB02` once released past the threshold.
- **⚙ Settings Tab**:
  - **Wireless & ADB**: Auto-connect ADB when phone answers probe; Probe timeout stepper (`2s` to `15s`).
  - **Smart Auto Sync**: Instant two-way text clipboard sync + handover on sleep/wake (default ON) with always-on backoff (`5s → 30s → sleep`).
  - **Notify on Changes** & **Notify on Links**: Independent alerts on Mac clipboard/phone changes and rich domain banners with an **Open Link** action.
  - **Sync Clipboard Images** *(Default ON, `CB05` `0x05`)*: Automatically syncs copied images (PNG/JPEG/TIFF) bidirectionally over LAN HTTP / `adb forward`, posting rich stacked macOS notifications (`UUID`-keyed so consecutive screenshots `X → Y → Z` remain stacked) and Android `BigPictureStyle` notifications with **Save to Downloads** and **Share** actions.
  - **Auto-Sync Screenshots** *(Default OFF, `CB05` `0x04`)*: Monitors phone `MediaStore.Images` with 300 ms debounce + OEM folder detection based on `Build.MANUFACTURER` (Samsung, Xiaomi/Redmi/Poco, Vivo/iQOO, OnePlus, Pixel/AOSP) and streams new screenshots straight to Mac without touching phone clipboard.
  - **System & Status**: Launch at login (`SMAppService`), Bluetooth radio state, GATT connection state, smart link phase, and diagnostics (`~/Library/Logs/AdbBle/app.log` + `OSLog`).

See [docs/PERFORMANCE.md](docs/PERFORMANCE.md) for full macOS + Android footprint metrics, HTTP image benchmarks, and streaming safeguards.
