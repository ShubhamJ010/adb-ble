# ADB BLE

Monorepo for wireless Android Debug Bridge (ADB) zero-friction pairing and connection over Bluetooth Low Energy (BLE).

## Overview

ADB wireless debugging randomizes ports on Android 11+ whenever WiFi reconnections or toggles occur. `adb-ble` solves this without manual IP:port lookups or typing commands.

- **Android Service (`android/`)**: Headless service monitoring the wireless ADB port via Shizuku. Listens for Mac BLE probes and bursts a 6-byte response beacon containing the phone's current local WiFi IPv4 and active ADB port. Includes a Quick Settings tile showing the live port and triggering instant bursts.
- **macOS App (`mac/`)**: Native menu bar-only app built with SwiftUI (`MenuBarExtra`). Displays all controls, endpoint details, and diagnostics upfront in a single clean popover panel. One click probes the phone, decodes the endpoint, and runs `adb connect`.

## Architecture & Wire Protocol

```
┌─────────────────────────────────┐                 ┌─────────────────────────────────┐
│        macOS Menu Bar App       │                 │       Android Phone Service     │
│             (SwiftUI)           │                 │         (Shizuku + BLE)         │
└────────────────┬────────────────┘                 └────────────────┬────────────────┘
                 │                                                   │
                 │ 1. Advertises Probe (UUID: 0xADB2)                │
                 ├──────────────────────────────────────────────────►│ (Scans for probe)
                 │                                                   │
                 │                                                   │ Queries /proc/net/tcp6
                 │                                                   │ via Shizuku for port
                 │                                                   │
                 │ 2. Scans for Beacon (UUID: 0xADB0)                │
                 │◄──────────────────────────────────────────────────┤ Bursts beacon:
                 │    Payload: [IP(4B)][Port(2B)]                    │ [192,168,1,50, 0x55,0x55]
                 │                                                   │
                 │ 3. Executes:                                      │
                 │    `adb connect 192.168.1.50:21845`               │
                 ▼                                                   ▼
```

### Wire Protocol Details
- **Probe (Mac -> Phone)**:
  - Service UUID: `0000ADB2-0000-1000-8000-00805F9B34FB` (16-bit alias `0xADB2`)
  - Local Name: `ADB_PROBE`
- **Response Beacon (Phone -> Mac)**:
  - Service UUID: `0000ADB0-0000-1000-8000-00805F9B34FB` (16-bit alias `0xADB0`)
  - Service Data (6 bytes):
    - Bytes `0..3`: IPv4 address octets (e.g., `192, 168, 1, 50`)
    - Bytes `4..5`: 16-bit Big-Endian Port (e.g., `0x55, 0x55` -> `21845`)

## Monorepo Structure

```
.
├── Makefile                # Unified build entry points (android, mac, install, clean)
├── README.md               # Architecture and setup documentation
├── .gitignore              # Ignores build/, dist/, caches, and local tooling
├── android/                # Android background service and QS tile
│   ├── build.gradle        # Standalone Gradle configuration
│   ├── libs/               # Shizuku runtime libraries and AIDL stubs
│   └── src/main/           # AndroidManifest, Java sources, resources
├── mac/                    # macOS SwiftUI menubar application
│   ├── Package.swift       # Swift Package Manager manifest
│   ├── Resources/          # App Info.plist and bundle settings
│   └── Sources/AdbBle/     # SwiftUI views, CoreBluetooth, and ADB process runner
└── scripts/                # Standalone POSIX build and install scripts
    ├── android-build.sh    # Fast toolchain build (aapt2 + d8 + apksigner)
    ├── mac-build.sh        # Swift release build + .app bundler + ad-hoc code sign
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

## macOS Features

Everything is visible upfront in the menu bar popover:
1. **Header**: Live connection status, Bluetooth radio state, and status indicator.
2. **Connect Button**: Prominent action button (Cmd+K) with animated probe countdown timer.
3. **Endpoint Details**: Live monospaced address display (`IP:port`), one-click copy buttons (Full Address, IP, Port), and signal strength (RSSI in dBm).
4. **ADB Control**: Direct `adb connect` and `adb disconnect` action buttons.
5. **Settings**:
   - `Auto-connect when found`: Runs `adb connect` immediately on beacon receipt.
   - `Timeout`: Configurable probe timeout (2s to 15s).
   - `Launch at login`: Registers app with macOS `SMAppService`.
6. **Diagnostics & Log**: Live rolling activity log with timestamp and one-click clear.
7. **Clean Exit**: Standard About panel and Quit (Cmd+Q).
