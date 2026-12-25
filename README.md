<p align="center">
  <img src="docs/assets/icon.png" alt="ADB BLE" width="112" height="112" />
</p>

<h1 align="center">adb-ble</h1>

<p align="center">
  macOS menu bar companion for Android: clipboard, images, notifications, calls, media over Bluetooth LE; wireless ADB over Wi-Fi on demand. Mac holds config/logic; phone runs a near-idle daemon.
</p>

<p align="center">
  <img src="docs/assets/product-demo.gif" alt="The adb-ble menu bar popover beside phone storage in Finder and the mirrored phone screen" width="600" />
</p>

Menu bar popover, phone storage in Finder, and screen mirror. Full recording: [product-demo.mp4](docs/assets/product-demo.mp4).

[Features](#features) · [Install](#install) · [Set up](#set-up) · [Use](#use) · [Folder sync](#sync-a-folder-with-rclone) · [Development](docs/DEVELOPMENT.md) · [Roadmap](docs/ROADMAP.md) · [All docs](docs/INDEX.md)

## What it is

`adb-ble`: Android phone as Mac accessory. One Mac, one phone, one Bluetooth LE link. Lightweight KDE Connect/MacDroid/OpenMTP/Android File Transfer alternative.

Mac owns settings/clipboard-policy/link-state/retries. Phone = daemon only: 1 foreground service, no UI/polling/wake locks. Advertises idle, answers Mac, stops on disconnect (telemetry/forwarding/screenshot-sync/HTTP+L2CAP/Shizuku-refreshes). No phone policy/background work while Mac away.

After setup: nothing to open on phone. Menu bar = interface.

No account/cloud/analytics. Data stays on devices.

## Features

- Clipboard both ways: 16 KiB/item, ring 5-50 (default 10).
- **Phone screen mirror**: mirror/control from Device tab (click/drag/scroll/keyboard back to phone; three-finger tap switches panel side, two-finger tap-or-hold long-presses at pointer); phone audio on Mac, optional Mac microphone forwarding to the phone. The mirror tile opens full-display mirror; the picker button left of it lists the current/last app and the phone's 10 most-used apps by usage to open one app alone on a virtual display while the phone stays usable. Uses the open-source [scrcpy](https://github.com/Genymobile/scrcpy) server (Apache-2.0); no separate scrcpy window.
- Images/screenshot-to-clipboard: token-guarded LAN HTTP or BLE L2CAP (12 MB cap).
- **Phone storage in Finder & two-way share**: `/sdcard` over local WebDAV (or `--headless` rclone URL); drag to menu icon/Finder Share (`Send to Android`); Share Sheet batches → `~/Downloads`.
- **Mac Drive for Phone**: opt-in BLE-gated WebDAV (curated, home, or custom scope; read-only default; screen-lock gate); one-tap `Send to Phone` creds (Android file managers).
- **Folder sync with rclone**: `adbble mount --headless` = loopback WebDAV `/sdcard`, no Finder mount; scripts copy whole folders (e.g. Music) to Mac. See [Sync a folder with rclone](#sync-a-folder-with-rclone).
- **Stream Mac video & mirror playback**: local (zero-copy LAN HTTP Range)/browser video → Android; resume, pause auto-offer (`Smart Stream`), phone-notification Mac control (`Mirror Mac Media`).
- **Agent CLI (`adbble`)**: opt-in `0600` JSON socket: file search/transfer, headless mounts, stream offers, ADB, caffeinate.
- **APK install from Finder**: Space on `.apk` shows icon/version/permissions; double-click installs via local transfer link, with/without wireless ADB.
- Notifications (chosen apps): inline reply/mark-read/dismiss, icons, previews, do-not-disturb sync, quiet hours.
- Calls/media: call pill, media widget, album art, controls.
- Screen gate/offline queue: `Copy Only When Screen On` holds Mac clips; tile/`Send to Mac` queue offline.
- ADB on demand: `Fetch Port`/`Connect`/`Disconnect` for scrcpy/dev tools; endpoint cache; temp-session APK updates.
- Low power: passive advertising, no polling, threads exit after 60 s idle; 1.4 mAh/11 h. [docs/PERFORMANCE.md](docs/PERFORMANCE.md).

<p align="center">
  <img src="docs/assets/webdav-finder-mount.gif" alt="Phone storage opened in Finder" width="720" />
</p>

Phone storage as Finder drive. Full recording: [webdav-finder-mount.mp4](docs/assets/webdav-finder-mount.mp4).

## Requirements

### To run

| Part | Needs |
|------|-------|
| Mac | macOS 14+ (Sonoma), Bluetooth LE |
| Phone | Android 8.0+ (API 26), Bluetooth LE |
| Network | Same Wi-Fi (images/ADB) |
| ADB | Mac `adb`: `brew install --cask android-platform-tools`, SDK platform-tools, or `ADB=/path/to/adb` |
| First setup | USB cable or Wireless debugging pairing |
| Wireless ADB | Shizuku/Sui: installed, running, authorized once |
| Background clipboard | Shizuku or overlay permission (focus-read fallback) |

### To build

Xcode/Command Line Tools 15+, Swift 5.9, JDK 17, Android SDK build-tools/platform 35, `make`. [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

### On the phone

- Developer options on; USB debugging for cable setup.
- Wireless debugging on for pairing (Shizuku can enable later).
- Allow debugging prompt + wizard's Bluetooth/notification/media/Shizuku permissions.

> [!NOTE]
> `adb` not bundled: setup/updates/ADB button need it on Mac. Shizuku optional. [What breaks without it](#when-shizuku-is-unavailable).

## Install

### Prebuilt

```bash
brew install --cask shubhamj010/tap/adb-ble
```

Or `AdbBle.dmg`/`AdbBle.zip` from [Releases](https://github.com/ShubhamJ010/adb-ble/releases) (also `adb-ble.apk`, `SHA256SUMS.txt`).

Allow Bluetooth first launch. Signed APK inside Mac bundle; wizard installs via USB/wireless ADB.

### From source

```bash
make android   # build/android/adb-ble.apk
make cert      # optional: stable "AdbBle Signing" cert
make install   # build, sign, install /Applications/AdbBle.app
```

`make install` rejects other-signer APKs and APK/Mac/`SetupConfig` version mismatches.

No `make cert` = ad-hoc signed: macOS re-asks Bluetooth per rebuild. `make android-cert` = Android release keystore. Keys local. Targets: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

## Set up

Five-step wizard, first launch.

1. `Set up a phone`: requirements (Shizuku/Sui for wireless ADB).
2. `Connect over ADB`: `USB` (allow prompt) or `Wireless` (pairing IP:port + 6-digit code, connect IP:port). `adb devices` polls only here.
3. `Install ADB BLE`: signature check/install/permissions/start service. `Use installed app and continue` skips if same key installed.
4. `Phone settings`: `Link this Mac` writes per-Mac pair token. Optional: `Silence the copied popup`, `Forward notifications`, `Survive battery saver`, `Pin the Quick Settings tile`.
5. `Ready`: connect Bluetooth, add phone, or finish.

Later: `Settings > Phones` (add/update/reinstall). Update keeps data/token; reinstall wipes phone app settings, relinks.

## Use

Header: Settings gear, ADB button, Bluetooth popover (Android version, missing permissions, manual `Update`), Quit.

| Tab | What is there |
|-----|---------------|
| Device | Battery/charging/ringer, notification count (clear/stream), 3-stage status (`Bluetooth`, `ADB over Wi-Fi`, `Clipboard`), newest clipboard card with pull/push controls and history button, storage mount |
| Notifications | Notifications (reply/mark-read/dismiss), media widget, call pill, history |

### Settings window

Settings is not a tab or popover. It opens in its own window with `⌘,` or the header gear, and closes with the window button or `⌘W`. Closing it frees the window and its views, so the app stays menu-bar-only. The sidebar has these panes:

| Pane | What is there |
|------|---------------|
| General | `AI Agentic` (`adbble` socket), `Phones`, `System` |
| Shortcuts | Global shortcut list, per-row Reset, `Reset All` |
| About | App name and version |
| Mirror | Focus on hover, screen off, always on top, pocket mode, mic forwarding, Dock icon, quality, window size |
| Notifications & Media | Forwarding, screen gate, DND sync, quiet hours, `Notification Apps & Sounds`, `Mirror Mac Media` |
| Clipboard | `Clipboard Sync` |
| Connections | `Auto-connect ADB`, auto-update, Bluetooth |
| Files | Incoming shares, auto-mount, APKs, Quick Look, `Headless WebDAV (rclone)` |
| Stream | Local video `Smart Stream`, resume timestamp, cancel on resume, untapped offer TTL, idle timeout |

### Global shortcuts

All shortcuts can be changed in Settings → Shortcuts. Click a shortcut and press the new key combination (`⌃`, `⌥`, `⇧` or `⌘` plus a key). `Esc` cancels. Changes apply immediately. A modifier alone does not save, and a conflicting assigned key shows a warning.

| Shortcut | Default | Action |
|----------|---------|--------|
| Open menu bar | `⌃⌘B` | Show or hide the menu bar pane |
| Mirror / Pocket | `⌃⌘C` | Open the mirror, or toggle Remove/Mirror when Always on pocket mode is on |
| Stream Video | `⌃⌘S` | Start or stop the Mac video stream. A focused mirror window keeps `⌃⌘S` for the phone screenshot |
| Alerts | `⌃⌘N` | Open notifications and alerts |
| Mount Storage | `⌃⌘M` | Mount or eject phone storage |
| Clipboard History | `⌃⌘V` | Open the Spotlight clipboard panel |

### Clipboard

Either side copies, other receives. Mac→phone `CB03`, phone→Mac `CB01`. Ring = app setting.

`Copy Only When Screen On`: Mac clip (phone screen off) waits on Mac, sends on telemetry screen-on. No write/upload while phone cannot paste.

### Images

LAN HTTP (per-install token via Bluetooth) or BLE L2CAP (LAN unreachable). Notification images/photos/album-art same path, encoded on request only.

### Watch video on either screen

Pause a local Mac video player (IINA, VLC, mpv, QuickTime, Infuse, Elmedia) → accept on phone → resumes same point there. Browser video links use copied-link notifications instead (YouTube `?t=Ns`; all sites show `Resume m:ss` and `Open · m:ss`). Recording: [smart-screen-webdav-video.mp4](docs/assets/smart-screen-webdav-video.mp4).

Copied browser video links work without AppleScript or Automation prompts on Safari, Chromium, and Gecko browsers (Firefox, Zen, LibreWolf, Waterfox). Android matches the page's Open Graph title against Mac Now Playing (treating bare site/host titles as uninformative) before keeping `Resume m:ss` / `Open · m:ss` (and YouTube `?t=Ns`).

<p align="center">
  <img src="docs/assets/smart-screen-webdav-video.gif" alt="A Mac video continuing on the phone" width="720" />
</p>

Phone mirrors to Mac too: [mirror-demo.mp4](docs/assets/mirror-demo.mp4); [smartstream.mp4](docs/assets/smartstream.mp4) = same handover, web player paused full-screen on Mac.

<p align="center">
  <a href="docs/assets/mirror-demo.mp4"><img src="docs/assets/mirror-demo.jpg" alt="The menu bar popover beside the mirrored phone screen" width="360" /></a>
</p>

### ADB over Wi-Fi

Separate TCP transport; Bluetooth never starts/stops/restarts it.

| Event | What happens |
|-------|--------------|
| Bluetooth connects/drops | Nothing. Live ADB untouched. |
| `Auto-connect ADB` on, endpoint reported | Mac: `adb connect ip:port`. Only auto-connect. |
| `Connect` | CB04 `0x01`: phone checks Shizuku/Wi-Fi/`adb_wifi_enabled`, enables wireless debugging, returns IP/port; Mac `adb connect`. |
| `Disconnect` | `adb disconnect`, `adb kill-server`, CB04 `0x03` (Shizuku disables wireless debugging). |
| APK update | Reuse session, or open/install/close. |

`Fetch Port` = endpoint only. `Auto-connect ADB` on: phone auto-reports, button = `Connect`/`Disconnect`. Contract: [spec/adb-integration.md](spec/adb-integration.md).

### Phone without opening the app

- Tile: tap = start link; tap again = send clipboard to Mac.
- Share sheet `Send to Mac`: text/images, any app.
- Mac away: newest item queued, sent on reconnect; older via pull refresh.

### When Shizuku is unavailable

Needed: wireless ADB, background clipboard, silent grants.

Breaks:

- ADB: `SHIZUKU_STOPPED`; `AdbWifi` cannot toggle `adb_wifi_enabled`/read port.
- Background phone→Mac clipboard: Android 10+ blocks background `ClipboardManager`; `ClipboardMonitor` loses `IClipboard` hook. Tile/share/pulls work.
- Locked screen: pulls from cache; writes wait unlock (`ClipboardSyncActivity` focus).
- Silent grants: setup opens settings; restart → `AlarmManager` fallback.

Still works:

- Link, notifications, calls, media.
- Screenshots via `MediaStore`/`READ_MEDIA_IMAGES`.
- Pull/push unlocked (overlay permission).
- Tile/share sheet, offline queue.

## Sync a folder with rclone

`adbble mount --headless` = loopback WebDAV `/sdcard`, no Finder mount; rclone scripts copy folders. Enable Local Agent Control (Settings > AI Agentic); `brew install rclone`. Below: phone Music → Mac `~/Music`, phone unchanged:

```bash
set -euo pipefail
OUT=$(adbble mount --headless --output json)
URL=$(printf '%s' "$OUT" | python3 -c "import sys,json;d=json.load(sys.stdin);assert d['ok'] and d['result'].get('url'),d;print(d['result']['url'])")
ALREADY=$(printf '%s' "$OUT" | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['alreadyServing'])")
rclone copy :webdav:/Music ~/Music --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
if [ "$ALREADY" = "False" ]; then adbble unmount --yes; fi
```

Port changes per run: capture, never save. Stop only if `alreadyServing` false. Reverse/exact-case/mandatory flags: [docs/RCLONE-SYNC.md](docs/RCLONE-SYNC.md).

> [!WARNING]
> `rclone copy` never deletes; `sync`/`bisync` delete destination files. `--dry-run` first; check direction/paths.

## Docs, roadmap and development

- [docs/INDEX.md](docs/INDEX.md): all docs/decisions/specs.
- [docs/ROADMAP.md](docs/ROADMAP.md): planned/parked work.
- [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md): build/checks/versioning.
