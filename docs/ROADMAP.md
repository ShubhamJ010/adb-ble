# Roadmap

Ex-README roadmap + old TODO. Order changes, no dates.

## Planned

- [x] scrcpy from menu bar: mirror/control via existing ADB session, no second tool.
- [x] Finder mount via local WebDAV, no MTP client.
- [ ] Tasker/MacroDroid actions/events: send clip, toggle ADB, read link/device state, ping phone (ring + notification), create notification.
- ~~**Apple Shortcuts / App Intents**~~: dropped for ad-hoc/self-signed builds — `linkd` requires a real Apple `TeamIdentifier` (`Unable to get teamId from in.sj010.adbble.mac`), so Spotlight/Shortcuts actions fail to execute without the $99 Apple Developer certificate (see [ARCHITECTURE](ARCHITECTURE.md)). `CoreSpotlight` app search works without a Team ID; custom notification pinning lives in Settings → Notifications & Media instead.
- [x] Agent skills/CLI: `adbble` socket (Claude/Codex/other) for link/clipboard/notifications/ADB. No MCP.

Want one sooner? Open an issue.

## Mirror (scrcpy)

- [x] **[High] Mic forwarding**: Mac mic → phone (calls/voice notes); `audio=true` phone -> Mac only.
- [ ] **Pinch-to-zoom**: `.magnify` monitor/session events never reached handler ([ADR-0013](decisions/0013-scrcpy-control-input-and-uhid-keyboard.md#L66)); restore two-finger pinch.
- [ ] **Mute vibration/haptics while mirroring**: ADB (`settings`/`cmd`) off in mirror, restore on stop/cleanup (pattern: `show_ime_with_hard_keyboard`).
- [x] **PiP mode**: shipped as pocket mode — floating mirror tilts/slides to the screen edge leaving a corner wedge (+ upright Apps button); unpocket restores it exactly as it was (full or single-app).
- [ ] **Display calibration**: Touch/pointer coordinate & aspect calibration for mirror.
- [x] **Single-app launch**: launch an individual Android app into a mirror virtual display (Apps picker, `SingleAppStatusBar` hover reset to full mirror).

## UI

- [ ] **Material You colors**: Dynamic Material You color tokens in Android UI.
- [x] **Single-page UI**: Drop tabs; merge into one-page layout.

## Camera

- ~~**Mac FaceTime -> Android front cam**~~: dropped, not feasible — scrcpy has no camera-frame injection; would need a custom Android virtual-camera provider app.
- ~~**Android cam -> Mac webcam**~~: dropped, not feasible — macOS virtual camera needs a signed system extension/DriverKit provider, out of scope for this app's signing/distribution.

## BLE / Multi-Device

- [x] **Multi-Android picker**: `SetupCoordinator.registry` holds paired phones; `DeviceSwitcherView` picks among them and `BleLink`'s advertisement filter matches registered devices (no first-`ADB0` grab).
- [x] **Multi-device quick switch**: switch paired Androids via BLE popover (`DeviceSwitcherPanel`/`switchToDevice`) and menu-bar right-click.

## Storage / Share

- [ ] **WebDAV USB `adb reverse` fallback**: AP-isolated Wi-Fi. Deferred [ADR-0010](decisions/0010-phone-to-mac-webdav-share.md#L30). (LAN IP rebind/re-push shipped 2026-12-14 on Mac IPv4 change.)
- [ ] **macOS FileProvider ghost files**: parked in [RFC-0001](rfcs/0001-macos-fileprovider-ghost-files.md#L3).
