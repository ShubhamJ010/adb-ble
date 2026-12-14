# ADR-006: Tiered Android clipboard sync and offline manual queue

## Status
Accepted

## Date
2026-12-02

## Context
Android 10+ limits background clipboard to focused app or privileged shell/IME. Sync depended on Shizuku only (`IClipboard` hook, `ClipboardMonitor`). Shizuku absent/stopped reboot/unauthorized: Mac `CB01` pulls stale cache, pushes fail silently, no manual fallback.

BLE unchanged: no new characteristic/service/`CB04` opcode. No polling, wake locks, or accessibility service was added to detect copies in the background. Reconnect sends latest clip only. `ClipboardHistory` (`CB02`) is never drained automatically, so older offline items stay on the phone until the user pulls them explicitly.

## Decision

### 1. Three-tier read and write routing on `CB01` / `CB03` / `CB05`
Mac pulls `CB01`, pushes `CB03` text / `ClipImageServer`/L2CAP images, fallback in `AdbPortService`/`ClipboardSyncActivity`:

- Tier 1 Shizuku: `ClipboardMonitor.isPrivilegedReadReady()`. Background watch updates `ClipboardHistory`, live `CB01`/`CB05` notify, `CB01` pull sync on `ioExecutor` (`refreshNowSync()`). Binder `DeadObjectException`: `resetPrivilegedHook()` clears binder, `refreshNowSync()` `false`, Tier 2 same pull, `hookPrivileged()` rebinds later.
- Tier 2 overlay focus: Shizuku unavailable + `Settings.canDrawOverlays(...)` (auto-granted setup/update: `appops set ... SYSTEM_ALERT_WINDOW allow`, `AdbRunner.grantAppAccess`. Non-Shizuku fallback Shizuku `opcode == 0x14`, `ACTION_MANAGE_OVERLAY_PERMISSION`. `CB07` telemetry `"overlay"`):
  - Pull `SOURCE_MAC_PULL`: `BleClipboardServer.parkClipReadIfNeeded()` parks `offset == 0` (`FRESH_CLIP_TIMEOUT_MS = 2500L`, coalesced, < Mac 4s timeout). Translucent `ClipboardSyncActivity` focuses, `ClipboardManager.getPrimaryClip()`, `AdbPortService.completeFreshClip(...)`. Image clips excluded, reconnect `CB01` never triggers uploads.
  - Text push `SOURCE_PUSH`: `ClipboardMonitor.setClipboardText(text, onUnavailable)`: direct `ClipboardManager.setPrimaryClip`, Shizuku `setPrimaryClip`, else `ClipboardSyncActivity` focused write.
  - Image push `SOURCE_PUSH_IMAGE`: `ClipboardMonitor.setClipboardImage(imageFile, mimeType, onUnavailable)`, same chain, fallback activity owns `ClipFileProvider` URI clip focused (pasting apps get grants). `HandoverNotifications.postImage` always posts.
- No Shizuku/overlay: `CB01` from `ClipboardHistory`. `noteManualClipSyncHint()` adds `sync needs Shizuku or overlay` to service notification ≤ once/10 min.
- Screenshots phone→Mac: `MediaStore.Images.Media` `ContentObserver`, `READ_MEDIA_IMAGES`/`READ_EXTERNAL_STORAGE`, `ContentResolver.openInputStream`. Works no-Shizuku, Mac connected.

### 2. Zero-permission manual doors (Quick Tile and Share Sheet)
No Shizuku/`SYSTEM_ALERT_WINDOW`, text+images:
- Tile `AdbTileService`: service stopped (`null`) tap starts it. Running tap launches `ClipboardSyncActivity` (`SOURCE_TILE`), focused clipboard text/`image/*` URI send/queue.
- Share `ShareToMacActivity` alias: exported `<activity-alias>` → unexported `ClipboardSyncActivity`, `ACTION_SEND` `text/plain`/`image/*`. Images: open `InputStream` via `ContentResolver` pre-finish, grants stay valid while `AdbPortService.pushManualImage(...)` stages on `ioExecutor`. Unexported (`android:exported="false"`) blocks spoofed `SOURCE_MAC_PULL`/`SOURCE_PUSH`/`SOURCE_PUSH_IMAGE`.

### 3. Offline queueing for Tile and Share
Mac disconnected (`AdbPortService` down or `!isMacConnected()`):
- Text: `queueOfflineClip(context, text)` (starts service via static staging, unspoofable by Intent extra), toast `"Saved for Mac"`. Pushes `ClipboardHistory`, newest in `pendingOfflineClip` (single-slot, latest wins, cleared if Shizuku captures newer offline). Reconnect + `CB01` subscribe (`BleClipboardServer.OnClipSubscriptionListener`): `flushPendingOfflineClip()` → `notifyNewClip(clipboardHistory.getTop())`, arms 2.5s `offlineClipGuardUntilMs` (reconnect `CB01` pull `requestFreshClip` must not overwrite Share clip with stale system text). Read before `onClipSubscribed`: `requestFreshClip` consumes `pendingOfflineClip`.
- Images: `pushManualImage(...)` stages `clip_images`, newest `pendingOfflineImage` (single-slot), toast. Reconnect + `hasImageSubscribers()` + image sync active (`OnImageSubscriptionListener`/`setClipboardImageSyncToggleListener(true)`): `flushPendingOfflineImage()` → `sendImageToMac(...)` on `ioExecutor`, Mac fetches HTTP/L2CAP.

### 4. Shared `ClipboardEchoGuard`
`ClipboardEchoGuard`: text slot + SHA-256 slot, `3000ms` TTL, consume once.
- `ClipboardSyncActivity.readPrimaryClip` + `ClipboardMonitor` consume echoes. Mac push never bounces back.
- Failed write: `clearTextIfMatches(text)`, later manual copy unsuppressed.
- `refreshNowSync()`: explicit Mac pull bypasses 300ms `lastClipTime` debounce.

## Alternatives considered

### Accessibility service to detect copy events without Shizuku
Auto sync, no Shizuku. Intrusive prompt, Android 13+ restricted settings block sideloaded, misses custom-view/game copies, steals focus per copy. Rejected: friction vs Shizuku+Tier2+Tile/Share.

### Add a new BLE characteristic or `CB04` opcode for pulls and offline queues
Separates manual pulls. Breaks `CB01` single-channel, adds cross-device protocol state, duplicates `CB01` L2CAP overflow. Rejected: reuse `CB01` + `ClipboardHistory`, GATT/reconnect unchanged.

### Drain offline `ClipboardHistory` items on Mac reconnect
Sends all offline items. Floods Mac pasteboard/history, breaks latest-clip contract. Rejected: single-slot newest only, rest via `CB02` pull-to-refresh.

## Consequences
- No Shizuku needed: pulls/pushes with `SYSTEM_ALERT_WINDOW`. Tile/Share zero special permissions. Screenshots `READ_MEDIA_IMAGES`.
- Shizuku active: background capture, live `CB01`/`CB05`, `requestFreshRead()` untouched.
- Tier 2 lock-screen limit: locked + no Shizuku, `ClipboardSyncActivity` no focus in 2.5s (`onFocusTimeout`). Pull from cache. Mac text/image unapplied until unlock. Image notification still delivers.
- Queues in memory: `pendingOfflineClip`, `pendingOfflineImage`, `ClipboardHistory` in `AdbPortService`. Image file `cache/clip_images`. Kill/reboot offline loses state. Users who need a clip to survive a restart therefore still need Shizuku running, or must copy it again after the phone restarts. That limit applies only to queued offline clips, not to clips already seen by the Mac application at all.
