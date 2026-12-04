# ADR-006: Tiered Android Clipboard Sync and Offline Manual Queue

## Status
Accepted

## Date
2026-12-02

## Context
Android 10+ restricts background clipboard reads and writes to the currently focused app (or privileged shell/IME roles). Previously, clipboard sync depended entirely on Shizuku (`IClipboard` binder hook in `ClipboardMonitor`). When Shizuku was not installed, stopped after a reboot, or unauthorized, Mac pulls (`CB01` reads) returned stale cached history, Mac-to-phone pushes failed silently, and users had no manual fallback.

At the same time, the BLE contract had to stay unchanged:
- No new GATT characteristic, service, or `CB04` opcode.
- No background polling loops, wake locks, or accessibility services.
- Latest clip only on reconnect — phone `ClipboardHistory` (`CB02`) is never drained automatically.

## Decision

### 1. Three-tier read and write routing on `CB01` / `CB03` / `CB05`
Route Mac-initiated pulls (`CB01` reads) and Mac-to-phone pushes (`CB03` text, `ClipImageServer` / L2CAP images) through existing channels with progressive fallback in `AdbPortService` and `ClipboardSyncActivity`:

- **Tier 1 (Shizuku hooked)**: `ClipboardMonitor.isPrivilegedReadReady()` is true. `ClipboardMonitor` watches clipboard text and image changes in the background, updates `ClipboardHistory`, pushes live `CB01`/`CB05` notifications, and handles `CB01` pulls synchronously on `ioExecutor` via `refreshNowSync()`. If the Shizuku binder throws `DeadObjectException`, `resetPrivilegedHook()` clears the cached binder and `refreshNowSync()` returns `false` so Tier 2 takes over on that same pull and `hookPrivileged()` can re-bind later.
- **Tier 2 (`SYSTEM_ALERT_WINDOW` focus window)**: When Shizuku is unavailable and `Settings.canDrawOverlays(...)` is granted (granted automatically during ADB setup/update via `appops set ... SYSTEM_ALERT_WINDOW allow` in `AdbRunner.grantAppAccess`, by Shizuku `opcode == 0x14` with `ACTION_MANAGE_OVERLAY_PERMISSION` as the non-Shizuku fallback, and reported in `CB07` telemetry as `"overlay"`):
  - **Mac pull (`SOURCE_MAC_PULL`)**: `BleClipboardServer.parkClipReadIfNeeded()` parks `offset == 0` `CB01` reads (coalescing overlapping pulls and bounding the wait to `FRESH_CLIP_TIMEOUT_MS = 2500L` before the Mac's 4s read timeout) while translucent `ClipboardSyncActivity` takes window focus, reads `ClipboardManager.getPrimaryClip()`, and answers via `AdbPortService.completeFreshClip(...)`. (Image clips on the clipboard are left out of text pulls so reconnect `CB01` reads never trigger unexpected image uploads.)
  - **Mac -> phone text (`SOURCE_PUSH`)**: `ClipboardMonitor.setClipboardText(text, onUnavailable)` tries direct `ClipboardManager.setPrimaryClip` first, then Shizuku `setPrimaryClip`, and finally launches `ClipboardSyncActivity` (`SOURCE_PUSH`) to write while focused.
  - **Mac -> phone image (`SOURCE_PUSH_IMAGE`)**: `ClipboardMonitor.setClipboardImage(imageFile, mimeType, onUnavailable)` applies the same chain and falls back to `ClipboardSyncActivity` (`SOURCE_PUSH_IMAGE`), which owns the `ClipFileProvider` URI clip while focused so pasting apps receive read grants; the rich image notification (`HandoverNotifications.postImage`) always posts regardless of Shizuku or overlay state.
- **Fallback without Shizuku or overlay**: `CB01` reads answer from the in-memory `ClipboardHistory` cache, and `noteManualClipSyncHint()` appends `sync needs Shizuku or overlay` to the ongoing service notification at most once every 10 minutes.
- **Screenshots (`Phone -> Mac`)**: `MediaStore.Images.Media` `ContentObserver` uses `READ_MEDIA_IMAGES` / `READ_EXTERNAL_STORAGE` and `ContentResolver.openInputStream`, so screenshot auto-sync works without Shizuku while the Mac is connected.

### 2. Zero-permission manual doors (Quick Tile and Share Sheet)
Expose two explicit user-initiated paths for both text and images that require neither Shizuku nor `SYSTEM_ALERT_WINDOW`:
- **Quick Settings Tile (`AdbTileService`)**: When `AdbPortService` is stopped (`null`), tapping the tile starts the service as before. Once running, tapping the tile launches `ClipboardSyncActivity` (`SOURCE_TILE`) to read the focused clipboard — text or `image/*` URI — and send or queue it.
- **Share Sheet (`ShareToMacActivity` alias)**: An exported `<activity-alias>` targeting unexported `ClipboardSyncActivity` accepts `ACTION_SEND` for both `text/plain` and `image/*`. For images, `ClipboardSyncActivity` opens the `InputStream` via `ContentResolver` before finishing so temporary share/clipboard URI read grants stay valid while `AdbPortService.pushManualImage(...)` stages the file on `ioExecutor`. Keeping `ClipboardSyncActivity` unexported (`android:exported="false"`) prevents external apps from spoofing internal `SOURCE_MAC_PULL`, `SOURCE_PUSH`, or `SOURCE_PUSH_IMAGE` intents.

### 3. Offline queueing for Tile and Share
When the Mac is disconnected (`AdbPortService` not running or `!isMacConnected()`):
- **Text**: Both Tile and Share call `AdbPortService.queueOfflineClip(context, text)` (starting `AdbPortService` if needed via static staging so no external Intent extra can spoof it) and toast `"Saved for Mac"`. `queueOfflineClip` pushes the text onto `ClipboardHistory` and holds the newest item in `pendingOfflineClip` (single-slot, latest wins; cleared if Shizuku captures a newer copy later while offline). On Mac reconnect and `CB01` subscription (`BleClipboardServer.OnClipSubscriptionListener`), `flushPendingOfflineClip()` pushes `clipboardHistory.getTop()` via `notifyNewClip` and arms a 2.5s `offlineClipGuardUntilMs` window so an immediate reconnect `CB01` pull (`requestFreshClip`) does not overwrite a Share-sheet clip with stale system clipboard text. If a `CB01` read arrives before `onClipSubscribed`, `requestFreshClip` consumes `pendingOfflineClip` directly.
- **Images**: Both Tile and Share call `AdbPortService.pushManualImage(...)`, staging the image into `clip_images` and holding the newest entry in `pendingOfflineImage` (single-slot, latest wins) with a `"Saved for Mac"` toast. On Mac reconnect, once `bleClipboardServer.hasImageSubscribers()` and image sync are active (`OnImageSubscriptionListener` or `setClipboardImageSyncToggleListener(true)`), `flushPendingOfflineImage()` calls `sendImageToMac(...)` on `ioExecutor` so the Mac fetches it over HTTP or L2CAP.

### 4. Shared `ClipboardEchoGuard`
Centralize loop suppression in `ClipboardEchoGuard` (one text slot + one SHA-256 slot, `3000ms` TTL, consumed once on match):
- `ClipboardSyncActivity` (`readPrimaryClip`) and `ClipboardMonitor` both consume text echoes so a Mac-pushed clip is never bounced back on the next pull or Shizuku event.
- Failed background writes call `clearTextIfMatches(text)` so a subsequent manual copy on the phone is not suppressed.
- `refreshNowSync()` bypasses the 300ms `lastClipTime` debounce when answering an explicit Mac pull.

## Alternatives Considered

### Accessibility service to detect copy events without Shizuku
- **Pros**: Automatic phone-to-Mac sync without Shizuku.
- **Cons**: Intrusive permission prompt, blocked by Android 13+ restricted settings for sideloaded APKs, misses custom-view/game copies, and still steals brief focus on every copy.
- **Rejected**: Disproportionate UX and setup friction compared to Shizuku + Tier 2 focus pull + Quick Tile/Share.

### Add a new BLE characteristic or `CB04` opcode for pulls and offline queues
- **Pros**: Separates manual pulls from `CB01` reads.
- **Cons**: Breaks the single-channel `CB01` contract, adds protocol state across Mac and Android, and duplicates L2CAP overflow handling already wired on `CB01`.
- **Rejected**: Reusing `CB01` read/notify and `ClipboardHistory` keeps the GATT table and Mac reconnect flow unchanged.

### Drain offline `ClipboardHistory` items on Mac reconnect
- **Pros**: Transfers multiple offline Tile/Share items automatically.
- **Cons**: Floods the Mac pasteboard and history on wake and violates the single-latest-clip contract.
- **Rejected**: Single-slot `pendingOfflineClip` delivers only the newest queued item; older items remain available on `CB02` pull-to-refresh.

## Consequences
- **No Shizuku required for two-way text or image sync**: Mac pulls, Mac-to-phone text pushes, and Mac-to-phone clipboard image writes work with `SYSTEM_ALERT_WINDOW`; Quick Tile and Share (text and images) work with zero special permissions, and `MediaStore` screenshot auto-sync works with `READ_MEDIA_IMAGES`.
- **Shizuku path unchanged**: When Shizuku is active, background capture, live `CB01`/`CB05` notifications, and `requestFreshRead()` pulls continue untouched.
- **Lock-screen limit on Tier 2**: If the phone screen is locked when a Tier-2 pull, `SOURCE_PUSH`, or `SOURCE_PUSH_IMAGE` runs without Shizuku, `ClipboardSyncActivity` cannot gain window focus within 2.5s (`onFocusTimeout`), leaving the pull to answer from cache and an incoming Mac text/image clip unapplied to the clipboard until unlocked (though the Mac image notification still delivers).
- **In-memory offline queue**: `pendingOfflineClip`, `pendingOfflineImage`, and `ClipboardHistory` live in `AdbPortService` memory (with `pendingOfflineImage`'s staged file in `cache/clip_images`); a process kill or phone reboot while offline drops queued state.
