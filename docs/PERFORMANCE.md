# Performance and resource profile

> **Deprecated:** superseded by [PERFORMANCE_V2.md](PERFORMANCE_V2.md). Kept for historical 0.1.1 measurements; numbers below can differ from the current profile.

`adb-ble` 0.1.1 (101), 2026-12-27. macOS: `AdbBle.app` (arm64, macOS 27.3, Apple M4). Android: `in.sj010.adbble` (OnePlus 8T, Android 14, 4,500 mAh).

> Update scope (2026-12-27): build sizes and idle Mac footprint were re-measured for 0.1.1 (101). A 30 s `xctrace` Time Profiler trace and a `/usr/bin/leaks` snapshot were added for the Mac app. Android was then re-measured on an attached OnePlus 8T over wireless ADB while connected to the Mac (Perfetto 30 s trace, `meminfo`, `batterystats`, `/proc/PID/stat`); away-mode battery and latency tables keep the earlier measurements and their dates.

## Build sizes

`make mac` (`scripts/mac-build.sh`: `swift build -c release` with Xcode 27.3, then bundle) and `make android-release` (`scripts/android-build.sh`), 2026-12-27:

| Target | Toolchain | Artifact | On disk |
| :--- | :--- | :--- | :--- |
| macOS (`AdbBle.app`) | `scripts/mac-build.sh` (`swift build -c release`) | 19.4 MB binary (`__TEXT` 6.4 MB) | 23 MB bundle |
| Android (`adb-ble.apk`) | `aapt2`, `d8 --release`, `zipalign`, `apksigner` | 226,362 B APK (221 KB) | 224 KB |

Mac bundle contents: `Contents/MacOS/AdbBle` 19.4 MB, `Assets.car` 1.98 MB, `AppIcon.icns` 777 KB, extensions in `Contents/PlugIns/` (Live Activities 547 KB, APK Quick Look preview 437 KB, APK Quick Look thumbnail 341 KB, Share 121 KB), `Helpers/adbble` CLI 424 KB, bundled `adb-ble.apk` 226 KB.

The 0.0.x build measured 3.9 MB binary / 6.6 MB bundle. 0.1.1 adds the mirror, Settings window, activity carousel / Live Activities, Folder Sync, and extension targets.

## Resource footprint

### macOS (`AdbBle.app` 0.1.1 (101), 2026-12-27, phone disconnected)

Fresh launch (`make install` relaunch), sampled 4-10 min later with no window open. Sources: `vmmap -summary`, `top -l`, `ps`, `lsof`.

| Metric | Value | Detail |
| :--- | :--- | :--- |
| Memory footprint | 63.0 MB | `vmmap` physical footprint with no window open; 73.2 MB later when a window was open; peak 110.4 MB. `ps` RSS 113-140 MB |
| Threads / ports | 8 threads | 434 Mach ports idle (9 threads / 452 ports with a window open) |
| CPU | 0.0-0.6% | `top` samples while idle; CPU time 4.5 s over the first 4 min (startup), +0.23 s over 60 s idle (~0.4% one core) |
| Sockets | None | `lsof` shows 0 TCP/UDP sockets while idle and disconnected |
| Idle wakeups | ~30-35/min | `top` IDLEW +9 to +12 per 20 s idle sample (552 at 4 min, 867 at 8 min, 1,978 at 16 min including window activity). Higher than ~2/min in the 2026-11-28 7h 55m run; cause not investigated |
| Timers | Only while needed | Pasteboard watcher (1.2 s, 0.4 s tolerance) while live sync, pasteboard notifications, or mirror clipboard pause is active. Folder Sync scheduler (60 s, 15 s tolerance) while rules exist. Storage idle watch (60 s) while serving |
| Process priority | Standard GUI accessory | No idle ADB daemon; BLE scanning only in Smart Link probes with reconnect backoff |

The Live Activities, Share, and APK Quick Look extensions in the bundle were not sampled in this update.

### macOS time profile (`xctrace` Time Profiler, 2026-12-27)

30 s attach to the installed `AdbBle` (0.1.1 (101)), phone disconnected. Trace file: `/tmp/AdbBle-tp.trace` (temporary).

* CPU usage (Time Profiler summary): avg 0.2%, min 0.0%, max 20.0%, std dev 1.7%.
* Sampled CPU: 69 ms over 30 s, across 3 sampled threads (main + 2). 8 threads existed (`ps -M`); the 5 idle threads got no samples.
* Hangs: none (`Hangs: No Data`).

| Hot spot (app code) | Weight | Share | Detail |
| :--- | :--- | :--- | :--- |
| `AppDelegate.main()` self | 49 ms | 71.0% | Main-thread event loop wait, not app work |
| `MediaRemoteSource.consume(_:)` | 6 ms | 8.7% | Main thread; reads the `mr-helper.py` media callback |
| `Task<>.init` from the `MirrorPanelController.installPocketMouseMonitor()` closure | 3 ms | 4.3% | Main thread; global mouse monitor task |
| `MediaRemoteSource.start()` worker closure | 2 ms | 2.9% | Second `AdbBle` worker thread; helper process I/O |
| `BleLink.checkMacPasteboard()` | 1 ms | 1.4% | 1.2 s pasteboard watcher tick |
| `closure #1 in BleLink.startKeepalive()` | 1 ms | 1.4% | Keepalive timer |

The total sampled weight is small (69 ms in 30 s), so the shares are indicative. A 20% single-sample spike occurred during the window; the trace does not isolate its cause.

### macOS leaks snapshot (`/usr/bin/leaks`, 2026-12-27)

After about 32 min runtime, idle and disconnected: 614 leaks, 48,896 bytes total. Biggest root cycle: 118 entries, 10.3 KB, an `_NSLocalEventObserver` -> `__NSMallocBlock__` (AdbBle NSEvent thunk) -> closure context cycle held through SwiftUI stored locations. The other leaks are small SwiftUI `StoredLocation` and closure-context objects. Not investigated or fixed. (`xctrace` Leaks template recorded no leak track for the run; `/usr/bin/leaks` produced this report.)

### Android 0.1.1 connected idle (OnePlus 8T, `PID 8829`, 2026-12-27, measured)

Wireless ADB (`<phone-lan-ip>:41593`), app 0.1.1 (101), BLE connected to Mac, screen on. Sources: Perfetto 30 s trace (64 MB), `dumpsys meminfo`, `dumpsys batterystats`, `/proc/PID/stat`.

| Metric | Value | Detail |
| :--- | :--- | :--- |
| CPU in Perfetto trace | **10.1 ms / 30 s** (0.034% one core) | Main 5.15 ms, `binder:8829_5` 4.24 ms, `binder:8829_3` 0.73 ms, `pool-2-thread-4` 0.30 ms |
| `/proc/PID/stat` delta | 10 ms over 31 s | 1 user + 1 kernel tick |
| `batterystats` UID CPU delta | 11 ms over 31 s | UID `u0a1915`, foreground service |
| Scheduler / wakeups | 30 sched events / 30 s; ~44-60 wakeups/min | Wakers: binder (system/app), BT Service Call, system_server/SystemUI broadcasts |
| Threads | **19** | 3 threads scheduled: main, 2 binder, 1 pool worker. Idle executor threads slept |
| RAM | **18.1 MB PSS** | 19.0 MB ~4 min earlier; Java heap 3.5 MB, native 2.8 MB, code 0.55 MB; private dirty 5.4 MB. RSS 101.7 MB includes shared pages |
| Wake locks | **0** | `dumpsys power` |
| Perfetto health | 0 data loss, 0 LMK kills | 29.98 s usable window |

Limits: phone stayed connected to Mac, so away mode was not re-measured; no before/after APK A/B (installed APK already has the two Android fixes); battery stats window was not reset. Details and queries: [PERFORMANCE_V2.md](PERFORMANCE_V2.md).

### Android (OnePlus 8T, `PID 5201`, 7h 48m; 2026-11-28 build, older baseline)

| Metric | Android away | Android connected |
| :--- | :--- | :--- |
| RAM | Headless, `Graphics: 0 KB` | 16.6 MB PSS (3.7 MB dirty, 4.7 MB swap, 0 KB graphics) |
| Threads | 16 threads (idle pools exit after 60s) | 19 threads (`ClipImageServer` x2, 1 worker) |
| CPU | Event-driven looper, binders | Event-driven looper, Shizuku binder, socket workers |
| Sockets | 0 TCP, 0 L2CAP | HTTP (`MiniHttpServer`, 2 workers), L2CAP CoC subscribed |
| Background monitors | `MediaStore`, telemetry, `MediaSession`, receivers off | Active Mac-connected/subscribed only |
| Process priority | `oom_score_adj = 200` (`connectedDevice` FGS) | `oom_score_adj = 200` (`connectedDevice` FGS) |
| Wakeups/alarms | 0 wakeup alarms | 53 ms partial `Icing` over 11h 14m (0 app wakelocks) |

## Battery drain

### Android (2026-11-28 build, 11h 14m mixed and away-from-laptop run; not re-run)

Via `adb shell dumpsys batterystats in.sj010.adbble` (`02:06`-`13:52`, `74% -> 37%`, 2h 45m screen-on, ~7h 39m away, `06:08`-`13:47`):

* Phone computed drain: 1,916 mAh (2,430 to 2,520 mAh actual)
* `in.sj010.adbble` (`u0a1883`) drain: **1.40 mAh** (~0.12 mAh/hr, **0.07%** of phone drain, **0.03%** of 4,500 mAh, ~0.07%/24h)

| Subsystem | Drain | Share | Activity |
| :--- | :--- | :--- | :--- |
| CPU | 1.06 mAh | 75.7% | 21.61s (12.74s user, 8.87s kernel; ~1.92s/hr; 14.1s screen-off, lowest) |
| System services | 0.302 mAh | 21.6% | Binder IPC, foreground notification |
| Wi-Fi | 0.031 mAh | 2.2% | 550 ms (397 ms Rx, 153 ms Tx), 2.59 MB Rx / 146 KB Tx (3,186 packets), 100.0% sleep |
| Wakelocks/alarms | 0.0001 mAh | <0.01% | 53 ms partial `Icing` (3x), 0 app wakelocks, 0 wakeup alarms |
| Bluetooth (BLE) | **0 mAh** | **0%** | 0 scans, 0 ms (passive `0xADB0` only) |

### macOS (pre-0.1.1 build, 2026-11-28, 7h 55m run; not re-run)

Via `top`, `vmmap -summary`, `PID 85899`:

| Metric | Value | Detail |
| :--- | :--- | :--- |
| Energy impact | 0.0 | BLE scans only in 10s Smart Link probes (`[1s, 2s, 5s, 10s, 30s, 60s]` backoff, 60s standby) |
| CPU time | 12.29s | ~1.55s/hr (~0.04%) over 7h 55m |
| Idle wakeups | 959 | ~2/min, pasteboard polling (1.2s, 0.4s tolerance) |
| Memory footprint | 45.6 MB | 82.4 MB peak, 12.6 MB malloc heap. Images file-backed |

## Latency benchmarks

Benchmarks below were measured on earlier builds (dates in each section) and were not re-run for 0.1.1. Mirror streaming, Folder Sync (rclone over headless WebDAV), Live Activities, and the Settings window are not benchmarked yet.

### BLE discovery and GATT text sync

30 roundtrips at 150 ms (Mac `CB03`->Shizuku->Mac `CB01`):

| Payload | Samples | Write | Read | Roundtrip avg | Roundtrip P95 | Success |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 32 Bytes | 10 | 55.6 ms | 60.3 ms | 115.8 ms | 119.6 ms | 100% |
| 128 Bytes | 10 | 55.1 ms | 60.7 ms | 115.9 ms | 119.2 ms | 100% |
| 500 Bytes | 10 | 54.1 ms | 87.2 ms | 141.4 ms | 146.6 ms | 100% |
| Overall | 30 | 54.9 ms | 69.4 ms | 124.4 ms | 146.6 ms | 100% (30/30) |

* Reconnect ~3s-9s cold/wake (passive `0xADB0`, `ADVERTISE_MODE_LOW_POWER`+`TX_POWER_MEDIUM`); ~4s Mac wake (`13:47:23`-`13:47:27`, `-86` to `-77 dBm`). Burst (`ADVERTISE_MODE_BALANCED`+`TX_POWER_HIGH`, 5s) post-install/update/setup, Bluetooth-on (~2s). Quick Settings tile never bursts (display-only).
* MTU 517 bytes (512 payload). `ClipboardHistory.clampUtf8` cap 16 KiB (16384 UTF-8 bytes), multi-byte unsplit. >512: CB01 1-byte `0x00` marker; fetch `/clip/latest` L2CAP.
* `BleClipboardServer`: buffers multi-chunk prepared writes per device until `onExecuteWrite`.

### LAN HTTP image transfer (`ClipImageServer` over Wi-Fi)

5 sequential transfers/test:

| Operation | Payload | TTFB range | Median | Range (`#1`-`#5`) | Detail |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `POST /clip/image` (Mac->Phone) | 504,928 B (~500 KB PNG) | 69.6 to 374.6 ms | 94.8 ms | 69.6 to 374.6 ms | 2 to 5: 69.6 to 101.2 ms. SHA-256 streaming, disk write, notification |
| `GET /clip/image` (Phone->Mac) | 504,928 B (~500 KB PNG) | 15.2 to 17.7 ms | 126.0 ms | 86.6 to 356.8 ms | 16 KB chunked TCP |
| `POST /clip/image` (Mac->Phone) | 2,018,698 B (~2.0 MB PNG) | 1.16 to 1.20 s | 1,198.5 ms | 1.16 to 1.20 s | ~1.7 MB/s incl. flash/thumbnail |
| `GET /clip/image` (Phone->Mac) | 2,018,698 B (~2.0 MB PNG) | 15.4 to 26.5 ms | 334.5 ms | 241.5 to 343.2 ms | ~6.5 MB/s. Fallback `adb forward tcp` if LAN unreachable |

### Loopback WebDAV storage mount (`WebDavServer` over Wi-Fi)

`/sdcard` mount (ADR-007), 2026-12-07, OnePlus 8T, 5 GHz Wi-Fi/RSSI `-56`: 128 MiB `/dev/urandom`, `dd bs=1m count=128` to `/Volumes/127.0.0.1/Download/adbble_speed.bin`, cold read post-remount.

| Operation | Payload | Time | Throughput | Detail |
| :--- | :--- | :--- | :--- | :--- |
| Write (`dd` -> `PUT`) | 128 MiB | 12.73 s | **10.5 MB/s** | Temp file, `PUT /fs/raw`. `md5` identical on `/sdcard` |
| Read (cold, `GET`/`Range`) | 128 MiB | 13.10 s | **10.2 MB/s** | Post-remount, no cache hit. `134217728 bytes` |
| Seek (`skip=64 count=1`) | 1 MiB | 8 ms | - | `Range` (warm) |

ADR-007 baseline, same Wi-Fi: `adb push` 10.7 MB/s, `adb pull` 12.1 MB/s. Mount ~2% both ways.

128 MiB write: Mac `AdbBle.app` peak **37.6%** CPU, **281 MB** RSS (temp-file retention, fixed: `write(2)` not `FileHandle.write(contentsOf:)`; [ARCHITECTURE.md](ARCHITECTURE.md#storage-mount-traps)). Harness (same server/upload): 128 MiB PUT ~0 MB over idle, cold read **72.8%** CPU/**118 MB**. Phone `in.sj010.adbble`: **19-22%** one core, 64 MiB write, `0.0%` within a second after, no app wake lock (`DOZE_WAKE_LOCK 'dream:doze'` system), battery `77%`, `27.1 °C` unchanged. Server stopped on unmount, port closed.

`StorageTests` (4): DAV XML/Range/404, in-test `NWListener` stub. Real app/phone data.

### SMB mount spike — NO-GO (2026-12-11)

SMB vs WebDAV. No product code. SimbaDroid/JFileServer SMB1 (TCP 4450, non-root cannot bind 445) on OnePlus 8T via `mount_smbfs`. 128 MiB, same Wi-Fi:

| Operation | SMB1 | WebDAV (above) |
| :--- | :--- | :--- |
| Write | 9.8 MB/s (13.6 s) | 10.5 MB/s |
| Read (cold) | 6.1 MB/s (22.0 s) | 10.2 MB/s |
| md5, mkdir/rename/delete | identical / OK | identical / OK |

No-go: (1) Not faster: Android SMB1 only. SMB2/3 Java (cryptomator/jsmb) needs JDK 25 virtual threads + Panama `MemorySegment`; absent ART. (2) SMB1: guest auth, no signing/encryption. (3) Direct SMB loses loopback wake (CB04 `0x08`, 5-min idle stop), Wi-Fi pill. WebDAV stays, no toggle.

### SMB3 mount spike via Go — faster, not integrated (2026-12-11)

Same phone/Wi-Fi, 128 MiB: `tobychui/smbsrv` (Go/MIT/no cgo), `GOOS=android GOARCH=arm64 CGO_ENABLED=0 -buildmode=pie` (7.7 MB) to `/data/local/tmp`, shell `:4450`, `/sdcard` (`-apple`). macOS `mount_smbfs` (SMB3/NTLMv2). No product code; binary/config deleted.

| Operation | Go SMB3 | WebDAV (above) | SMB1 (above) |
| :--- | :--- | :--- | :--- |
| Write | **13.1 MB/s** (10.2 s) | 10.5 MB/s | 9.8 MB/s |
| Read (cold, after remount) | **12.9 MB/s** (10.4 s) | 10.2 MB/s | 6.1 MB/s |
| md5, mkdir/rename/delete | identical / OK | identical / OK | identical / OK |

~25% faster both ways, not transformative (direct `PUT`/`GET`: 23.3/14.5 MB/s). Not integrated: Go toolchain (APK build), supervised child vs `FsServer` lifecycle, config/token provisioning (6-star single-author), lost loopback wake-on-request/pill. Pending user decision. WebDAV unchanged.

### Headless WebDAV for rclone (2026-12-11)

`adbble mount --headless`: `WebDavServer`/`PhoneFs` wake, no NetFS mount. URL `http://127.0.0.1:<port>/<share>/` via `control.sock`. rclone `:webdav:`, `vendor=other`, auth ignored. Stop `unmount --yes` only if `alreadyServing:false`. 30-min TTL. Chunks refresh activity; long files safe. OnePlus 8T/Wi-Fi:

| Operation | Finder mount (`webdavfs_agent`) | Headless HTTP |
| :--- | :--- | :--- |
| `rclone copy Pictures/<folder>` (153.5 MiB, 134 files) | 19.20 s, 8.4 MB/s, 11 size-padding errors, retry OK | **11.79 s, 13.7 MB/s, rc=0, no errors** |
| `rclone copyto` 32 MiB -> phone `/Download` | - | 2.35 s, 14.3 MB/s, md5 OK download-back |

Bytes identical: 160,938,831 B. Mac peak: 107.3 MB RSS, 47.2% CPU (upload 119.0 MB). No `webdavfs_agent`: no 2 MiB padding corruption/Finder-hang.

Caveats:

- Mac->phone `--size-only`. `PUT` `mtime`=upload time.
- Finder mount post-headless: restart race. 500ms settle + 1 retry mitigates. Manual retry if unlucky.

### Share transfer (`FsServer` + `PhoneFs`, ADR-008)

2026-12-08, `0.0.56 (56)`, OnePlus 8T/Android 14, same 5 GHz Wi-Fi/ADR-007 (RSSI `-56` dBm), Mac `AdbBle.app`/macOS 27.2.1/Apple M4. Mac->phone: `PUT /fs/raw`->`/sdcard/Download`. Phone->Mac: `GET /share/<id>`->`~/Downloads`. No WebDAV/`LOCK`/`PROPFIND`/port. Manifest: CB04 `0x0A`, `GET /share`.

`/dev/urandom` payloads, `md5` both ends.

#### End-to-end checks

| Case | Build | Payload | Mac->phone | Phone->Mac | md5 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Small file (both) | `d78d64b0` | 8 KiB | 0.2 s | 0.4 s | `b50b45681243e890397a9302e441bdfd` both |
| Small file, final-size | `e3647a23` | 4 KiB | 0.3 s | <0.1 s | `dcdc807d0e919778a68c41e9bdfcd125` both |
| Large file (both) | `d78d64b0` | 256 MiB | 11.5 s | 18.5 s | `b37174820b7cb6e98fb4c62120dfc558` both |

Manifest chain checked: staged share, CB04 `0x0A`->Mac (`phone shares · 1 waiting`), `/share/<id>` download, `DELETE` clears slot (`/sdcard/Download`: source only; no `Waiting for Mac`). Trigger: `adbble://download-shares` (not button). Both call `downloadAllShares`. 256 MiB file: Mac push, shared back, same bytes.

#### 256 MiB throughput

| Operation | Payload | Time | Throughput |
| :--- | :--- | :--- | :--- |
| Mac->phone (`PUT /fs/raw`) | 268,435,456 B | 11.5 s | **23.3 MB/s** |
| Phone->Mac (`GET /share/<id>`) | 268,435,456 B | 18.5 s | **14.5 MB/s** |

Log times (`share → phone · 268.4 MB in 11.5s`, `saved adbble_256m.bin · 268.4 MB in 18.5s`), excl. harness `open`/polling. Harness 21.2 s (`open adbble://download-shares`->file): 2.7 s trigger/startup, 0.5 s polling, 18.5 s.

#### Mac resources during the 256 MiB transfers

`ps -o rss=,%cpu= -p <pid>` every 0.2 s pre/log-line. Peak=max.

| State | Samples | RSS avg/peak | CPU avg/peak |
| :--- | :--- | :--- | :--- |
| Idle, BLE connected (post-test) | 10 | 68.9 / 68.9 MB | 0.00 / 0% |
| Mac->phone 256 MiB | 65 | - / **124.7 MB** | - / **11%** |
| Phone->Mac 256 MiB | 98 | - / **120.0 MB** | - / **18%** |

`ps` RSS (shared pages) incomparable to `vmmap` (45.6 MB/82.4 MB peak, other session). Idle: later, not pre-test. Peaks +51-56 MB over 68.9 MB, flat vs size (`URLSession`/`write(2)` streaming, no buffer).

Phone `in.sj010.adbble`, download: `adb shell top -b -n 18 -d 1 -p <pid>`:

| Metric | Value |
| :--- | :--- |
| CPU | 7-13% one core, 18 samples |
| RES | 107 MB (constant; `top` RES, not PSS) |
| Battery/temp. after | 71% / 27.9 °C |
| Wake locks | None. `FsServer` executor |

Mac->phone unsampled (no phone CPU/RSS).

#### Compared with the other transports on this link

| Path | Mac->phone | Phone->Mac | Notes |
| :--- | :--- | :--- | :--- |
| Share, ADR-008 | **23.3 MB/s** | **14.5 MB/s** | One request/file, no WebDAV |
| WebDAV mount, ADR-007 | 10.5 MB/s | 10.2 MB/s | 128 MiB. Finder/`webdavfs`, `LOCK`/`PROPFIND` |
| Wireless ADB, ADR-007 baseline | 10.7 MB/s | 12.1 MB/s | `adb push`/`pull`, same link, measured then, not re-run |

Share: ~2.2x mount Mac->phone, ~1.4x phone->Mac. Reads slower both HTTP paths, as mount. Cause not split (flash/socket/disk).

#### Method

* Mac: `ps -o rss=,%cpu= -p <pid>` every 0.2 s, pre-trigger/post-log. Peak=max, mean=average.
* Phone: `adb shell top -b -n 18 -d 1 -p <pid>` concurrent. `%CPU`=one-core share.
* Rate=payload/app elapsed, not harness time.
* Integrity: `md5` source/phone/Mac+`268435456` bytes (`adb shell md5sum`).
* Staging: 256 MiB in `/sdcard`: `ShareStore` path-only (zero copy/cache). Smaller provider copies staged once (app cache), deleted download/replacement. Not timed.
* Builds (release): `scripts/android-build.sh`, `scripts/mac-build.sh`. Mac self-sampling puts 0.2 s `ps` in CPU (small; idle/transfer).

#### Not measured

* One run/size/direction. No P50/P95/variance.
* Not timed: batches (<=32), provider cache, <=12 MB image exemption.
* `c1603e43`: ShareRoutes idle-window guard only (accounting, not loop). Build/connect verified. 4 KiB on `e3647a23`.
* Drag/Finder menus: uninstrumented. URL exercised.

## Architecture safeguards

1. Passive `0xADB0` beacon (`BleAdbServer`): zeroed 6-byte (`0.0.0.0:0`), `ADVERTISE_MODE_LOW_POWER`+`TX_POWER_MEDIUM`, disconnected only. 0 scans. Stops GATT connect.
2. Connection-gated (`AdbPortService`, `ClipboardMonitor`, `DeviceTelemetryMonitor`, `NotificationForwarder`): `ClipImageServer` 2 workers, `L2capAssetServer`, `MediaStore`, clipboard staging, battery/ringer receivers, `MediaSessionManager`, unforced Shizuku/Wi-Fi probes. Off if disconnected.
3. Idle-timeout executors (`AdbPortService`, `ClipboardMonitor`, `NotificationForwarder`, `MiniHttpServer`, `L2capAssetServer`): `ThreadPoolExecutor`, 60s `allowCoreThreadTimeOut(true)`. Android: 16 threads away.
4. Lazy encoding (`NotifAssets`, `AssetStore`): bounded LRU keys (`32`/`32`/`16`) at post for pictures/photos/art. Demand: JPEG quality 80 (`<=480 px` notif, `<=160 px` album), WebP quality 80 (`<=128 px` contacts), `/app/*`. Bitmaps recycle `finally`. `AssetStore`: no RAM cache. `NotificationForwarder`: 20 cap.
5. Streaming 16 KB pipeline (`ClipboardMonitor`, `ClipImageServer`): to 12 MB stream-to-disk, incremental SHA-256, `clip_images` capped 6, `inJustDecodeBounds`+`RGB_565` (`<=512 px`). Mac `~/Library/Caches`: downscaled thumbs.
6. Screen-gated clipboard (ADR-002): `Copy Only When Screen On`, screen off: `BleHandshake`->`AppModel`, not `CB03`. Images held pre-request/upload. Newest only (one slot, 12 MB). Sent `scr=false -> true`. No BLE/HTTP/L2CAP while unpasteable.
7. Mirror (ADR-012 to ADR-016): Mac-only scrcpy. Locating scrcpy and touching ADB happen only when the user opens the mirror wedge or window; always-on pocket launch attaches no ADB/scrcpy. The in-window engine runs the scrcpy server and decodes H.264 with VideoToolbox. UHID keyboard attaches on the first Mac keystroke and detaches on blur and pocket. Mic capture opens only while an Android app records (`0x01`/`0x00` demand). Mirror was not profiled in this update.
8. Folder Sync: one queue. Scheduler timer (60 s, 15 s tolerance) exists only while rules exist; the on-connect trigger waits 4 s after GATT connect. Runs rclone copy/pull/bisync over the existing headless WebDAV server. That server idle-stops after `headlessIdleMinutes` (5/10/15/30/60, default 30). No phone wake lock.
9. Live Activities (ADR-018): ActivityKit extension `AdbBleLiveActivities.appex` on macOS 27.3+, active only when `useLiveActivitiesForPills` is on and an activity exists. Other activity carousel widgets render in the app.
10. Settings window: only the selected pane is built; closing the window releases the view tree. Clipboard history uses SQLite with time retention 24-168 h (default 72 h), not count-based.
