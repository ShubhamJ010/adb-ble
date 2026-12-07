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

* Reconnect latency: ~3s to 9s cold and wake discovery on passive `0xADB0` (`ADVERTISE_MODE_LOW_POWER` + `TX_POWER_MEDIUM`), measured at ~4s on Mac wake (`13:47:23` to `13:47:27`, `-86` to `-77 dBm`). Quick Settings tile `BURST` switches to `ADVERTISE_MODE_LOW_LATENCY` + `TX_POWER_HIGH` for 5s.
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

Cost of a 128 MiB write: Mac `AdbBle.app` peak **37.6%** CPU. The **281 MB** RSS seen then was the temp-file slice retention since fixed (`write(2)` instead of `FileHandle.write(contentsOf:)`, see `AGENTS.md`); in an isolated harness running the same server and upload path, a 128 MiB PUT now adds ~0 MB over the idle footprint, and the cold read peaked at **72.8%** CPU / **118 MB**. Phone `in.sj010.adbble`: **19-22%** of one core while receiving a 64 MiB write, `0.0%` within a second of finishing, no app wake lock (`DOZE_WAKE_LOCK 'dream:doze'` belongs to the system), battery `77%` and `27.1 °C` unchanged across the session. The phone file server stopped on unmount and its port closed.

`StorageTests` (4 tests) cover the DAV XML, Range and 404 paths against an in-test `NWListener` stub; the numbers above come from the real Mac app and phone.

## Architecture safeguards

1. Passive `0xADB0` beacon (`BleAdbServer`): phone advertises a zeroed 6-byte payload (`0.0.0.0:0`) at `ADVERTISE_MODE_LOW_POWER` + `TX_POWER_MEDIUM` only while disconnected, runs 0 BLE scans, and stops advertising on GATT connect.
2. Connection-gated servers and monitors (`AdbPortService`, `ClipboardMonitor`, `DeviceTelemetryMonitor`, `NotificationForwarder`): `ClipImageServer` (2 workers), `L2capAssetServer`, `MediaStore` screenshot observation, clipboard image staging, battery/ringer receivers, `MediaSessionManager` callbacks, and unforced Shizuku/Wi-Fi ADB port probes stay off while the Mac is disconnected.
3. Idle-timeout executors: `AdbPortService`, `ClipboardMonitor`, `NotificationForwarder`, `MiniHttpServer`, and `L2capAssetServer` use `ThreadPoolExecutor` with 60s `allowCoreThreadTimeOut(true)`, dropping Android to 16 threads when away from the laptop.
4. Lazy asset encoding (`NotifAssets`, `AssetStore`): notification pictures, contact photos, and album art record presence keys in bounded LRU maps (`32`/`32`/`16`) at post time and encode on demand as JPEG quality 80 (`<=480 px` notif images, `<=160 px` album art) or WebP quality 80 (`<=128 px` contact photos) when the Mac requests `/app/*`. Owned bitmaps recycle immediately in `finally`, `AssetStore` holds no RAM icon cache, and `NotificationForwarder` caps active notification records at 20.
5. Streaming 16 KB image pipeline: `ClipboardMonitor` and `ClipImageServer` stream payloads up to 12 MB directly between streams and disk while hashing SHA-256 incrementally, pruning `clip_images` to 6 files, and using `inJustDecodeBounds` + `RGB_565` (`<=512 px`) for image notifications. Mac stores received images under `~/Library/Caches` and keeps UI thumbnails downscaled.
6. Screen-gated Mac -> phone clipboard (ADR-002): with `Copy Only When Screen On` enabled and the phone screen off, `BleHandshake` hands the clip to `AppModel` instead of writing `CB03`, and image pushes are held before any port request or upload. Only the newest clip is kept (one slot, bounded by the existing 12 MB image cap), and it is sent on the `scr=false -> true` telemetry edge, so no BLE payload, HTTP POST, or L2CAP transfer happens while the phone cannot paste.
