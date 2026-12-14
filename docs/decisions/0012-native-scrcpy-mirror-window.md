# 0012 — Native mirror window driven by scrcpy (foundation)

- Status: Accepted (phase 1); phone input superseded by ADR-0013 (2026-12-14),
  view-only constraint there lifted, video/audio decisions stand
- Date: 2026-12-11
- Related: ADR-004 (Mac owns the ADB lifecycle), ADR-0013 (control-socket input, UHID keyboard), `spec/scrcpy-integration.md` → "Window contract"

## Context

Mac app owns ADB, clipboard, notifications, `/sdcard`. Phone viewing still needed second app (scrcpy): own window, shortcuts, lifecycle.

Want one native window: Device tab Liquid Glass button opens it. Exists only while ADB connected. Trackpad gestures map to Android (top band → notifications, bottom band → home, right edge → back). Mac media keys/short shortcuts drive phone while focused. Floats picture-in-picture. Leaves no process on close/quit.

## Decision

**scrcpy is video engine. Mac app owns window, input mapping, process.**

1. `ScrcpyLocator` finds binary (`$SCRCPY`, Homebrew, local paths), reads version once. Missing install is shown state, not error.
2. `MirrorEngine` seam. `ScrcpyProcessEngine` runs `scrcpy` child process with `--no-audio`, `--no-clipboard-autosync` (BLE clipboard only path). Stops on stop/close/quit. Generation token stops finishing old process reporting into new session.
3. `MirrorGestureRouter` pure: normalized swipe → one `MirrorAction`. Only `MirrorAction.shellArguments` maps actions to `adb shell`. Media keys, shortcuts, swipes never build commands.
4. `MirrorPanelController` hosts borderless non-activating `NSPanel` + SwiftUI shell. `MirrorHostingView` delivers two-finger scroll phases, ⇧⌘ shortcuts. Local `.systemDefined` monitor delivers media keys only while panel key.
5. ADB gates: Device tile disabled without live transport. Session shows why on transport drop.

### Phase 2: in-window video

`ScrcpyStreamEngine` runs server (jar `ScrcpyInstall.serverJarPath`, reverse tunnel to local listener, client's exact server arguments), parses stream (`ScrcpyStreamParser`: 80-byte handshake, pts/flags+size packets, verified scrcpy-server 5.0.1 real device), decodes H.264 via VideoToolbox into stage. Only stage changed. Router, shortcuts, layout, state machine untouched, per plan.

## Consequences

- No new Android code, BLE characteristic, or polling. All rides existing `adb shell`.
- One mirror process per window. Window close/app quit always stops it.
- Presets (`compact`, `balanced`, `sharp`) in one enum, remembered in `UserDefaults`.
- Phase 2 swapped video surface only.
