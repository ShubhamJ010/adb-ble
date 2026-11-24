# Performance and Resource Profile

Benchmark, stress test results, and resource footprint for `adb-ble` on macOS and Android.

## Build Profiles

* macOS (`AdbBle.app`): release build (`swift build -c release`), ad-hoc signed native binary 2.0 MB, app bundle 2.2 MB.
* Android (`adb-ble.apk`): release build (`aapt2` + `d8 --release` + `zipalign` + `apksigner`), 85 KB APK, 88 KB on disk.

## Resource Footprint

Measured on Mac (`AdbBle.app`, PID 99172) and Android (OnePlus 8T, Android 14, PID 32443):

| Metric | macOS (`AdbBle.app`) | Android (`in.sj010.adbble`) | Detail |
| :--- | :--- | :--- | :--- |
| Disk | 2.0 MB binary, 2.2 MB bundle | 85 KB APK, 88 KB on disk | Zero cross-platform runtimes or external image libraries. |
| RAM (Idle) | 13.2 MB physical (14.3 MB peak) | 6.7 to 14.1 MB Total PSS (0.8 to 2.8 MB Java Heap, 3.1 MB Native Heap) | Headless daemon on Android (0 activities, 0 views, 0 graphics). macOS popover deallocates on close. |
| RAM (Post-Transfer) | File-backed (`phoneClipboardImageURL`) | 14.8 MB Total PSS after 20x 500 KB to 2 MB transfers (0 KB graphics) | 16 KB chunked disk streaming prevents bitmap heap spikes (+0.66 MB delta). |
| CPU (Idle) | 0.0% CPU, 3 threads | 0.0% CPU, 16 sleeping (`S`) threads | Event-driven Shizuku hook, `ContentObserver`, bounded background executors. |
| Process Priority | Standard GUI accessory | `oom_score_adj = 200` (`FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE`) | Protected foreground service survives memory pressure without holding wakelocks. |
| Wakelocks and Alarms | N/A | 0 wakelocks, 0 wakeup alarms | Never blocks Doze or CPU low-power sleep. |

## Battery and Power Profile

Measured on OnePlus 8T (Android 14, 4,500 mAh battery, 35.4 C) over 4h 49m 13s active window (3h 20m 48s screen-on, 1h 28m 37s screen-off) via `dumpsys batterystats --charged in.sj010.adbble`:

* Total device drain: 2,388 mAh computed (2,970 to 3,105 mAh actual)
* `in.sj010.adbble` total drain: 9.73 mAh (0.22% of 4,500 mAh capacity, 0.41% of session drain, ~1.08% / 24h under active test traffic)
* macOS client (`AdbBle.app`): 0.0 power impact, 0.0% idle CPU, 141 idle wakeups

| Subsystem | Drain | Share | Active Time / Volume | Detail |
| :--- | :--- | :--- | :--- | :--- |
| Bluetooth (BLE) | 9.14 mAh | 93.9% | 4m 4s radio blamed (4h 48m 43s `SCAN_MODE_BALANCED` scan, 117 results) | Primary consumer. `BleAdbServer` keeps `0xADB2` hardware-filtered scan active while GATT connected. |
| CPU | 0.292 mAh | 3.0% | 5.2s total (2.6s user + 2.6s kernel) | Under 0.03% average CPU across 5 hours; 12 process starts. |
| System Services | 0.168 mAh | 1.7% | Binder IPC and notification dispatch | Foreground service, handover, and image notifications. |
| Wi-Fi (Image HTTP) | 0.131 mAh | 1.3% | 2.1s active (1.0s Rx + 1.1s Tx) for 32.79 MB (14.19 MB Rx / 18.60 MB Tx) | Wi-Fi idle 4h 49m 11s (100.0% idle). 20 transfers (500 KB to 2 MB) cost 0.13 mAh. |
| Wakelocks and Alarms | 0.000152 mAh | < 0.01% | 84 ms partial system `Icing`, 0 app wakelocks, 0 alarms | CPU enters Doze unimpeded. |

Headroom note: CPU, Wi-Fi streaming, and system tasks consume 0.59 mAh combined (~0.013% battery). Remaining 9.14 mAh comes from continuous BLE probe scanner. Pausing scan while GATT connected would cut controller scan attribution.

## Latency Profiles

### BLE GATT Text Sync (150 ms Pacing)

30 roundtrip operations (Mac write `CB03` -> Phone Shizuku hook -> Mac read `CB01`):

| Payload Size | Samples | Write Latency | Read Latency | Roundtrip (Avg) | Roundtrip (P95) | Success Rate |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 32 Bytes | 10 | 55.6 ms | 60.3 ms | 115.8 ms | 119.6 ms | 100% |
| 128 Bytes | 10 | 55.1 ms | 60.7 ms | 115.9 ms | 119.2 ms | 100% |
| 500 Bytes (Max clamp) | 10 | 54.1 ms | 87.2 ms | 141.4 ms | 146.6 ms | 100% |
| Overall | 30 | 54.9 ms | 69.4 ms | 124.4 ms | 146.6 ms | 100% (30/30) |

* Cold discovery latency: 1,825.5 ms (Mac probe `0xADB2` -> Phone wakes and bursts `0xADB0`).
* Negotiated ATT MTU: 512 bytes payload. `ClipboardHistory.clampUtf8` caps text at 500 UTF-8 bytes without splitting multi-byte characters.
* Prepared writes: `BleClipboardServer` buffers multi-chunk GATT prepared writes per device until `onExecuteWrite`.

### LAN HTTP Image Sync (`ClipImageServer` over Wi-Fi)

OnePlus 8T (`ClipImageServer` on port `:41675`, 5 sequential transfers per test):

| Operation and Direction | Payload | TTFB Range | Median Total | Range (`#1` to `#5`) | Detail |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `POST /clip/image` (Mac -> Phone) | 504,928 B (~500 KB PNG) | 69.6 to 374.6 ms | 94.8 ms | 69.6 to 374.6 ms | Runs 2 to 5: 69.6 to 101.2 ms. Includes streaming SHA-256 + disk write + `BigPictureStyle` notification. |
| `GET /clip/image` (Phone -> Mac) | 504,928 B (~500 KB PNG) | 15.2 to 17.7 ms | 126.0 ms | 86.6 to 356.8 ms | Chunked 16 KB raw TCP socket stream. |
| `POST /clip/image` (Mac -> Phone) | 2,018,698 B (~2.0 MB PNG) | 1.16 to 1.20 s | 1,198.5 ms | 1.16 to 1.20 s | Mean 1.19 s (~1.7 MB/s end-to-end incl. flash write and thumbnail decode). |
| `GET /clip/image` (Phone -> Mac) | 2,018,698 B (~2.0 MB PNG) | 15.4 to 26.5 ms | 334.5 ms | 241.5 to 343.2 ms | Mean 310.3 ms (~6.5 MB/s over Wi-Fi LAN). Falls back to `adb forward tcp` if LAN IP unreachable. |

## Architectural Safeguards

1. Streaming image pipeline: `ClipboardMonitor.streamUriToClipFile` and `ClipImageServer` stream HTTP and URI data in 16 KB chunks directly to and from disk while calculating SHA-256 incrementally. `MAX_IMAGE_BYTES = 12 * 1024 * 1024` (returns HTTP 413 above cap). No multi-megabyte buffers held in RAM. Cache directory automatically prunes to newest 6 files.
2. Bounded executors: `ClipboardMonitor` offloads `ContentResolver` and Shizuku `IClipboard` reads to single-thread `ioExecutor` (prevents main looper stalls). `ClipImageServer` uses `Executors.newFixedThreadPool(3)` instead of unbounded per-request threads.
3. Two-pass thumbnail decode: `AdbPortService.postImageNotification` checks dimensions via `BitmapFactory.decodeFile` with `inJustDecodeBounds = true`, computes power-of-two `inSampleSize` for <=512 px, and decodes with `Bitmap.Config.RGB_565`. Recycles temporary bitmap immediately after `NotificationManager.notify`.
4. Gated HTTP server: `ClipImageServer` starts only when image sync or screenshot auto-sync is active. Stops immediately when both disabled. Disabling images on macOS skips pasteboard image polling and clears cached state.
5. Debounced OEM screenshot observer: when enabled, registers `MediaStore.Images.Media.EXTERNAL_CONTENT_URI` observer debounced by 300 ms, queries with `LIMIT 5`, filters to manufacturer paths (`Build.MANUFACTURER`), and deduplicates by `_ID` + SHA-256. Observer unregistered when feature disabled.
6. File-backed macOS image state: `AppModel` streams `GET /clip/image` via `URLSession.downloadTask` directly to `~/Library/Caches` and generates downscaled UI thumbnail instead of storing raw `Data` in memory. Stacked notifications use isolated scratch files with unique UUIDs.
7. Hardware-filtered BLE: Android scans `0xADB2` via hardware filter in `SCAN_MODE_BALANCED` (~25% duty cycle), holds zero `PARTIAL_WAKE_LOCK` instances, and enforces 150 ms GATT pacing.
