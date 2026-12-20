# Task List

Scope: Mac mirror + single-app ("app mirror") + pocket. No backward compatibility — replace old paths outright, no shims/flags/legacy branches. Each task ships with its tests/fixtures updated and a `CHANGELOG.md` `[Unreleased]` entry.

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

## 8. Single-app screenshot + ⌘V image paste flow

Bug: Mac screenshot copied (file/image on Mac pasteboard) → ⌘V in single-app mirror pastes the file name / does nothing. Current ⌘V only reads `NSPasteboard.general.string` and sends text via `sendMacClipboard(paste: true)`; images fall through to HID Ctrl+V.

New flow (no back-compat with text-filename paste):
- ⌘V in mirror checks Mac pasteboard types in order: image (PNG/TIFF → PNG) / file URL (screenshot file on disk) / text.
- Image: push image bytes to phone clipboard (reuse image clipboard sync path — `BleClipboardServer` / clipboard image sync, sized/compressed for clipboard), wait for phone clipboard readback/ack, then trigger paste (`KEYCODE_PASTE` / existing paste action). Same flow for both normal and single-app mirror.
- Screenshot taken on Mac (file on disk from macOS screenshot) handled as file URL → image bytes → paste.
- Text keeps current behavior; never send a filename as text when the pasteboard holds an image/file.
- Touch: `MirrorSession.swift` (`handleKey` ⌘V branch, `sendMacClipboard`), `AppModel+Clipboard.swift` / `AppModel+Images.swift`, `BleClipboardServer.java` (only if image write path needs a verb — reuse before adding), tests.
