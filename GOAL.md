# Goal: Single-app launch into mirror (phone stays usable)

## Problem

Today mirror always shows phone’s main display. Using WhatsApp or another chat app in mirror takes over phone screen too: user can’t use phone for something else without disturbing mirrored session, and reading or typing on phone conflicts with mirror window.

User wants one app, such as WhatsApp, in mirror window only, on virtual display, while physical phone stays free for anything else. App currently or last used on phone should appear in launch area (“dock”: Device tab mirror tile / status line); clicking it should launch mirror showing only that app.

## Goal in one sentence

Add single-app mirror mode: click current/last app in dock and mirror window opens with that app alone on Android virtual display, while physical phone stays unlocked and usable for other apps.

## User-visible behavior

- Dock (Device tab, next to `ScrcpyLaunchTile`) and status line driven by `batteryStatusLine` show phone’s current app label when known, e.g. “WhatsApp — click to mirror this app”.
- Clicking tile opens mirror window in single-app mode for that package:
  - Virtual display shows only target app; no launcher or other apps behind it.
  - Physical phone display stays untouched; user can switch phone apps without changing mirror.
  - Mac mouse, trackpad, and UHID keyboard input goes only to app in mirror.
- Full-display mirror remains available (existing tile behavior or secondary control); single-app mode adds to it. One mirror window at a time (see `spec/scrcpy-integration.md`, “Multi-mirror/multi-phone” out of scope).
- If current app unknown (no Usage Access permission, screen off, telemetry not arrived, foreground package launcher/SystemUI), tile falls back to today’s plain full-display mirror and says so. No error or dead click.
- Stopping mirror (close window, ⌘Esc, ⌘Q) tears down virtual display and leaves no orphan scrcpy server process, as today.

## Which app is targeted

Reuse existing telemetry; add no phone-side mechanism:

- Source: `DeviceTelemetryMonitor.java` tracks `foregroundApp` (frontmost, last-resumed package) and `previousApp` from UsageEvents `MOVE_TO_FOREGROUND`. Mac: `AppModel.phoneForegroundApp` / `phonePreviousApp`, set in `AppModel+Device.swift`, already surfaced in Device tab status line (`DeviceTab.batteryStatusLine`, `BatteryStatusText`).
- Resolve at click time: `phoneForegroundApp` → `phonePreviousApp` → nil (full mirror). Snapshot package at launch; never retarget running mirror when phone foreground app changes.
- Filter launcher and SystemUI packages (`BatteryStatusText.isLauncherOrSystem`); mirroring launcher as single app is meaningless.
- Resolve display label as `batteryStatusLine` does (`model.topApps` lookup by package, else short package name).
- Validate package string before shell command (strict package-name shape). Telemetry is trusted local data, but value reaches `adb shell`; treat it as untrusted input.

## Technical approach

All changes Mac-side (`mac/`), consistent with mirror architecture: stock scrcpy-server on phone, no new Android service/BLE code, characteristic, UUID, opcode, or timer. Phone app (`MicInjector` etc.) untouched.

### Step 0 — Spike: verify how scrcpy 5.0.1 creates a virtual display and starts an app on it

Current engine launches server directly (no scrcpy client), with this command shape in `ScrcpyStreamEngine`:

```
CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server <version> scid=<hex> log_level=info video_codec=h265 video_bit_rate=<n> audio=true audio_codec=aac control=true max_size=1080 max_fps=<n> stay_awake=true clipboard_autosync=true > /data/local/tmp/scrcpy.log 2>&1 & echo started
```

scrcpy 5.0.1 supports `--new-display` (creates virtual display) and `--start-app=<package>` (`?` name-prefix and `+` force-stop variants) at CLI level, but `--start-app` may be client-side (client runs `am start --display <id>`) rather than server option — 5.0.1 server jar option keys include `new_display` and `display_id`, but no `start_app` key was found in strings. Spike must determine on real device (OnePlus 8T / KB2001, Android 14, used for previous mirror verification):

1. Does passing `new_display=` (main-display size/dpi defaults) to `com.genymobile.scrcpy.Server` create virtual display captured unchanged by existing engine (same 3 sockets, same handshake)?
2. How does started app reach virtual display?
   - Hypothesis A: server option exists (`start_app=<package>` or similar) — check server `Options`/argument parsing and scrcpy 5.0.1 release docs.
   - Hypothesis B (likely, given client-side `--start-app`): after server launch, discover virtual display id (e.g. `dumpsys display` / `cmd display`, or server-created display) and run `adb shell am start -n <package>/<activity> --display <id>`, resolving launch activity via `cmd package resolve-activity` / `monkey`. Timing matters: app must start on virtual display, not flash onto physical one.
   - Reject fallback “start app on main display and mirror that”; violates core requirement (phone stays usable, app only in mirror).
3. Default Android launch behavior moves app’s existing task to virtual display. Desired v1 semantics: one app instance, now in mirror; phone can run other apps. Document actual device behavior.
4. Display power: engine sends `setDisplayPower(on: false)` on control connect when screenOff is on (dark phone while mirroring). On virtual display, this must not affect physical display. Check hover/power heuristics in `MirrorPanelController`/`MirrorSession` (reason about phone screen on/off, CB07) against virtual-display semantics. Single-app mode likely skips screen-off optimization so phone stays usable.
5. Rotation and size: `cmd window user-rotation` and `wm size` target physical display. Verify virtual display size/rotation behavior and whether rotate toggle (⌃⌘O) works or must be disabled.
6. IME suppression (`show_ime_with_hard_keyboard=0`, latched-IME dismiss): settings global; UHID keyboard attaches per display. Verify soft keyboard stays hidden on virtual display and typing works there (WhatsApp typing is acceptance test, per existing Enter-contract verification).
7. Audio: scrcpy `audio=true` capture source, plus existing mic/VoIP lanes — verify WhatsApp call/message audio on virtual display does not regress or leak phone-side playback unexpectedly.

Record spike findings in implementation PR description and `spec/scrcpy-integration.md` (“Single-app mode” subsection). If Hypothesis B display-id discovery proves fragile across devices, gate feature on successful discovery and fall back to full mirror with logged reason — never silently mirror wrong display.

### Step 1 — Engine: optional single-app start

- `ScrcpyStreamEngine.start(...)`: add optional target package parameter (e.g. `singleAppPackage: String? = nil`). Nil = today’s command, byte-for-byte.
- Build server command in one place so single-app variant is unit-testable as pure function (command string construction), following existing static pure helper pattern (`classifySocket`, `drainVoipFrames`, `shouldFailStartup`).
- If Hypothesis B wins: after server launch and before/without racing first frame, run app-start shell commands for virtual display. Failures log and fall back (full mirror on main display) rather than end run — or end run with clear message; decide from spike, but never show main display while labeled single-app mode.
- Cleanup unchanged in spirit: scoped `pkill -f 'scid=<hex>'` kills server, which destroys virtual display. Verify no orphan display/task (`dumpsys display` clean, no `scrcpy.Server` process).

### Step 2 — Session and model plumbing

- `MirrorSession.start()`: accept target package (snapshot at call time) and pass to engine. Keep generation/run-token discipline (`runID`) so stale start cannot relaunch into newer run.
- `AppModel`: compute target package at click time using resolution order and launcher/SystemUI filter above. Expose resolved label for dock tile (reuse `topApps` label lookup).
- Window request path: `AppDelegate.showMirrorWindow()` / `model.mirrorWindowRequest` currently carries only `Bool` (open/close). Extend to carry single-app target (or small request struct) without breaking CLI `adbble mirror [--close]` flow (`ControlServer` `mirror` verb). CLI package argument (e.g. `adbble mirror --app <pkg>`) is stretch goal, not v1.

### Step 3 — Dock UI

- `ScrcpyLaunchTile` (Device tab): when target app known, show label under/with tile (“Mirror · WhatsApp”) and tooltip/accessibility text saying it opens WhatsApp only in mirror while phone stays usable. Keep liquid-wave visuals and loading/error states unchanged.
- Primary click = single-app launch when target known, full mirror otherwise. Provide explicit classic full-mirror option when target known (secondary button / context menu / long-press; choose smallest UI fitting existing tile row; don’t redesign Device tab).
- Phone status line (`batteryStatusLine`) already names foreground app; tile label and status line must never disagree (same source, same resolved package).

### Step 4 — Spec, tests, changelog

- Update `spec/scrcpy-integration.md`: single-app launch sequence, virtual-display power/rotation/IME notes, failure modes (display not found, app not startable, fallback policy).
- Add ADR only if mechanism choice is non-obvious or contradicts earlier decision (check ADR-012/013/014/015 first; mirror is Mac-only scrcpy per ADR-012).
- Unit tests (Mac, scoped runs):
  - Target-package resolution: foreground → previous → nil; filter launcher/SystemUI; unknown telemetry → nil.
  - Package-name validation rejects shell metacharacters.
  - Server/app-start command construction for both modes (pure-function tests next to existing `MirrorGateTests` patterns).
- Live verification (manual, device required):
  - WhatsApp foreground on phone → click dock tile → mirror shows only WhatsApp; phone retains previous state and accepts touches/app switching without affecting mirror.
  - Type in mirrored WhatsApp (including `b`, ⌘C/⌘V, Enter-send, Shift+Enter newline per existing Enter contract); soft IME never appears on virtual display.
  - Quit mirror → `adb shell pgrep -f scrcpy.Server` empty, no orphan virtual display, IME setting restored, BLE clipboard resumes (existing teardown contract).
  - Unknown-app case (Usage Access off): tile falls back to full mirror.
  - `ADBLE_LIVE_MIRROR=1 swift test --filter MirrorStreamLiveTests` still passes classic path.
- Changelog: add entries under `## [Unreleased]` in `CHANGELOG.md`. Do NOT bump version (see AGENTS.md): version bumps happen once at release across whole trio.

## Non-goals

- No app picker / recent-apps list UI; v1 targets only current/last app.
- No simultaneous full mirror + single-app mirror; one window rule stands.
- No second independent instance of same app on phone and mirror; Android task semantics move task. Accepted v1 behavior.
- No Android-side changes: no new service, permission, BLE opcode, or APK code.
- No clipboard ownership change (ADR-014), mic forwarding, or VoIP lane change beyond verifying they still work.
- No new scrcpy version support; 5.x gate stays.

## Risks and open questions

- Virtual-display creation/start-app mechanics may differ by OEM ROM (OxygenOS on test device). Step 0 spike decides feasibility; if `new_display` capture works but app placement unreliable, ship nothing rather than mode flashing target app on physical display.
- Some apps detect virtual displays or `FLAG_SECURE`/DRM restrictions, showing blank or refusing input. WhatsApp must work; blank-app failure must surface clear message, not frozen window (black-frame detection may need virtual-display-aware message).
- Notifications/deep links may pull target app task back to physical display. Accept for v1; note in spec if observed.
- Rotation toggle and screen-off power saving likely don’t apply to virtual display; single-app mode should disable/ignore them rather than fight physical display user is holding.
- Dock tile gains second meaning (single-app vs full). Label must be unambiguous so click never surprises user.

## Acceptance criteria

- [ ] With WhatsApp last used on phone, dock shows WhatsApp; one click opens mirror window containing only WhatsApp on virtual display.
- [ ] While mirror live, user can unlock and use phone for other apps; mirrored app and physical display are independent.
- [ ] Mac input (mouse/trackpad/UHID keyboard, clipboard per ADR-014) works in mirrored app; soft IME stays hidden.
- [ ] With no known current app, tile launches classic full-display mirror exactly as before.
- [ ] Stopping mirror leaves no scrcpy server process, no orphan virtual display, and IME setting restored.
- [ ] Scoped Mac tests pass (`swift test --package-path mac --filter MirrorGateTests` plus new tests), lint clean (`swiftlint lint --strict --config .swiftlint.yml`), version trio untouched (`./scripts/check-version.sh`).
- [ ] `spec/scrcpy-integration.md` documents single-app mode; `CHANGELOG.md` has `[Unreleased]` entry.

## Verify commands

```
swift test --package-path mac --filter MirrorGateTests
swiftlint lint --strict --config .swiftlint.yml
./scripts/check-version.sh
ADBLE_LIVE_MIRROR=1 swift test --filter MirrorStreamLiveTests   # gated, device required
adb shell pgrep -f scrcpy.Server   # must be empty after mirror stop
```
