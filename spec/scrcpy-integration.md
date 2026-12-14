# scrcpy integration spec

Status: current for `0.0.63` build `63`
Owners: Mac app (`mac/`) only. Phone runs stock scrcpy-server, zero app code.
Related: [ADR-012](../docs/decisions/0012-native-scrcpy-mirror-window.md), [ADR-013](../docs/decisions/0013-scrcpy-control-input-and-uhid-keyboard.md), [ADR-014](../docs/decisions/0014-native-scrcpy-clipboard-while-mirroring.md), [ADR-004](../docs/decisions/0004-mac-owned-adb-lifecycle.md)

## Scope

How the Mac mirror window runs scrcpy-server, renders video/audio, sends phone input, and cleans up.

In scope:

- scrcpy install locate + version gate + server-jar sourcing.
- Server launch (reverse tunnel, args), socket lifecycle, watchdog.
- Video wire format + decode, audio wire format + playback.
- Control-socket wire formats: touch, scroll, UHID keyboard, clipboard.
- Input translation: mouse, trackpad, keyboard, Enter semantics.
- Soft-IME suppression. CLI `adbble mirror`. Teardown.

Out of scope:

- Running the `scrcpy` client binary. Binary used only for `--version` + jar path.
- Clipboard *images* while mirroring (native clipboard is text-only; BLE image auto-sync pauses — §Clipboard ownership).
- Non-5.x scrcpy versions (fail loud, §Version gate).
- Multi-mirror / multi-phone. One mirror per window.
- Pinch zoom (dropped — no magnify handling; trackpad pinch does nothing in mirror).

## Roles

| Side | Owns |
|------|------|
| Mac | Window, server lifecycle, tunnel, decode, playback, all input translation, IME setting, cleanup |
| Phone | Stock `com.genymobile.scrcpy.Server` process only. No app code, no service, no permission beyond ADB shell |
| scrcpy install (Mac) | Version string + `scrcpy-server` jar file. Nothing else |

## Version gate

Locate order: `$SCRCPY` → `/opt/homebrew/bin/scrcpy` → `/usr/local/bin/scrcpy` → `~/.local/bin/scrcpy` → `/usr/bin/scrcpy`. First executable wins.

- Probe: `scrcpy --version`, 2s budget, SIGTERM then SIGKILL +0.5s. Hang ≠ stall window.
- Parse: first line, first numeric token. URL in output must never leak into shell command (redirection trap).
- Supported: major version `== 5` only. Other/unknown → start throws, UI shows reason. No fallback guessing (`"unknown" -> "5.0.1"` deleted on purpose).
- Missing binary → `needsScrcpy` phase shown, not error. Missing jar → `missingServerJar` throw at start.
- Jar path: realpath(client) → `../../share/scrcpy/scrcpy-server` (Homebrew Cellar/prefix layout). Must exist on disk.

## Launch sequence

1. Jar sync: `stat -c %s /data/local/tmp/scrcpy-server.jar` on phone; push jar only on size mismatch.
2. `scid = random(1...0x7FFF_FFFF)` (signed Java int), abstract name `scrcpy_%08x`.
3. Ephemeral `NWListener` port bound first → `adb reverse localabstract:scrcpy_<hex> tcp:<port>`. Mapping before launch, no readiness race.
4. Shell launch, log → `/data/local/tmp/scrcpy.log`:

```
CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server <version> scid=<hex> log_level=info video_bit_rate=8000000 audio=true audio_codec=raw control=true max_size=1080 max_fps=60 clipboard_autosync=true > /data/local/tmp/scrcpy.log 2>&1 & echo started
```

5. IME setting save + set 0 (§IME suppression).
6. Watchdog armed: 10s to first packet, then off forever (§Failure modes).

Restart rule: new run awaits prior cleanup task before listen/reverse/launch (old `pkill` can never kill new run).

## Sockets

Exactly 3 accepted connections, in server order: **video, audio, control**. 4th+ = cancelled (not ours). One parser state per socket, never shared (interleaved bytes corrupt framing).

| Socket | Classification | Failure owner |
|--------|---------------|---------------|
| Video | 80-byte handshake parse | Socket fail → run ends with message |
| Audio | First 4 bytes = codec id: `raw`=`0x00726177` played; `opus`/`aac`/`flac` discarded | Stream lives without it |
| Control | 3rd by order (marked at accept; carries device messages back) | Dead alone → input silently dropped, stream lives |

Generation token: every callback carries run generation; stale run events ignored, cannot kill newer run.

## Video wire + decode

- Handshake: 80 bytes (device name + codec + width + height tail). Decoder format built from config packet.
- Packets: BE `u64` pts+flags, BE `u32` size, Annex B payload. µs timestamps; flag nibble masked out before decode: `4`=config (SPS/PPS), `2`=key frame, `0`=normal.
- Decode: VideoToolbox session → `CVPixelBuffer` → `onFrame`. Render via `CIContext.createCGImage` layer contents (CIImage/IOSurface contents render black on this OS — verified).
- Decoded pixel size captured from format description = input coordinate space (§Control wire coords).
- Session coalesces frames to 60fps (`TransferProgressGate`); dropped frame replaced by next.

## Audio wire + playback

Raw codec only: s16le stereo PCM, 48kHz, played via `MirrorAudioPlayer` (AVAudioEngine). Silent unless packets arrive. Non-raw codecs: socket classified discard, nothing plays.

## Control wire formats

All big-endian. Verified vs server 5.0.1 `ControlMessageReader`. Encoders: `ScrcpyControlMessage`. Sends fire-and-forget (completion ignored).

| Type | Name | Layout |
|------|------|--------|
| 2 | Touch | `u8 action` (0=down, 1=up, 2=move), `i64 pointerId`, `i32 x`, `i32 y`, `u16 screenW`, `u16 screenH`, `u16 pressure`, `i32 actionButton=0`, `i32 buttons=0` |
| 3 | Scroll | `i32 x`, `i32 y`, `u16 screenW`, `u16 screenH`, `i16 hScroll`, `i16 vScroll`, `u32 buttons=0` |
| 12 | UHID create | `u16 id=1`, `u16 vendor=0x0B6C`, `u16 product=0`, `u8 nameLen` + `"AdbBle Keyboard"`, `u16 descLen` + boot descriptor |
| 13 | UHID input | `u16 id`, `u16 len=8`, report `[modifierByte, 0, usage×6]` |
| 14 | UHID destroy | `u16 id` |
| 9 | Set clipboard | `i64 sequence=0` (no ack), `u8 paste`, `u32 len` + UTF-8 text (≤256KB−14) |

Device messages back on the same socket (`ScrcpyDeviceMessageParser`): type 0 clipboard (`u32 len` + UTF-8 → Mac pasteboard), type 1 ack (`i64 sequence`, consumed), type 2 UHID output (`u16 id`, `u16 len`, bytes — consumed). Unknown type → buffer dropped, stream survives.

Coordinate rule: `x = round(unitX × decodedW)`, clamped `[0, W-1]` (same Y). Server drops positional events with `screenW/H ≠ decoded size` → send exact decoded size always. Input dropped as no-op until control socket + video size known.

Pointer id: generic finger `-2`. Mouse id `-1` never used. Pressure: `0xFFFF` down/move, `0` up.

Scroll units: wire `i16 = units × 2048` (1/16 fixed point), clamped i16.

## Clipboard ownership (ADR-014 — no tug of war)

Exactly one auto-sync owner, switched by mirror liveness (`AppModel.setMirrorLive`):

| | Mirror live | Mirror stopped |
|---|---|---|
| Phone → Mac | Server `clipboard_autosync=true` → device message type 0 → `applyMirrorPhoneClipboard` (pasteboard + history + log) | BLE CB01 notify → `handlePhoneClipNotify` |
| Mac → phone | Pasteboard watcher rerouted native: `SET_CLIPBOARD(paste=false)`; ⌘V in window intercepts to `SET_CLIPBOARD(paste=true)` (no HID Ctrl+V) | BLE watcher → CB03 write |
| Images | No sync (native is text-only; CB05 downloads dropped) | BLE CB05 image sync |
| Alerts | Suppressed (mirror is on screen) | Per settings |

Pause mechanics: `BleLink.setMirrorClipboardPaused(true)` at live — watcher runs (mirror-only if smart sync is off), fires `onMacClipWhileMirrorLive` instead of writing; `completeLatestClip` still completes explicit pulls but does not dispatch the auto notify. Switch resets the watcher change count, so nothing replays stale. Echo guards: `MirrorSession` drops text equal to its last sent/received this run (trimmed), and applying a phone clip marks the BleLink change count. Manual Pull/Push/refresh are never paused.

## Touch + trackpad semantics

Monitors: local `NSEvent` monitors in `MirrorPanelController`, installed on show, removed on hide/close/quit. Never hitTest (video view doesn't hit-test; monitors fire regardless of view under pointer).

| Input | Phone effect |
|-------|-------------|
| Click | Tap (down+up, same point) |
| Click-hold-drag | One-pointer down/move/up; moves clamped to video rect |
| Trackpad 2-finger | Finger-swipe replay: down@origin → moves → up@last (gain 1.6 video-px/pt, X inverted — device-verified; 6px slop gate → tap stays silent; momentumPhase dropped) |
| Classic wheel | Scroll units: precise pts/50, wheel notch 1:1, cap ±2/event, <0.01 dropped; negative v = content up |
| Glass strip (frame) | Window drag. Not input. |

Video rect = content bounds inset 8pt glass padding, aspect-fit to device size (`wm size` fetched on open). Pointer outside video on scroll → center (0.5, 0.5).

## Keyboard HID

Boot report: `[modifierByte, 0, usage0…5]`, zero-padded. >6 held keys: first 6 sorted usages only.

Modifier bits (left only — Mac flags carry no L/R for held modifiers). Modifier press/release arrives as `flagsChanged`, never keyDown — monitor refreshes report on flagsChanged so no modifier sticks on UHID device:

| Bit | Meaning |
|-----|---------|
| `0x01` | LeftCtrl |
| `0x02` | LeftShift |
| `0x04` | LeftAlt (⌥) |
| `0x08` | LeftMeta (⌘) |

Usage IDs (HID keyboard page): letters A–Z = 4–29, digits 1–0 = 30–39, Enter=40, Esc=41, Backspace=42, Tab=43, Space=44, `-`/`=`/`[`/`]`/`\` = 45–49, `;`/`'`/`` ` `` = 51/52/53, `,`/`.`/`/` = 54/55/56, Caps=57, F1–F12 = 58–69, Home=74, PgUp=75, FwdDel=76, End=77, PgDn=78, Right=79, Left=80, Down=81, Up=82. Unmapped (media, Help…) → no report change.

Shortcut translation (`MirrorKeyboard.modifierByte(from:for:)`):

| Mac | HID report effect |
|-----|-------------------|
| ⌘+A/Z/X/C/V, ⌘Backspace, ⌘FwdDel | Meta bit → Ctrl bit (select-all/undo/redo-with-Shift/cut/copy/paste/erase-word) |
| ⌘+←/↑, ⌘+→/↓ | Home / End usage, Meta stripped (Shift kept → select to start/end) |
| Physical Ctrl+letter | Ctrl bit as-is |

Caps sync: when `flags.capsLock` differs from last-sent state, tap usage 57 once before main report. Caps key itself = usage 57 slot while held.

Mac media keys while panel hovered/key (`.systemDefined` local monitor, subtype 8; app-consumed only — Mac volume/brightness still move, system acts below app dispatch): NX sound up/down (0/1) → `KEYCODE_VOLUME_UP`=24/`DOWN`=25, mute (7) → 164, brightness up/down (2/3) → 221/220 (device-verified: 220 steps brightness down, 221 up), power (6) → `KEYCODE_POWER`=26 toggle (awake→sleep/lock, asleep→wake); each is an inject-keycode pass (down repeat=0, down repeat=1, up — the lone first down is dropped by this Android build: eventTime == downTime, verified on device; the repeat down counts exactly once), auto-repeat re-sends. F6/F15 in F-key mode also power-toggle via the key monitor (media-mode F6 DND never reaches the app — system consumes it). `⌃⌘P` = power toggle, `⌃⌘+/−/0` = volume up/down/mute in the key monitor (repeat ramps). Unmapped NX codes pass through and log `media key unmapped`.

System keys (monitor-consumed, both edges, never HID — except ⌘Q passthrough): `Esc` → `KEYCODE_BACK`=4 inject-keycode (not live → hide window; HID usage 41 rejected, app-dependent) · `⌘W` → `KEYCODE_HOME`=3 inject-keycode (HID 74 = cursor Home, wrong) · `⌘Esc` → quit session+close window (pre-guard any-window while visible; no menu equivalent) · `⌘Q` → passthrough on key-down (up swallowed, no HID) → app-menu Quit terminates AdbBle (mirror stops first in `applicationWillTerminate`); ⇧⌘Q stays HID · `⌥↑`/`⌥↓` → `cmd statusbar expand-notifications/collapse` via adb shell (protocol types 5/7 reach server but OxygenOS silently ignores reflection call — verified on device) · `⌘R` → restart (local; key-up swallowed). Inject-keycode scoped to Back/Home/Recents + media keys above; regular typing stays HID-only.

### Enter contract (universal, no per-app gate)

| Mac input | Modifier byte | Intended effect |
|-----------|--------------|-----------------|
| Enter / ⌘Enter / numpad Enter / Ctrl+Enter | `0x01` | Editor-action send (chat/send, search/submit); plain fields newline/submit as designed |
| Shift+Enter (⌘Shift+Enter too) | `0x00` | Newline (multiline), submit (single-line) |

Device-verified signal truth (WhatsApp): plain/Meta/Numpad Enter = newline; Ctrl+Enter = send; Shift+Enter = send; Alt+Enter = nothing. Design chooses signals, apps choose outcomes. Known tradeoff: Termux (Ctrl+Enter=newline) flips Enter↔Shift+Enter there.

## IME suppression

Goal: soft keyboard never shows while mirror runs. Two layers:

1. **Setting:** `settings get secure show_ime_with_hard_keyboard` → save; `settings put … 0` at start. Restore in cleanup iff changed + saved non-empty. 0 blocks future shows; already-shown IME stays latched — layer 2 exists for that.
2. **Latched dismiss (start only):** wait ≤5s for control socket → on-device `dumpsys input_method | grep -m 1 mInputShown` → while shown (max 3, 1s apart): `input keyevent 4` (Back). Back+IME-shown = policy consumes → hides IME, no navigation. Never Back when check says hidden. Log per attempt.

Gotcha: never parse full `dumpsys` via `AdbRunner` — pipe drains only at exit, >64KB output deadlocks writer till 20s timeout. Grep on-device → tiny output.

## Window contract

Frameless non-resizable `NSPanel`, `.floating` level, height 540 aspect-fit to device (`wm size` on open), glass 8pt frame, video fills inner rect edge-to-edge (no letterbox). Right-click anywhere toggles snap side (`nextSnapSide`: snapped right→left, left→right, user-moved→left; 24pt margin, vertically centered, animated). Auto-start on open (`startWhenReady`); ⌘Esc quits session (monitor pre-guard while visible; no menu equivalent to beat), ⌘R restart, Esc=Back/⌘W=Home per §Keyboard HID, ⌘Q = normal app quit. Panel is activating (click activates app) — nonactivating left keys landing on frontmost app beneath. Draggable by frame strip only (`MirrorHostingView` manual tracking; interior pass-through to monitors). ADB-gated tile: dimmed without transport, always tappable → starts `enableAdb()`, window auto-opens on connect (30s pending).

CLI: `adbble mirror [--close]` → control method `mirror` `{open: bool}` → `AppDelegate.mirrorWindowRequest` closure (window owned by delegate, not `AppModel`) → `{open, adbConnected}`.

Panel details (verified on device):

- Spawn: right-middle on active display, 24 pt margin, clamped; `fitToDevice` preserves right anchor until user drags (`hasUserMoved` until next snap).
- Focus: `Focus mirror on hover` default ON — 140 ms hover activates + restores `previousApp` on exit; off = click-to-focus. On focus, `KEYCODE_WAKEUP` 224 if `CB07` says screen off.
- Orientation flip (device rotate, YouTube fullscreen, ⌃⌘O `cmd window user-rotation lock` toggle (target flips from last lock, not videoSize — portrait-locked apps never flip videoSize; `set-ignore-orientation-request true` first so even portrait-locked apps rotate — YouTube watch verified clean letterbox; tradeoff: launcher strands portrait layout while forced, device-verified; freed on stop): session packet announces ahead of first frame -> SwiftUI blur out ~120 ms, panel swaps size instantly at peak, blur back in; same long side both orientations (252×540 ↔ 540×252), clamped to screen; reduce-motion disables blur; input mapping follows `displaySize`. Panel sized to live video aspect (`MirrorSession.videoSize` from decoded frames; `wm size` only pre-first-frame) so video fills edge-to-edge.
- Display power: `setDisplayPower(on: false)` self-heals on `wakeDevice()` (+300 ms), `CB07` `false->true` (+250 ms), blur/hover-exit (1 s cooldown) while `isGattConnected`; BLE drop restores `on: true`; `finish()` flushes `on: true` before cancelling `control` (crash fallback: `input keyevent 224` in `cleanUpRemote`). Mac sends CB04 `[0x0C, 0x01|0x00]` live/off; Android `AdbBleService.setScrcpyLive` pauses media (`MediaSessionRelay.pause` -> `KEYCODE_MEDIA_PAUSE` fallback) on `true->false` or GATT disconnect.
- Overlays (`MirrorWindowView`, passthrough `allowsHitTesting(false)`): asleep (`!isPhoneScreenOn` -> `moon.zzz.fill`); locked PIN (`isPhoneLocked` from `CB07` `lck` + `isBlackFrame` 350 ms luma check -> `lock.fill` + masked `lockedTypedCount` dots + plain Enter submit); unlocked `FLAG_SECURE` (`lock.shield.fill`).

## Lifecycle + cleanup

Stop paths (all → same teardown): window close/Esc/⌘W, hide, quit (immediate kill), ADB disconnect (session → failed+reason), socket failure, watchdog timeout. No automatic retry anywhere. One mirror per window.

Teardown order:

1. Generation++ (stale callbacks dead).
2. Send UHID destroy (fire-and-forget, before socket cancel).
3. Cancel listener + all connections; invalidate decoder on queue.
4. Cleanup task: restore IME setting → `adb reverse --remove localabstract:scrcpy_<hex>` → `pkill -f 'scid=<hex>'`. Scoped kill only — never bare `scrcpy` pattern (must not kill user's own scrcpy).

Known gap: app killed by signal → cleanup may not run → orphan server process, UHID device, setting=0 can persist on phone. Next mirror start overwrites (new scid, re-read setting). Manual phone cleanup: `pkill -f com.genymobile.scrcpy.Server`.

## Failure modes

| Failure | Behavior |
|---------|----------|
| scrcpy binary missing | `needsScrcpy` phase shown |
| Jar missing | Start throws `missingServerJar` → failed phase |
| Version major ≠ 5 | Start throws unsupported → failed phase, reason shown |
| No packet within 10s of launch | Watchdog ends run with message (pre-launch hangs bounded by adb timeouts instead) |
| Static screen, zero packets after live | Never fails. Watchdog off after first packet |
| Video/audio socket fail | Run ends, message shown (generation-checked) |
| Control socket dead alone | Input silently dropped. Stream untouched |

## Known limitations

- **No pinch zoom:** dropped after on-device failure investigation (events dispatched, session call never entered — root cause unresolved). All pinch code removed; `.magnify` events unconsumed.
- US layout assumed: HID usages are position-based; Android maps via its hardware layout. Non-US Mac layouts mislabel punctuation.
- Termux-class apps flip under Enter contract (above).
- Caps sync approximate (toggle-tap on change detection only).

## Parked / TODO

- **Mirror quiet mode (phone vibration + system sounds):** Silence haptics (`haptic_feedback_enabled`), UI/lock sounds (`sound_effects_enabled`, `lockscreen_sounds_enabled`, `STREAM_SYSTEM`), and notif/call chime + vibrate (DND `INTERRUPTION_FILTER_ALARMS` or `RINGER_MODE_SILENT` — OS blocks `AudioPlaybackCapture` for `USAGE_NOTIFICATION`/`RINGTONE`/`ALARM`/`ASSISTANCE_SONIFICATION`, so phone system sounds cannot be routed to Mac).
  - **Recommended hook:** Android `CB04 0x0C` (`AdbBleService.setScrcpyLive`) + `SharedPreferences` snapshot/restore + Shizuku for `Settings.System` — auto-restores on GATT disconnect, BT off, and service restart.
  - **Alternative (fast, riskier):** Mac-only `adb shell` in `ScrcpyStreamEngine` beside `show_ime_with_hard_keyboard` (no APK change, but Wi-Fi drop or Mac crash leaves phone silenced).

## Verify

- Unit: `MirrorKeyboardTests` (usage table, B/bracket regressions, modifier bytes, Enter byte, report layout, UHID wire bytes), `MirrorGateTests` (version gate, watchdog live-silence, socket classification, SET_CLIPBOARD encoding, device-message parser incl. fragmentation/ack/UHID output).
- Live (gated): `ADBLE_LIVE_MIRROR=1 swift test --filter MirrorStreamLiveTests`.
- Manual device: IME hidden at start even if latched before launch; type incl. `b`; ⌘C/V/X/A/Z in a text field (⌘C on phone → Mac pasteboard; copy on Mac → ⌘V in mirror pastes phone-side); Enter sends in WhatsApp; Shift+Enter newlines there; ⌘←/→ jump line ends; 2-finger scroll swipes lists; quit → no orphan server (`adb shell pgrep -f scrcpy.Server` empty), IME setting restored, BLE clipboard resumes.
