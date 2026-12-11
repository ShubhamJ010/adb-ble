<p align="center">
  <img src="docs/assets/icon.png" alt="ADB BLE" width="112" height="112" />
</p>

<h1 align="center">adb-ble</h1>

<p align="center">
  macOS menu bar companion for Android. Clipboard, images, notifications, calls and media over Bluetooth LE. Wireless ADB over Wi-Fi, on demand. Config and logic on the Mac, a near-idle daemon on the phone.
</p>

<p align="center">
  <img src="docs/assets/demo.gif" alt="ADB BLE menu bar app demo" width="720" />
</p>

## What it is

`adb-ble` makes an Android phone behave like a Mac accessory. One Mac, one phone, one Bluetooth LE link. A lightweight alternative to KDE Connect, MacDroid, OpenMTP, and Android File Transfer.

The Mac app is the product. Settings, clipboard policy, link state and retries live there. The phone is a daemon: one foreground service, no UI, no polling, no wake locks. It advertises while idle, answers the Mac, then stops on disconnect, including telemetry, forwarding, screenshot sync, the HTTP and L2CAP servers and Shizuku refreshes. It keeps no policy of its own, and no background work runs while the Mac is away.

After setup there is nothing to open on the phone. The menu bar is the interface.

No account, no cloud, no analytics. Data stays on your devices.

## Features

- Clipboard text both ways, 16 KiB per item, ring of 5 to 50 (default 10).
- Images and screenshot-to-clipboard over token-guarded LAN HTTP or BLE L2CAP (12 MB cap).
- **Phone storage in Finder & two-way share**: mount `/sdcard` natively over local WebDAV (or `--headless` URL for `rclone` folder sync), drag-drop or Finder Share (`Send to Android`) to phone, and receive Share Sheet batches into `~/Downloads`.
- **Mac Drive for Phone**: opt-in, BLE-gated WebDAV share of Mac folders (curated, home, or custom; read-only default; screen-lock gate) for Android file managers with one-tap `Send to Phone` credentials.
- **Stream Mac video & mirror playback**: send local video files (zero-copy LAN HTTP Range) or browser videos to Android with playback resume, auto-offer on pause (`Smart Stream`), and control Mac media from a phone notification (`Mirror Mac Media`).
- **Agent CLI (`adbble`)**: opt-in `0600` JSON control socket for phone file search/transfer, headless `rclone` sync, stream offers, ADB, and caffeinate.
- Notifications from chosen apps: inline reply, mark read, dismiss, icons, link previews.
- Calls and media: Mac call pill and media widget with album art and controls.
- Screen gate & offline queue: `Copy Only When Screen On` holds clips on Mac; Quick Settings tile and `Send to Mac` queue while disconnected.
- ADB on demand: `Fetch Port`, `Connect`, `Disconnect` for `scrcpy` and dev tools, persisted endpoint cache, and temporary-session APK updates.
- Low power: passive advertising, no polling, threads exit after 60 s idle. 1.4 mAh over 11 h. See [docs/PERFORMANCE.md](docs/PERFORMANCE.md).

## Requirements

### To run

| Part | Needs |
|------|-------|
| Mac | macOS 14 (Sonoma) or newer, Bluetooth LE |
| Phone | Android 8.0 (API 26) or newer, Bluetooth LE |
| Network | Mac and phone on the same Wi-Fi for images and ADB |
| ADB | `adb` on the Mac: `brew install --cask android-platform-tools`, Android SDK platform-tools, or `ADB=/path/to/adb` |
| First setup | USB cable, or the phone's Wireless debugging screen for pairing |
| Wireless ADB | Shizuku or Sui installed, running, authorized once |
| Background clipboard | Shizuku, or the overlay permission for the focus-read fallback |

### To build

| Tool | Version |
|------|---------|
| Xcode or Command Line Tools | 15 or newer, Swift 5.9 |
| JDK | 17 |
| Android SDK | build-tools 35, platform 35 |
| `make` | any recent version |

### On the phone

- Developer options on, with USB debugging for a cable setup.
- Wireless debugging on for the pairing flow. Shizuku can turn it on later.
- Allow the debugging prompt, plus the Bluetooth, notification, media and Shizuku permissions the wizard grants.

`adb` is not bundled. Setup, app updates and the ADB button all need it on the Mac. Shizuku is optional. [What breaks without it](#when-shizuku-is-unavailable).

## Install

### Prebuilt

```bash
brew install --cask shubhamj010/tap/adb-ble
```

Or take `AdbBle.dmg` (or `AdbBle.zip`) from [Releases](https://github.com/ShubhamJ010/adb-ble/releases). Each release also ships `adb-ble.apk` and `SHA256SUMS.txt`.

Allow Bluetooth on first launch. The signed APK ships inside the Mac bundle, and the setup wizard installs it over USB or wireless ADB.

### From source

```bash
make android   # build/android/adb-ble.apk
make cert      # optional: stable "AdbBle Signing" cert
make install   # build, sign, install /Applications/AdbBle.app
```

`make install` refuses an APK from another signer, and any version mismatch between APK, Mac app and `SetupConfig`.

Without `make cert` the app is ad-hoc signed, so macOS asks for Bluetooth again after each rebuild. `make android-cert` creates the Android release keystore. Both keys stay local.

| Target | Command | Result |
|--------|---------|--------|
| Android APK | `make android` | `build/android/adb-ble.apk` |
| macOS app | `make mac` | `build/mac/AdbBle.app`, APK inside |
| Install | `make install` | `/Applications/AdbBle.app`, relaunched |
| Mac cert | `make cert` | `AdbBle Signing` identity |
| Android key | `make android-cert` | `~/.android/adbble-release.keystore` and `.pass` |
| Clean | `make clean` | drops `build/`, `android/build/`, `mac/.build/` |

## Set up

The menu bar app opens a five-step wizard on first launch.

1. `Set up a phone`. Requirements, including Shizuku or Sui for wireless ADB.
2. `Connect over ADB`. `USB` (allow the prompt) or `Wireless` (pairing IP:port and 6-digit code, then connect IP:port). `adb devices` polls only on this page.
3. `Install ADB BLE`. Signature check, install, permissions, start the service. `Use installed app and continue` skips it when the same key is installed.
4. `Phone settings`. `Link this Mac` writes a per-Mac pair token. Optional: `Silence the copied popup`, `Forward notifications`, `Survive battery saver`, `Pin the Quick Settings tile`.
5. `Ready`. Connect Bluetooth now, set up another phone, or finish.

Add, update or reinstall later from `Settings > Phones`. An update keeps phone data and the token. Reinstall wipes phone app settings, then links again.

## Use

Header: ADB button, phone Bluetooth popover (Android version, missing permissions, manual `Update`), Quit.

| Tab | What is there |
|-----|---------------|
| Device | Battery, charging, ringer, notification count with clear and stream buttons, three-stage link status (`Bluetooth`, `ADB over Wi-Fi`, `Clipboard`) |
| Alerts | Forwarded notifications with inline reply, mark read, dismiss; media widget; call pill; history |
| Clip | Clipboard feed, pull to refresh (`CB02`), push, auto sync, image cards with preview, save, copy, link cards, held-clip popover |
| Settings | `Phones`; `ADB` (`Auto-connect ADB`, auto app update); `Notification & Media` (forwarding, screen gate, DND sync, quiet hours, `Smart Stream`, `Mirror Mac Media`); `Notification Apps & Sounds`; `Clipboard Sync`; `Mac Drive for Phone`; `AI Agentic` (`adbble` socket); `System` |

### Clipboard

Copy on either side, the other side gets it. Mac to phone uses `CB03`, phone to Mac `CB01`. The ring size matches the app setting.

With `Copy Only When Screen On`, a Mac clip made while the phone screen is off waits on the Mac, then goes out when telemetry reports the screen on. No write or upload while the phone cannot paste.

### Images

Images and screenshots use LAN HTTP with a per-install token the Mac learns over Bluetooth, or BLE L2CAP when the LAN is unreachable. Notification images, contact photos and album art take the same path, encoded only when the Mac asks.

### ADB over Wi-Fi

ADB is a separate TCP transport. The Bluetooth link never starts, stops or restarts it.

| Event | What happens |
|-------|--------------|
| Bluetooth connects or drops | Nothing. A live ADB session is untouched. |
| `Auto-connect ADB` on, endpoint reported | The Mac runs `adb connect ip:port`. The only automatic connect. |
| `Connect` | CB04 `0x01`. Phone checks Shizuku, Wi-Fi and `adb_wifi_enabled`, turns wireless debugging on, returns IP and port. Mac runs `adb connect`. |
| `Disconnect` | `adb disconnect`, `adb kill-server`, then CB04 `0x03` so Shizuku turns wireless debugging off. |
| APK update needed | Reuse a live session, or open one, install, close. |

`Fetch Port` only asks for an endpoint. With `Auto-connect ADB` on, the phone reports its own and the button goes straight to `Connect` or `Disconnect`. Full contract: [spec/adb-integration.md](spec/adb-integration.md).

### Phone without opening the app

- Quick Settings tile: tap once to start the link, tap again to send the current clipboard to the Mac.
- Share sheet: `Send to Mac` takes text and images from any app.
- With the Mac away, both keep the newest item and send it on reconnect. Older items arrive on a pull to refresh.

### When Shizuku is unavailable

Wireless ADB, background clipboard capture and silent grants need Shizuku.

Breaks:

- ADB actions report `SHIZUKU_STOPPED`. `AdbWifi` cannot toggle `adb_wifi_enabled` or read the port.
- Background phone to Mac clipboard, because Android 10 and later block background `ClipboardManager` reads and `ClipboardMonitor` loses its `IClipboard` hook. Tile, share sheet and pulls still work.
- Locked screen: pulls answer from cache, and writes wait for unlock because `ClipboardSyncActivity` cannot take focus.
- Silent grants. Setup opens Android settings, and a restart falls back to `AlarmManager`.

Still works:

- Link, notifications, calls, media controls.
- Screenshot sync through `MediaStore` with `READ_MEDIA_IMAGES`.
- Pull and push while unlocked, with overlay permission.
- Quick Settings tile and share sheet, with offline queueing.

## Development

### Layout

Phone app in `android/` (Java, no Gradle). Mac app in `mac/` (Swift, SwiftPM). Build scripts in `scripts/`, contracts in `spec/`.

Full map: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

### Checks

```bash
swift test --package-path mac
swiftlint lint --strict --config .swiftlint.yml
./scripts/check-version.sh
make android
```

CI adds `javac -Xlint:all -Werror`, the Android unit test, SpotBugs, PMD and gitleaks. A pull request must touch `CHANGELOG.md` unless labeled `skip-changelog`.

### Versioning

One version for both apps. `0.0.61` build `61` in three files.

| File | Fields |
|------|--------|
| `android/src/main/AndroidManifest.xml` | `versionName`, `versionCode` |
| `mac/Resources/Info.plist` | `CFBundleShortVersionString`, `CFBundleVersion` |
| `mac/Sources/AdbBle/Core/Setup/SetupConfig.swift` | `bundledAppVersionName`, `bundledAppVersionCode` |

Bump all three, add a `CHANGELOG.md` section. `scripts/mac-build.sh` and `scripts/check-version.sh` fail on a mismatch.

### Changing the link

Read [AGENTS.md](AGENTS.md) first.

- No new characteristic, service, UUID or timer when one exists.
- No backward compatibility. Both apps ship together.
- Android stays cheap: no polling, wake locks, extra threads, or work in a BLE callback.
- The Mac owns retry and liveness. The phone answers.

`CB04` opcodes and characteristic UUIDs are fixed.

## Roadmap

Order changes. No dates.

- [ ] scrcpy from the menu bar. Mirror and control the phone over the existing ADB session, without a second tool.
- [x] Mount Android storage in Finder over local WebDAV, no MTP client.
- [ ] Tasker and MacroDroid actions and events: send a clip, toggle ADB, read link and device state.
- [x] Agent skills and CLI. The `adbble` CLI over the local control socket for link state, clipboard, notifications and ADB tasks in Claude, Codex and other clients. No MCP server.

Want one sooner? Open an issue.

## Docs

| Document | Covers |
|----------|--------|
| [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) | Roles, gating, reliability, module map, state |
| [docs/FLOWS.md](docs/FLOWS.md) | Discovery, keepalive, state machine, ADB, clipboard, images |
| [docs/PROTOCOL.md](docs/PROTOCOL.md) | UUIDs, CB01 to CB07, opcodes, telemetry, token |
| [docs/PERFORMANCE.md](docs/PERFORMANCE.md) | Size, memory, CPU, battery, latency |
| [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | Link, ADB, clipboard, notifications, build |
| [spec/adb-integration.md](spec/adb-integration.md) | ADB lifecycle, statuses, validation |
| [docs/decisions/](docs/decisions/) | ADR-001 to ADR-011 |
| [AGENTS.md](AGENTS.md) | Code rules and verification list |
| [CHANGELOG.md](CHANGELOG.md) | Release notes |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Setup, checks, pull request rules |
| [SECURITY.md](SECURITY.md) | Private reporting, scope |

## License

MIT. The software comes with no warranty. See [LICENSE](LICENSE).
