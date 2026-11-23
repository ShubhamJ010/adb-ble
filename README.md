# adb-ble

Zero-click wireless ADB connection and two-way clipboard sync over Bluetooth Low Energy.

Android 11+ randomizes the wireless ADB port every time Wi-Fi reconnects. `adb-ble` automates endpoint discovery so you never have to copy-paste ports from Developer Options or type manual commands.

```mermaid
sequenceDiagram
    participant M as macOS Menubar App
    participant P as Android Service
    participant S as Shizuku
    participant A as adb binary

    Note over M,P: 1. ADB Pairing & Connect
    M->>P: BLE Probe (0xADB2 "ADB_PROBE")
    P->>S: Check adb_wifi_enabled (wake if off)
    P->>S: Query /proc/net/tcp6 for listening port
    S-->>P: IP: 192.168.1.80, Port: 41929
    P-->>M: BLE Beacon (0xADB0 [IP: 4B, Port: 2B])
    M->>A: adb connect 192.168.1.80:41929
    A-->>M: connected to 192.168.1.80:41929

    Note over M,P: 2. Clipboard Sync (GATT 0xCB00)
    M->>P: Connect GATT
    P-->>M: Notify CB01 (Phone copy -> Mac pasteboard)
    M->>P: Write CB03 (Mac copy -> Phone pasteboard via Shizuku)
```

---

## Architecture

```mermaid
graph TD
    subgraph macOS ["macOS (SwiftUI Menubar Extra)"]
        UI["MenuBarView (Tabs: ADB, Clipboard, Settings)"]
        Model["AppModel (@Observable)"]
        BLE_Mac["BleHandshake (Central + Peripheral)"]
        ADB_Run["AdbRunner (Async Process)"]

        UI --> Model
        Model --> BLE_Mac
        Model --> ADB_Run
    end

    subgraph Android ["Android (Background Service + Tile)"]
        Tile["AdbTileService (Quick Settings)"]
        Service["AdbPortService (Foreground Service)"]
        BLE_Serv["BleAdbServer (Scanner + Beacon Advertiser)"]
        GATT["BleClipboardServer (GATT 0xCB00)"]
        ClipMon["ClipboardMonitor (Shizuku Hook)"]
        ClipHist["ClipboardHistory (RAM Ring Buffer)"]

        Tile --> Service
        Service --> BLE_Serv
        Service --> GATT
        Service --> ClipMon
        ClipMon --> ClipHist
        GATT --> ClipHist
    end

    BLE_Mac <-->|"Probe 0xADB2 / Beacon 0xADB0"| BLE_Serv
    BLE_Mac <-->|"GATT CB01 (Read/Notify), CB03 (Write)"| GATT
    ADB_Run -.->|"TCP Socket Connection"| Android
```

---

## Wire Protocol

| Type | Direction | Identifier | Payload | Notes |
|------|-----------|------------|---------|-------|
| **Probe** | Mac -> Phone | `0xADB2` | None | Service UUID `ADB2`, name `ADB_PROBE`. Broadcast by Mac. |
| **Response** | Phone -> Mac | `0xADB0` | 6 bytes: `[IPv4 (4B)][Port (2B BE)]` | Advertised by phone for 5s upon receiving probe or tile tap. |
| **Latest Clip** | Phone <-> Mac | `0xCB01` | UTF-8 String | Read or notify on phone clipboard copy. |
| **History** | Phone -> Mac | `0xCB02` | Newline-delimited text | Read top 10 recent items from phone RAM buffer. |
| **Write Clip** | Mac -> Phone | `0xCB03` | UTF-8 String | Write with response. Phone sets primary clip via Shizuku shell. |

Circular sync loops are prevented through in-memory deduplication on both platforms.

---

## Monorepo Layout

```
.
├── Makefile                # Build targets: all, android, mac, install, clean
├── README.md               # Architecture and protocol reference
├── .gitignore              # Ignores build artifacts and local tooling
├── android/                # Android background service & QS tile
│   ├── build.gradle        # Standalone Gradle configuration
│   ├── libs/               # Shizuku runtime dependencies
│   └── src/main/           # Manifest, Java source, resources
│       └── java/in/sj010/adbble/
│           ├── AdbPortService.java       # Silent foreground daemon
│           ├── AdbTileService.java       # Quick Settings tile (shows port)
│           ├── BleAdbServer.java         # Probe scanner & beacon advertiser
│           ├── BleClipboardServer.java   # GATT server (0xCB00)
│           ├── ClipboardHistory.java     # Ring buffer (max 10 items, 500 chars)
│           ├── ClipboardMonitor.java     # Shizuku clipboard hook
│           └── MainActivity.java         # Bootstrap activity
├── mac/                    # macOS SwiftUI menubar application
│   ├── Package.swift       # Swift package manifest
│   ├── Resources/          # Info.plist bundle config
│   └── Sources/AdbBle/
│       ├── App/
│       │   ├── AdbBleApp.swift           # MenuBarExtra entry point
│       │   └── MenuBarView.swift         # 3-tab UI layout
│       └── Core/
│           ├── AdbRunner.swift           # Non-shell adb process wrapper
│           ├── AppModel.swift            # Observable state container
│           ├── BleHandshake.swift        # CoreBluetooth central & peripheral
│           ├── BleProtocol.swift         # UUID definitions
│           ├── Endpoint.swift            # IPv4 + Port binary decoder
│           ├── LaunchAtLogin.swift       # SMAppService helper
│           └── Log.swift                 # In-app logging buffer
└── scripts/
    ├── android-build.sh    # Direct SDK toolchain (aapt2 + d8 + apksigner)
    ├── mac-build.sh        # Swift release build + bundle packaging
    └── mac-install.sh      # Installs app to /Applications and relaunches
```

---

## Build & Install

### Requirements
- **macOS**: Xcode Command Line Tools (`swift build`, `codesign`).
- **Android**: Android SDK (`build-tools`, `platforms`), Shizuku installed on test device.

### 1. Build Both Targets
```bash
make all
# Outputs:
#   build/android/adb-ble.apk
#   build/mac/AdbBle.app
```

### 2. Install & Setup Android
```bash
# Install debug APK
adb install -r build/android/adb-ble.apk

# Grant Shizuku + Bluetooth permissions
adb shell "pm grant in.sj010.adbble moe.shizuku.manager.permission.API_V23"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_CONNECT"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_SCAN"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_ADVERTISE"

# Start the foreground service
adb shell "am start-foreground-service in.sj010.adbble/.AdbPortService"

# Optional: Add Quick Settings tile to status bar
adb shell "cmd statusbar add-tile in.sj010.adbble/.AdbTileService"

# Optional: Disable "Shell pasted from your clipboard" privacy toast (Android 12+)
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

Everything is accessible from the menubar icon popover:

- **📱 Device Tab**:
  - Displays device name (extracted over BLE / ADB), connection status, and endpoint IP:port badge.
  - One-click `Connect ADB` (⌘K) action that smoothly animates into green `✓ Connected` tick.
  - Direct disconnect/reconnect control.
- **📋 Clipboard Tab**:
  - `Pull to Mac`: Fetches phone clipboard (`CB01`) to local pasteboard.
  - `Push to Phone`: Sends local pasteboard to phone (`CB03`).
  - `Live Auto-Sync`: Background two-way pasteboard synchronization.
  - `History`: Reads top 10 in-memory items (`CB02`) with individual copy buttons.
- **⚙ Settings Tab**:
  - Auto-connect when phone answers probe.
  - Probe timeout stepper (2s to 15s).
  - Launch at login toggle (`SMAppService`).
  - Bluetooth radio and GATT connection status indicators.
- **Diagnostics**:
  - Silent background persistence to `~/Library/Logs/AdbBle/app.log` and Apple Unified Log (`OSLog`).
  - Standard `About` window and `Quit` (⌘Q).
