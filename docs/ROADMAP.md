# Roadmap

Ex-README roadmap + old TODO. Order changes, no dates.

## Planned

- [x] scrcpy from menu bar: mirror/control via existing ADB session, no second tool.
- [x] Finder mount via local WebDAV, no MTP client.
- [ ] Tasker/MacroDroid actions/events: send clip, toggle ADB, read link/device state.
- [x] Agent skills/CLI: `adbble` socket (Claude/Codex/other) for link/clipboard/notifications/ADB. No MCP.

Want one sooner? Open an issue.

## Mirror (scrcpy)

- [x] **[High] Mic forwarding**: Mac mic → phone (calls/voice notes); `audio=true` phone -> Mac only.
- [ ] **Pinch-to-zoom**: `.magnify` monitor/session events never reached handler ([ADR-0013](decisions/0013-scrcpy-control-input-and-uhid-keyboard.md#L66)); restore two-finger pinch.
- [ ] **Mute vibration/haptics while mirroring**: ADB (`settings`/`cmd`) off in mirror, restore on stop/cleanup (pattern: `show_ime_with_hard_keyboard`).

## BLE / Multi-Device

- [ ] **Multi-Android picker**: `Setup` pairs via `CB04` `0x07`; [BleLink.swift:1178](../mac/Sources/AdbBle/Core/Ble/BleLink.swift#L1178) takes first `ADB0`. Add `SetupCoordinator.registry` picker first.

## Storage / Share

- [ ] **WebDAV USB `adb reverse` fallback**: AP-isolated Wi-Fi. Deferred [ADR-0010](decisions/0010-phone-to-mac-webdav-share.md#L30). (LAN IP rebind/re-push shipped 2026-12-14 on Mac IPv4 change.)
- [ ] **macOS FileProvider ghost files**: parked in [RFC-0001](rfcs/0001-macos-fileprovider-ghost-files.md#L3).
