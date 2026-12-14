# ADR-002: Mac-side clipboard screen gate

## Status
Accepted

## Date
2026-11-27

## Context
Mac clipboard changes push to phone via `CB03` GATT write. Images upload via LAN HTTP/L2CAP. Screen off, that is wasted: Android cannot show clip, ping wakes radio, clip seen late or overwritten. Users want clean clipboard on wake: last copied clip, not intermediates.

First version gated on phone (`clipGate` in `CB06` `0x06` config, screen receiver in `AdbPortService`, held slot, deferred image notification). It still paid transfer avoided: text write, image port request, full upload, then parked on phone. Policy split across apps. Phone held unneeded state.

## Decision

### 1. Decide and hold on the Mac
- `BleHandshake.shouldHoldClipForPhone: (() -> Bool)?`. `checkMacPasteboard` asks before `writeClip`. True: text returns via `onClipHeld: ((String) -> Void)?`, nothing written. Images route via `onMacImageDetected`, held before port request.
- `AppModel.heldPhoneClip`: one clip only, `.text(String)` or `.image(Data, mimeType)`, newer overwrites. `isPhoneClipHeldNow = isClipScreenGateEnabled && !isPhoneScreenOn`.
- Gate all Mac→phone paths incl. watcher: `pushClipboardText`, `pushMacClipImage` (manual `Push`, held release, `handleMacImageDetected` auto images), `handleAutoWriteFailed` retry landing after screen-off.
- Release on screen-off→on. `updatePhoneScreenState(true)` flushes. `setClipScreenGate(false)` flushes too. `flushHeldPhoneClip` defers one tick if watchdog busy, then re-enters.

### 2. Learn the screen state from existing telemetry
- `DeviceTelemetryMonitor` already emits `CB07`, started/stopped with GATT. Add `scr` (bool, `PowerManager.isInteractive()`, cached `ACTION_SCREEN_ON`/`ACTION_SCREEN_OFF`), re-emit on map change.
- Mac decodes `DeviceTelemetry.isScreenOn`. `applyTelemetry` → `updatePhoneScreenState`, keeps `isPhoneScreenOn` for alerts indicator. `CB06` `0x0B` (screen) stays forwarding path when notification forwarding on.
- GATT disconnect forces `isPhoneScreenOn=false`. Gate on, link-down clips hold, first post-reconnect telemetry releases. Not reconnect retry slot.

### 3. Delete the phone-side gate (no compatibility shim)
Remove `KEY_CLIP_SCREEN_GATE`, `clipScreenGateEnabled`, `HeldMacClip`, held lock/slot, `screenStateReceiver`/`screenOnState`, `applyMacClipText`/`applyMacClipImage`, `flushHeldMacClip`/`clearHeldMacClip`, `setClipScreenGate`, `clipGate` parse in `applyForwarderConfig`, `deferred` arg on `postImageNotification`/`HandoverNotifications.postImage` ("Image copied to clipboard" again).
Listeners write through: `clipboardMonitor.setClipboardText(...)`, `clipboardMonitor.setClipboardImage(file, mime)`, normal notification. Ship both sides together, no older-phone fallback.

### 4. Minimal UI
Auto Sync deck shows `Holding` + shared `HelpTooltip`, no fake lane animation. States screen-on required for Mac→phone clipboard, or disable in `Settings -> Clipboard Sync`. Toggle there (`Copy Only When Screen On`), default off, tooltip explains hold-on-Mac.

## Alternatives considered

### Keep the gate on the phone and defer the write there
Mac policy-free, one change point. Pays `CB03` write, image port handshake, full upload before parking. Needs screen receiver, held state in headless service, flag agreement. Rejected: Mac hold removes payload, the cost avoided.

### Write immediately, then restore the previous clipboard on screen-off
No extra state, clip always on phone. Flashes clipboard asleep, races user copy, images written cannot undo. Rejected: assumes nothing else touches clipboard screen-off.

### Poll screen state from the Mac (`CB04`/`CB06` query on every copy)
No new telemetry field. Round trip per change, wakes phone for query gate avoids. Rejected: `CB07` subscribed whole link life, pushing `scr` costs nothing.

## Consequences
- Gate on + screen off: no `CB03` write, no `CB05` `0x02` port request, no HTTP/L2CAP image transfer. Radio idle until wake.
- Newest held clip only. Second screen-off copy replaces first. Held images in memory, existing 12 MB cap. Mac quit drops held clip.
- Reconnect/busy watchdog delays release ≤ few hundred ms. Gate off never drops clip silently.
- Gate trusts last `scr`. Screen-on while link down waits next post-reconnect telemetry.
- No backward compat. Phone ignores old `clipGate` setting, never holds. Safe, saves nothing. Update both apps together.
- Default off. Behavior unchanged unless enabled. Turning it on trades phone radio use for a possible wait until the screen next turns on and telemetry reports that change.
