# Parked TODOs

## Mirror (scrcpy)

- [ ] **[High] Mic forwarding**: Forward Mac microphone audio to phone for calls and voice notes (currently `audio=true` is phone -> Mac only).
- [ ] **Pinch-to-zoom**: `.magnify` events dispatched in monitor/session never reached handler ([ADR-0013](decisions/0013-scrcpy-control-input-and-uhid-keyboard.md#L66)); debug and restore two-finger pinch gesture.
- [ ] **Mute vibration / haptics while mirroring**: Use ADB (`settings` / `cmd`) to disable phone vibration/haptics during live mirror and restore on stop/cleanup (same save/restore pattern as `show_ime_with_hard_keyboard`).

## BLE / Multi-Device

- [ ] **Multi-Android picker**: `Setup` pairs this Mac to an Android over `CB04` `0x07`, but discovery in [BleLink.swift:1155](/Users/sj/Desktop/ws/adb-ble/mac/Sources/AdbBle/Core/BLE/BleLink.swift#L1155) still takes the first `ADB0` peripheral. Add a picker keyed by `SetupCoordinator.registry` before claiming multi-Android links.

## Storage / Share

- [ ] **WebDAV LAN IP-change push & USB `adb reverse` fallback**: Deferred in [ADR-0010](decisions/0010-phone-to-mac-webdav-share.md#L29-L30).
- [ ] **macOS FileProvider ghost files**: Parked future exploration in [RFC-0001](rfcs/0001-macos-fileprovider-ghost-files.md#L3).
