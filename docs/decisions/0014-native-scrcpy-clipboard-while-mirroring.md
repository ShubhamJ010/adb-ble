# 0014 — Native scrcpy clipboard while mirroring; BLE auto-sync paused

- Status: Accepted
- Date: 2026-12-14
- Related: ADR-006 (tiered BLE clipboard sync), ADR-012/013 (mirror window) `AGENTS.md` → "Mirror window", `spec/scrcpy-integration.md` → "Clipboard ownership"

## Context

While the mirror is live, two clipboard owners fought over the same
clipboards: the BLE bridge (CB01 notifies phone → Mac, pasteboard watcher
Mac → phone over CB03) and the phone itself. A copy made in the mirror
window could land twice, stale, or not at all, and the Mac → phone watcher
polled at 1.2 s while a paste keypress needs the clip *now*.

## Decision

**Exactly one owner at a time, switched by mirror liveness:**

- Mirror live (`phase == .live`; `AppModel.setMirrorLive`): scrcpy native
  clipboard is the only auto-sync path, both directions.
  - Server launches with `clipboard_autosync=true`. Phone copies arrive as
    control-socket device messages (type 0) and are applied to the Mac
    pasteboard (`AppModel.applyMirrorPhoneClipboard`).
  - Mac copies go out as `SET_CLIPBOARD` (type 9, sequence 0, paste=false)
    from the existing pasteboard watcher, rerouted by `BleLink` instead of
    written over BLE. ⌘V in the mirror window intercepts to
    `SET_CLIPBOARD(paste=true)` (server sets the clip, then presses
    KEYCODE_PASTE) instead of HID Ctrl+V — upstream scrcpy semantics, so a
    copy made inside the watcher interval still pastes.
  - BLE clipboard *auto-sync* is paused: watcher writes/images/alerts are
    suppressed, CB01-notify phone clips are not dispatched, and CB05 image
    downloads are dropped. Nothing is queued — clips made during the
    mirror are carried natively or not at all.
- Mirror stopped/failed: BLE auto-sync resumes (`BleLink` watcher restarts;
  its change count resets on the switch, so no stale replay).

Echo control lives in `MirrorSession` (last sent / last received this run),
backed by the existing `markLocalPasteboardChange` on apply.

## Consequences

- Text only while mirroring: native clipboard has no image path, so copied
  images do not sync during a mirror (manual BLE Push/Pull still work —
  only *auto-sync* pauses).
- Manual Pull/Push/refresh buttons are unchanged at all times.
- The control socket is no longer write-only: `ScrcpyDeviceMessageParser`
  frames clipboard/ack/UHID-output messages; clipboard loss never kills
  the stream.
