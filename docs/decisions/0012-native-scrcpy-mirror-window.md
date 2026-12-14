# 0012 — Native mirror window driven by scrcpy (foundation)

- Status: Accepted (phase 1); phone input superseded by ADR-0013 (2026-12-14) —
  the view-only constraint below is lifted there, video/audio decisions stand
- Date: 2026-12-11
- Related: ADR-004 (Mac owns the ADB lifecycle), ADR-0013 (control-socket input, UHID keyboard), `spec/scrcpy-integration.md` → "Window contract"

## Context

The Mac app already owns the ADB transport, the phone's clipboard, notifications
and `/sdcard`. A user watching the phone still needs a second app (scrcpy) with
its own window, its own shortcuts and its own lifecycle.

We want one native window that:

- opens from the Device tab with one Liquid Glass button,
- only exists while ADB is connected,
- turns macOS trackpad gestures into Android ones (top band → notifications,
  bottom band → home, right edge → back),
- lets the Mac's media keys and short Mac shortcuts drive the phone while the
  window is focused,
- floats like a picture-in-picture card, and
- leaves no process behind when the window closes or the app quits.

## Decision

**scrcpy is the video engine; the Mac app owns the window, the input mapping and
the process.**

1. `ScrcpyLocator` finds the binary (`$SCRCPY`, then Homebrew and local paths)
   and reads its version once. A missing install is a shown state, not an error.
2. `MirrorEngine` is the seam. `ScrcpyProcessEngine` runs the `scrcpy` client as
   a child process with `--no-audio` and `--no-clipboard-autosync` (the BLE
   clipboard channel stays the only clipboard path), and terminates it on stop,
   close and quit. A generation token keeps a finishing old process from
   reporting into a new session.
3. `MirrorGestureRouter` is pure: a normalized swipe becomes one `MirrorAction`.
   Actions map to `adb shell` in exactly one place (`MirrorAction.shellArguments`),
   so media keys, shortcuts and swipes never build their own commands.
4. `MirrorPanelController` hosts a borderless, non-activating `NSPanel` with the
   SwiftUI shell. Two-finger scroll phases and ⇧⌘ shortcuts arrive through
   `MirrorHostingView`; media keys come through a local `.systemDefined` monitor
   that only fires while the panel is key.
5. ADB is the gate. The Device tab tile is disabled without a live transport,
   and the session shows why if the transport drops.

### Phase 2: in-window video

`ScrcpyStreamEngine` runs the server itself (jar from
`ScrcpyInstall.serverJarPath`, a reverse tunnel to a local listener, and the
client's exact server arguments), parses the stream (`ScrcpyStreamParser`:
80-byte handshake, then pts/flags+size packets; verified against
scrcpy-server 5.0.1 on a real device), and decodes H.264 with VideoToolbox
into the stage. Only the stage changed: the router, shortcuts, layout and
state machine are untouched, per the plan.

## Consequences

- No new Android code, no new BLE characteristic, no polling. Everything rides
  the existing `adb shell` path.
- One mirror process per window. Closing the window or quitting the app always
  stops it.
- Quality presets (`compact`, `balanced`, `sharp`) live in one enum and are
  remembered in `UserDefaults`.
- Phase 2 swapped the video surface without touching the gesture router, the
  shortcuts or the window layout.
