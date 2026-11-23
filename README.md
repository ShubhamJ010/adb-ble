# ADB BLE

Monorepo for wireless Android Debug Bridge (ADB) discovery and bidirectional Clipboard Synchronization over Bluetooth Low Energy (BLE).

## Overview

ADB wireless debugging randomizes ports on Android 11+ whenever WiFi reconnects or toggles. `adb-ble` solves this and adds 2-way clipboard sync without cloud servers or typing commands.

- **Android Service (`android/`)**: Headless foreground service monitoring the wireless ADB port via Shizuku. Listens for Mac BLE probes and bursts a 6-byte response beacon with WiFi IPv4 + active ADB port. Auto-wakes wireless ADB via Shizuku (`settings put global adb_wifi_enabled 1`) if off. Hosts a BLE GATT server for clipboard exchange. Quick Settings tile displays live port and triggers instant bursts.
- **macOS App (`mac/`)**: Native menu bar app built with SwiftUI (`MenuBarExtra(.window)`). Tabbed interface (`ADB`, `Clipboard`, `Settings`). Probes phone, decodes endpoint, connects ADB, and bridges system pasteboards bidirectionally.

## Wire Protocol & GATT Architecture

```
┌─────────────────────────────────┐                 ┌─────────────────────────────────┐
│        macOS Menu Bar App       │                 │       Android Phone Service     │
│             (SwiftUI)           │                 │         (Shizuku + BLE)         │
└────────────────┬────────────────┘                 └────────────────┬────────────────┘
                 │                                                   │
                 │ 1. Advertises Probe (UUID: 0xADB2)                │
                 ├──────────────────────────────────────────────────►│ (Scans for probe)
                 │                                                   │ Auto-wakes WADB if off
                 │ 2. Scans for Beacon (UUID: 0xADB0)                │
                 │◄──────────────────────────────────────────────────┤ Bursts beacon:
                 │    Payload: [IP(4B)][Port(2B)]                    │ [192,168,1,50, 0x55,0x55]
                 │                                                   │
                 │ 3. Runs: adb connect 192.168.1.50:21845           │
                 │                                                   │
                 │ 4. Connects to GATT Service 0xCB00                │
                 ├──────────────────────────────────────────────────►│ (Hosts GATT Server)
                 │    - CB01: Read / Notify Latest Clip              │
                 │    - CB02: Read Top-10 In-Memory History          │
                 │    - CB03: Write Mac Clipboard to Phone           │
                 ▼                                                   ▼
```

### Protocol Specifications
1. **ADB Probe (Mac -> Phone)**:
   - Service UUID: `0000ADB2-0000-1000-8000-00805F9B34FB` (16-bit alias `0xADB2`)
   - Local Name: `ADB_PROBE`
2. **ADB Response Beacon (Phone -> Mac)**:
   - Service UUID: `0000ADB0-0000-1000-8000-00805F9B34FB` (16-bit alias `0xADB0`)
   - Service Data (6 bytes): `[IP byte 0..3][Port Big-Endian 2B]`
3. **Clipboard GATT Service (`0xCB00`)**:
   - `CB00`: `0000CB00-0000-1000-8000-00805F9B34FB` (Primary Service)
   - `CB01`: `0000CB01-0000-1000-8000-00805F9B34FB` (Read, Notify — Latest clip)
   - `CB02`: `0000CB02-0000-1000-8000-00805F9B34FB` (Read — Top 10 ring buffer)
   - `CB03`: `0000CB03-0000-1000-8000-00805F9B34FB` (Write with response — Mac to Phone)

## Monorepo Layout

```
.
├── Makefile                # Build entry points (android, mac, install, clean)
├── README.md               # Architecture and setup documentation
├── .gitignore              # Ignores build/, dist/, caches, and local tooling
├── android/                # Android background service & QS tile
│   ├── build.gradle        # Standalone Gradle configuration
│   ├── libs/               # Shizuku runtime libraries and AIDL stubs
│   └── src/main/           # AndroidManifest, Java sources, resources
│       └── java/.../
│           ├── AdbPortService.java       # Foreground service & lifecycle
│           ├── AdbTileService.java       # Quick Settings tile
│           ├── BleAdbServer.java         # Probe scanner & beacon advertiser
│           ├── BleClipboardServer.java   # GATT server (CB00 service)
│           ├── ClipboardHistory.java     # Ring buffer (max 10 items, 500 chars)
│           ├── ClipboardMonitor.java     # Shizuku clipboard hook & appops
│           └── MainActivity.java         # Bootstrap activity
├── mac/                    # macOS SwiftUI menubar application
│   ├── Package.swift       # Swift Package Manager manifest
│   ├── Resources/          # App Info.plist and bundle settings
│   └── Sources/AdbBle/
│       ├── App/
│       │   ├── AdbBleApp.swift           # MenuBarExtra main entry point
│       │   └── MenuBarView.swift         # 3-tab popover interface
│       └── Core/
│           ├── AdbRunner.swift           # Process runner for `adb connect`
│           ├── AppModel.swift            # Main state model (@Observable)
│           ├── BleHandshake.swift        # CoreBluetooth central & peripheral
│           ├── BleProtocol.swift         # UUID and wire protocol definitions
│           ├── Endpoint.swift            # IP:port serialization
│           ├── LaunchAtLogin.swift       # SMAppService login item helper
│           └── Log.swift                 # Timestamped in-app logger
└── scripts/                # Standalone POSIX build and install scripts
    ├── android-build.sh    # Fast toolchain build (aapt2 + d8 + apksigner)
    ├── mac-build.sh        # Swift release build + .app bundler + codesign
    └── mac-install.sh      # Installs AdbBle.app to /Applications and relaunches
```

## Quick Start

### Build All
```bash
make all
# Outputs:
# - build/android/adb-ble.apk
# - build/mac/AdbBle.app
```

### macOS App
```bash
# Build release app bundle
make mac

# Build and install to /Applications
make install
```

### Android App
```bash
# Build signed debug APK
make android

# Install APK to connected device
adb install -r build/android/adb-ble.apk

# Grant required permissions (Shizuku + Bluetooth)
adb shell "pm grant in.sj010.adbble moe.shizuku.manager.permission.API_V23"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_CONNECT"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_SCAN"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_ADVERTISE"

# Start the foreground service
adb shell "am start-foreground-service in.sj010.adbble/.AdbPortService"

# Add Quick Settings tile (optional)
adb shell "cmd statusbar add-tile in.sj010.adbble/.AdbTileService"
```

## macOS Menubar UI Features

The redesigned UI uses a clean 3-tab popover panel with persistent header, live diagnostic log, and controls:

1. **Header (Persistent)**: Live status dot (orange probing, green connected, gray idle), active endpoint or status text, GATT link indicator, Bluetooth radio state.
2. **Tab 1: ⚡ ADB**:
   - Prominent **Connect Phone** action button (Cmd+K) with animated probe countdown timer.
   - Endpoint inspection (`IP:port`), one-click copy buttons (Full Address, IP, Port), and signal strength (RSSI in dBm).
   - Direct `adb connect` and `adb disconnect` action buttons.
3. **Tab 2: 📋 Clipboard**:
   - Preview box with selectable monospace text of the latest phone clipboard item.
   - **Pull to Mac**: Reads `CB01` and copies to macOS pasteboard.
   - **Push to Phone**: Writes current macOS clipboard to phone `CB03` via Shizuku shell IPC.
   - **Live Auto-Sync (2-Way)** toggle: Automatically syncs phone copy events to Mac, and Mac copy events to phone with circular-echo suppression.
   - **History (Top 10)**: Queries `CB02` ring buffer, displays scrollable list with 1-click copy per item.
4. **Tab 3: ⚙ Settings**:
   - `Auto-connect when found`: Runs `adb connect` automatically upon receiving beacon.
   - `Probe Timeout`: Configurable stepper (2s to 15s).
   - `Launch at login`: Uses macOS `SMAppService`.
   - Radio state inspection (Bluetooth, GATT connection, Last sync time).
5. **Footer & Log (Persistent)**: Live rolling log list with clear button, standard About panel, and Quit (Cmd+Q).
