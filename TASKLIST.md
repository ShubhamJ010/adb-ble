# Task List

Scope: Mac mirror + single-app ("app mirror") + pocket. No backward compatibility — replace old paths outright, no shims/flags/legacy branches. Each task ships with its tests/fixtures updated and a `CHANGELOG.md` `[Unreleased]` entry.

## 1. Screenshot shortcut `⌃⌘S` → macOS screenshot location

Current state: screenshot chord is `⌃⌘P` + `⌃⌘-` and writes PNG to `~/Desktop` (`MirrorSession.writeScreenshot`).

Change:
- Rebind to `⌃⌘S` (Mac S keyCode 1). Chord fires screenshot only; `⌃⌘P` stays power (tap toggle / hold power menu), `⌃⌘-` stays volume down. Drop the two-key chord state (`minusHeld`, `screenshotChordFired`, `powerHoldDelay` cancellation path) or keep the delay only if still needed to avoid power toggle on `⌃⌘S`.
- Save dir = macOS screenshot setting: `defaults read com.apple.screencapture location` (expand `~`), fallback `~/Desktop`. Re-read per capture so a settings change applies live. Never write to the phone/Android.
- Keep naming `Screenshot <date>.png` + same-second numbering.
- Touch: `mac/Sources/AdbBle/App/Mirror/MirrorPanelController.swift` (`handlePowerKey`, `fireScreenshotChord`, key monitor), `mac/Sources/AdbBle/Core/Mirror/MirrorSession.swift` (`takeScreenshot`, `writeScreenshot`), `mac/Sources/AdbBle/App/Mirror/MirrorUsageView.swift`, `spec/scrcpy-integration.md`, ADR-013.
- Verify: `MirrorGateTests` (chord classification, write dir/numbering).

## 2. Pocket edge app icons

Pocket currently shows one compact Apps button (`pocketAppsPanel`, 46 pt) above the corner wedge. Replace it with the smaller app icon row we already show on the device screen (`MirrorAppPicker` icon strip), docked at the pocket edge, using live app icons (`IconCache`).

- Reuse existing `MirrorAppPickerList` / icon assets and `IconCache`; no new icon pipeline.
- Tap icon = open that app straight out of pocket (same as today's Apps picker).
- Edge placement must follow `pocketSide` (left/right) and corner peek geometry (`pocketPeekWidth`, `pocketAngleDegrees`); stay clickable, don't overlap the wedge.
- Touch: `MirrorPanelController.swift` (`showPocketAppsButton`, `makePocketAppsPanel`, `revealPocketApps`, pocket layout), `MirrorAppPicker.swift`.

## 3. Most-used apps = usage inside the mirror, not on the phone

Picker and pocket icons rank by phone CB07 usage stats (`used`, 7-day foreground) today (`DeviceTelemetry.topUsedApps`). Replace with Mac-side usage tracked only for apps opened/used through the mirror (single-app launches + pocket picks), persisted in `UserDefaults` (count + last-used time), ranked locally. "Last opened" stays last mirror-opened app. Phone-side usage ranking (`CB07 used`) is no longer read for the picker — do not remove the CB07 telemetry frame itself.

- No backward compat: drop the old `used`-based ordering path in `MirrorAppPickerList`; no fallback mix of phone usage.
- Touch: `Core/AppModel` (usage store), `App/Components/MirrorAppPicker.swift`, `Core/Mirror/MirrorSession.swift` (record launch), `Core/Mirror/MirrorTarget.swift` / `Core/Model/DeviceTelemetry.swift` (stop feeding picker from `topUsedApps`), tests in `MirrorGateTests`.

## 4. Browser media stream support — Chromium + WebKit

Current "stream" media detection relies on system Now Playing (`MediaRemoteSource` → `MacNowPlayingBridge`); browsers that don't register with Now Playing (Arcadia, Helium, other Chromium builds) never show the stream icon. Chrome / Edge / Yandex do. Can't support every browser — add a browser-independent detection flow:

- Chromium family (Chrome, Edge, Yandex, Arcadia, Helium, …): talk CDP over the browser's DevTools/remote-debugging port (or `--remote-debugging-port` when launched by us) → list page targets → query `document.querySelectorAll('video,audio')` + `navigator.mediaSession.metadata` for URL/title/artist/position/rate. One adapter covers all Chromium variants.
- WebKit family (Safari, other WebKit): WebKit Remote Inspector / WebDriver or Safari AppleScript (`do JavaScript` needs Develop-menu setting) → read media elements + `navigator.mediaSession.metadata`. Pick the least-permission option that works signed/ad-hoc (AppleScript needs Automation entitlement).
- Normalize both into the existing `MacNowPlayingBridge` item shape (title/artist/position/duration/rate/artwork/source) and feed the existing stream pipeline (`AppModel+MediaMirror`, `MacStreamServer`); MediaRemote stays for native apps. Browser adapters only fill in when MediaRemote has no active browser item; per-browser enable/poll gated while BLE connected, no new polling loops beyond the existing media source cadence.
- Touch: `Core/Notify/MediaRemoteSource.swift`, new CDP + WebKit adapters under `Core/Notify/`, `MacNowPlayingBridge.swift`, `AppModel+MediaMirror.swift`.

## 5. Always-on pocket; only Remove exits it

- App launch always opens the mirror pocketed; delete the `Show pocket on launch` setting and any "not pocketed on launch" path (`pendingPocketOnPresent` / `pocketOnPresent` defaults).
- Only way out: click the **Remove** button; it reflects state (pocket visible → Remove; removed → Mirror). Removing unpockets and stops the mirror; next launch pockets again.
- Device tab tile: label **Mirror** when pocket removed, **Remove** when pocketed. No "Pocket" label, no pocket wording in Settings → Mirror for this flow.
- Touch: `DeviceTab.swift`, `ScrcpyLaunchTile.swift` (drop `isPocketAlways ? "Pocket"`), `SettingsTab.swift` (remove toggle), `AppModel.swift` (remove key), `MirrorPanelController.swift` launch path, tests.

## 6. Single-app mirror pocket follows app-scoped release

In single-app mirror, pocket follows the same rule but scoped to that app:
- Pocket → immediate soft release.
- After 15 s pocketed → hard release: stop scrcpy server + close the app (existing `Close app when mirror closes` path).
- Opening pocket after hard release relaunches **only that app** in single-app mirror (existing 0x10 `start_app` on virtual display), never the whole mirror.
- Auto-unpocket wakes the phone / reopens same app. Applies to auto-pocket (15 s asleep) and manual `⌥P`/gesture pocket.
- Touch: `MirrorPanelController.swift` (`pocketReleaseWork`, `isPocketSoftReleased`/`isPocketHardReleased`, `pocketOnPresent`), `MirrorSession.swift` (single-app stop/restart, `singleAppPackage`), `AppModel+MediaMirror.swift`.

## 7. Single-app Enter / Return

In single-app mirror, Enter/Return inserts a newline; normal mirror sends correctly. Fix the single-app key path (`show_ime_with_hard_keyboard=1` / IME text input) so plain/⌘Enter sends (editor action signal) and ⇧Enter inserts newline, matching normal mirror (`MirrorKeyboard` Enter rules). No mode-dependent keymap divergence.

- Touch: `Core/Mirror/MirrorKeyboard.swift` (`isEnterKey`, `modifierByte`), `Core/Mirror/MirrorSession.swift` (`handleKey`), `ScrcpyStreamEngine.swift` single-app IME settings; test in `MirrorKeyboardTests`.

## 8. Single-app screenshot + ⌘V image paste flow

Bug: Mac screenshot copied (file/image on Mac pasteboard) → ⌘V in single-app mirror pastes the file name / does nothing. Current ⌘V only reads `NSPasteboard.general.string` and sends text via `sendMacClipboard(paste: true)`; images fall through to HID Ctrl+V.

New flow (no back-compat with text-filename paste):
- ⌘V in mirror checks Mac pasteboard types in order: image (PNG/TIFF → PNG) / file URL (screenshot file on disk) / text.
- Image: push image bytes to phone clipboard (reuse image clipboard sync path — `BleClipboardServer` / clipboard image sync, sized/compressed for clipboard), wait for phone clipboard readback/ack, then trigger paste (`KEYCODE_PASTE` / existing paste action). Same flow for both normal and single-app mirror.
- Screenshot taken on Mac (file on disk from macOS screenshot) handled as file URL → image bytes → paste.
- Text keeps current behavior; never send a filename as text when the pasteboard holds an image/file.
- Touch: `MirrorSession.swift` (`handleKey` ⌘V branch, `sendMacClipboard`), `AppModel+Clipboard.swift` / `AppModel+Images.swift`, `BleClipboardServer.java` (only if image write path needs a verb — reuse before adding), tests.

## 9. Single-app IME visible when app has no input field

Single-app mirror suppresses the soft keyboard (hard-keyboard mode). If the launched app has no focused input field, force the IME visible so the phone shows its keyboard; when the phone is being used separately (not app mirror), this replaces the current flow instead of coexisting.

- Detect input focus (or let IME show unconditionally in single-app when no text focus); show/restore IME per single-app session, independent of the hard-keyboard setting used for typing.
- No new opcode/timer: drive from existing scrcpy control messages / ADB setting already used by single-app IME (`ScrcpyStreamEngine`), and restore on exit.
- Touch: `MirrorSession.swift`, `ScrcpyStreamEngine.swift` (IME restore key path), keyboard wiring; test for state transition.
