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
    M->>P: BLE Probe (0xADB2, Mac computer name)
    P->>S: Check adb_wifi_enabled (wake if off)
    P->>S: Query /proc/net/tcp6 for listening port
    S-->>P: IP: 192.168.1.80, Port: 41929
    P-->>M: BLE Beacon (0xADB0 [IP: 4B, Port: 2B])
    M->>A: adb connect 192.168.1.80:41929
    A-->>M: connected to 192.168.1.80:41929

    Note over M,P: 2. Clipboard Sync (GATT ADBB…CB00)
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
        GATT["BleClipboardServer (GATT ADBB…CB00)"]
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
    BLE_Mac <-->|"GATT ADBB…CB00: CB01 (Read/Notify), CB02 (Read), CB03 (Write)"| GATT
    ADB_Run -.->|"TCP Socket Connection"| Android
```

---

## Wire Protocol

| Type | Direction | Identifier | Payload | Notes |
|------|-----------|------------|---------|-------|
| **Probe** | Mac -> Phone | `0xADB2` | None | Service UUID `ADB2`, with the Mac's computer name as the local name (clamped to 20 UTF-8 bytes so the legacy advertisement still fits). |
| **Response** | Phone -> Mac | `0xADB0` | 6 bytes: `[IPv4 (4B)][Port (2B BE)]` | Advertised by phone for 5s upon receiving probe or tile tap. |
| **Latest Clip** | Phone -> Mac | `ADBB0000-CB01-4400-8000-ADB0CB000001` | UTF-8 String | Read, or notify on phone clipboard copy once the `0x2902` CCCD is subscribed. Truncated to 500 bytes with `…`. |
| **History** | Phone -> Mac | `ADBB0000-CB02-4400-8000-ADB0CB000001` | Newline-delimited UTF-8 | Read the top 10 recent items from the phone RAM buffer, each truncated to 500 bytes with `…`. Long reads honour offset requests. |
| **Write Clip** | Mac -> Phone | `ADBB0000-CB03-4400-8000-ADB0CB000001` | UTF-8 String | Write with or without response; long (prepared) writes are assembled per device. Phone sets its primary clip via Shizuku shell, appends to history, and stages the clip for handover. |

All three characteristics live in the primary GATT service `ADBB0000-CB00-4400-8000-ADB0CB000001`.

Circular sync loops are prevented through in-memory deduplication on both platforms.

Handover is behaviour on the Write Clip path, not a separate characteristic: the phone stages the last clip it received over `CB03` and posts a "From Mac" notification when the Mac disconnects or sleeps. A link that arrives while the Mac link is live is surfaced immediately, and is tappable.

The GATT service is unauthenticated: any central that connects can write `CB03`. The bridge assumes a trusted nearby device and ships no pairing or auth layer.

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
│           ├── BleClipboardServer.java   # GATT server (ADBB…CB00)
│           ├── ClipboardHistory.java     # Ring buffer (max 10 items, 500 chars)
│           ├── ClipboardMonitor.java     # Shizuku clipboard hook
│           └── BootReceiver.java         # Headless boot autostart receiver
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
  - Two minimal Liquid Glass buttons with SF Symbols only — `Pull` (`arrow.down.doc.fill`, phone → Mac) and `Push` (`arrow.up.doc.fill`, Mac → phone). No labels, just a tiny subtext under each symbol.
  - Smart mode is **off by default**: nothing moves until you tap Pull or Push, exactly as before.
  - When Smart mode is on, a `Smart mode is on` subtext appears below the buttons.
  - Dynamic entry cards, one per clipboard entry (`×N` count in the header). Long clips truncate to two lines with an ellipsis.
  - The newest entry sits above the scrolling history container, unnumbered and marked with a `heart.text.clipboard.fill` symbol on the right. It is visually prominent with a static white glow and drop shadow — no animation or gradients.
  - History cards are numbered and carry an interactive copy button that copies that entry to the Mac pasteboard, animating the symbol to a `checkmark.seal.fill` (`.symbolEffect(.replace)`).
  - **Link cards**: history entries that are `http(s)` URLs render with a parsed title (the humanised last path segment, otherwise the site name) and the link itself as small subtext below. Safari becomes the primary action, with the copy button next to it.
  - **Pull to refresh**: two-finger pull down anywhere in the popover. Nothing reloads mid-pull — the ring fills and the label turns into “Release to refresh”; the refresh starts only when you let go past the threshold (`CB02`). A half-finished pull springs back, and the indicator floats above the list (arrow → spinner → gone). Refreshed cards animate in with a short spring and a slight stagger.
- **⚙ Settings Tab**:
  - Auto-connect when phone answers probe.
  - Probe timeout stepper (2s to 15s).
  - **Handover** — on Mac sleep, pushes your last copy to the phone and asks the Android app to post it as a notification; on wake, shows the phone's latest copy as a Mac notification.
  - **Notify Clipboard Changes** — independent of handover: a Mac notification every time the clipboard changes on the Mac or on the phone. Alert-only, it never moves clipboard data by itself.
  - Launch at login toggle (`SMAppService`).
  - `Smart Auto Sync Clipboard` — single bi-directional toggle (replaces the old clipboard-tab `Live Auto-Sync (2-Way)` and the temporary standalone always-on toggle). Always-on link policy, see below.
  - Bluetooth radio, GATT connection, smart link phase and last-sync indicators.

## Smart Clipboard

### Smart Auto Sync Clipboard

The bi-directional toggle moved from the Clipboard tab into **Settings** and was renamed. When enabled, phone clipboard notifications (`CB01` notify) are pushed straight into the Mac pasteboard and Mac pasteboard changes are written back to the phone (`CB03`). Loop prevention is unchanged: both sides de-duplicate the last known value. The same toggle also owns the always-on link policy below — there is only one smart switch.

When Smart mode is on, the Clipboard tab shows a small `Smart mode is on` subtext under the glass buttons, plus the live link state.

### Always-on link policy

While Smart Auto Sync is enabled:

| Situation | Behaviour |
|-----------|-----------|
| **At desk** | GATT stays connected 24/7 — instant two-way sync, no polling. |
| **Walk away** | Link drop is detected, aggressive scanning stops. Reconnect back-off: **5s → 30s → sleep**. |
| **Phone returns** | The next back-off probe (or a manual Pull/Push) re-establishes the link. |
| **Mac wake / unlock** | `NSWorkspace` screen-wake, system-wake and session-active notifications trigger a quiet quick probe (~4s) for an instant relink. |

While sleeping, no BLE scanning happens, so the radio and battery stay quiet until the Mac wakes or you sync manually. All probes used by always-on are quiet: failures advance the back-off instead of raising a timeout error. Settings shows the current phase (`linked · 24/7`, `retry in Ns`, `sleeping · wake Mac to relink`).
- **Diagnostics**:
  - Silent background persistence to `~/Library/Logs/AdbBle/app.log` and Apple Unified Log (`OSLog`).
  - Boxed `power` quit control at the right end of the title row (⌘Q).
