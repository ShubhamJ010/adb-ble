# adb-ble

Zero-click BLE GATT clipboard synchronization with on-demand wireless ADB enhancement.

Android 11+ randomizes the wireless ADB port every time Wi-Fi reconnects. `adb-ble` runs a 100% headless background daemon on the phone and a lightweight SwiftUI menu bar app on macOS:
* **Basic Mode (Default)**: Auto-connects over BLE GATT on launch. ADB is OFF by default. Works 100% without Shizuku and without wireless ADB. Phone advertises port 0; clipboard sync and smart handover work immediately.
* **Enhanced Mode (On-Demand)**: User clicks "Connect" on Mac -> Mac asks phone over BLE characteristic `CB04` -> phone activates wireless ADB via Shizuku -> returns dynamic port -> Mac connects ADB socket (`:41929`).
* **Auto-Fallback**: If ADB socket disconnects (Wi-Fi drop, sleep), Mac falls back to Basic BLE link. GATT connection and clipboard sync stay alive.

```mermaid
sequenceDiagram
    participant M as macOS Menubar App
    participant P as Android Headless Daemon
    participant S as Shizuku (Optional)
    participant A as adb binary

    Note over M,P: 1. Basic Mode (Default — Auto BLE Connect)
    M->>P: BLE Probe (0xADB2, Mac computer name)
    P-->>M: BLE Beacon (0xADB0 [IP: 4B, Port: 0x0000])
    M->>P: Connect GATT (ADBB…CB00)
    P-->>M: Notify CB01 (Phone copy -> Mac pasteboard)
    M->>P: Write CB03 (Mac copy -> Phone pasteboard)

    Note over M,P: 2. Enhanced Mode (On-Demand ADB via CB04)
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
        UI["MenuBarView (Tabs: Device, Clipboard, Settings)"]
        Model["AppModel (@Observable)"]
        BLE_Mac["BleHandshake (Central + Peripheral)"]
        ADB_Run["AdbRunner (Async Process)"]

        UI --> Model
        Model --> BLE_Mac
        Model --> ADB_Run
    end

    subgraph Android ["Android (100% Headless Daemon)"]
        Boot["BootReceiver (Auto-start on boot)"]
        Tile["AdbTileService (Quick Settings)"]
        Service["AdbPortService (Foreground Service)"]
        BLE_Serv["BleAdbServer (Scanner + Beacon Advertiser)"]
        GATT["BleClipboardServer (GATT ADBB…CB00)"]
        ClipMon["ClipboardMonitor (Shizuku Hook)"]
        ClipHist["ClipboardHistory (RAM Ring Buffer)"]

        Boot --> Service
        Tile --> Service
        Service --> BLE_Serv
        Service --> GATT
        Service --> ClipMon
        ClipMon --> ClipHist
        GATT --> ClipHist
    end

    BLE_Mac <-->|"Probe 0xADB2 / Beacon 0xADB0"| BLE_Serv
    BLE_Mac <-->|"GATT: CB01 (Read/Notify), CB02 (Read), CB03 (Write), CB04 (Control)"| GATT
    ADB_Run -.->|"TCP Socket Connection (Enhanced Mode)"| Android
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

All four characteristics live in the primary GATT service `ADBB0000-CB00-4400-8000-ADB0CB000001`.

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

The Android app is **100% headless** (daemon only, zero UI activities). It auto-starts on device startup via `BootReceiver` and runs silently in the background.

```bash
# 1. Install APK
adb install -r build/android/adb-ble.apk

# 2. Grant Bluetooth permissions
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_CONNECT"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_SCAN"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_ADVERTISE"

# 3. (Optional) Enable Shizuku for Enhanced wireless ADB
# Terminal method (zero UI):
adb shell "pm grant in.sj010.adbble moe.shizuku.manager.permission.API_V23"
# Or in Phone UI: Open Shizuku App -> Authorized Applications -> Toggle "ADB BLE" ON.

# 4. Start the background service (first install bootstrap)
adb shell "am start-foreground-service in.sj010.adbble/.AdbPortService"

# 5. Optional: Add Quick Settings tile to status bar
adb shell "cmd statusbar add-tile in.sj010.adbble/.AdbTileService"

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
