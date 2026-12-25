# ADR-008: Bidirectional Share Flow over FsServer + BLE Wake

## Status
Proposed

Amended: the floating transfer pill UI described below is superseded by unified activity widgets — see [ADR-0018](0018-activity-widgets-notices-and-popover-modes.md). Transport, fast-path, and action semantics remain current.

## Date
2026-12-08

## Context
Bidirectional share, no new servers, BLE UUIDs, heavy Finder extensions:
- Phone→Mac: Share Sheet file/batch. Mac offline: phone holds until reconnect, then transfer pill accept/reject. Live: auto-accept, download starts.
- Mac→Phone: file/folder lands `/sdcard/Download/`. No Mac offline queue.
- Default rule: only clipboard copies sync to clipboard. Shared single image `<= 12 MB` (`ClipImageServer.MAX_IMAGE_BYTES` / `AppModel.maxImageBytes`) uses the clipboard fast path only when `autoCopySharedImage` is ON (default OFF); otherwise it uses the normal file transfer pill. Mac→Android never auto-copies shared images.

`AGENTS.md`/`ADR-007` constraints: Android cheap (no RAM byte buffers, polling, permanent wake locks). Reuse `CB04` (`0x08` wake) + `FsServer`/`PhoneFs` HTTP. No silent Mac multi-item queues.

## Decision

### 1. Transport Split: `FsServer` + `PhoneFs` (not `WebDavServer`)
Reuse `FsServer` (Android) + `PhoneFs` (Mac), plain HTTP/1.1 + Bearer, woken via `CB04` `0x08`. `WebDavServer` only for Finder `/Volumes/127.0.0.1` (`ADR-007`). App transfer skips WebDAV XML (`PROPFIND`/`LOCK`).

### 2. Optional Image Clipboard Fast Path (`<= 12 MB`, default OFF)
Controlled by Mac setting `autoCopySharedImage` (default `false`), synced to Android via CB06 `0x06` and stored in `adbble_prefs`. When ON, a single `image/*` `<= 12 MB` uses `pushManualImage(isShare = true)` → `sendImageToMac` → Mac clipboard (`isShare == true` bypasses `isSyncClipboardImagesEnabled`). When OFF (default), all shared images use the normal file transfer pill below so only clipboard copies sync to the clipboard. `> 12 MB` images (`ClipImageServer.streamBoundedToFileWithSha256` aborts at 12 MB), unknown-size URIs, and `ACTION_SEND_MULTIPLE` batches always use the pill flow. Mac→Android shares always go to `/sdcard/Download/`.

### 3. Phone -> Mac: Single-Slot `pendingShare` Batch + Transfer Pill
- `AdbPortService` holds one `PendingShare` batch max (one Share action, `ACTION_SEND`/`ACTION_SEND_MULTIPLE`). New share overrides prior, deletes staged cache files.
- RAM metadata `{id, name, size, mime, sdcardPath | cacheFile}`, bytes on disk. `content://` → `/sdcard/...`: path only, zero copy. Private `content://` (grant expires on activity close): stream-copy to app cache.
- Android: reuse ongoing notification `refreshSilentNotification`, no second foreground notification/polling. Pulling: live `Sending · N%` + **Cancel**. Idle: `Waiting for Mac` + Cancel. Multi-item = one folder.
- Mac: floating pill, call pill Liquid Glass style. Live auto-accept. Offline-staged: accept/reject. Long capsule + red Cancel → finished capsule green tick, `Saved to Downloads`/`Sent to Android`, Finder button reveals file/folder. Failure: red capsule, Retry/Dismiss. Batch → `<adjective>_<noun>_<timestamp>` folder in `~/Downloads`. Cancel/Reject deletes phone slot.
- `GET /share` returns `{batch, live, items}`. `live` = Mac link up at batch landing. Separates auto-accept from offline prompt.

### 4. Mac -> Phone: Direct Push
Wake `FsServer` (`CB04` `0x08`), `PhoneFs`: `POST /fs/mkdir` (dirs), `PUT /fs/raw` → `/sdcard/Download/<name>`. `FsServer` calls `MediaScannerConnection.scanFile()`, files immediate in Android Downloads/Files. Unreachable: 1-shot error + manual Retry. No Mac offline queue.

## Alternatives considered

### Finder Native Ghost Files (`NSFileProviderReplicatedExtension`)
Native badges in Finder Sidebar (`Locations`). Needs `.appex`, breaks SwiftPM. Needs App Sandbox, App Groups, Developer ID signing. Separate `fileproviderd`, XPC/IPC to `AppModel`. Cannot place in `~/Downloads`. Parked: [RFC-0001](../rfcs/0001-macos-fileprovider-ghost-files.md).

### App-to-App over `WebDavServer`
Single client path. Wastes `PROPFIND`/`LOCK` XML round-trips. `PhoneFs`→`FsServer` already direct. Rejected.

### Multi-Share Persistent Queue on Android
Queues multiple offline Share invocations. Unbounded cache growth, complex queue UI. Rejected: single-slot override matches `pendingOfflineImage`, keeps Android cheap.

## Consequences
- Zero new servers/UUIDs. Rides `FsServer` (~10 MB/s), Bearer auth, 5-min idle sleep (`ADR-007`).
- >12 MB photos/RAWs, multi-image shares no longer fail `"Could not read image"`.
- Pill reversible. Adopt `RFC-0001` FileProvider later, `FsServer`/`PhoneFs` unchanged.
