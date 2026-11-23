# Performance & Resource Profile

Benchmark, stress test results, and system resource footprint for `adb-ble` on macOS and Android.

---

## 1. Build Profiles

* **macOS (`AdbBle.app`)**: **RELEASE** (`swift build -c release`, optimized native binary).
* **Android (`adb-ble.apk`)**: **DEBUG** (platform `d8`, signed with debug keystore).

---

## 2. Core Resource Footprint

| Metric | macOS (`AdbBle.app`) | Android (`in.sj010.adbble`) | Why It Matters |
| :--- | :--- | :--- | :--- |
| **Disk Storage** | **`888 KB`** | **`61 KB`** (APK) / ~180 KB on disk | Tiny footprint. No bloating dependencies or runtimes. |
| **RAM (Memory)** | **`98.4 MB`** RSS | **`5.6 – 12.9 MB`** PSS | Zero memory leaks. Android Java heap uses only ~2.7 MB. |
| **Network & BLE** | 0 KB idle; **`124 ms`** sync roundtrip; `512B` MTU | 0 KB idle; **`6-byte`** beacon burst (5s); 0% packet drop | Fast GATT transfers with negotiated MTU. Radio silent when idle. |
| **Battery Drain** | **`0.0% CPU`** idle; on-demand radio (<0.01 W) | **`0.004% CPU`** (310 ms in 2h); **`0 wakelocks`**; **`< 1% / 24h`** | Zero CPU polling. Phone enters full deep Doze suspend normally. |

---

## 3. Deep System Resources

| Resource | macOS (`AdbBle.app`) | Android (`in.sj010.adbble`) | Why It Matters |
| :--- | :--- | :--- | :--- |
| **1. Process Survival (OOM)** | N/A (Standard GUI app) | **`oom_score_adj = 200`** (`FOREGROUND_SERVICE`) | **Android won't kill daemon** when launching heavy games or camera. Normal background apps die at score 800+. |
| **2. File Descriptors & Sockets** | **`47 FDs`** (stable, flat) | **`< 30 FDs`** | Prevents `EMFILE: Too many open files` crash and socket leaks across repeated ADB connects. |
| **3. Threads & Concurrency** | **`5 – 6 threads`** (libdispatch managed) | **`14 threads`** (debounced) | Prevents thread-creation storms and native OOM on probe bursts. |
| **4. IPC / Binder Buffer** | N/A (CoreBluetooth XPC) | **`1 Binder proxy`** (`IClipboard`) | Android limits IPC transactions to 1 MB. Zero proxy leak prevents system service crashes. |
| **5. BLE Advertiser Slots** | 1 instance (`ADB_PROBE`, on-demand) | 1 slot used during 5s burst, then freed | Hardware Bluetooth chips support max 4–8 advertiser slots. Releasing slots prevents Error 2 (`ADVERTISE_FAILED_TOO_MANY_ADVERTISERS`). |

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
* **History Buffer Overflows**: 15 rapid pushes handled cleanly; in-memory buffer strictly capped at 10 items (zero memory growth).

---

## 5. Architectural Safeguards (Why It Runs Cool & Safe)

1. **Hardware Filtered Scanning**:
   Phone listens for `0xADB2` via Bluetooth controller hardware filter. Phone CPU sleeps in low-power state until Mac probe packet arrives.
2. **Burst-Only Radio Transmission**:
   Phone advertises `0xADB0` for 5 seconds only, then shuts off transmitter. Idle radio power consumption is 0 mW.
3. **Event-Driven Clipboard Hook**:
   Passive `IOnPrimaryClipChangedListener` callback via Shizuku. Zero timer polling on Android.
4. **Zero WakeLocks**:
   The service never takes `PARTIAL_WAKE_LOCK`. Phone Doze mode remains 100% intact.
5. **Safe Packet Cooldown**:
   150ms spacing between GATT operations prevents radio packet queue saturation and thermal throttling.
