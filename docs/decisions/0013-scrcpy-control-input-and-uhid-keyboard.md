# 0013 — Phone input over scrcpy control socket (touch, trackpad, UHID keyboard)

- Status: Accepted
- Date: 2026-12-14
- Related: ADR-0012 (mirror video/audio foundation), ADR-004 (Mac owns ADB lifecycle), `spec/scrcpy-integration.md` → "Keyboard HID"

## Context

ADR-0012: mirror view-only. `ScrcpyStreamEngine` runs scrcpy-server 5.0.1, decodes H.264 in-window, plays audio. Control socket silent → phone gets zero input.

Want: click=tap, drag=swipe, trackpad 2-finger=swipe, wheel=scroll; Mac keyboard types, ⌘C/V/X/A/Z work; Enter=send, Shift+Enter=newline in chat; soft IME hidden.

Constraints: no Android code, no new BLE characteristic, no phone polling. All rides existing server process (ADR-0012).

## Decision

**Input rides scrcpy control socket. Mac owns all translation.**

1. **Control socket.** Server args +`control=true`. Accept order video/audio/control; control never sends bytes → classified by order (3rd), stored `controlConnection`. Input fire-and-forget: dead control ≠ kill stream (video socket owns failure). Encodings in `ScrcpyControlMessage`, verified byte-for-byte vs server 5.0.1 `ControlMessageReader`: touch=2, scroll=3, UHID create/input/destroy=12/13/14.

2. **Touch + scroll.** Point normalized 0…1 in aspect-fit video rect → exact decoded-video pixels (server drops size-mismatch events). Click=down/up tap. Drag=down/move/up, pointer id -2. Trackpad 2-finger = swipe replay (down@origin, moves, up; 6px slop → tap stays silent; gain/caps in `MirrorScrollMapper`); momentum dropped. Wheel=scroll units (1 unit=50pts, capped/event).

3. **Pinch: dropped.** Implemented, never worked on device (magnify events dispatched, session handler never entered — unresolved). All pinch code since removed.

4. **Keyboard = UHID HID reports** (native `scrcpy -K`). UHID id 1 "AdbBle Keyboard" created on control-connect in full-display mirror and lazily on the first keystroke in single-app mirror (detached on blur, hover-exit, or pocket), boot 8-byte descriptor, destroyed on teardown. `MirrorSession` held-key set → full report per change. Modifier byte from flags (left bits); `flagsChanged` monitor refreshes (macOS modifiers = flagsChanged, never keyDown) → no stuck modifier. Caps: usage-57 tap when Mac caps toggles. Table (`MirrorKeyboard.hidUsage`) + wire format locked by `MirrorKeyboardTests`.

5. **Shortcuts, Mac-side, one place.** ⌘C/V/X/A/Z (+⇧⌘Z redo), ⌘⌫/fwd-del: Meta bit → Ctrl bit (Android apps expect Ctrl). ⌘←/→/↑/↓ → Home/End usages.

6. **Enter universal, no per-app gate.** Enter/⌘Enter → Ctrl+Enter report. Shift+Enter → plain Enter report (0 modifiers). Verified live vs WhatsApp: Ctrl+Enter + Shift+Enter = send; plain/Meta/Numpad Enter = newline; Alt+Enter = nothing. Ctrl bit = editor-action send signal; plain EditText ignores Ctrl → newline/submit as designed.

7. **IME policy.** Full-display: start saves `show_ime_with_hard_keyboard`, sets 0, restores in scid-scoped cleanup on stop. 0 blocks future show, not latched IME → after control-connect dismiss once: on-device `grep -m 1 mInputShown`; while shown (max 3) `input keyevent 4` (Back). Back+IME-shown = policy consumes, hides IME, no navigation. Never Back when hidden. Single-app: saves the prior value, sets 1, restores on cleanup, and does not run the latched dismiss.

## Alternatives considered

### Inject-keycode channel (v1)
- Pros: trivial Mac virtual-code → `KEYCODE_*` map; Meta bits for ⌘.
- Cons: virtual device → hide-IME-on-hard-key never fires, soft IME kept appearing; B→Q wrong-key bug.
- Rejected: keyboard must be real HID device.

### ACTION_MULTIPLE newline (Shift+Enter)
- Pros: commits `"\n"` text, bypasses editor SEND action in theory.
- Cons: on-device WhatsApp: literally nothing happened.
- Rejected: dead path, removed.

### Per-app gate (adb package lookup per Enter, WhatsApp-only)
- Pros: worked (Enter→Ctrl+Enter only in `com.whatsapp`).
- Cons: dumpsys round-trip per Enter, down/up races, fragile on app switch; user rejected as hack.
- Rejected: universal (6) needs zero detection.

### INJECT_TEXT / clipboard paste
- Pros: text APIs exist in protocol.
- Cons: server charmap turns `"\n"` → plain Enter event, no Shift → unreliable; paste clobbers clipboard.
- Rejected: unreliable + side effects.

### Accessibility service clicks Send (Enter2Send-style)
- Pros: forces send in any chat app, any Enter handling.
- Cons: phone-side service + permission; breaks no-Android-code/cheap-phone rule.
- Rejected: disproportionate — Ctrl+Enter already hits WhatsApp send path.

## Consequences

- No Android code, no BLE change. Mapping Mac-only (`MirrorKeyboard`, `MirrorScrollMapper`, `ScrcpyControlMessage`, `MirrorSession`); phone = stock server only.
- Input loss ≠ stream death (fire-and-forget); failure via stream path only.
- Enter: universal signal, per-app outcome. Chat=send, multiline=newline, single-line=submit. Tradeoff: Termux binds Ctrl+Enter=newline → Enter/Shift+Enter flipped there.
- US layout assumed (HID position-based; Android applies its layout). Caps sync approximate.
- Pinch dropped: `.magnify` events arrived and dispatched, session call never entered (0/300+ attempts, scroll path same fn fine). Root cause unresolved; feature removed rather than shipped broken.
- Gotcha: no full dumpsys via `AdbRunner` — pipe drains at exit only, >64KB output deadlocks writer till timeout. Grep on-device (`dismissSoftKeyboardIfShown`).
- Tests lock past bugs: B usage, bracket order, ⌘→Ctrl swap, Enter byte, UHID wire format.

## Amendment 2026-12-14 — system keys

Window keys moved from local-close to phone-system actions, all consumed in the panel key monitor (both edges, no HID leak):

- `Esc` → Android Back (`KEYCODE_BACK`=4 via inject-keycode; HID usage 41 rejected — app-dependent). Not live → hide window.
- `⌥W` → phone Home (`KEYCODE_HOME`=3, same channel; HID usage 74 = cursor Home, wrong).
- `⌘Esc` → quit mirror session + close window. (`⌘Q` reverted to normal app quit — see routing note below.)
- `⌥E` toggles notification shade → `cmd statusbar expand-notifications/collapse` via adb shell; `⌥E` then `E` within 1s → `cmd statusbar expand-settings` (quick tiles). Protocol types 5/7 tried first: bytes reach server handler, but OxygenOS/Android 14 silently ignores its reflection call (no error in server log; `cmd statusbar` verified working on device, commands listed by `cmd statusbar help`).
- `⌘R` restart unchanged (hosting `performKeyEquivalent`; its key-up now swallowed).

Inject-keycode encoder revived for Back/Home only. Keyboard still HID-only.

⌘Q routing fix (same day): App-menu Quit equivalent beat the keyDown monitor, and the `.nonactivatingPanel` style meant clicks never activated AdbBle — ⌘Q landed on the frontmost app beneath. Panel now activating; ⌘Q claimed in `MirrorPanel.performKeyEquivalent` (key window beats main menu) plus a monitor pre-guard for any-window while panel visible.

⌘Q replaced by ⌘Esc (same day): menu-equivalent clearing worked but fragile. ⌘Esc has no menu/system binding (Force Quit is ⌘⌥Esc — avoid that combo), so a plain monitor pre-guard suffices; panel activating kept. ⌘Q back to standard app quit.

⌘Q passthrough (later same day): the monitor returned `nil` for ⌘Q, so it fell through to HID Meta+Q and never reached the menu. Now plain ⌘Q returns the key-down event (key-up swallowed), AppKit menu dispatch fires Quit, and `applicationWillTerminate` stops the mirror first. ⇧⌘Q stays phone HID.

Media keys + snap (later same day): Mac media keys while the panel shows are decoded from a `.systemDefined` local monitor (subtype 8, `data1` NX_KEYTYPE: sound 0/1, brightness 2/3, power 6, mute 7) and sent as inject-keycode down+up pairs (volume 24/25, mute 164, brightness 221 up / 220 down — verified on device, opposite the intuitive numbering — power 26 toggle). Mapped keys are app-consumed only (Mac volume still moves — system acts below app dispatch; no Accessibility by decision), gated to hovered/key panel after a user bug report (keys fired while unfocused). F6/F15 in F-key mode power-toggle via the key monitor; media-mode F6 never reaches the app, so `⌃⌘P` is the power shortcut and `⌃⌘+/−/0` volume up/down/mute; unmapped codes pass through and log. Later: `⌃⌘P` became power down while held / up on release (tap toggles power, hold opens power menu), and `⌃⌘S` takes the screenshot over ADB (`exec-out screencap -p` → macOS's configured `com.apple.screencapture location`, fallback `~/Desktop`, never writing to the phone). `⌃⌘-` stays volume down. Right-click anywhere on the panel toggles snap side (right→left, left→right, user-moved→left).
