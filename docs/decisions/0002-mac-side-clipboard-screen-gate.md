# ADR-002: Mac-side clipboard screen gate

## Status
Accepted

## Date
2026-11-27

## Context
Every Mac clipboard change is pushed to the phone with a `CB03` GATT write, and every clipboard image is uploaded over LAN HTTP or L2CAP. When the phone screen is off, that work is wasted: Android cannot show the new clipboard to the user, the ping wakes the phone radio for nothing, and the clipboard it lands in is only seen much later (or overwritten again before the user looks). Users also asked for a clean phone clipboard on wake. The value they get should be the last clip they copied, not a stream of intermediate ones.

A first implementation put the gate on the phone (`clipGate` flag in the `CB06` `0x06` config, a screen receiver in `AdbPortService`, a held-clip slot, and a deferred image notification). That still paid for the transfer it was trying to avoid: the text write, the image port request, and the whole upload happened only to be parked on the phone's side. It also split one policy across two apps and made the phone hold state it does not need.

## Decision

### 1. Decide and hold on the Mac
- **`BleHandshake`**: add `shouldHoldClipForPhone: (() -> Bool)?`. `checkMacPasteboard` asks it before `writeClip`; when true the text is handed back through `onClipHeld: ((String) -> Void)?` and nothing is written. Images are already routed through `onMacImageDetected`, so the app holds them before any port request.
- **`AppModel`**: keep exactly one pending clip in `heldPhoneClip` (`.text(String)` or `.image(Data, mimeType)`), overwritten by newer clips. `isPhoneClipHeldNow` is `isClipScreenGateEnabled && !isPhoneScreenOn`.
- **Gate every Mac -> phone path**, including the pasteboard watcher: `pushClipboardText`, `pushMacClipImage` (manual `Push`, held-clip release, auto-detected images via `handleMacImageDetected`), and `handleAutoWriteFailed` when a reconnect retry lands after the screen went off.
- **Release on the screen-off -> on edge**: `updatePhoneScreenState(true)` flushes the slot; `setClipScreenGate(false)` also flushes, so turning the setting off is itself a release. `flushHeldPhoneClip` defers one tick if the single clipboard watchdog is busy, then re-enters.

### 2. Learn the screen state from existing telemetry
- `DeviceTelemetryMonitor` already emits a `CB07` map and is started/stopped with the GATT link. Add `scr` (boolean, `PowerManager.isInteractive()`, cached from `ACTION_SCREEN_ON`/`ACTION_SCREEN_OFF`) and re-emit when the map changes.
- The Mac decodes it as `DeviceTelemetry.isScreenOn` and `applyTelemetry` calls `updatePhoneScreenState`, which also keeps `isPhoneScreenOn` fresh for the alerts screen-gate indicator. `CB06` `0x0B` (screen) remains the forwarding path when notification forwarding is on.
- `isPhoneScreenOn` is forced to `false` on GATT disconnect. With the gate on, clips copied while the link is down are held and released by the first telemetry frame after reconnect instead of being parked in the reconnect retry slot.

### 3. Delete the phone-side gate (no compatibility shim)
- Remove `KEY_CLIP_SCREEN_GATE`, `clipScreenGateEnabled`, `HeldMacClip`, the held-clip lock/slot, `screenStateReceiver`/`screenOnState`, `applyMacClipText`/`applyMacClipImage`, `flushHeldMacClip`/`clearHeldMacClip`, `setClipScreenGate`, `clipGate` parsing in `applyForwarderConfig`, and the `deferred` argument on `postImageNotification`/`HandoverNotifications.postImage` ("Image copied to clipboard" again).
- The clip listeners write straight through: `clipboardMonitor.setClipboardText(...)` and `clipboardMonitor.setClipboardImage(file, mime)` plus the normal notification.
- Ship both sides together; no fallback for an older phone build.

### 4. Minimal UI
- The Auto Sync deck shows `Holding` with the shared `HelpTooltip` instead of a fake lane animation: screen-on is required for Mac -> phone clipboard, or the setting can be turned off in `Settings -> Clipboard Sync`.
- The toggle stays in Settings (`Copy Only When Screen On`), off by default, with a tooltip describing the hold-on-Mac behavior.

## Alternatives considered

### Keep the gate on the phone and defer the write there
- **Pros**: Mac stays policy-free; one place to change.
- **Cons**: Pays the `CB03` write, the image port handshake, and the full upload before parking the clip; needs a screen receiver and held state in the headless service; two apps must agree on the flag.
- **Rejected**: Holding on the Mac removes the payload entirely, which is the actual cost being avoided.

### Write immediately, then restore the previous clipboard on screen-off
- **Pros**: No extra state; the clip is always on the phone.
- **Cons**: Flashes the clipboard while the phone is asleep, races with any user copy, and cannot be undone for images already written.
- **Rejected**: It makes the undocumented assumption that nothing else touches the clipboard while the screen is off.

### Poll screen state from the Mac (`CB04`/`CB06` query on every copy)
- **Pros**: No new telemetry field.
- **Cons**: Adds a round trip per clipboard change and wakes the phone for the query that the gate is trying to avoid.
- **Rejected**: `CB07` is already subscribed for the whole link lifetime, so pushing `scr` costs nothing extra.

## Consequences
- **Payload savings**: while the gate is on and the screen is off, no `CB03` write, no `CB05` `0x02` port request, and no HTTP/L2CAP image transfer occurs. The phone radio stays idle until the user wakes it.
- **One-slot semantics**: only the newest held clip survives; a second copy while the screen is off replaces the first. Held images stay in memory (bounded by the existing 12 MB image cap) until released, and a mac app quit drops the held clip.
- **Ordering**: a reconnecting link or a busy clipboard watchdog delays the release by at most a few hundred milliseconds; the clip is never silently dropped when the gate is off.
- **Freshness**: the gate trusts the last `scr` value. If the phone screen turns on while the link is down, the clip waits for the next telemetry frame after reconnect.
- **No backward compatibility**: the phone no longer understands `clipGate`; an older APK ignores the setting (and never holds), which is safe but does not save the payload. Both apps are expected to be updated together.
- **Setting default**: the gate is off by default, so existing behavior is unchanged unless the user turns it on.
