# Parked TODOs

## Mirror (scrcpy)

- [ ] **[High] Mic forwarding**: Forward Mac microphone audio to phone for calls and voice notes (currently `audio=true` is phone -> Mac only).
- [ ] **Native scrcpy clipboard**: Switch clipboard sync to scrcpy native (`SET_CLIPBOARD` / `clipboard_autosync`) while mirror is live and pause `AdbBle` BLE clipboard auto-sync during that time.
- [ ] **Landscape / rotation resize + shortcut**: Dynamically resize `MirrorPanelController` when `ScrcpyStreamEngine.videoSize` changes aspect (portrait <-> landscape) and add a rotate shortcut.
- [ ] **Volume & Power keybinds**: Add Mac shortcuts for `VOLUME_UP`, `VOLUME_DOWN`, and `POWER` (lock/sleep phone).
- [ ] **Right-click window snap**: Right-click anywhere on mirror window toggles side (left <-> right on active display; if moved elsewhere, snap back to left).
- [ ] **`⌘Q` passthrough**: Let `⌘Q` pass through `MirrorPanelController` `keyMonitor` instead of returning `nil`, so `⌘Q` quits `AdbBle` while mirror is focused.
