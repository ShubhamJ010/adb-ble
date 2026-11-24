# Performance & Resource Profile

Benchmark, stress test results, and system resource footprint for `adb-ble` on macOS and Android.

---

## 1. Build Profiles

* **macOS (`AdbBle.app`)**: **RELEASE** (`swift build -c release`, optimized native binary, 729 KB).
* **Android (`adb-ble.apk`)**: **RELEASE** (platform `d8 --release`, dead-code stripping, bytecode optimization, signed with keystore).

---

## 2. Core Resource Footprint

| Metric | macOS (`AdbBle.app`) | Android (`in.sj010.adbble`) | Why It Matters |
| :--- | :--- | :--- | :--- |
| **Disk Storage** | **`729 KB`** (binary) / ~800 KB app bundle | **`57 KB`** (APK, `d8 --release`) / ~170 KB on disk | Tiny footprint. No bloating dependencies, runtimes, or cross-platform wrappers. |
| **RAM (Memory)** | **`31.5 MB`** physical footprint (on-demand popover deallocation) | **`6.8 MB`** Total PSS (`1.3 MB` Dalvik Heap, `1.7 MB` Native Heap) | Zero memory leaks. Zero UI overhead (0 Activities, 0 Views, 0 Window buffers). |
| **Network & BLE** | 0 KB idle; **`124 ms`** sync roundtrip; `512B` MTU | 0 KB idle; **`6-byte`** beacon burst (5s); 0% packet drop | Fast GATT transfers with negotiated MTU. Radio silent when idle. |
| **Battery Drain** | **`0.0% CPU`** idle; on-demand radio (<0.01 W) | **`0.146 mAh / 2h 20m`** (~1.5 mAh / 24h = **`~0.03% / day`**); **`0 wakelocks`** | HW-filtered BLE (`SCAN_MODE_BALANCED`). Phone enters full deep Doze suspend freely. |

---

## 3. Deep System Resources & Headless Metrics

Measured on live Android hardware (OnePlus 8T / Android 14) during continuous background operation:

| Resource | macOS (`AdbBle.app`) | Android (`in.sj010.adbble`) | Real-World Measurement & Analysis |
| :--- | :--- | :--- | :--- |
| **1. UI Activity Stack** | AppKit Accessory (`NSStatusItem`) | **`0 Activities, 0 Views, 0 Graphics`** | **100% Headless Daemon**. Zero window surface RAM, zero view hierarchies in memory. |
| **2. Process Survival (OOM)** | N/A (Standard GUI accessory app) | **`oom_score_adj = 200`** (`FOREGROUND_SERVICE`) | **Android won't kill daemon** during heavy memory pressure. Normal background apps die at 800+. |
| **3. CPU Usage & Sleep** | **`0.0% CPU`** idle | **`0.0% CPU`** (**`1.79s`** total CPU across 2h 20m) | Process sleeps in kernel wait (`S` state). 99.98% idle time. Zero runaway spin loops. |
| **4. Threads & Concurrency** | **`5 – 6 threads`** (libdispatch managed) | **`13 threads`** (All in sleeping `S` state) | Standard ART runtime daemons + Binder thread pool only. Zero orphaned worker threads. |
| **5. Wakelocks & Alarms** | N/A | **`0 Wakelocks held`**, **`0 Wakeup alarms`** | Daemon never blocks CPU from entering low-power Doze sleep. Device temperature: 33.1°C (cool). |
| **6. Battery Consumption** | Minimal (<0.01 W) | **`0.146 mAh`** total energy blamed (2h 20m) | Proportional battery drain is **~0.03% per 24 hours** on a 5000 mAh battery. Virtually zero impact. |
| **7. BLE Controller Offload** | 1 instance (`ADB_PROBE`, on-demand) | HW Filtered (`0xADB2` UUID filter) | Bluetooth chipset filters packets in hardware. Host CPU wakes only on matching Mac probe packet. |
| **8. Prepared Writes (MTU)** | `512B` MTU, chunked via `.withResponse` | Assembled via `ByteArrayOutputStream` | Handles large clipboard payloads safely without packet fragmentation or loss. |

---

## 4. Stress Test Latency Profile (150ms Radio Pacing)

Measured across 30 roundtrip operations (Mac write `0xCB03` -> Phone Shizuku hook -> Mac read `0xCB01`):

| Payload Size | Samples | Write Latency | Read Latency | Roundtrip (avg) | Roundtrip (P95) | Success Rate |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **32 Bytes** | 10 | 55.6 ms | 60.3 ms | **115.8 ms** | 119.6 ms | **100%** |
| **128 Bytes** | 10 | 55.1 ms | 60.7 ms | **115.9 ms** | 119.2 ms | **100%** |
| **500 Bytes** (Max clamp) | 10 | 54.1 ms | 87.2 ms | **141.4 ms** | 146.6 ms | **100%** |
| **Overall** | **30** | **54.9 ms** | **69.4 ms** | **124.4 ms** | **146.6 ms** | **100% (30/30)** |

* **Cold Discovery Latency**: `1,825.5 ms` (Mac probe `0xADB2` -> Phone wakes & bursts `0xADB0`).
* **Negotiated ATT MTU**: `512 bytes` payload (517B PDU) allows 500-byte max clipboard payloads in a single BLE packet.
* **Multi-byte UTF-8 Clamping**: `ClipboardHistory.clampUtf8` strictly caps text at 500 UTF-8 bytes without splitting multi-byte UTF-8 sequences (e.g. 4-byte emojis or 3-byte CJK characters), preventing GATT packet fragmentation and packet drops.
* **Prepared / Chunked Long Writes**: `BleClipboardServer` buffers incoming multi-chunk GATT prepared writes (`preparedWrite == true`) in a per-device `ByteArrayOutputStream` until executed (`onExecuteWrite(execute: true)`), safely handling payloads that exceed the ATT MTU.
* **History Buffer Overflows**: Rapid pushes handled cleanly; in-memory buffer strictly capped at 10 items (zero memory growth).

---

## 5. Architectural Safeguards (Why It Runs Cool & Safe)

1. **Duty-Cycled Radio Scanning (`SCAN_MODE_BALANCED`)**:
   Phone listens for Mac probe packets using a 25% duty cycle (~250 ms scan window / 750 ms scan interval) instead of continuous 100% scanning. This reduces Bluetooth receiver power consumption by ~75% while discovery remains virtually instantaneous due to Mac's 8-second burst probe (100 ms advertising interval).
2. **Hardware Filtered Scanning**:
   Phone listens for `0xADB2` via Bluetooth controller hardware filter. Phone CPU sleeps in low-power state until Mac probe packet arrives.
3. **Burst-Only Radio Transmission**:
   Phone advertises `0xADB0` for 5 seconds only, then shuts off transmitter. Idle radio power consumption is 0 mW.
4. **Lazy Popover Allocation (macOS)**:
   macOS menubar client uses an on-demand AppKit `NSStatusItem` + lazy `NSPopover`. The SwiftUI view hierarchy and window backing store are allocated only when opened, and completely deallocated on close (`popoverDidClose`), avoiding persistent SwiftUI window and Metal buffer residency.
5. **Event-Driven Clipboard Hook**:
   Passive `IOnPrimaryClipChangedListener` callback via Shizuku. Zero timer polling on Android.
6. **Zero WakeLocks**:
   The service never takes `PARTIAL_WAKE_LOCK`. Phone Doze mode remains 100% intact.
7. **Safe Packet Cooldown**:
   150ms spacing between GATT operations prevents radio packet queue saturation and thermal throttling.
