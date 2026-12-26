# scrcpy integration spec

Status: current for `0.0.65` build `65`
Owners: Mac app (`mac/`) only, plus the shell-run `MicInjector` class in the Android app APK. Phone: stock scrcpy-server, zero scrcpy server code.
Related: [ADR-012](../docs/decisions/0012-native-scrcpy-mirror-window.md), [ADR-013](../docs/decisions/0013-scrcpy-control-input-and-uhid-keyboard.md), [ADR-014](../docs/decisions/0014-native-scrcpy-clipboard-while-mirroring.md), [ADR-004](../docs/decisions/0004-mac-owned-adb-lifecycle.md)

## Scope

Mirror window: server run, video/audio, Mac-mic forwarding, input, cleanup.

In scope:

- Install locate, version gate, server-jar sourcing.
- Launch (reverse tunnel, args), sockets, watchdog.
- Video/audio wire format, decode, playback.
- Mac microphone forwarding to the phone microphone input (Android 13+).
- Control wire: touch, scroll, UHID keyboard, clipboard.
- Input translation: mouse, trackpad, keyboard, Enter.
- Soft-IME suppression, CLI `adbble mirror`, teardown.

Out of scope:

- `scrcpy` client binary run. Used only for `--version`, jar path.
- Clipboard *images* mirroring (text-only native, BLE pauses, §Clipboard ownership).
- Non-5.x versions (fail loud, §Version gate).
- Multi-mirror/multi-phone. One mirror/window.
- Pinch zoom (dropped, no magnify, pinch no-op).

## Roles

| Side | Owns |
|------|------|
| Mac | Window, server lifecycle, tunnels, decode, playback, mic capture, input translation, IME setting, cleanup |
| Phone | Stock `com.genymobile.scrcpy.Server` for mirror; `in.sj010.adbble.mirror.MicInjector` run by the Mac over `adb shell` for optional mic injection. No service/BLE code, no permission beyond ADB shell |
| scrcpy install (Mac) | Version string, `scrcpy-server` jar. Nothing else |

## Version gate

Locate `$SCRCPY`→`/opt/homebrew/bin/scrcpy`→`/usr/local/bin/scrcpy`→`~/.local/bin/scrcpy`→`/usr/bin/scrcpy`, first executable.

- Probe `scrcpy --version`: 2s, SIGTERM then SIGKILL +0.5s. Hang ≠ window stall.
- Parse first line/first numeric token. Output URL never in shell command.
- Major `== 5` only. Other/unknown throws, UI reason shown. No guessing (`"unknown" -> "5.0.1"` deleted).
- No binary: `needsScrcpy` phase. No jar: `missingServerJar` throw.
- Jar: realpath(client) → `../../share/scrcpy/scrcpy-server`. Must exist.

## Single-app mode

The Device tab mirror tile opens the current or last app alone on an Android virtual display, while the physical phone stays unlocked and usable for other apps.

- **Target resolution:** `MirrorTarget.resolve(foreground:previous:isScreenOn:)` picks `phoneForegroundApp`, else `phonePreviousApp` from CB07 telemetry, else nil. Launcher/SystemUI packages, invalid package names, and screen-off state fall back to classic full-display mirror. The tile and `batteryStatusLine` share this resolved package and label (`topApps` label, else short package name).
- **Dock UI:** `ScrcpyLaunchTile` is the classic mirror button (`Mirror`): clicking it always opens full-display mirror. To its left, the pill-shaped `MirrorAppPickerButton` (`Apps`) opens a popup list: an `Opened` section at the top shows the current/last app (`mirrorTargetPackage`/`mirrorTargetLabel`), followed by the phone's 10 most-used apps ranked by actual Android foreground usage over 7 days (`CB07` `used`, from `UsageStatsManager.queryUsageStats`), not notification interaction ranking. Picking a row opens single-app mode for that package; icons are fetched through `IconCache` from the phone icon endpoint. Dock icon is opt-in — Settings → Mirror → `Show mirrored app in Dock`, default off (off = menu-bar-only, no Dock icon in any mode). When on, full mirror still stays menu-bar-only; in single-app mode the app becomes a regular Dock app only once the mirrored app's icon is loaded — the Dock icon copies that app (e.g. WhatsApp) and the AdbBle icon is never shown in the Dock (no icon loaded → no Dock icon). Closing the mirror returns to menu-bar-only.
- **Notification tap:** clicking a forwarded phone notification banner on the Mac sends CB06 `0x1C` (`nk`); the phone fires the notification's `contentIntent` (e.g. opens the WhatsApp chat for that conversation) and cancels the notification, mimicking a shade tap. The Mac then opens that package in single-app mirror, so `START_APP` moves the just-opened task — chat included — to the virtual display. Package comes from the banner's `userInfo` (`pkg`), falling back to notification history for older banners.
- **Launch command:** the stock server gets `new_display= vd_system_decorations=false vd_destroy_content=true` by default (virtual display at main-display size/density, no system decorations, app task destroyed when the display closes), plus `clipboard_autosync=true` and the normal video/audio/control arguments. Settings → Mirror → `Close app when mirror closes` (default on) controls this; turning it off sends `vd_destroy_content=false`, which moves the app task back to the main display instead. Full-display command is unchanged.
- **Start app:** when the third (control) socket connects, the Mac sends control message `TYPE_START_APP` (`0x10`): `u8 0x10`, `u8 UTF-8 length`, `package` bytes (`ControlMessageReader.parseStartApp` -> `parseString(1)`). Stock server `Controller.startApp` waits up to 1 s for the new virtual display id and starts the package with `ActivityOptions.setLaunchDisplayId` (`Android 10+`, `ActivityManager.startActivity`), moving the existing task to the virtual display. Package name is validated against a strict dot-separated Android package shape before use.
- **Virtual-display behavior (OnePlus 8T / KB2001, Android 14, scrcpy-server 5.0.1):** app task moves from Display #0 to a new virtual display (seen as `type VIRTUAL` in `dumpsys display`), physical display continues on launcher/other apps, decoded video contains only the target app (fullscreen, no status/nav bars), UHID keyboard and touch/scroll/clipboard ride the control socket and work on the virtual display. Single-app mode saves and forces `show_ime_with_hard_keyboard=1` for the session (restored on cleanup), never dismisses the soft IME, and holds no stay-awake wake lock (`stay_awake=false`); the UHID keyboard (`AdbBle Keyboard`) is attached lazily on the first Mac keystroke and detached on blur, hover-exit, or pocket so no hardware keyboard lingers while the mirror is not being typed into. Full-display mode keeps the old behavior (`show_ime_with_hard_keyboard=0` + latched-IME dismiss, `stay_awake=true`).
- **Power/rotation:** single-app mode never sends `setDisplayPower(on: false)` or wake keycodes and ignores the rotate toggle (physical display power and rotation belong to the user). Power fallback restore on finish is skipped too.
- **Keyboard focus:** Android routes hardware keys to the last-touched display, so after using the physical phone, clicking the mirrored video taps the virtual display and flips keyboard focus back to it; phone touches flip it back. Mac keys and phone soft keyboard therefore each land on the display last interacted with.
- **Teardown:** same scoped `pkill -f 'scid=<hex>'` kills the server; Android destroys the virtual display and, with the default `vd_destroy_content=true`, closes the app task instead of returning it to the phone screen. With `Close app when mirror closes` off (`vd_destroy_content=false`), the app moves back to the main display. No orphan server process or virtual display remains. IME setting restore is unchanged.
- **Failure modes:** invalid package -> `invalidPackage` error before launch; new display not created (Android < 10 or server error) -> stream ends via watchdog/failed state, never silently mirrors the main display as single-app. If the app cannot start on the virtual display (blank/secure frame), black-frame detection overlays behave as today.

## Launch sequence

1. Jar: phone `stat -c %s /data/local/tmp/scrcpy-server.jar`, push on size mismatch only.
2. `scid = random(1...0x7FFF_FFFF)` (signed Java int), abstract `scrcpy_%08x`.
3. Ephemeral `NWListener` first → `adb reverse localabstract:scrcpy_<hex> tcp:<port>` pre-launch, no race.
   Mic forwarding on: second ephemeral `NWListener` → `adb reverse localabstract:adbble_mic_<hex> tcp:<micPort>`.
4. Shell launch, log `/data/local/tmp/scrcpy.log`:

```
CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server <version> scid=<hex> log_level=info video_codec=h265 video_bit_rate=<n> audio=true audio_codec=aac control=true max_size=1080 max_fps=<n> stay_awake=<true full-display|false single-app> clipboard_autosync=true > /data/local/tmp/scrcpy.log 2>&1 & echo started
```

   Single-app mode adds `audio_source=playback` and appends `new_display= vd_system_decorations=false vd_destroy_content=true` (or `false` when `Close app when mirror closes` is off) before the redirect and sends the start-app control message (§Single-app mode).

5. Mic forwarding on: launch `MicInjector` over `adb shell` from the installed APK (`CLASSPATH=<pm path base.apk> app_process / in.sj010.adbble.mirror.MicInjector adbble_mic_<hex> > /data/local/tmp/adbble-mic.log 2>&1 &`). The process connects back on the mic reverse and starts capture only after it connects.
6. IME save/set 0 (§IME suppression).
7. Watchdog: 10s to first packet, then off forever (§Failure modes).

Restart awaits prior cleanup pre-listen/reverse/launch (old `pkill` cannot kill new run).

## Sockets

Full mirror uses 3 sockets in order (video, audio, control; 4th+ cancelled). Audio-only (`audcpy`) uses 1 socket (`video=false control=false send_dummy_byte=false send_device_meta=false`). Parser state per socket, unshared (interleaving corrupts framing).

| Socket | Classification | Failure owner |
|--------|---------------|---------------|
| Video | 80-byte handshake parse | Fail → run ends with message |
| Audio | First 4 bytes codec: `raw`=`0x00726177` played, `opus`/`aac`/`flac` discarded | Stream lives without it |
| Control | 3rd ordered (marked at accept, carries device messages) | Dead alone: input dropped silently, stream lives |

Per-callback generation token. Stale events ignored, cannot kill newer run.

## Video wire + decode

- Handshake 80B: name/codec/width/height tail. Format from config packet.
- Packets BE `u64` pts+flags, `u32` size, Annex B, µs. Mask flag nibble pre-decode: `4`=config SPS/PPS, `2`=key, `0`=normal.
- Decode VideoToolbox→`CVPixelBuffer`→`onFrame`. Render `CIContext.createCGImage` contents (CIImage/IOSurface black here, verified).
- Decoded size (format description) = input space (§Control wire formats).
- Coalesce 60fps (`TransferProgressGate`), next replaces dropped.

## Audio wire + playback

PCM playback (`MirrorAudioPlayer`, AVAudioEngine): AAC from scrcpy is decoded to PCM, raw s16le stereo 48kHz PCM is the fallback, and both the scrcpy audio lane and the concurrent VoIP raw-PCM lane run on separate `AVAudioPlayerNode`s into `mainMixerNode`. Each lane has its own ~160ms pending cap/flush token (`maxPendingBuffers = 8`). When raw-PCM VoIP frames arrive, the duplicate scrcpy `audio` lane is suppressed for 350ms (monotonic uptime) to prevent echo. Both full-display and single-app (and audio-only) use `audio_source=playback` without `audio_dup` (loopback only) so `USAGE_GAME`/AAudio and virtual-display playback flow to the Mac and keep the phone speaker silent. Playback capture needs Android 13+; on older Android scrcpy disables audio and video continues. Apps that opt out of playback capture may stay silent. Stock scrcpy 5.0.1 has no per-app virtual-display audio isolation.

## Microphone forwarding (Mac mic → phone)

Setting: Settings → Mirror → `Forward Mac microphone` (default off, applies when a mirror starts). Scope: phone calls, voice notes, recorders. Phone audio continues to the Mac only as above.

Stock scrcpy 5.0.1 has no client-mic injection (`audio_source=mic` is phone→Mac only; upstream PRs #6439/#7004 are unmerged), so the Mac drives a small shell-run class from the existing Android APK:

- Launch: installed APK path from `pm path in.sj010.adbble`, `app_process / in.sj010.adbble.mirror.MicInjector adbble_mic_<hex>`. Runs as shell UID; no Android service, BLE work, timers or new UUID/opcode.
- Tunnel: separate `adb reverse localabstract:adbble_mic_<hex> tcp:<micPort>` and second Mac `NWListener`; independent of the 3 scrcpy sockets, so accept order and classification never change.
- Wire: `[BE u32 byte count][payload]` Mac → phone (interleaved s16le stereo 48 kHz PCM, ~10.7 ms frames from `MirrorMicCapture`, ~192 KB/s, no Opus dependency; Mac send queue capped at 6 frames, `TCP_NODELAY`), and 1-byte demand signals phone → Mac (`0x01` = Android app recording on a mic preset, `0x00` = idle).
- Mac capture (`MirrorMicCapture`): gated on `0x01`/`0x00` demand from `MicInjector` so the Mac mic is only open while an Android app is recording. `AVAudioEngine` input tap copies buffers off CoreAudio's real-time thread onto a serial queue, `AVAudioConverter` resamples continuously to s16le stereo 48 kHz (mono mapped to both channels, multichannel uses 0/1), and computes a ~30 Hz perceptual RMS level (`0...1`) driving the dark-orange upper-rim `MirrorMicGlowOverlay` (widening sideways with mic beats). Requires `NSMicrophoneUsageDescription`; denial or failure logs and closes only the mic lane.
- Phone injection (`MicInjector`, Android 13+): registers an AudioPolicy injector mix (`MIX_ROLE_INJECTOR`, `ROUTE_FLAG_LOOP_BACK`, PCM16/48k/stereo) matching capture presets `DEFAULT`, `MIC`, `VOICE_COMMUNICATION`, `UNPROCESSED`, plus optional `CAMCORDER`, `VOICE_RECOGNITION`, `VOICE_PERFORMANCE`; watches active non-silenced recordings via `AudioManager.AudioRecordingCallback` to send `0x01`/`0x00` demand; pre-rolls ~60 ms before `track.play()`, buffers up to ~240 ms (4-byte frame-aligned), and applies a ~4 ms linear fade-out/in across underruns. Shell system-context setup mirrors scrcpy's `Workarounds`; uses reflection only.
- Scope note: works for recorders, voice notes, and VoIP app calls (`VOICE_COMMUNICATION`/`MIC`); carrier/cellular calls (`TELEPHONY_TX`) bypass `AudioRecord` in the vendor HAL and are not intercepted on unrooted devices.
- Failure isolation: mic listener/reverse/injector/capture errors are logged and never end the video/audio/control stream. Injector exits on socket EOF or `pkill`; AudioService drops the policy on process death.

## VoIP call audio forwarding (phone → Mac)

Same setting/gate as mic forwarding above (off by default; applies when a mirror starts). Stock scrcpy cannot capture `USAGE_VOICE_COMMUNICATION` (its `output` source excludes that usage and `playback` capture is policy-blocked for non-privileged callers), so a second shell-run class from the same APK does it:

- Launch: `app_process / in.sj010.adbble.mirror.VoipAudioSink adbble_voip_<hex>` over its own `adb reverse localabstract:adbble_voip_<hex> tcp:<port>` + Mac `NWListener` (scid-scoped `pkill`/reverse-remove on cleanup, like the mic lane).
- Phone (`VoipAudioSink`, Android 13+): registers an AudioPolicy players mix (`MIX_ROLE_PLAYERS`, `RULE_MATCH_ATTRIBUTE_USAGE` = `USAGE_VOICE_COMMUNICATION` + `..._SIGNALLING`, PCM16/48k/stereo) with `ROUTE_FLAG_RENDER|ROUTE_FLAG_LOOP_BACK`, falling back to loop-back only — render+loop-back keeps the call audible on the phone while the Mac gets a copy. Reads the policy `AudioRecord` sink and streams `[BE u32 byte count][payload]` s16le stereo 48 kHz frames (~20 ms), suppressing all-zero frames. Carrier `TELEPHONY_TX` calls bypass this path as with the mic injector.
- Mac: `ScrcpyStreamEngine.drainVoipFrames` extracts frames into `MirrorSession`'s VoIP callback → `MirrorAudioPlayer.enqueue` (raw-PCM lane with its own `AVAudioPlayerNode`, bypassing the scrcpy AAC decoder that `enqueuePacket` would wrongly apply; shares the engine/output with scrcpy audio and mixes concurrently). Bad frame length clears the buffer; buffered bytes are capped.
- Verified on OnePlus 8T (KB2001, Android 14): `VoipAudioSink <socket> selftest` plays a 1 kHz `VOICE_COMMUNICATION` tone for 2 s and the captured stream measured peak 12000 / RMS 8451 over exactly 2.00 s. OEM HALs that route communication audio through a DSP-only path may still deliver silence — that fails soft (lane silent, call unaffected on the phone).

## Control wire formats

Big-endian, verified 5.0.1 `ControlMessageReader`. Encoders `ScrcpyControlMessage`, fire-and-forget.

| Type | Name | Layout |
|------|------|--------|
| 2 | Touch | `u8 action` (0=down, 1=up, 2=move), `i64 pointerId`, `i32 x`, `i32 y`, `u16 screenW`, `u16 screenH`, `u16 pressure`, `i32 actionButton=0`, `i32 buttons=0` |
| 3 | Scroll | `i32 x`, `i32 y`, `u16 screenW`, `u16 screenH`, `i16 hScroll`, `i16 vScroll`, `u32 buttons=0` |
| 12 | UHID create | `u16 id=1`, `u16 vendor=0x0B6C`, `u16 product=0`, `u8 nameLen` + `"AdbBle Keyboard"`, `u16 descLen` + boot descriptor |
| 13 | UHID input | `u16 id`, `u16 len=8`, `[modifierByte, 0, usage×6]` |
| 14 | UHID destroy | `u16 id` |
| 9 | Set clipboard | `i64 sequence=0` (no ack), `u8 paste`, `u32 len` + UTF-8 (≤256KB−14) |

Device messages (`ScrcpyDeviceMessageParser`, same socket): 0 clipboard (`u32 len`+UTF-8→pasteboard), 1 ack (`i64 sequence`, consumed), 2 UHID output (`u16 id`,`u16 len`,bytes, consumed). Unknown: drop buffer, stream survives.

Coords: `x = round(unitX × decodedW)`, clamp `[0, W-1]` (Y same). Server drops `screenW/H ≠ decoded size`. Send exact decoded always. No-op until control+video size known.

Pointer: finger `-2`, mouse `-1` unused. Pressure `0xFFFF` down/move, `0` up.

Scroll: wire `i16 = units × 2048` (1/16 fixed point), clamped.

## Clipboard ownership (ADR-014 — no tug of war)

One auto-sync owner, switched by mirror liveness (`AppModel.setMirrorLive`):

| | Mirror live | Mirror stopped |
|---|---|---|
| Phone → Mac | `clipboard_autosync=true` → type 0 → `applyMirrorPhoneClipboard` (pasteboard/history/log) | BLE CB01 → `handlePhoneClipNotify` |
| Mac → phone | Watcher rerouted native `SET_CLIPBOARD(paste=false)`, ⌘V intercepts `SET_CLIPBOARD(paste=true)` (no HID Ctrl+V) | BLE watcher → CB03 |
| Images | None (text-only, CB05 dropped) | BLE CB05 |
| Alerts | Suppressed | Per settings |

Pause: `BleLink.setMirrorClipboardPaused(true)` at live. Watcher runs (mirror-only if smart sync off), fires `onMacClipWhileMirrorLive`, no write. `completeLatestClip`: explicit pulls complete, no auto notify. Switch resets change count, no stale replay. `MirrorSession`: drops text = last sent/received this run (trimmed). Phone clip marks BleLink count. Manual Pull/Push/refresh never paused.

## Touch + trackpad semantics

Local `NSEvent` monitors (`MirrorPanelController`): show install, hide/close/quit remove. No hitTest (video ignores it, monitors fire regardless).

| Input | Phone effect |
|-------|-------------|
| Click | Tap (down+up, same point) |
| Click-hold-drag | One-pointer down/move/up, clamped to video rect |
| Trackpad 2-finger | Swipe replay down@origin→moves→up@last (1.6 video-px/pt, X inverted verified, 6px slop→tap silent, momentumPhase dropped) |
| Classic wheel | pts/50 precise, notch 1:1, ±2/event cap, <0.01 drop, negative v=up |
| Glass strip (frame) | Window drag. Not input |

Video rect: bounds inset 8pt glass, aspect-fit device (`wm size` open). Scroll outside: center (0.5,0.5).

## Keyboard HID

`[modifierByte,0,usage0…5]` zero-padded. >6 held: first 6 sorted.

Left only (Mac flags lack held L/R). Press/release `flagsChanged`, never keyDown. Refresh there, none stick:

| Bit | Meaning |
|-----|---------|
| `0x01` | LeftCtrl |
| `0x02` | LeftShift |
| `0x04` | LeftAlt (⌥) |
| `0x08` | LeftMeta (⌘) |

HID usages: A-Z 4-29, 1-0 30-39, Enter=40, Esc=41, Backspace=42, Tab=43, Space=44, `-`/`=`/`[`/`]`/`\` 45-49, `;`/`'`/`` ` `` 51/52/53, `,`/`.`/`/` 54/55/56, Caps=57, F1-F12 58-69, Home=74, PgUp=75, FwdDel=76, End=77, PgDn=78, Right=79, Left=80, Down=81, Up=82. Unmapped (media, Help…): no report change.

Shortcuts (`MirrorKeyboard.modifierByte(from:for:)`):

| Mac | HID effect |
|-----|------------|
| ⌘+A/Z/X/C/V, ⌘Backspace, ⌘FwdDel | Meta→Ctrl (select-all/undo/redo+Shift/cut/copy/paste/erase-word) |
| ⌘+←/↑, ⌘+→/↓ | Home/End, Meta stripped (Shift kept, select to start/end) |
| Physical Ctrl+letter | Ctrl as-is |

Caps: `flags.capsLock` ≠ last-sent → tap 57 once pre-report. Held Caps: 57 slot.

Media keys (panel hovered/key, `.systemDefined`, subtype 8, app-only, Mac volume/brightness still move): NX up/down (0/1)→`KEYCODE_VOLUME_UP`=24/`DOWN`=25, mute (7)→164, brightness (2/3)→221/220 (220 down, 221 up, verified), power (6)→`KEYCODE_POWER`=26 toggle (awake→sleep/lock, asleep→wake). Inject-keycode each (down r0, down r1, up; lone first down dropped, `eventTime==downTime` verified, repeat counts once), auto-repeat resends. F6/F15 F-key mode: power via key monitor (media F6 DND system-consumed). `⌃⌘P` power: down while held, up on release, so Android toggles power on a tap and opens the power menu / assistant on a hold; `⌃⌘S` screenshot saves a phone PNG to macOS's configured screenshot directory (`com.apple.screencapture location`, fallback `~/Desktop`) via `adb exec-out screencap -p` (never writes to the phone); `⌃⌘+/−/0` volume up/down/mute (repeat ramps). Unmapped NX: passthrough, log `media key unmapped`.

System keys (monitor, both edges, no HID except ⌘Q passthrough): `Esc`→`KEYCODE_BACK`=4 inject-keycode (not live→hide, HID 41 app-dependent rejected), `⌥W`→`KEYCODE_HOME`=3 (HID 74=cursor Home, wrong), `⌘Esc`→quit+close (any-window pre-guard, no menu equivalent), `⌘Q`→passthrough down (up swallowed)→menu Quit ends AdbBle (mirror stops first, `applicationWillTerminate`), ⇧⌘Q HID, `⌥E` toggle shade→`cmd statusbar expand-notifications/collapse` shell, `⌥E` then `E` within 1s→`cmd statusbar expand-settings` quick tiles (types 5/7 OxygenOS-ignored, verified; command list via `cmd statusbar help`), `⌘R`→local restart (up swallowed). Inject-keycode: Back/Home/Recents+media only. Typing HID only.

### Enter contract (universal, no per-app gate)

| Mac input | Modifier byte | Intended effect |
|-----------|--------------|-----------------|
| Enter / ⌘Enter / numpad Enter / Ctrl+Enter | `0x01` | Editor-action send (chat/search submit), plain fields newline/submit as designed |
| Shift+Enter (⌘Shift+Enter too) | `0x00` | Newline (multiline), submit (single-line) |

Verified WhatsApp: plain/Meta/Numpad=newline, Ctrl/Shift=send, Alt=nothing. Signals designed, apps decide outcomes. Termux Ctrl+Enter=newline flips Enter↔Shift+Enter there.

## IME policy

Full-display mirror suppresses the soft keyboard:

1. Setting: save `settings get secure show_ime_with_hard_keyboard`, `settings put … 0` start. Cleanup restores iff changed + saved non-empty. Blocks future shows, not latched-shown. Layer 2: that case.
2. Latched dismiss (start only): wait ≤5s control → on-device `dumpsys input_method | grep -m 1 mInputShown` → shown: `input keyevent 4` (max 3, 1s apart). Back+shown consumed, hides IME, no navigation. Hidden: never Back. Log attempts.

Single-app mirror instead saves and sets `show_ime_with_hard_keyboard=1` (restored on cleanup), skips latched dismiss, attaches UHID lazily on first keystroke, and detaches it on blur, hover-exit, or pocket.

Never full `dumpsys` via `AdbRunner` (drains at exit, >64KB deadlocks writer→20s timeout). On-device grep: tiny.

## Window contract

Frameless non-resizable `NSPanel` `.floating`, 540 aspect-fit (`wm size`), 8pt glass, video edge-to-edge (no letterbox). 3-finger tap toggles pocket mode. Top 8pt glass bezel strip owns mirror gestures (gated on gesture start, outside the video, never blocks status bar scroll): 2-finger horizontal swipe snaps left/right, 2-finger vertical swipe up/down steps size S/M/L, single click on the top edge toggles snap side (`nextSnapSide`: right→left/left→right/moved→left, 24pt, centered, animated). Pocketed: phone tilts 15°, only a 48pt corner wedge peeks from the nearer edge with an upright Apps icon panel above the peeking corner (opens the app picker and switches directly out of pocket into that single-app mirror); click wedge / inward 2-finger swipe / 3-finger tap restores. Single-app mirror follows the same pocket lifecycle (soft release, 15 s hard release closing the app via `destroyContentOnClose`, unpocketing relaunching only that app; auto-pocket enabled). Entering pocket mode (full mirror) immediately soft-releases the phone (`setDisplayPower(on: true)` + `show_ime_with_hard_keyboard=1`); after 15s pocketed, hard-releases by stopping scrcpy while keeping the quiet pocket wedge ready to restart on unpocket. Auto pocket when phone screen off for 15s (`isMirrorAutoPocketEnabled`, default on; wake never pockets; unpocketing wakes the phone immediately), Always on pocket mode (`isMirrorPocketAlwaysEnabled`, default off; launch attaches only the idle pocket wedge without starting ADB/scrcpy and opening it starts the mirror; mirror tile becomes Remove/Mirror; `⌘Esc` stops scrcpy and returns to pocket instead of removing it). Frame rendering pauses while pocketed or under sleep/lock overlay. 2-finger tap/hold video: pointer long-press (tap via `rightMouseDown`, hold 0.45s via `NSTouch`, debounced 0.8s). `MirrorHostingView` sets `allowedTouchTypes = [.indirect]` (`MirrorTouchGestureState` in `Core/Mirror/MirrorTouchGestures.swift`); `scrollWheel` cancels hold. Was right-click/2-finger. Auto-start `startWhenReady`. ⌘Esc quit (visible pre-guard), ⌘R restart, Esc/⌥W (§Keyboard HID), ⌘Q quit. Activating panel, nonactivating keys→app beneath. Drag frame-strip only (manual `MirrorHostingView`). Tile dimmed w/o ADB, tappable→`enableAdb()`, auto-open (30s pending).

CLI: `adbble mirror [--close]` → `mirror` `{open: bool}` → `AppDelegate.mirrorWindowRequest` (delegate owns window, not `AppModel`) → `{open, adbConnected}`.

Panel details (device-verified):

- Spawn right-middle, active display, 24pt margin clamped. `fitToDevice`: right anchor kept until drag (`hasUserMoved`).
- Focus: `Focus mirror on hover` ON (default), 140ms activates, exit restores `previousApp`. Off: click-focus. Focus sends `KEYCODE_WAKEUP` 224 if `CB07` off.
- Rotate (device, YouTube fullscreen, ⌃⌘O `cmd window user-rotation lock` toggle; target=last lock, not videoSize; portrait-locked never flip videoSize; `set-ignore-orientation-request true` first, portrait-locked rotate, YouTube verified clean letterbox; tradeoff launcher portrait forced, verified, freed on stop): packet pre-first-frame → blur out ~120ms, swap at peak, blur back. Long side same (252×540 ↔ 540×252), screen-clamped, reduce-motion no blur. Mapping follows `displaySize`. Size from live video (`MirrorSession.videoSize` decoded, `wm size` pre-first-frame only).
- Power: `setDisplayPower(on: false)` heals `wakeDevice()` (+300ms), `CB07` `false->true` (+250ms), blur/hover-exit (1s cooldown), if `isGattConnected`. BLE drop→`on: true`. `finish()` flushes `on: true` pre-`control` cancel (crash fallback `input keyevent 224`, `cleanUpRemote`). Mac CB04 `[0x0C, 0x01|0x00]`. Android `AdbBleService.setScrcpyLive` pauses media (`MediaSessionRelay.pause`→`KEYCODE_MEDIA_PAUSE`) on `true->false`/GATT drop.
- Overlays (`MirrorWindowView`, `allowsHitTesting(false)`): asleep (`!isPhoneScreenOn`→`moon.zzz.fill`), PIN locked (`isPhoneLocked` CB07 `lck`+`isBlackFrame` 350ms luma→`lock.fill`, masked `lockedTypedCount` dots, plain Enter submits), unlocked `FLAG_SECURE` (`lock.shield.fill`).

## Lifecycle + cleanup

Stop (same teardown): close/⌘Esc, hide, quit (immediate kill), ADB disconnect (failed+reason), socket fail, watchdog. No auto retry, one mirror/window.

Teardown:

1. Generation++ (stale callbacks dead).
2. UHID destroy (fire-and-forget, pre-cancel).
3. Cancel listeners/connections, stop mic capture, invalidate decoder on queue.
4. Cleanup: IME restore→`adb reverse --remove localabstract:scrcpy_<hex>`→(mic on: `adb reverse --remove localabstract:adbble_mic_<hex>` + `pkill -f 'adbble_mic_<hex>'`)→`pkill -f 'scid=<hex>'`. Scoped only, never bare `scrcpy`.

Gap: signal-kill may skip cleanup, orphan server/UHID/setting=0 persist. Next start overwrites (new scid, re-read). Manual: `pkill -f com.genymobile.scrcpy.Server`.

## Failure modes

| Failure | Behavior |
|---------|----------|
| Binary missing | `needsScrcpy` phase |
| Jar missing | `missingServerJar` throw → failed |
| Major ≠ 5 | Unsupported throw → failed, reason shown |
| No packet 10s post-launch | Watchdog ends run with message (pre-launch hangs: adb timeouts) |
| Static screen, zero packets post-live | Never fails. Watchdog off after first packet |
| Video/audio socket fail | Run ends, message (generation-checked) |
| Control dead alone | Input dropped silently. Stream untouched |
| Mic forwarding setup/capture/injector fails | Logged; mic lane torn down; video/audio/control untouched |
| Android < 13 | Injector exits before connecting; mirror runs without mic forwarding |
| Mac mic permission denied/unavailable | Logged; mic lane closed; mirror unaffected |

## Known limitations

- Mic forwarding requires Android 13+ and shell `AudioPolicy` behavior that can vary by vendor ROM; voice-call-source capture restrictions apply. It sends the Mac mic into microphone capture paths, not as a virtual USB mic.
- Mic forwarding setting changes apply on the next mirror start; turning it off mid-run does not hot-switch the injector.
- Pinch zoom dropped: device failure (events dispatched, session never entered, cause unresolved). Code removed, `.magnify` unconsumed.
- US layout assumed (HID position-based, Android hardware map). Non-US punctuation mislabels.
- Termux-class apps flip under Enter contract.
- Caps sync approximate: toggle-tap on change only.

## Parked / TODO

- Mirror quiet mode: silence haptics (`haptic_feedback_enabled`), UI/lock (`sound_effects_enabled`,`lockscreen_sounds_enabled`,`STREAM_SYSTEM`), chime/vibrate (DND `INTERRUPTION_FILTER_ALARMS`/`RINGER_MODE_SILENT`). OS blocks `AudioPlaybackCapture` (`USAGE_NOTIFICATION`/`RINGTONE`/`ALARM`/`ASSISTANCE_SONIFICATION`). Phone sounds cannot route to Mac.
  - Hook: `CB04 0x0C` (`AdbBleService.setScrcpyLive`) + `SharedPreferences` snapshot/restore + Shizuku `Settings.System`. Restores on GATT drop/BT off/restart.
  - Alternative: Mac `adb shell` in `ScrcpyStreamEngine` beside `show_ime_with_hard_keyboard`. No APK change, Wi-Fi drop/crash leaves silenced.

## Verify

- Unit: `MirrorKeyboardTests` (usages, B/bracket regressions, modifiers, Enter byte, report, UHID wire), `MirrorGateTests` (gate, watchdog live-silence, socket classification, SET_CLIPBOARD, parser fragmentation/ack/UHID, mic PCM conversion/framing, mic setting default/persistence, single-app target resolution/package validation/server command/START_APP encoding).
- Live gated: `ADBLE_LIVE_MIRROR=1 swift test --filter MirrorStreamLiveTests` (classic and single-app WhatsApp virtual display; cleanup checks no `app_process` server and no `type VIRTUAL` display).
- Manual: IME hidden start (even pre-latched), type incl. `b`, ⌘C/V/X/A/Z field (phone ⌘C→Mac pasteboard, Mac copy→⌘V phone), Enter WhatsApp send, Shift+Enter newline, ⌘←/→ line ends, 2-finger scroll, quit→no orphan (`adb shell ps -A | grep -w app_process` empty; `pgrep -f scrcpy.Server` matches its own shell command line), IME restored, BLE clipboard resumes. Single-app: tap the picker button left of the mirror tile → pinned WhatsApp row → click → only WhatsApp in window, phone usable for other apps; classic mirror tile still opens full display.
