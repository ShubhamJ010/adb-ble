# ADR-007: Native Mac storage mount via localhost WebDAV + Android HTTP/Range + BLE CB04

## Status
Accepted

## Date
2026-12-07

## Context
Goal: mount Android `/sdcard` natively in macOS Finder (`/Volumes/<Phone>`) and Terminal, zero kexts, invisible on Android (screen-off, zero extra UI/notifs), zero idle battery drain.

Measured baseline on OnePlus 8T (`KB2001`, 5 GHz 802.11ac, RSSI `-56`, Tx `351 Mbps`, Rx `468 Mbps`, 128 MiB `/dev/urandom`):
- `adb push`: **10.7 MB/s** (`11.992s`)
- `adb pull`: **12.1 MB/s** (`10.566s`)
- Raw Wi-Fi TCP (`toybox nc`): **9.59 MB/s** up / **7.13 MB/s** down

Constraints from `AGENTS.md`:
- No backward compat shims; ship Mac + Android together.
- Reuse existing CB04 GATT characteristic; no new UUID/service/keepalive.
- Android stays cheap: no polling loops, no permanent wake locks, no work in BLE callback.
- Keep `adb` daemon OFF by default.

## Decision

### 1. 3-Layer Transport Split
- **BLE (CB04):** Control, auth, wake, kill switch only. Never move file bytes over BLE (~50–300 KB/s).
- **Wi-Fi HTTP/1.1 + `Range`:** Primary data plane. 64-bit `Content-Length` (`UInt64`/`long`), byte-range seek for video scrub/QuickLook.
- **ADB (`adb forward`):** Fallback + upgrade tunnel only (hotel/corp Wi-Fi AP isolation or USB cable plugged). Never primary; keeps `adb` daemon off by default.
- **Wi-Fi <-> USB Hot-Swap:** USB cable plugged while mounted -> Mac detects USB `adb` -> runs `adb forward tcp:<macPort> tcp:<phonePort>` -> silently flips WebDAV backend without unmounting Finder. Unplug -> flips back to Wi-Fi.

### 2. Auth & Security
- Android generates random 256-bit bearer token per session -> returns `IP + port + token` over encrypted BLE CB04 link.
- Every HTTP request requires `Authorization: Bearer <token>` (blocks LAN neighbors).

### 3. Mac Mount Layer (`AdbBle`)
- **Localhost WebDAV (`NWListener` on `127.0.0.1:<port>`) + `NetFSMountURLSync`:** Native `/Volumes/<Phone>`. Fits SwiftPM build; zero `.appex`, zero kext.
- **macOS Noise Blocking:** Serve virtual `.metadata_never_index` (stops Spotlight crawl). Return `404`/virtualize `.Spotlight-V100`, `.fseventsd`, `.Trashes`, `.DS_Store`, `._*` locally so `/sdcard` stays clean.
- **Performance:** 3s in-memory `PROPFIND`/stat cache (invalidated on write/delete/move); HTTP/1.1 keep-alive pool (4–6 sockets); `1–2 MB` sequential read-ahead.

### 4. Android File Server (`AdbPortService`)
- **Invisible In-Process Server:** Lives in `AdbPortService` (`ServerSocket(0)` ephemeral port). Zero extra UI, zero extra notif, works screen-off.
- **Storage Access:** `MANAGE_EXTERNAL_STORAGE` granted once in Setup for direct `FileChannel` I/O (Shizuku fallback if denied).
- **Zero-Copy Streaming:** Fixed `256 KB` buffers / `FileChannel.transferTo()`. Flat RAM (< 20 MB Android, < 50 MB Mac); supports > 4 GB files.
- **MediaStore Hook:** Call `MediaScannerConnection.scanFile()` on `PUT`/`MOVE`/`DELETE` -> files appear immediately in Android Gallery/apps.

### 5. Lifecycle, Battery & 2-Stage TTL
- **On-Demand Start:** Zero open ports, zero sockets, zero `WifiLock` when unmounted.
- **Stage 1 — Invisible Idle Sleep (5 min idle, `activeTransfers == 0`):**
  - Android closes `ServerSocket` + drops `WifiLock`/threads -> 0% extra battery/RAM.
  - Mac keeps `/Volumes/<Phone>` mounted + WebDAV alive. Next Finder click triggers CB04 wake (~200–500 ms) -> zero disconnect error.
- **Stage 2 — Hard TTL Unmount (30–60 min idle, `activeTransfers == 0`):**
  - Mac cleanly unmounts `/Volumes/<Phone>`, stops WebDAV + `adb forward`, sends CB04 `STOP_FS`.
- **Crash / Sleep Guards:**
  - Android 5 min self-TTL + immediate close on BLE disconnect.
  - Mac `willSleep` / `applicationWillTerminate` -> unmount + `STOP_FS`.
  - `WifiLock` held only while HTTP request in flight (+5s grace), never permanently.

### 6. Phase 2 UX & Safety Extensions
- **Auto-Mount Option:** 1-click menu bar, or optional auto-mount on trusted Home Wi-Fi (zero MTP prompt, works locked).
- **Curated Root Toggle:** Clean virtual root (`Downloads/`, `DCIM/`, `Pictures/`, `Documents/`, `All Storage/`) vs raw `/sdcard`.
- **Read-Only Toggle:** Menu bar switch returns `403` on writes.
- **Safe Delete Guard:** Optional move to `/sdcard/.AdbBleTrash` (7d auto-purge) instead of permanent `unlink()` on WebDAV `DELETE`.
- **Resumable Drop-Zone (> 1 GB):** Menu bar drop target using HTTP `Range`/offset append (survives Wi-Fi drops, unlike Finder drag-drop).
- **Live Transfer Pill:** Menu bar shows `MB/s`, route (`Wi-Fi`/`USB`), idle sleep countdown.

## Alternatives considered

### Pure `adb` (`adb sync` / `adb shell`)
- **Pros:** Zero Android storage permission (`uid 2000`), works over USB.
- **Cons:** `adbd` `SYNC` lacks byte-range seek (scrubbing 2 GB video downloads whole file), per-file `stat` via shell laggy + escaping bugs, forces `adb` daemon on constantly (violates ADR-004).
- **Rejected:** Keep `adb` for `adb forward` tunnel fallback only.

### `macFUSE`
- **Pros:** Full POSIX VFS.
- **Cons:** Needs kext + Reduced Security on Apple Silicon. Terrible install UX.
- **Rejected.**

### Apple File Provider (`NSFileProviderReplicatedExtension`)
- **Pros:** Best native CloudStorage UX, built-in eviction/offline.
- **Cons:** Needs `.appex` bundle, App Groups, signing/entitlements (breaks simple SwiftPM build), XPC overhead, weak for random-write POSIX CLI tools.
- **Rejected for Phase 1:** Revisit only if `webdavfs` quirks hurt.

### Local NFSv3 / SMB2 Server
- **Pros:** Fastest, cleanest POSIX + Finder behavior.
- **Cons:** Heavy protocol implementation from scratch (or bundling Go/Rust binary).
- **Rejected for Phase 1:** Android HTTP/Range server stays identical if Mac bridge swaps WebDAV -> NFSv3 later.

## Consequences
- **Expected 1h Resource Impact (Estimated deltas):**
  - Idle: Android `+2–8 MB` RAM / `< 0.2–0.5%` battery before 5m sleep (`0%` after); Mac `+5–15 MB` RAM / `< 0.1–0.3%` battery.
  - Active (~12 MB/s): Android `+8–20 MB` RAM / `3–8%` CPU / `6–12%` battery; Mac `+20–50 MB` RAM / `2–5%` CPU / `3–6%` battery.
- **Large Transfers:** Dual-hop 5 GHz Wi-Fi (~11–12 MB/s) = ~4–5 min for 3 GB, ~6–8 hr for 256 GB (use USB `adb forward` or resumable drop-zone for > 10 GB).
- **Future Swap Safe:** Android HTTP/Range + CB04 stays unchanged if Mac swaps WebDAV -> NFSv3 or File Provider later.

### Measured (2026-12-07, OnePlus 8T `KB2001`, 5 GHz, RSSI `-56`)
Same 128 MiB `/dev/urandom` file through `/Volumes/127.0.0.1`:
- WebDAV write: **10.5 MB/s** (`12.73s`, md5 identical on `/sdcard`); cold read: **10.2 MB/s** (`13.10s`). Within ~2% of `adb push`/`pull`.
- Mac: peak `37.6%` CPU / `281 MB` RSS while writing, `72.8%` / `118 MB` while reading.
- Android app: `19–22%` of one core during a write, `0%` when idle; battery level and temperature unchanged (77%, `27.1 °C`), no app wake lock (`DOZE_WAKE_LOCK` is the system's `dream:doze`).
- FsServer stops on unmount and after 5 min idle; phone port closed afterwards.
- Full test report: [docs/PERFORMANCE.md](../PERFORMANCE.md#loopback-webdav-storage-mount-webdavserver-over-wi-fi).

### Known limitations
- Volume name: an unprivileged mount is named after the host, so it appears as `/Volumes/127.0.0.1`; `diskutil rename` refuses on WebDAV. Renaming needs a privileged helper.
- `df` reports `0` because the bridge serves no `statfs`/quota properties, and file sizes come from a `PROPFIND` stat rather than a live block count.
- No resumable transfer: a dropped Wi-Fi link mid-`PUT` fails the copy and Finder reports the error; retrying starts the file over.
- Mount lifetime is the app's: quitting or sleeping the Mac unmounts, and the phone stops serving after 5 minutes without requests, so a scripted copy cannot outlive the session.
- Only exercised from `dd`, `rm`, `cat`, `md5` and `mount`; Finder drag-and-drop, `statfs`-driven progress bars, and third-party tools that assume POSIX locking are untested.
