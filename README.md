<p align="center">
  <img src="docs/assets/icon.png" alt="ADB BLE icon" width="112" height="112" />
</p>

<h1 align="center">ADB BLE</h1>

<p align="center">
  <strong>Your Android, as a dumb BLE peripheral for Mac.</strong><br />
  Native screen mirror, Finder WebDAV with rclone, clipboard, media and notification sync. Fast and efficient.
</p>

<p align="center">
  <a href="https://github.com/ShubhamJ010/adb-ble/releases/latest"><img src="https://img.shields.io/github/v/release/ShubhamJ010/adb-ble?label=release" alt="Latest release" /></a>
  <a href="https://github.com/ShubhamJ010/adb-ble/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/ShubhamJ010/adb-ble/ci.yml?branch=main&label=CI" alt="CI status" /></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-000000" alt="macOS 14 or later" />
  <img src="https://img.shields.io/badge/Android-8.0%2B-3ddc84" alt="Android 8.0 or later" />
</p>

<p align="center">
  <img src="docs/assets/product-demo.gif" alt="ADB BLE menu bar popover with phone status, notifications, media controls and storage in Finder" width="720" />
</p>

<p align="center">
  <a href="docs/assets/product-demo.mp4">Full demo (78 s)</a> ·
  <a href="docs/assets/product-demo.jpg">Snapshot</a> ·
  <a href="docs/assets/product-demo-part2.mp4">Clipboard demo (24 s)</a>
</p>

## Contents

- [Why ADB BLE](#why-adb-ble)
- [Features](#features)
- [Requirements](#requirements)
- [Install](#install)
- [Set up](#set-up)
- [Use](#use)
- [Clipboard](#clipboard)
- [Notifications, media and calls](#notifications-media-and-calls)
- [Stream and mirror](#stream-and-mirror)
- [Files, APKs and the agent CLI](#files-apks-and-the-agent-cli)
- [Sync a folder with rclone](#sync-a-folder-with-rclone)
- [Docs and development](#docs-and-development)

## Why ADB BLE

ADB BLE makes an Android phone a Mac accessory over one Bluetooth LE link. It is a lightweight alternative to KDE Connect, MacDroid and OpenMTP, without accounts, cloud services or analytics. Data stays on your devices.

The Mac owns settings, clipboard policy, link state and retries. The phone runs one foreground service with no UI, polling or wake locks: it advertises while idle, answers the Mac, and stops forwarding, telemetry and background work when the Mac is away. After setup there is nothing to open on the phone; the menu bar is the interface.

## Features

- **Clipboard both ways**: text and links with SQLite history (24 hours by default, 1 to 7 days), a Spotlight-style history panel on `⌃⌘V`, and a newest-clip card with Quick Look.
- **Screen mirror**: full-display or single-app mirror from the Device tab with mouse, trackpad, keyboard and phone audio. Uses the open-source [scrcpy](https://github.com/Genymobile/scrcpy) server; no separate scrcpy window.
- **Phone storage in Finder**: `/sdcard` over local WebDAV or headless rclone, with `Send to Android` from drag-and-drop and Finder Share. Optional BLE-gated Mac Drive for the phone.
- **Stream from Mac**: send local or browser video to the phone, resume where you paused, and control Mac playback from the phone notification. Works in Safari, Chromium and Gecko without AppleScript.
- **Notifications and calls**: reply, mark read or dismiss from the Mac, with pinned apps, a view-only All list, DND sync, quiet hours and unified activity widgets. Live Activities for calls and transfers on macOS 27.3+.
- **APK install from Finder**: Space shows icon, version and permissions; double-click installs over the local link, with or without wireless ADB.
- **Agent CLI (`adbble`)**: opt-in `0600` JSON socket for file search and transfer, headless mounts, stream offers, ADB and caffeinate.
- **Low power**: passive advertising, no polling, idle threads exit after 60 s. About 1.4 mAh over 11 hours ([docs/PERFORMANCE.md](docs/PERFORMANCE.md)).

## Requirements

| Part | Needs |
|------|-------|
| Mac | macOS 14+ (Sonoma), Bluetooth LE |
| Phone | Android 8.0+ (API 26), Bluetooth LE |
| Network | Same Wi-Fi for images and ADB |
| ADB | `adb` on the Mac: `brew install --cask android-platform-tools`, SDK platform-tools, or `ADB=/path/to/adb` |
| First setup | USB cable or Wireless debugging pairing |
| Wireless ADB | Shizuku/Sui installed, running and authorized once |
| Background clipboard | Shizuku or overlay permission (focus-read fallback) |

To build: Xcode or Command Line Tools 15+, Swift 5.9, JDK 17, Android SDK build-tools and platform 35, and `make`. See [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

On the phone: enable Developer options and USB debugging, enable Wireless debugging for pairing, then accept the wizard's Bluetooth, notification, media and Shizuku permission requests.

> [!NOTE]
> `adb` is not bundled. Setup, app updates and the ADB button need it on the Mac. Shizuku is optional; see [When Shizuku is unavailable](#when-shizuku-is-unavailable).

## Install

### Homebrew

```bash
brew install --cask shubhamj010/tap/adb-ble
```

### Prebuilt release

Download `AdbBle.dmg` or `AdbBle.zip` from [Releases](https://github.com/ShubhamJ010/adb-ble/releases) (also `adb-ble.apk` and `SHA256SUMS.txt`). Allow Bluetooth access on first launch. The signed APK lives inside the Mac bundle; the wizard installs it over USB or wireless ADB.

### From source

```bash
make android   # build/android/adb-ble.apk
make cert      # optional: stable "AdbBle Signing" certificate
make install   # build, sign and install /Applications/AdbBle.app
```

`make install` rejects APKs signed by another key and mismatches between the APK, Mac app and `SetupConfig` versions. Without `make cert` the app is ad-hoc signed, so macOS asks for Bluetooth again after each rebuild. Keys stay local; see [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) for all targets.

After an update, AdbBle opens a borderless What's New window with that release's notes.

## Set up

First launch opens a five-step borderless glass wizard.

1. **Set up a phone**: requirements, including Shizuku/Sui for wireless ADB.
2. **Connect over ADB**: choose `USB` (accept the allow prompt) or `Wireless` (pairing IP:port and six-digit code, then connect IP:port). `adb devices` polls only here.
3. **Install ADB BLE**: signature check, install, permissions and service start. `Use installed app and continue` skips to the next step when the same key is already installed.
4. **Phone settings**: `Link this Mac` writes the per-Mac pair token. Optional: silence the copied popup, forward notifications, survive battery saver, pin the Quick Settings tile.
5. **Ready**: connect Bluetooth, add the phone, or finish.

Add, update or reinstall a phone later in `Settings > Phones`. An update keeps app data and the pair token; a reinstall wipes phone app settings and relinks.

## Use

The menu bar icon opens the popover. Its header has Settings, the ADB button, a Bluetooth popover (Android version, missing permissions, manual `Update`) and Quit.

| Tab | What is there |
|-----|---------------|
| Device | Battery, charging and ringer, notification count (clear/stream), three-stage status (`Bluetooth`, `ADB over Wi-Fi`, `Clipboard`), activity widget carousel, newest clipboard card with Quick Look, pull/push controls and history button, storage mount |
| Notifications | Phone notifications (reply, mark read, dismiss, pinned apps), view-only `All` list, media widget, history |

Three modes share the same panel: the full popover, the mount card (`⌃⌘M`), and widgets only (`⌃⌘W`). Activity widgets auto-open for calls, transfers and headless sync.

### Settings

Settings opens in its own window with `⌘,` or the gear, and closes with the window button or `⌘W`. Closing it frees the window and its views, so the app returns to menu-bar-only use.

| Pane | Options |
|------|---------|
| General | `AI Agentic` (`adbble` socket), `Phones`, `System` (`Launch at Login`, `Live Activities for calls & transfers` on macOS 27.3+) |
| Shortcuts | Global shortcuts, per-row Reset, `Reset All` |
| Mirror | Focus on hover, screen off, always on top, pocket mode, mic forwarding, Dock icon, quality, window size |
| Notifications & Media | Forwarding, screen gate, DND sync, quiet hours, `Apps & Sounds` (pins + sounds), `Media` (`Mirror Android Media`, `Sync to Mac Now Playing`, `Mirror Mac Media`) |
| Clipboard | `Clipboard Sync` |
| Connections | `Auto-connect ADB`, auto-update, Bluetooth |
| Files | Incoming Shares (`Auto-copy shared images`, auto-mount), APKs, Quick Look, `Headless WebDAV (rclone)` |
| Stream | Local video `Smart Stream`, resume timestamp, cancel on resume, offer TTL, idle timeout |
| About | App name and version |

### Global shortcuts

Change any shortcut in Settings → Shortcuts: click it, press the new combination (`⌃`, `⌥`, `⇧` or `⌘` plus a key), and `Esc` cancels. Changes apply immediately. A modifier alone does not save, and conflicts show a warning.

| Shortcut | Default | Action |
|----------|---------|--------|
| Open menu bar | `⌃⌘B` | Show or hide the menu bar pane |
| Mirror / Pocket | `⌃⌘C` | Open the mirror, or toggle Remove/Mirror when Always on pocket mode is on |
| Stream video | `⌃⌘S` | Start or stop the Mac video stream. A focused mirror keeps `⌃⌘S` for the phone screenshot |
| Alerts | `⌃⌘N` | Open notifications and alerts |
| Mount storage | `⌃⌘M` | Mount or eject phone storage |
| Widgets | `⌃⌘W` | Show or toggle active widgets and notices |
| Clipboard history | `⌃⌘V` | Open the Spotlight clipboard panel |

## Clipboard

Copy on either side and it reaches the other: Mac to phone uses `CB03`, phone to Mac uses `CB01`. History lives in SQLite: the last 24 hours by default, configurable from 1 to 7 days, with old count-based history retired. Mac-sent clips never return to phone history.

`Copy Only When Screen On` holds Mac clips while the phone screen is off and sends them when telemetry reports the screen on. Nothing is written or uploaded while the phone cannot paste.

<p align="center">
  <img src="docs/assets/product-demo-part2.gif" alt="Clipboard history panel with search and Quick Look" width="560" />
</p>

`⌃⌘V` or the clipboard history button opens the searchable panel. The Device tab shows the newest clip with a Quick Look thumbnail: images, single links as `.webloc`, and text as `.txt`. [Clipboard demo (24 s)](docs/assets/product-demo-part2.mp4) · [Snapshot](docs/assets/product-demo-part2.jpg).

From the phone without opening the app: tap the Quick Settings tile to start the link (tap again to send clipboard to the Mac), or use Share → `Send to Mac` for text and images. If the Mac is away, the newest item waits and sends on reconnect; older items arrive through pull refresh.

A single shared image up to 12 MB can go straight to the Mac clipboard via Settings → Files → Incoming Shares → `Auto-copy shared images` (off by default). Batches, larger images and unknown-size shares transfer as files. Images travel over LAN HTTP with a per-install token from Bluetooth, or BLE L2CAP when LAN is unreachable.

## Notifications, media and calls

Forwarded notifications support inline reply, mark read and dismiss from the Mac, with app icons, previews, pinned apps and a view-only `All` list of every active notification. Do Not Disturb stays in sync, quiet hours silence forwarded banners, and the menu bar shows a sound profile flash and a purple DND moon.

Calls, transfers, headless sync, media and notices share one swipeable activity carousel that auto-opens for calls, transfers and sync. On macOS 27.3+, Settings → General → System can move calls and transfers into system Live Activities instead.

The popover shows media playback with album art, title and controls, and `Mirror Mac Media` lets the phone notification control Mac playback.

<p align="center">
  <img src="docs/assets/media-widget.gif" alt="Mac music playback beside the phone media widget and popover media controls" width="640" />
</p>

[Media demo](docs/assets/media-widget.mp4) · [Snapshot](docs/assets/media-widget.jpg).

## Stream and mirror

Pause a local Mac video in IINA, VLC, mpv, QuickTime, Infuse or Elmedia, then accept the offer on the phone to resume from the same point. `Smart Stream` keeps the transfer local. Browser video links use copied-link notifications instead: YouTube links open at `?t=Ns`, and other sites show `Resume m:ss` and `Open · m:ss`. Safari, Chromium and Gecko browsers (Firefox, Zen, LibreWolf, Waterfox) work without AppleScript or Automation prompts; Android matches the page's Open Graph title against Mac Now Playing.

Mirror the phone in a borderless Mac window, or open one app on a virtual display while the phone stays usable. The mirror tile opens full-display mirror; the picker beside it lists the current or last app and the ten most-used apps by Android usage stats. Switch to single-app mode with `⌃⌘A`, save screenshots with `⌃⌘S`, and return to the pocket wedge with `⌘Esc` when Always on pocket mode is on.

<p align="center">
  <a href="docs/assets/app-mirroring.png"><img src="docs/assets/app-mirroring.jpg" alt="A browser video beside the mirrored phone app" width="760" /></a>
</p>

[Full-size screenshot](docs/assets/app-mirroring.png) · [Snapshot JPG](docs/assets/app-mirroring.jpg).

## Files, APKs and the agent CLI

- **Finder drive**: mount `/sdcard` under Applications in Finder through local WebDAV. Eject from the popover or `⌃⌘M`. For headless use, `adbble mount --headless` serves loopback WebDAV without a Finder mount.
- **Send to Android**: share files from Finder or drag them onto the menu bar icon. Share Sheet batches on the phone land in `~/Downloads`.
- **Mac Drive for Phone**: optional BLE-gated WebDAV on the phone (curated, home or custom scope; read-only by default; locked while the screen is off) with one-tap `Send to Phone` credentials.
- **APK Quick Look**: Space on an `.apk` shows icon, version and permissions. Double-click installs via the local transfer link; AdbBle checks installed versionCode and SHA-256 first and opens the app in single-app mirror when the build is current or newer.
- **Agent CLI**: enable Local Agent Control in Settings → General → AI Agentic to expose `adbble` over a `0600` JSON socket. It covers file search and transfer, headless mounts, stream offers, ADB and caffeinate. The bundled [skill](skills/adbble/SKILL.md) documents it.

### ADB over Wi-Fi

ADB uses its own TCP transport; Bluetooth never starts, stops or restarts it.

| Event | What happens |
|-------|--------------|
| Bluetooth connects or drops | Nothing; live ADB stays untouched |
| `Auto-connect ADB` on, endpoint reported | Mac runs `adb connect ip:port`; this is the only auto-connect |
| `Connect` | CB04 `0x01`: phone checks Shizuku, Wi-Fi and `adb_wifi_enabled`, enables wireless debugging and returns the endpoint; Mac connects |
| `Disconnect` | `adb disconnect`, `adb kill-server`, CB04 `0x03` (Shizuku disables wireless debugging) |
| APK update | Reuse the session, or open, install and close |

`Fetch Port` requests the endpoint only. With `Auto-connect ADB` on, the phone reports its endpoint and the button becomes `Connect`/`Disconnect`. Contract: [spec/adb-integration.md](spec/adb-integration.md).

### When Shizuku is unavailable

Shizuku is needed for wireless ADB, background clipboard and silent grants.

- **ADB**: returns `SHIZUKU_STOPPED`; `AdbWifi` cannot toggle `adb_wifi_enabled` or read the port.
- **Background phone-to-Mac clipboard**: Android 10+ blocks background `ClipboardManager`; the tile, share sheet and pull refresh still work.
- **Locked screen**: pulls come from cache; writes wait for unlock through `ClipboardSyncActivity` focus.
- **Silent grants**: setup opens the settings screen; after a restart an `AlarmManager` fallback applies.

Linking, notifications, calls, media, screenshots through `MediaStore`/`READ_MEDIA_IMAGES`, unlocked pull and push (with overlay permission), the tile, share sheet and offline queue still work.

## Sync a folder with rclone

`adbble mount --headless` serves loopback WebDAV at `/sdcard` without a Finder mount, so rclone scripts can copy whole folders. Enable Local Agent Control in Settings → General → AI Agentic and install rclone (`brew install rclone`). This example copies phone `Music` to Mac `~/Music` and leaves the phone unchanged:

```bash
set -euo pipefail
OUT=$(adbble mount --headless --output json)
URL=$(printf '%s' "$OUT" | python3 -c "import sys,json;d=json.load(sys.stdin);assert d['ok'] and d['result'].get('url'),d;print(d['result']['url'])")
ALREADY=$(printf '%s' "$OUT" | python3 -c "import sys,json;print(json.load(sys.stdin)['result']['alreadyServing'])")
rclone copy :webdav:/Music ~/Music --config /dev/null --webdav-url "$URL" --webdav-vendor other --transfers 4 --size-only --exclude '._*'
if [ "$ALREADY" = "False" ]; then adbble unmount --yes; fi
```

The port changes per run: capture it, never save it. Stop the mount only when `alreadyServing` is false. Reverse sync, exact-case matching and mandatory flags are covered in [docs/RCLONE-SYNC.md](docs/RCLONE-SYNC.md).

> [!WARNING]
> `rclone copy` never deletes files. `sync` and `bisync` delete destination files. Run `--dry-run` first and check direction and paths.

## Docs and development

- [docs/INDEX.md](docs/INDEX.md): all docs, decisions and specs
- [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md): build, checks and versioning
- [docs/ROADMAP.md](docs/ROADMAP.md): planned and parked work
- [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md): common problems
- [AGENTS.md](AGENTS.md): repository rules for agent contributions
- [CONTRIBUTING.md](CONTRIBUTING.md) and [CHANGELOG.md](CHANGELOG.md)
