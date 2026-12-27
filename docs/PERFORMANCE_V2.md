# Performance V2

Profiles of the Mac `AdbBle.app` (arm64, macOS 27.3, Apple M4) and Android `in.sj010.adbble` (OnePlus 8T `KB2001`, Android 14, 4,500 mAh) across idle, away, battery, transfer, and link scenarios. Dates are shown per scenario. Summary first; profile details follow.

Scope: measured profiles only; dates mark sample dates. Implementation and change notes are not part of this document.

**Skills used:** Mac profile from `debugging-instruments`; Android profile from `android-profiler`.

## Simple summary

- **Mac idle (no UI, phone disconnected):** 30.7 MB footprint, 6 threads, ~29 wakeups/min, 0.6% average CPU, 0 leaks, no helper process. Long-run sample: 12.29 s CPU over 7 h 55 m (~1.55 s/hr), ~2 wakeups/min, 0.0 energy impact.
- **Mac transfer load:** Share 256 MiB peaks 124.7 MB RSS / 11% CPU sending and 120.0 MB / 18% receiving. WebDAV 128 MiB peaks 37.6% CPU / 281 MB RSS. rclone copy peaks 107.3 MB RSS / 47.2% CPU.
- **Android connected idle (BLE connected, screen on):** 10.1 ms CPU / 30 s (0.034% one core), 18.1 MB PSS, 19 threads, 0 app wake locks, ~44-60 wakeups/min.
- **Android away idle (Mac BLE off, screen off, dozing, unplugged):** 60 s trace 2.621 ms CPU (0.0044% one core), ~10 wakeups/min, 0 app wake locks, 0 data loss, 0 LMK kills. 252 s window: 137 ms CPU (~2.0 s/hr), PSS 13.4 -> 18.9 MB, 18-19 threads; app battery delta below 0.01 mAh resolution.
- **Links and transfers:** Share 23.3 MB/s Mac -> phone, 14.5 MB/s back. WebDAV mount ~10.5 / 10.2 MB/s. Headless rclone 13.7 MB/s. BLE round trip 124.4 ms avg, 146.6 ms P95. LAN image 500 KB POST 94.8 ms median; 2 MB POST 1.20 s.
- **Build footprint:** Mac bundle 11 MB (6.8 MB binary). Android APK 226,362 B (221 KiB).

## Build footprint

| Target | Artifact | On disk |
| :--- | :--- | :--- |
| macOS `AdbBle.app` | `Contents/MacOS/AdbBle` 6.8 MB; `AdbBleAPKPreview.appex` 280 KB; `AdbBleAPKThumbnail.appex` 236 KB; `AdbBleLiveActivities.appex` 232 KB; `AdbBleShare.appex` 112 KB; resources + APK | **11 MB** bundle |
| Android `adb-ble.apk` | `adb-ble.apk` | **226,362 B** (221 KiB) |

## Mac app profile

### macOS idle

Idle, no menu bar or settings UI open, phone disconnected, 2026-12-27.

| Metric | Measured | Detail |
| :--- | :--- | :--- |
| Process memory footprint | **30.7 MB** | Peak 32.3 MB |
| RSS | 60-65 MB | Includes shared pages; footprint is the clean number |
| Helper process | **None** | No media helper running with media features off |
| Threads | **6** | - |
| Idle wakeups | **~29/min** | 68 -> 87 over 40 s |
| CPU (20 s sample) | **116 ms** sampled weight | Avg 0.6%, min 0.0%, max 130% spike, std dev 5.7% |
| Process CPU time | 0.62 s over 3 min 38 s | ~0.3% one core |
| Hangs | None | `No Data` |
| Leaks | **0 leaks, 0 bytes** | 103,628 nodes, 15,317 KB malloced |

Hot spots, 20 s Time Profiler trace:

| Hot spot | Weight | Share | Detail |
| :--- | :--- | :--- | :--- |
| Main thread event loop wait | 53 ms | 45.7% | Idle wait |
| CoreBluetooth XPC message handling | 15 ms | 12.9% | BLE central |
| CoreAnimation transaction commit | 15 ms | 12.9% | UI commit |
| Timer callback | 12 ms | 10.3% | Run-loop timer |
| View display | 11 ms | 9.5% | Display pass |

No MediaRemote frames. The 130% max CPU was one short sample spike; average stayed 0.6%.

### macOS memory layout

Shared-region memory sample:

| Region | Resident | Note |
| :--- | :--- | :--- |
| `__TEXT` | 389.4 MB | Shared Apple framework code, file-backed and counted across apps |
| `__LINKEDIT` | 25.2 MB | Shared symbol/link data |
| `__OBJC_RO` | 50.9 MB | Shared read-only Objective-C metadata |
| `Malloc Small` | 5.9 MB | App heap |
| Total writable written | 44.7 MB, 46.9 MB swapped | Private writable memory |
| Default malloc zone | 3.9 MB | Live app objects |

Physical footprint counts private dirty/compressed memory, not shared resident pages. Typical AppKit + SwiftUI menu bar footprint is roughly 30-55 MB with loaded UI (pocket wedge, mirror panel, view tree). Fresh launch idle measured 30.7 MB.

### macOS long idle energy

Long-run sample, 2026-11-28, 7 h 55 m.

| Metric | Value | Detail |
| :--- | :--- | :--- |
| Energy impact | 0.0 | BLE scans only in 10 s Smart Link probes (`[1s, 2s, 5s, 10s, 30s, 60s]` backoff, 60 s standby) |
| CPU time | 12.29 s | ~1.55 s/hr (~0.04%) over 7 h 55 m |
| Idle wakeups | 959 | ~2/min, pasteboard polling (1.2 s, 0.4 s tolerance) |
| Memory footprint | 45.6 MB | 82.4 MB peak, 12.6 MB malloc heap; images file-backed |

### macOS under transfer load

Share 256 MiB transfer, RSS (shared pages) and CPU:

| State | Samples | RSS avg/peak | CPU avg/peak |
| :--- | :--- | :--- | :--- |
| Idle, BLE connected (post-test) | 10 | 68.9 / 68.9 MB | 0.00 / 0% |
| Mac -> phone 256 MiB | 65 | - / **124.7 MB** | - / **11%** |
| Phone -> Mac 256 MiB | 98 | - / **120.0 MB** | - / **18%** |

RSS includes shared pages and is not comparable to footprint. Idle was sampled after the test; peaks are +51-56 MB over 68.9 MB and flat vs payload size (streaming, no buffer).

WebDAV 128 MiB write: Mac peak **37.6%** CPU, **281 MB** RSS (temp-file retention). Same server/upload: PUT ~0 MB over idle, cold read **72.8%** CPU / **118 MB**.

rclone copy (153.5 MiB, 134 files): Mac peak **107.3 MB** RSS, **47.2%** CPU (upload 119.0 MB).

## Android app profile

### Connected idle (BLE connected, screen on)

Phone: OnePlus 8T (`KB2001`), Android 14, `in.sj010.adbble`, wireless ADB, BLE-connected to Mac (GATT `<redacted-bluetooth-mac>`), screen on, 2026-12-27.

| Metric | Measured | Detail |
| :--- | :--- | :--- |
| Trace | 29.98 s, 0 data loss, 0 LMK kills | 64 MB buffer; scheduler, CPU idle/frequency, process stats |
| App CPU in trace | **10.1 ms / 30 s** (**0.034%** of one core) | 5.15 ms main, 4.24 ms `binder:8829_5`, 0.73 ms `binder:8829_3`, 0.30 ms `pool-2-thread-4` |
| Process CPU delta | 10 ms over 31 s | 1 user + 1 kernel tick = 0.032% one core |
| UID CPU delta | 11 ms over 31 s | UID `u0a1915`, foreground service |
| Thread states | 10.1 ms Running, 4.8 ms Runnable, 0.8 ms Runnable preempted | Sleeping for the rest of 64.2 thread-seconds |
| Scheduler activity | 30 events / 30 s | 3 of 19 threads ran: main, 2 binder threads, 1 pool worker |
| Wakeups | ~22-30 per 30 s (~44-60/min) | Wakers: binder from system/app, BT Service Call, `system_server`, SystemUI broadcast, swapper |
| PSS | **18.1 MB** (19.0 MB ~4 min earlier) | Java heap 3.5 MB, native heap 2.8 MB, code 0.55 MB, private dirty 5.4 MB; RSS 101.7 MB includes shared pages |
| Threads | **19** | Main, Signal Catcher, perfetto_hprof, JIT, HeapTaskDaemon, RefQueue, Finalizer, FinalizerWatchd, 5 binder, Profile Saver, ConnectivityThread, queued-work-looper, ClipImageServer, L2capAssetServer, 2 idle pool threads |
| Wake locks | **0** | No app wake locks |
| Sockets | Not re-counted | GATT connected; HTTP and L2CAP servers idle in trace (only main, binder, 1 pool thread ran) |

Caveats:

- Battery tracking window was not reset (user data). App UID total 1.14 mAh over 2 h 45 m since boot, 0.71 mAh CPU, 11.7 s CPU; mixed connected session, not a controlled drain test.
- The first 60 s trace with 32 MB buffer yielded only a usable 36.4 s window (245,579 sched events; `ftrace_cpu_dropped_events_delta` 0, `traced_buf_data_loss_overwrite` 0). The table uses the full 29.98 s / 64 MB trace (269,792 sched events).

### Away idle (Mac BLE off, screen off, dozing, unplugged)

Phone: OnePlus 8T (`KB2001`), Android 14, `in.sj010.adbble`, wireless ADB still connected for collection, 2026-12-27. `AdbBle.app` stopped on Mac (no BLE central; Mac Bluetooth radio stayed on); no GATT connection to Mac at start or end. Phone unplugged (`AC powered: false`, status 4), screen off, dozing.

| Metric | Measured | Detail |
| :--- | :--- | :--- |
| Clean away window | 252 s (23:48:43-23:52:55) | unplugged, screen off, dozing; Mac app stopped; no GATT connection |
| Process CPU delta | **140 ms / 252 s** (0.056% one core; ~2.0 s/hr) | utime/stime 176+126 -> 181+135 ticks (14 ticks) |
| UID CPU delta | **137 ms / 252 s** (0.054% one core; ~1.96 s/hr) | UID `u0a1915`, 14 s 784 ms -> 14 s 921 ms |
| Doze trace | **59.98 s, 0 data loss, 0 LMK kills** | 128 MB buffer; recorded while screen off, dozing, still charging; not used for battery |
| App CPU in 60 s trace | **2.621 ms / 60 s** (**0.0044%** one core) | 10 sched events; `binder:11715_3` 1.302 ms, `HeapTaskDaemon` 0.562 ms, `FinalizerWatchd` 0.508 ms, main 0.248 ms |
| Scheduler activity | 10 events / 60 s | 4 of 18-19 threads ran; 10 runnable rows |
| Wakeups | **10 in 60 s (~10/min)** | `R` row count; 5 matched wakers (`system_server`, `cmd`, 2 system binder, own binder) are a lower bound; connected idle was ~44-60/min |
| PSS | **13.4 MB -> 18.9 MB** over 252 s | Java 1.1 -> 3.3 MB, native 1.3 -> 1.2 MB, code 0.5 MB, private other 1.4 -> 5.9 MB, system 8.9 -> 7.8 MB; RSS 95.9 -> 102.6 MB |
| Threads | **18** at both window ends (19 at check) | idle pools asleep |
| Wake locks | **0 app wake locks** | Only system `DOZE_WAKE_LOCK 'dream:doze'` (uid 1000) |
| Battery level | 68% -> 67% over 252 s | whole-phone drop after unplugging; not app-attributable |
| UID drain | 1.38 -> 1.38 mAh | below 0.01 mAh display resolution; Wi-Fi 880 ms, Bluetooth 8 ms, wake lock 4 ms unchanged; CPU 137 ms |

Caveats:

- **Mac BLE off means `AdbBle.app` stopped, not the Mac Bluetooth radio:** app stopped; no GATT connection; Bluetooth power state unchanged.
- **Battery drop is not resolved:** 252 s is too short; UID stayed 1.38 mAh (0.01 mAh resolution); 68% -> 67% is whole phone, not app; do not read it as app drain.
- **Short window:** 60 s trace is very low, but 252 s averages ~2.0 s/hr; a longer unplugged screen-off away run is needed to separate bursts from steady idle.
- **Clean trace was charging:** 60 s trace at 23:39 while dozing, screen off, AC on. Later unplugged 30 s and 45 s traces had `mismatched_sched_switch_tids` errors (308 and 248) and stretched wall time (55.64 s and 63.38 s), likely suspend/CPU hotplug, so discarded. 252 s CPU figures come from process and UID CPU counters only.

### Long-run battery and away profile (2026-11-28, 11 h 14 m)

OnePlus 8T, 2026-11-28, 7 h 48 m process lifetime.

| Metric | Android away | Android connected |
| :--- | :--- | :--- |
| RAM | Headless, `Graphics: 0 KB` | 16.6 MB PSS (3.7 MB dirty, 4.7 MB swap, 0 KB graphics) |
| Threads | 16 threads (idle pools exit after 60 s) | 19 threads (`ClipImageServer` x2, 1 worker) |
| CPU | Event-driven looper, binders | Event-driven looper, Shizuku binder, socket workers |
| Sockets | 0 TCP, 0 L2CAP | HTTP (`MiniHttpServer`, 2 workers), L2CAP CoC subscribed |
| Background monitors | `MediaStore`, telemetry, `MediaSession`, receivers off | Active Mac-connected/subscribed only |
| Process priority | `oom_score_adj = 200` (`connectedDevice` FGS) | `oom_score_adj = 200` (`connectedDevice` FGS) |
| Wakeups/alarms | 0 wakeup alarms | 53 ms partial `Icing` over 11 h 14 m (0 app wakelocks) |

Battery run (`02:06`-`13:52`, `74% -> 37%`, 2 h 45 m screen-on, ~7 h 39 m away, `06:08`-`13:47`):

- Phone computed drain: 1,916 mAh (2,430 to 2,520 mAh actual).
- App `in.sj010.adbble` (UID `u0a1883`) drain: **1.40 mAh** (~0.12 mAh/hr, **0.07%** of phone drain, **0.03%** of 4,500 mAh, ~0.07%/24 h).

| Subsystem | Drain | Share | Activity |
| :--- | :--- | :--- | :--- |
| CPU | 1.06 mAh | 75.7% | 21.61 s (12.74 s user, 8.87 s kernel; ~1.92 s/hr; 14.1 s screen-off, lowest) |
| System services | 0.302 mAh | 21.6% | Binder IPC, foreground notification |
| Wi-Fi | 0.031 mAh | 2.2% | 550 ms (397 ms Rx, 153 ms Tx), 2.59 MB Rx / 146 KB Tx (3,186 packets), 100.0% sleep |
| Wakelocks/alarms | 0.0001 mAh | <0.01% | 53 ms partial `Icing` (3x), 0 app wakelocks, 0 wakeup alarms |
| Bluetooth (BLE) | **0 mAh** | **0%** | 0 scans, 0 ms (passive `0xADB0` only) |

## Link and transfer profiles

Dates are shown per section; read each table with its date.

### BLE discovery and GATT text sync

30 roundtrips at 150 ms (Mac `CB03` -> Shizuku -> Mac `CB01`):

| Payload | Samples | Write | Read | Roundtrip avg | Roundtrip P95 | Success |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 32 Bytes | 10 | 55.6 ms | 60.3 ms | 115.8 ms | 119.6 ms | 100% |
| 128 Bytes | 10 | 55.1 ms | 60.7 ms | 115.9 ms | 119.2 ms | 100% |
| 500 Bytes | 10 | 54.1 ms | 87.2 ms | 141.4 ms | 146.6 ms | 100% |
| Overall | 30 | 54.9 ms | 69.4 ms | 124.4 ms | 146.6 ms | 100% (30/30) |

- Reconnect ~3-9 s cold/wake (passive `0xADB0`, `ADVERTISE_MODE_LOW_POWER` + `TX_POWER_MEDIUM`); ~4 s Mac wake (`13:47:23`-`13:47:27`, `-86` to `-77 dBm`). Burst (`ADVERTISE_MODE_BALANCED` + `TX_POWER_HIGH`, 5 s) after install/update/setup, Bluetooth-on (~2 s); Quick Settings tile never bursts (display-only).
- MTU 517 B (512 payload). Clipboard payload cap 16 KiB (16,384 UTF-8 bytes), multi-byte unsplit. Payloads >512 B: 1-byte marker; fetch `/clip/latest` over L2CAP.
- Multi-chunk prepared writes are buffered per device until execute.

### LAN HTTP image transfer

5 sequential transfers per test:

| Operation | Payload | TTFB range | Median | Range (`#1`-`#5`) | Detail |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `POST /clip/image` (Mac -> Phone) | 504,928 B (~500 KB PNG) | 69.6 to 374.6 ms | 94.8 ms | 69.6 to 374.6 ms | 2 to 5: 69.6 to 101.2 ms. SHA-256 streaming, disk write, notification |
| `GET /clip/image` (Phone -> Mac) | 504,928 B (~500 KB PNG) | 15.2 to 17.7 ms | 126.0 ms | 86.6 to 356.8 ms | 16 KB chunked TCP |
| `POST /clip/image` (Mac -> Phone) | 2,018,698 B (~2.0 MB PNG) | 1.16 to 1.20 s | 1,198.5 ms | 1.16 to 1.20 s | ~1.7 MB/s incl. flash/thumbnail |
| `GET /clip/image` (Phone -> Mac) | 2,018,698 B (~2.0 MB PNG) | 15.4 to 26.5 ms | 334.5 ms | 241.5 to 343.2 ms | ~6.5 MB/s. Fallback `adb forward tcp` if LAN unreachable |

### Loopback WebDAV storage mount (2026-12-07)

`/sdcard` WebDAV mount, OnePlus 8T, 5 GHz Wi-Fi / RSSI `-56`: 128 MiB `/dev/urandom`, `dd bs=1m count=128` to `/Volumes/127.0.0.1/Download/adbble_speed.bin`; cold read after remount.

| Operation | Payload | Time | Throughput | Detail |
| :--- | :--- | :--- | :--- | :--- |
| Write (`dd` -> `PUT`) | 128 MiB | 12.73 s | **10.5 MB/s** | Temp file, `PUT /fs/raw`. `md5` identical on `/sdcard` |
| Read (cold, `GET`/`Range`) | 128 MiB | 13.10 s | **10.2 MB/s** | Post-remount, no cache hit. `134217728 bytes` |
| Seek (`skip=64 count=1`) | 1 MiB | 8 ms | - | `Range` (warm) |

Reference on same Wi-Fi: `adb push` 10.7 MB/s, `adb pull` 12.1 MB/s; mount ~2% slower both ways.

Phone `in.sj010.adbble` during 64 MiB write: **19-22%** one core, `0.0%` within 1 s after, no app wake lock (only system doze lock), battery `77%`, `27.1 °C` unchanged.

### SMB1 mount comparison (2026-12-11)

SimbaDroid/JFileServer SMB1 (TCP 4450; non-root cannot bind 445) on OnePlus 8T via `mount_smbfs`; 128 MiB, same Wi-Fi.

| Operation | SMB1 | WebDAV |
| :--- | :--- | :--- |
| Write | 9.8 MB/s (13.6 s) | 10.5 MB/s |
| Read (cold) | 6.1 MB/s (22.0 s) | 10.2 MB/s |
| md5, mkdir/rename/delete | identical / OK | identical / OK |

SMB1 is slower than WebDAV both ways; not part of the app.

### SMB3 mount comparison via Go (2026-12-11)

Same phone/Wi-Fi, 128 MiB: `tobychui/smbsrv` (Go/MIT/no cgo), `GOOS=android GOARCH=arm64 CGO_ENABLED=0 -buildmode=pie` (7.7 MB) to `/data/local/tmp`, shell `:4450`, `/sdcard` (`-apple`), macOS `mount_smbfs` (SMB3/NTLMv2).

| Operation | Go SMB3 | WebDAV | SMB1 |
| :--- | :--- | :--- | :--- |
| Write | **13.1 MB/s** (10.2 s) | 10.5 MB/s | 9.8 MB/s |
| Read (cold, after remount) | **12.9 MB/s** (10.4 s) | 10.2 MB/s | 6.1 MB/s |
| md5, mkdir/rename/delete | identical / OK | identical / OK | identical / OK |

~25% faster both ways than WebDAV, but below direct `PUT`/`GET` (23.3 / 14.5 MB/s). Not part of the app.

### Headless WebDAV for rclone (2026-12-11)

Headless WebDAV serves loopback files without a Finder mount. URL `http://127.0.0.1:<port>/<share>/`; rclone WebDAV, `vendor=other`, auth ignored. 30-min TTL; chunks refresh activity, long files safe. OnePlus 8T / Wi-Fi:

| Operation | Finder mount (`webdavfs_agent`) | Headless HTTP |
| :--- | :--- | :--- |
| `rclone copy Pictures/<folder>` (153.5 MiB, 134 files) | 19.20 s, 8.4 MB/s, 11 size-padding errors, retry OK | **11.79 s, 13.7 MB/s, rc=0, no errors** |
| `rclone copyto` 32 MiB -> phone `/Download` | - | 2.35 s, 14.3 MB/s, md5 OK download-back |

Mac peak: 107.3 MB RSS, 47.2% CPU (upload 119.0 MB). No Finder WebDAV mount: avoids 2 MiB padding corruption and Finder hangs.

Caveats:

- Mac -> phone `--size-only`; `PUT` `mtime` = upload time.
- Finder mount after headless: restart race; 500 ms settle + 1 retry mitigates; manual retry if unlucky.

### Share transfer (2026-12-08)

OnePlus 8T / Android 14, 5 GHz Wi-Fi link (RSSI `-56` dBm), Mac `AdbBle.app` / macOS 27.2.1 / Apple M4. Mac -> phone: `PUT /fs/raw` -> `/sdcard/Download`; phone -> Mac: `GET /share/<id>` -> `~/Downloads`. `/dev/urandom` payloads; integrity checked both ends.

End-to-end checks:

| Case | Build | Payload | Mac -> phone | Phone -> Mac | md5 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Small file (both) | `d78d64b0` | 8 KiB | 0.2 s | 0.4 s | `b50b45681243e890397a9302e441bdfd` both |
| Small file, final-size | `e3647a23` | 4 KiB | 0.3 s | <0.1 s | `dcdc807d0e919778a68c41e9bdfcd125` both |
| Large file (both) | `d78d64b0` | 256 MiB | 11.5 s | 18.5 s | `b37174820b7cb6e98fb4c62120dfc558` both |

256 MiB throughput:

| Operation | Payload | Time | Throughput |
| :--- | :--- | :--- | :--- |
| Mac -> phone (`PUT /fs/raw`) | 268,435,456 B | 11.5 s | **23.3 MB/s** |
| Phone -> Mac (`GET /share/<id>`) | 268,435,456 B | 18.5 s | **14.5 MB/s** |

App transfer times: 11.5 s Mac -> phone (268.4 MB), 18.5 s phone -> Mac (268.4 MB), excluding trigger and polling.

Phone `in.sj010.adbble` during 256 MiB download:

| Metric | Value |
| :--- | :--- |
| CPU | 7-13% one core, 18 samples |
| RES | 107 MB (constant; resident memory, not PSS) |
| Battery/temp. after | 71% / 27.9 °C |
| Wake locks | None |

Mac -> phone transfer was not sampled for phone CPU/RSS.

Compared with other transports on this link:

| Path | Mac -> phone | Phone -> Mac | Notes |
| :--- | :--- | :--- | :--- |
| Share | **23.3 MB/s** | **14.5 MB/s** | One request/file, no WebDAV |
| WebDAV mount | 10.5 MB/s | 10.2 MB/s | 128 MiB. Finder/`webdavfs`, `LOCK`/`PROPFIND` |
| Wireless ADB | 10.7 MB/s | 12.1 MB/s | `adb push`/`pull`, same link |

Share is ~2.2x mount Mac -> phone, ~1.4x phone -> Mac. Reads are slower on both HTTP paths, as with mount; cause not split (flash/socket/disk).

Caveats:

- One run per size/direction; no P50/P95/variance.
- Not timed: batches (<=32), provider cache, <=12 MB image exemption.
- Drag/Finder menus: uninstrumented; URL exercised.
- Staging: 256 MiB path-only in `/sdcard` (zero copy/cache); smaller provider copies staged once in app cache and deleted after download/replacement; not timed.
- Mac CPU figures include small RSS/CPU sampling overhead (~0.2 s CPU).
