# Performance and resource profile

Benchmarks and resource measurements for `adb-ble` on macOS (`AdbBle.app`) and Android (`in.sj010.adbble`, OnePlus 8T, Android 14, 4,500 mAh battery).

## Build sizes

| Target | Toolchain | Artifact size | On disk |
| :--- | :--- | :--- | :--- |
| macOS (`AdbBle.app`) | `swift build -c release`, ad-hoc signed | 3.9 MB binary | 6.6 MB bundle |
| Android (`adb-ble.apk`) | `aapt2`, `d8 --release`, `zipalign`, `apksigner` | 137 KB APK | 140 KB |

## Resource footprint

Measured on macOS (`PID 85899`, 7h 55m uptime) and OnePlus 8T (`PID 5201`, 7h 48m uptime):

| Metric | macOS (`AdbBle.app`) | Android away from laptop | Android connected |
| :--- | :--- | :--- | :--- |
| RAM | 45.6 MB physical (82.4 MB peak, 12.6 MB malloc heap) | Headless process, `Graphics: 0 KB` | 16.6 MB Total PSS (3.7 MB private dirty, 4.7 MB swap PSS, 0 KB graphics) |
| Threads | 6 threads, 264 Mach ports | 16 threads (idle pools exit after 60s) | 19 threads (`ClipImageServer` x2 + 1 worker) |
| CPU | 0.0% idle, 12.29s over 7h 55m (~1.55s/hr) | Event-driven looper and binders | Event-driven looper, Shizuku binder, and socket workers |
| Listening sockets | None | 0 TCP sockets, 0 L2CAP sockets | HTTP (`MiniHttpServer`, 2 workers) + L2CAP CoC when subscribed |
| Background monitors | Pasteboard timer (1.2s interval, 0.4s tolerance) | `MediaStore`, telemetry, `MediaSession`, and system receivers off | Active only while Mac connected and subscribed |
| Process priority | Standard GUI accessory | `oom_score_adj = 200` (`connectedDevice` FGS) | `oom_score_adj = 200` (`connectedDevice` FGS) |
| Wakeups and alarms | 959 idle wakeups over 7h 55m, 0.0 power impact | 0 wakeup alarms | 53 ms total partial `Icing` across 11h 14m (0 app wakelocks) |

## Battery drain

### Android (11h 14m mixed and away-from-laptop run)

Measured via `adb shell dumpsys batterystats in.sj010.adbble` (`02:06` to `13:52`, battery `74% -> 37%`, 2h 45m screen-on, ~7h 39m away from laptop between `06:08` and `13:47`):

* Phone computed drain: 1,916 mAh (2,430 to 2,520 mAh actual)
* `in.sj010.adbble` (`u0a1883`) drain: **1.40 mAh** (~0.12 mAh/hr, **0.07%** of phone drain, **0.03%** of 4,500 mAh capacity, ~0.07% per 24h)

| Subsystem | Drain | Share | Activity |
| :--- | :--- | :--- | :--- |
| CPU | 1.06 mAh | 75.7% | 21.61s total (12.74s user, 8.87s kernel; ~1.92s/hr; 14.1s screen-off at lowest clusters) |
| System services | 0.302 mAh | 21.6% | Binder IPC and ongoing foreground notification |
| Wi-Fi | 0.031 mAh | 2.2% | 550 ms active (397 ms Rx, 153 ms Tx) for 2.59 MB Rx / 146 KB Tx (3,186 packets), 100.0% Wi-Fi sleep |
| Wakelocks and alarms | 0.0001 mAh | <0.01% | 53 ms partial `Icing` (3x), 0 app wakelocks, 0 wakeup alarms |
| Bluetooth (BLE) | **0 mAh** | **0%** | 0 BLE scans, 0 ms scan time (passive `0xADB0` controller advertising only) |

### macOS (`AdbBle.app`, 7h 55m run)

Measured via `top` and `vmmap -summary` on `PID 85899`:

| Metric | Value | Detail |
| :--- | :--- | :--- |
| Energy impact | 0.0 | BLE central scans only during 10s Smart Link probes (`[1s, 2s, 5s, 10s, 30s, 60s]` backoff, then a 60s standby probe) |
| CPU time | 12.29s | ~1.55s/hr (~0.04% average) across 7h 55m |
| Idle wakeups | 959 | ~2/min across pasteboard polling (1.2s timer, 0.4s tolerance) |
| Memory footprint | 45.6 MB | 82.4 MB peak, 12.6 MB allocated malloc heap; image transfers stay file-backed on disk |

## Latency benchmarks

### BLE discovery and GATT text sync

30 roundtrip operations at 150 ms pacing (Mac write `CB03` -> Phone Shizuku hook -> Mac read `CB01`):

| Payload size | Samples | Write latency | Read latency | Roundtrip avg | Roundtrip P95 | Success |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 32 Bytes | 10 | 55.6 ms | 60.3 ms | 115.8 ms | 119.6 ms | 100% |
| 128 Bytes | 10 | 55.1 ms | 60.7 ms | 115.9 ms | 119.2 ms | 100% |
| 500 Bytes | 10 | 54.1 ms | 87.2 ms | 141.4 ms | 146.6 ms | 100% |
| Overall | 30 | 54.9 ms | 69.4 ms | 124.4 ms | 146.6 ms | 100% (30/30) |

* Reconnect latency: ~3s to 9s cold and wake discovery on passive `0xADB0` (`ADVERTISE_MODE_LOW_POWER` + `TX_POWER_MEDIUM`), measured at ~4s on Mac wake (`13:47:23` to `13:47:27`, `-86` to `-77 dBm`). The service bursts (`ADVERTISE_MODE_BALANCED` + `TX_POWER_HIGH`, 5s) after install/update/setup and on Bluetooth-on (measured ~2s reconnect after Bluetooth toggle-on); the Quick Settings tile is display-only and never bursts.
* GATT MTU: 517 bytes negotiated (512 byte payload). `ClipboardHistory.clampUtf8` caps each item at 16 KiB (16384 UTF-8 bytes) without splitting multi-byte characters. A clip above 512 bytes answers a CB01 read with the 1-byte `0x00` overflow marker, and the Mac fetches `/clip/latest` over L2CAP.
* Prepared writes: `BleClipboardServer` buffers multi-chunk GATT prepared writes per device until `onExecuteWrite`.

### LAN HTTP image transfer (`ClipImageServer` over Wi-Fi)

Measured over LAN HTTP (5 sequential transfers per test):

| Operation | Payload | TTFB range | Median total | Range (`#1` to `#5`) | Detail |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `POST /clip/image` (Mac -> Phone) | 504,928 B (~500 KB PNG) | 69.6 to 374.6 ms | 94.8 ms | 69.6 to 374.6 ms | Runs 2 to 5: 69.6 to 101.2 ms; streaming SHA-256, disk write, and notification. |
| `GET /clip/image` (Phone -> Mac) | 504,928 B (~500 KB PNG) | 15.2 to 17.7 ms | 126.0 ms | 86.6 to 356.8 ms | Chunked 16 KB raw TCP socket stream. |
| `POST /clip/image` (Mac -> Phone) | 2,018,698 B (~2.0 MB PNG) | 1.16 to 1.20 s | 1,198.5 ms | 1.16 to 1.20 s | ~1.7 MB/s end to end including flash write and thumbnail decode. |
| `GET /clip/image` (Phone -> Mac) | 2,018,698 B (~2.0 MB PNG) | 15.4 to 26.5 ms | 334.5 ms | 241.5 to 343.2 ms | ~6.5 MB/s over Wi-Fi LAN; falls back to `adb forward tcp` if LAN unreachable. |

### Loopback WebDAV storage mount (`WebDavServer` over Wi-Fi)

`/sdcard` mounted into Finder (ADR-007), measured 2026-12-07 on the same OnePlus 8T over 5 GHz Wi-Fi (RSSI `-56`). Payload: 128 MiB `/dev/urandom` written with `dd bs=1m count=128` to `/Volumes/127.0.0.1/Download/adbble_speed.bin`, read back cold after an unmount/remount.

| Operation | Payload | Time | Throughput | Detail |
| :--- | :--- | :--- | :--- | :--- |
| Write (`dd` -> `PUT`) | 128 MiB | 12.73 s | **10.5 MB/s** | Mac streams the body to a temp file, then one `PUT /fs/raw`; `md5` identical on `/sdcard` |
| Read (cold, `GET` with `Range`) | 128 MiB | 13.10 s | **10.2 MB/s** | After remount, so no page-cache hit; `134217728 bytes` transferred |
| Seek (`skip=64 count=1`) | 1 MiB | 8 ms | — | One `Range` request (file already warm) |

ADR-007 baseline on the same Wi-Fi via wireless ADB: `adb push` 10.7 MB/s, `adb pull` 12.1 MB/s, so the mount is within ~2% of ADB for both directions.

Cost of a 128 MiB write: Mac `AdbBle.app` peak **37.6%** CPU. The **281 MB** RSS seen then was the temp-file slice retention since fixed (`write(2)` instead of `FileHandle.write(contentsOf:)`, see [ARCHITECTURE.md](ARCHITECTURE.md#storage-mount-traps)); in an isolated harness running the same server and upload path, a 128 MiB PUT now adds ~0 MB over the idle footprint, and the cold read peaked at **72.8%** CPU / **118 MB**. Phone `in.sj010.adbble`: **19-22%** of one core while receiving a 64 MiB write, `0.0%` within a second of finishing, no app wake lock (`DOZE_WAKE_LOCK 'dream:doze'` belongs to the system), battery `77%` and `27.1 °C` unchanged across the session. The phone file server stopped on unmount and its port closed.

`StorageTests` (4 tests) cover the DAV XML, Range and 404 paths against an in-test `NWListener` stub; the numbers above come from the real Mac app and phone.

### SMB mount spike — NO-GO (2026-12-11)

Tested whether replacing the WebDAV mount with SMB (the usual "native" choice) would beat it. No product code changed; an external SMB1 server (SimbaDroid/JFileServer, TCP 4450 — non-root Android cannot bind 445) ran on the same OnePlus 8T and macOS mounted it with `mount_smbfs`. 128 MiB payload, same Wi-Fi:

| Operation | SMB1 | WebDAV (above) |
| :--- | :--- | :--- |
| Write | 9.8 MB/s (13.6 s) | 10.5 MB/s |
| Read (cold) | 6.1 MB/s (22.0 s) | 10.2 MB/s |
| md5, mkdir/rename/delete | identical / OK | identical / OK |

No-go reasons, in order: (1) not faster — the only Android-runnable SMB server is SMB1; the SMB2/3 Java server (cryptomator/jsmb) needs JDK 25 virtual threads + Panama `MemorySegment`, absent from ART. (2) SMB1 means no signing/encryption and guest auth. (3) A direct SMB mount also loses the loopback proxy's on-demand wake (CB04 `0x08` retarget after the phone's 5-min idle stop) and the Wi-Fi throughput pill. Result: WebDAV mount stays; SMB toggle not built.

### SMB3 mount spike via Go — faster, not integrated (2026-12-11)

Same phone/Wi-Fi, 128 MiB: `tobychui/smbsrv` (pure Go, MIT, no cgo) cross-compiled `GOOS=android GOARCH=arm64 CGO_ENABLED=0 -buildmode=pie` (7.7 MB), pushed to `/data/local/tmp`, run as shell on `:4450` serving `/sdcard` with `-apple`; macOS `mount_smbfs` (SMB3, NTLMv2). No product code changed; spike binary/config deleted from the phone after.

| Operation | Go SMB3 | WebDAV (above) | SMB1 (above) |
| :--- | :--- | :--- | :--- |
| Write | **13.1 MB/s** (10.2 s) | 10.5 MB/s | 9.8 MB/s |
| Read (cold, after remount) | **12.9 MB/s** (10.4 s) | 10.2 MB/s | 6.1 MB/s |
| md5, mkdir/rename/delete | identical / OK | identical / OK | identical / OK |

~25% faster than WebDAV both ways — real but not transformative (direct HTTP `PUT`/`GET` path measured 23.3/14.5 MB/s above). Still not integrated: shipping it means a Go toolchain step in the APK build, a supervised child process replacing `FsServer` lifecycle, inventing config/token provisioning for a 6-star single-author library, and losing the loopback proxy's wake-on-request + throughput pill. Decision pending user call; WebDAV mount unchanged.

### Headless WebDAV for rclone (2026-12-11)

Path: `adbble mount --headless` → same `WebDavServer` + `PhoneFs` wake, no NetFS Finder mount. Returns loopback URL (`http://127.0.0.1:<port>/<share>/`) over `control.sock`. rclone `:webdav:`, `vendor=other`, no auth (server ignores). Stop: `unmount --yes`, only if `alreadyServing:false`. 30-min idle TTL same as mount; mid-transfer chunks refresh activity, long single file safe. Same OnePlus 8T/Wi-Fi as above:

| Operation | Finder mount (`webdavfs_agent`) | Headless HTTP |
| :--- | :--- | :--- |
| `rclone copy Pictures/Nicole` (153.5 MiB, 134 files) | 19.20 s, 8.4 MB/s, 11 size-padding errors, retry OK | **11.79 s, 13.7 MB/s, rc=0, no errors** |
| `rclone copyto` 32 MiB -> phone `/Download` | — | 2.35 s, 14.3 MB/s, md5 OK on download-back |

Bytes identical both ways: 160,938,831 B. Mac app peak: 107.3 MB RSS, 47.2% CPU (upload: 119.0 MB). No `webdavfs_agent` → no 2 MiB padding corruption, no Finder-hang surface.

Caveats, still:

- Mac->phone: `--size-only` required. Phone `PUT` sets `mtime` = upload time.
- Finder mount right after headless stop: phone server restart race. Mitigated: 500ms settle + 1 retry in control path. Manual retry if still unlucky.

### Share transfer (`FsServer` + `PhoneFs`, ADR-008)

Measured 2026-12-08 with both apps at `0.0.56 (56)`: OnePlus 8T (Android 14) on the same 5 GHz Wi-Fi link as ADR-007 (RSSI `-56` dBm), Mac `AdbBle.app` on macOS 27.2.1 / Apple M4. This is the app-to-app path: Mac -> phone is one `PUT /fs/raw` into `/sdcard/Download`, phone -> Mac is one `GET /share/<id>` written straight into `~/Downloads`. No WebDAV verbs, no `LOCK`/`PROPFIND`, no second port; the share manifest itself is the CB04 `0x0A` notification plus one `GET /share`.

Payloads were `/dev/urandom`, hashed with `md5` on both ends after the transfer.

#### End-to-end checks

| Case | Build | Payload | Mac -> phone | Phone -> Mac | md5 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Small file, both directions | `d78d64b0` | 8 KiB | 0.2 s | 0.4 s | `b50b45681243e890397a9302e441bdfd` both |
| Small file, final-size payload | `e3647a23` | 4 KiB | 0.3 s | <0.1 s | `dcdc807d0e919778a68c41e9bdfcd125` both |
| Large file, both directions | `d78d64b0` | 256 MiB | 11.5 s | 18.5 s | `b37174820b7cb6e98fb4c62120dfc558` both |

Each small-file run exercised the manifest chain too: the phone staged the share, CB04 `0x0A` reached the Mac (`phone shares · 1 waiting`), the download ran over `/share/<id>` and `DELETE` cleared the slot (`/sdcard/Download` then held only the source file, and no `Waiting for Mac` notification remained). The download was triggered with the `adbble://download-shares` verb rather than the card's button; both call the same `downloadAllShares`. The 256 MiB phone file was produced by the Mac -> phone push, then shared back to the Mac, so both directions ran on the same bytes.

#### 256 MiB throughput

| Operation | Payload | Time | Throughput |
| :--- | :--- | :--- | :--- |
| Mac -> phone (`PUT /fs/raw`) | 268,435,456 B | 11.5 s | **23.3 MB/s** |
| Phone -> Mac (`GET /share/<id>`) | 268,435,456 B | 18.5 s | **14.5 MB/s** |

Times are the app's own log lines (`share → phone · 268.4 MB in 11.5s`, `saved adbble_256m.bin · 268.4 MB in 18.5s`), so they exclude the harness `open` call and polling. The download's harness wall time was 21.2 s from `open adbble://download-shares` to the saved file, i.e. 2.7 s of trigger, startup and 0.5 s polling around the 18.5 s transfer.

#### Mac resources during the 256 MiB transfers

Sampled with `ps -o rss=,%cpu= -p <pid>` every 0.2 s from before the trigger until the log line; peak is the maximum sample.

| State | Samples | RSS avg / peak | CPU avg / peak |
| :--- | :--- | :--- | :--- |
| Idle, BLE connected (post-test) | 10 | 68.9 / 68.9 MB | 0.00 / 0% |
| Mac -> phone 256 MiB | 65 | — / **124.7 MB** | — / **11%** |
| Phone -> Mac 256 MiB | 98 | — / **120.0 MB** | — / **18%** |

RSS here is `ps` resident size, which includes shared framework pages, so it is not comparable to the `vmmap` footprint numbers earlier in this file (45.6 MB physical / 82.4 MB peak on a different session). The connected-idle sample was taken in a later session after the tests, not immediately before them; against that 68.9 MB the peaks are 51-56 MB higher. They stayed at that level rather than growing with file size, consistent with streaming bodies through `URLSession`/`write(2)` and keeping no whole-file buffer.

Phone `in.sj010.adbble` during the phone -> Mac download, `adb shell top -b -n 18 -d 1 -p <pid>`:

| Metric | Value |
| :--- | :--- |
| CPU | 7-13% of one core across the 18 one-second samples |
| RES | 107 MB (constant; `top` RES, not PSS) |
| Battery / temperature after | 71% / 27.9 °C |
| Wake locks | None added; the transfer runs on `FsServer`'s existing executor |

The phone was not sampled during the Mac -> phone push, so no phone CPU/RSS figure exists for that direction.

#### Compared with the other transports on this link

| Path | Mac -> phone | Phone -> Mac | Notes |
| :--- | :--- | :--- | :--- |
| Share, ADR-008 | **23.3 MB/s** | **14.5 MB/s** | One HTTP request per file; no WebDAV layer |
| WebDAV mount, ADR-007 | 10.5 MB/s | 10.2 MB/s | 128 MiB payload; Finder/`webdavfs` plus `LOCK`/`PROPFIND` |
| Wireless ADB, ADR-007 baseline | 10.7 MB/s | 12.1 MB/s | `adb push` / `adb pull`, same link, measured then not re-run |

The share path is ~2.2x the mount for Mac -> phone and ~1.4x for phone -> Mac. Reads are the slower direction on both HTTP paths, which matches the mount's result; the difference was not broken down further (flash read, socket write, Mac disk write).

#### Method

* Mac: `ps -o rss=,%cpu= -p <pid>` sampled every 0.2 s for the whole transfer, started before the URL trigger and stopped after the completion log line. Peak = max sample, average = mean of the samples.
* Phone: `adb shell top -b -n 18 -d 1 -p <pid>` running concurrently with the download; `%CPU` is share of one core.
* Rate = payload bytes / the app's elapsed time, not harness wall time.
* Integrity: `md5` on the source, on the phone file (`adb shell md5sum`) and on the Mac file, plus `268435456` byte size checks.
* Staging: the 256 MiB phone share came from a file already inside `/sdcard`, so `ShareStore` kept only a path (zero copy) and no cache copy was made. Smaller content-provider copies are staged once into app cache and deleted on download or replacement; that path was not timed.
* Both apps were the release builds from `scripts/android-build.sh` / `scripts/mac-build.sh`; the Mac was sampling itself, so the 0.2 s `ps` loop is included in its own CPU figure (small, but present in both idle and transfer numbers).

#### Not measured

* One run per size and direction, so there are no P50/P95 numbers or variance bars.
* Multi-item batches (up to 32), the cache-staged provider path, and the single-image <=12 MB clipboard exemption were not timed.
* The final installed build `c1603e43` adds only the share-transfer idle-window guard in `ShareRoutes` (accounting, not the transfer loop); it was build- and connect-verified, and the 4 KiB roundtrip was run on the preceding `e3647a23`.
* Dragging onto the menu bar and the Finder Share menu were not instrumented; their hand-off URL was exercised directly.

## Architecture safeguards

1. Passive `0xADB0` beacon (`BleAdbServer`): phone advertises a zeroed 6-byte payload (`0.0.0.0:0`) at `ADVERTISE_MODE_LOW_POWER` + `TX_POWER_MEDIUM` only while disconnected, runs 0 BLE scans, and stops advertising on GATT connect.
2. Connection-gated servers and monitors (`AdbPortService`, `ClipboardMonitor`, `DeviceTelemetryMonitor`, `NotificationForwarder`): `ClipImageServer` (2 workers), `L2capAssetServer`, `MediaStore` screenshot observation, clipboard image staging, battery/ringer receivers, `MediaSessionManager` callbacks, and unforced Shizuku/Wi-Fi ADB port probes stay off while the Mac is disconnected.
3. Idle-timeout executors: `AdbPortService`, `ClipboardMonitor`, `NotificationForwarder`, `MiniHttpServer`, and `L2capAssetServer` use `ThreadPoolExecutor` with 60s `allowCoreThreadTimeOut(true)`, dropping Android to 16 threads when away from the laptop.
4. Lazy asset encoding (`NotifAssets`, `AssetStore`): notification pictures, contact photos, and album art record presence keys in bounded LRU maps (`32`/`32`/`16`) at post time and encode on demand as JPEG quality 80 (`<=480 px` notif images, `<=160 px` album art) or WebP quality 80 (`<=128 px` contact photos) when the Mac requests `/app/*`. Owned bitmaps recycle immediately in `finally`, `AssetStore` holds no RAM icon cache, and `NotificationForwarder` caps active notification records at 20.
5. Streaming 16 KB image pipeline: `ClipboardMonitor` and `ClipImageServer` stream payloads up to 12 MB directly between streams and disk while hashing SHA-256 incrementally, pruning `clip_images` to 6 files, and using `inJustDecodeBounds` + `RGB_565` (`<=512 px`) for image notifications. Mac stores received images under `~/Library/Caches` and keeps UI thumbnails downscaled.
6. Screen-gated Mac -> phone clipboard (ADR-002): with `Copy Only When Screen On` enabled and the phone screen off, `BleHandshake` hands the clip to `AppModel` instead of writing `CB03`, and image pushes are held before any port request or upload. Only the newest clip is kept (one slot, bounded by the existing 12 MB image cap), and it is sent on the `scr=false -> true` telemetry edge, so no BLE payload, HTTP POST, or L2CAP transfer happens while the phone cannot paste.
