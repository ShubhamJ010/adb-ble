# ADR-007: Native Mac storage mount via localhost WebDAV + Android HTTP/Range + BLE CB04

## Status
Accepted

## Date
2026-12-07

## Context
Goal: native macOS Finder (`/Volumes/<Phone>`) + Terminal mount of Android `/sdcard`. Zero kexts. Android invisible (screen-off, no UI/notifs), zero idle battery.

Baseline, OnePlus 8T (`KB2001`, 5 GHz 802.11ac, RSSI `-56`, Tx `351 Mbps`, Rx `468 Mbps`, 128 MiB `/dev/urandom`):
- `adb push`: **10.7 MB/s** (`11.992s`)
- `adb pull`: **12.1 MB/s** (`10.566s`)
- Raw Wi-Fi TCP (`toybox nc`): **9.59 MB/s** up, **7.13 MB/s** down

`AGENTS.md`: no compat shims, ship Mac+Android together. Reuse CB04, no new UUID/service/keepalive. Android cheap: no polling, permanent wake locks, BLE-callback work. `adb` daemon OFF default.

## Decision

### 1. 3-Layer Transport Split
- BLE CB04: control/auth/wake/kill only. No file bytes (~50–300 KB/s).
- Wi-Fi HTTP/1.1 + `Range`: data plane. 64-bit `Content-Length` (`UInt64`/`long`). Byte-range seek: video scrub/QuickLook.
- ADB `adb forward`: fallback/upgrade only (AP isolation hotel/corp Wi-Fi, USB plugged). Never primary. Daemon off default.
- Wi-Fi↔USB hot-swap: USB plugged mounted → detect USB `adb` → `adb forward tcp:<macPort> tcp:<phonePort>` → flip WebDAV backend, no Finder unmount. Unplug → Wi-Fi.

### 2. Auth & Security
Android random 256-bit bearer token/session. Returns `IP + port + token` over encrypted BLE CB04. HTTP requires `Authorization: Bearer <token>`. LAN neighbors blocked.

### 3. Mac Mount Layer (`AdbBle`)
- Localhost WebDAV (`NWListener` `127.0.0.1:<port>`) + `NetFSMountURLSync` → `/Volumes/<Phone>`. SwiftPM fit. Zero `.appex`/kext.
- Virtual `.metadata_never_index` stops Spotlight. Local `404`/virtualize `.Spotlight-V100`, `.fseventsd`, `.Trashes`, `.DS_Store`, `._*`. `/sdcard` clean.
- 3s in-memory `PROPFIND`/stat cache, invalidated write/delete/move. HTTP/1.1 keep-alive pool 4–6 sockets. `1–2 MB` read-ahead.

### 4. Android File Server (`AdbPortService`)
- In-process `AdbPortService`, `ServerSocket(0)` ephemeral. No UI/notif. Screen-off works.
- `MANAGE_EXTERNAL_STORAGE` once in Setup, direct `FileChannel` I/O. Shizuku fallback denied.
- `256 KB` buffers, `FileChannel.transferTo()`. RAM <20 MB Android, <50 MB Mac. >4 GB files.
- `MediaScannerConnection.scanFile()` on `PUT`/`MOVE`/`DELETE`. Immediate Gallery/apps visibility.

### 5. Lifecycle, Battery & 2-Stage TTL
- Unmounted: no ports/sockets/`WifiLock`.
- Stage 1 idle sleep (5 min, `activeTransfers == 0`): Android closes `ServerSocket`, drops `WifiLock`/threads. 0% battery/RAM extra. Mac keeps mount + WebDAV. Finder click → CB04 wake ~200–500 ms, no disconnect error.
- Stage 2 hard unmount (30–60 min, `activeTransfers == 0`): Mac unmounts, stops WebDAV + `adb forward`, CB04 `STOP_FS`.
- Guards: Android 5 min self-TTL, immediate BLE-disconnect close. Mac `willSleep`/`applicationWillTerminate`: unmount + `STOP_FS`. `WifiLock` only in-flight HTTP (+5s grace).

### 6. Phase 2 UX & Safety Extensions
- Auto-mount: menu bar 1-click, optional trusted Home Wi-Fi (no MTP prompt, locked works).
- Curated root toggle: virtual `Downloads/`, `DCIM/`, `Pictures/`, `Documents/`, `All Storage/` vs raw `/sdcard`.
- Read-only toggle: writes `403`.
- Safe delete: optional `/sdcard/.AdbBleTrash` (7d purge) vs permanent WebDAV `DELETE` `unlink()`.
- Resumable drop-zone >1 GB: menu bar, HTTP `Range`/offset append, survives Wi-Fi drops unlike Finder drag-drop.
- Transfer pill: `MB/s`, route `Wi-Fi`/`USB`, idle countdown.

## Alternatives considered

### Pure `adb` (`adb sync` / `adb shell`)
No storage permission (`uid 2000`), USB works. `adbd SYNC` no byte-range (2 GB scrub downloads whole file). Per-file shell `stat` laggy, escaping bugs. Forces constant daemon, violates ADR-004. Rejected: `adb forward` fallback only.

### `macFUSE`
Full POSIX VFS. Kext + Reduced Security (Apple Silicon), terrible install UX. Rejected.

### Apple File Provider (`NSFileProviderReplicatedExtension`)
Best CloudStorage UX, eviction/offline built-in. `.appex`, App Groups, signing/entitlements break SwiftPM. XPC overhead. Weak random-write POSIX CLI. Rejected Phase 1: revisit if `webdavfs` quirks hurt.

### Local NFSv3 / SMB2 Server
Fastest, cleanest POSIX/Finder. Heavy from-scratch protocol or Go/Rust binary. Rejected Phase 1: Android HTTP/Range identical, swap WebDAV→NFSv3 later.

## Consequences
- Estimated 1h impact:
  - Idle: Android `+2–8 MB` RAM, `< 0.2–0.5%` battery pre-5m sleep (`0%` after). Mac `+5–15 MB`, `< 0.1–0.3%`.
  - Active ~12 MB/s: Android `+8–20 MB`, `3–8%` CPU, `6–12%` battery. Mac `+20–50 MB`, `2–5%` CPU, `3–6%` battery.
- Transfers dual-hop 5 GHz (~11–12 MB/s): 3 GB ~4–5 min, 256 GB ~6–8 hr. >10 GB: USB `adb forward` or drop-zone.
- Later WebDAV→NFSv3/File Provider swap: Android HTTP/Range + CB04 unchanged.

### Measured (2026-12-07, OnePlus 8T `KB2001`, 5 GHz, RSSI `-56`)
128 MiB `/dev/urandom` via `/Volumes/127.0.0.1`:
- Write **10.5 MB/s** (`12.73s`, md5 identical `/sdcard`). Cold read **10.2 MB/s** (`13.10s`). ~2% of `adb push`/`pull`.
- Mac peak write `37.6%` CPU/`281 MB` RSS. Read `72.8%`/`118 MB`.
- Android: write `19–22%` one core, idle `0%`. Battery/temp unchanged (77%, `27.1 °C`). No wake lock (`DOZE_WAKE_LOCK` = system `dream:doze`).
- FsServer stops unmount, 5 min idle. Port closed after.
- Report: [docs/PERFORMANCE.md](../PERFORMANCE.md#loopback-webdav-storage-mount-webdavserver-over-wi-fi).

### Known limitations
- Unprivileged mount named by host: `/Volumes/127.0.0.1`. WebDAV `diskutil rename` refuses. Needs privileged helper.
- `df` `0`: no `statfs`/quota served. Sizes from `PROPFIND` stat, not live blocks.
- No resume: Wi-Fi drop mid-`PUT` fails copy, Finder errors, retry restarts.
- App-lifetime mount: Mac quit/sleep unmounts. Phone serves 5 min max idle. Scripted copy cannot outlive session.
- Tested only `dd`, `rm`, `cat`, `md5`, `mount`. Untested: Finder drag-drop, `statfs` progress, POSIX-locking tools.
