# 0014 — Native scrcpy clipboard while mirroring; BLE auto-sync paused

- Status: Accepted
- Date: 2026-12-14
- Related: ADR-006 (tiered BLE clipboard sync), ADR-012/013 (mirror window) `spec/scrcpy-integration.md` → "Clipboard ownership"

## Context

Live mirror had two clipboard owners: BLE bridge (CB01 phone → Mac, watcher Mac → phone CB03) and phone. Mirror copies could land twice, stale, or never. Watcher polled 1.2 s. Paste needs clip now.

## Decision

**One owner at a time, switched by mirror liveness:**

- Mirror live (`phase == .live`; `AppModel.setMirrorLive`): scrcpy native clipboard only auto-sync, both directions.
  - Server `clipboard_autosync=true`. Phone copies: control-socket device messages type 0 → Mac pasteboard (`AppModel.applyMirrorPhoneClipboard`).
  - Mac copies: `SET_CLIPBOARD` type 9, sequence 0, paste=false, from pasteboard watcher, rerouted by `BleLink`, not BLE. ⌘V intercepts → `SET_CLIPBOARD(paste=true)` (server sets clip, presses KEYCODE_PASTE), not HID Ctrl+V. Upstream scrcpy semantics, so skip-interval copies paste.
  - BLE auto-sync paused: watcher writes/images/alerts suppressed, CB01-notify clips undispatched, CB05 image downloads dropped. Nothing queued.
- Mirror stopped/failed: BLE auto-sync resumes. `BleLink` watcher restarts, change count resets, no stale replay.

Echo control: `MirrorSession` (last sent/received this run), backed by `markLocalPasteboardChange` on apply.

## Consequences

- Text only mirroring. Native clipboard has no image path. Images do not sync during mirror. Manual BLE Push/Pull still work. Only auto-sync pauses.
- Manual Pull/Push/refresh unchanged always.
- Socket no longer write-only: `ScrcpyDeviceMessageParser` frames clipboard/ack/UHID-output. Clipboard loss never kills stream.
