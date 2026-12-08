# ADR-008: Bidirectional Share Flow over FsServer + BLE Wake

## Status
Proposed

## Date
2026-12-08

## Context
Need bidirectional share between Android and macOS without new servers, BLE UUIDs, or heavy Finder extensions:
- **Phone -> Mac:** User shares file/batch from Android Share Sheet. If Mac offline, phone holds share until Mac reconnects, then the Mac's transfer pill asks accept/reject (live shares auto-accept and start downloading).
- **Mac -> Phone:** User shares file/folder from Mac -> lands in `/sdcard/Download/`. No offline queue on Mac.
- **Exception:** Single shared image `<= 12 MB` (`ClipImageServer.MAX_IMAGE_BYTES` / `AppModel.maxImageBytes`) must auto-copy to Mac clipboard (existing path) rather than joining the transfer pill.

Constraints from `AGENTS.md` and `ADR-007`:
- Android stays cheap: no byte buffers in RAM, no polling loops, no permanent wake locks.
- Reuse existing `CB04` (`0x08` wake) + `FsServer` / `PhoneFs` HTTP transport.
- No silent multi-item queues on Mac.

## Decision

### 1. Transport Split: `FsServer` + `PhoneFs` (not `WebDavServer`)
- Reuse `FsServer` (Android) and `PhoneFs` (Mac) over plain HTTP/1.1 + Bearer token, woken on demand via `CB04` `0x08`.
- `WebDavServer` stays strictly for Finder `/Volumes/127.0.0.1` mount (`ADR-007`). App-to-app transfer skips WebDAV XML (`PROPFIND` / `LOCK`) overhead.

### 2. Image Exemption (`<= 12 MB` Clipboard Fast Path)
- Single `image/*` `<= 12 MB` stays on existing `pushManualImage(isShare = true)` -> `sendImageToMac` -> Mac clipboard path.
- Explicit `isShare == true` bypasses `isSyncClipboardImagesEnabled` so sharing an image still works when automatic clipboard-image sync is off.
- Images `> 12 MB` (where `ClipImageServer.streamBoundedToFileWithSha256` currently aborts at 12 MB) and `ACTION_SEND_MULTIPLE` image batches route to the transfer pill flow below.

### 3. Phone -> Mac: Single-Slot `pendingShare` Batch + Transfer Pill
- **Single-slot override:** `AdbPortService` holds at most one `PendingShare` batch (representing one Share Sheet action, supporting `ACTION_SEND` and `ACTION_SEND_MULTIPLE`). A new share overrides the previous `PendingShare` and deletes any prior staged cache files.
- **Metadata in RAM, bytes on disk:** Store `{id, name, size, mime, sdcardPath | cacheFile}` in RAM. If a `content://` URI resolves to `/sdcard/...`, keep path only (zero copy). If private `content://` whose grant expires on activity close, stream-copy to app cache.
- **Android UX:** Reuse ongoing service notification via `refreshSilentNotification` (no second foreground notification or polling): while the Mac pulls, show live `Sending · N%` progress plus a **Cancel** action; while idle, show `Waiting for Mac` with the same Cancel. Multi-item batches are named as one folder.
- **Mac UX:** A floating transfer pill in the call pill's Liquid Glass style. Live shares auto-accept; shares staged while the Mac was off surface accept/reject. Progress runs in a long capsule with a red Cancel, then the pill collapses to a finished capsule with a green tick, `Saved to Downloads` / `Sent to Android`, and a Finder button that reveals the landed file or batch folder; a failure is the same capsule tinted red with Retry and Dismiss. A multi-item batch lands in one `<adjective>_<noun>_<timestamp>` folder in `~/Downloads`. Cancel/Reject deletes the phone slot.
- **Manifest:** `GET /share` returns `{batch, live, items}`. `live` records whether the Mac link was up when the batch landed, which is what separates auto-accept from the offline prompt.

### 4. Mac -> Phone: Direct Push
- Mac wakes `FsServer` (`CB04` `0x08`) and transfers via `PhoneFs`: `POST /fs/mkdir` for directories + `PUT /fs/raw` into `/sdcard/Download/<name>`.
- `FsServer` invokes `MediaScannerConnection.scanFile()` so files appear in Android Downloads/Files immediately.
- No offline queue on Mac: if phone unreachable, surface 1-shot error + manual Retry.

## Alternatives considered

### Finder Native Ghost Files (`NSFileProviderReplicatedExtension`)
- **Pros:** Native cloud-download badges directly in Finder Sidebar (`Locations`).
- **Cons:** Breaks SwiftPM build (needs `.appex` target), requires App Sandbox + App Groups + Developer ID signing, separate `fileproviderd` process needing XPC/IPC to `AppModel`, cannot place files in `~/Downloads`.
- **Parked:** Documented in [RFC-0001](../rfcs/0001-macos-fileprovider-ghost-files.md) for future exploration.

### App-to-App over `WebDavServer`
- **Pros:** Single client path.
- **Cons:** Unnecessary `PROPFIND`/`LOCK` XML round-trips when `PhoneFs` already talks directly to `FsServer`.
- **Rejected.**

### Multi-Share Persistent Queue on Android
- **Pros:** Queues multiple separate Share Sheet invocations offline.
- **Cons:** Unbounded cache growth, complex queue management UI.
- **Rejected:** Single-slot batch override matches `pendingOfflineImage` and keeps Android cheap.

## Consequences
- **Zero new servers or BLE UUIDs:** Rides `FsServer` (~10 MB/s), Bearer token auth, and 5-min idle sleep from `ADR-007`.
- **Fixes 12 MB ceiling:** Large photos/RAWs (> 12 MB) and multi-image shares no longer fail with `"Could not read image"`.
- **Reversible UI:** The transfer pill lives in AdbBle Mac UI today; if `RFC-0001` (FileProvider) is ever adopted, `FsServer` / `PhoneFs` transport stays unchanged.
