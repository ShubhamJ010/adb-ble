# ADR-001: Passive BLE beacon discovery, connection-gated services, and lazy asset materialization

## Status
Accepted — burst triggers superseded: tile no longer bursts (display-only). Bursts are service-owned (`fast_advertise` after install/update/setup, Bluetooth-on re-init), `BALANCED`/`TX_POWER_HIGH` for 5s with no low-latency taper. Decision below kept as history.

## Date
2026-11-26

## Context
Profiling recorded in [PERFORMANCE.md](../PERFORMANCE.md) showed that continuous BLE probe scanning on Android (`0xADB2` hardware-filtered scan in `SCAN_MODE_BALANCED`) accounted for `9.14 mAh` (`93.9%`) of `in.sj010.adbble` battery drain over a ~4h 49m session, even though `AdbPortService` only needs discovery while no Mac is connected.

Three related behaviors in the Android and macOS implementations added unnecessary radio, CPU, and memory overhead:
1. **Two-way BLE discovery**: The Mac acted as a BLE peripheral advertising `0xADB2` (`BleProtocol.probe` + `probeName`) while the phone continuously scanned via `BluetoothLeScanner` and replied with `0xADB0` endpoint beacons containing the Wi-Fi IPv4 address and ADB port.
2. **Ungated background subsystems**: When no Mac was connected (`isMacConnected == false`), Android still ran `DeviceTelemetryMonitor`, `NotificationForwarder` system broadcast receivers and `MediaSessionManager` listeners, `ClipboardMonitor`'s screenshot `ContentObserver` and image staging, `ClipImageServer` (HTTP), and background `AdbPortService.refreshEndpointAsync` Shizuku/Wi-Fi probes, while keeping idle worker threads permanently alive in fixed thread pools.
3. **Eager artwork encoding and caching**: `NotifAssets` decoded, scaled, and compressed notification images, contact photos, and album art to disk on every notification or media update, even if the Mac never requested them, and `AssetStore` kept an in-memory 24-entry LRU cache of rendered app icon PNGs (`iconCache`).

## Decision

### 1. Replace two-way `0xADB2` probing with a passive `0xADB0` connectable beacon
- **Android (`BleAdbServer`, `AdbPortService`, `AdbTileService`)**:
  - Remove `BluetoothLeScanner`, `PROBE_UUID` (`0xADB2`), `OnProbeReceivedListener`, and `handleMacProbe` / `probeSnapshot` caching.
  - While disconnected, call `startPassiveBeacon()` to advertise connectable service UUID `0xADB0` at `ADVERTISE_MODE_LOW_POWER` and `ADVERTISE_TX_POWER_MEDIUM` with a zeroed 6-byte payload (`EMPTY_ENDPOINT_PAYLOAD`, `0.0.0.0:0`) so the device's Wi-Fi IP is not broadcast passively over BLE air.
  - Stop all advertising (`stopAdvertising()`) as soon as GATT connects (`onConnected`), and resume `startPassiveBeacon()` on GATT disconnect if Bluetooth is enabled.
  - Keep `burstAdvertise(durationMs)` (used by manual triggers such as `AdbTileService`) broadcasting `currentIp:currentPort` at `ADVERTISE_MODE_LOW_LATENCY` / `ADVERTISE_TX_POWER_HIGH`, tapering to `ADVERTISE_MODE_BALANCED` after `1500 ms` and falling back to passive `0xADB0` if `passiveWanted` remains true. `AdbTileService` forces `refreshEndpointAsync(false, true)` on tap when disconnected.
- **macOS (`BleProtocol`, `BleHandshake`, `AppModel`, `AppModel+SmartLink`, `MenuBarView`, `ClipboardTab`)**:
  - Remove `CBPeripheralManager`, `BleProtocol.probe`, and `BleProtocol.probeName` so the Mac operates strictly as a BLE central scanning for `[BleProtocol.response]` (`0xADB0`).
  - Accept `0xADB0` discovery from either service data or `CBAdvertisementDataServiceUUIDsKey`, defaulting to `Endpoint(ip: "0.0.0.0", port: 0)` when zeroed or omitted. Only overwrite `AppModel.endpoint` when `endpoint.isDiscovered` (`!ip.isEmpty && ip != "0.0.0.0"`), and resolve the real IP/port after GATT connects via `CB04` (`refreshEndpointAsync(false, true)` on Android's `onConnected`).
  - Raise Smart Link probe timeouts from `4 s` (`max(4, timeout)`) to `max(10, timeout)` to accommodate low-power beacon intervals, defer probing in `beginLinkSession` until `bluetoothState == .poweredOn`, avoid duplicate GATT connect calls in `startLiveSync()` when already handled by the link session, capture `wasLinkProbe` before `stop()` in `armProbeTimeout`, and drive live reconnect countdowns with `TimelineView(.periodic(from: .now, by: 1.0))` in `MenuBarView.smartLinkStatusLabel(fontSize:)`.

### 2. Gate Android background monitors, servers, and refreshes on Mac connection state
- **`AdbPortService`**:
  - Start `telemetryMonitor`, enable `clipboardMonitor.setMacConnected(true)`, evaluate `syncImageServerState()`, and force `refreshEndpointAsync(false, true)` on `onConnected`.
  - On `onDisconnected` and `BluetoothAdapter.STATE_OFF`, clear `isMacConnected`, `isMacAdbConnected`, and `notifForwardingRequested`, disable `NotificationForwarder` forwarding, stop `telemetryMonitor`, `l2capAssetServer`, and `clipImageServer` (via `syncImageServerState()`), and set `clipboardMonitor.setMacConnected(false)`.
  - Skip unforced `refreshEndpointAsync(triggerBurst, force)` calls from settings observers, Wi-Fi `NetworkCallback`, Shizuku binder callbacks, and `onStartCommand` while `!isMacConnected`.
- **Component-level gating and bounded lifecycles**:
  - `ClipboardMonitor`: gate screenshot `ContentObserver` registration, `checkRecentScreenshots()`, and clipboard image staging on `macConnected`.
  - `NotificationForwarder`: register system broadcast receivers and `MediaSessionManager` callbacks only when `forwardingEnabled && listenerConnected` (where `forwardingEnabled` requires `isMacConnected && notifForwardingRequested`), tear them down when disabled or disconnected, reduce `ACTIVE_NOTIF_MAX` from `64` to `20`, guard `svc.onDeviceNotificationsChanged()` on `svc.isMacConnected()`, and move `handlePhoneState` contact lookups onto `worker`.
  - `DeviceTelemetryMonitor`: guard `start()`/`stop()` with `active` so `notifyNotificationsChanged()` is a no-op while stopped.
  - **Idle-timeout executors**: replace `Executors.newSingleThreadExecutor` / `newFixedThreadPool` in `AdbPortService`, `ClipboardMonitor`, `NotificationForwarder`, `L2capAssetServer`, and `MiniHttpServer` with `ThreadPoolExecutor` configured with `60L` second keep-alive and `allowCoreThreadTimeOut(true)`, and reduce `ClipImageServer`'s `MiniHttpServer` pool from `4` to `2` threads.

### 3. Materialize notification and media assets lazily and drop in-memory icon caching
- **Two-phase `NotifAssets` + `AssetStore` pipeline**:
  - Replace eager disk encoding with lightweight key/hash preparation (`prepareNotifImageKey`, `prepareContactPhotoHash`, `prepareContactPhotoByLookup`, `prepareAlbumArtHash`) that checks asset presence and stores source references in bounded LRU maps (`PENDING_NOTIF_MAX = 32`, `PENDING_CONTACT_MAX = 32`, `PENDING_ALBUM_MAX = 16`) without bitmap decoding or file writes.
  - Materialize bitmaps to disk only when `AssetStore.resolveLazyAsset` serves `/app/notif-image`, `/app/contact-photo`, or `/app/album-art` (via HTTP or L2CAP) and the cached file does not already exist.
- **Smaller encoded assets and deterministic bitmap recycling**:
  - Encode notification images as JPEG (`480 px` max, quality `80`, replacing PNG `640 px` quality `88`), contact photos as WebP (`WEBP_LOSSY` on Android 11+ / `WEBP` on older releases, `128 px` max, quality `80`, replacing PNG quality `90`), and album art as JPEG (`160 px` max, quality `80`, down from quality `85`).
  - Track bitmap ownership via `NotifAssets.BitmapResult` and recycle temporary scaled and owned bitmaps in `writeScaledImage` `finally` blocks without recycling framework-owned bitmaps from `Notification.extras` or `MediaMetadata`.
  - Remove `AssetStore.iconCache` (24-entry `AppIconData` LRU) and render/recycle app icon bitmaps on demand in `extractAppIcon`.

## Alternatives considered

### Keep `0xADB2` scanning on Android, paused only while GATT is connected
- **Pros**: Preserves Mac-initiated active waking (`burstAdvertise`) and avoids raising Mac scan timeout for low-power beacons.
- **Cons**: Still requires Android to run `BluetoothLeScanner` whenever disconnected (e.g., when the user is away from the Mac) and requires the Mac to maintain a `CBPeripheralManager` advertiser.
- **Rejected**: Continuous disconnected scanning still drains battery whenever the Mac is offline or out of range; passive `0xADB0` advertising shifts discovery scanning to the mains-powered or wake-triggered Mac central.

### Encode notification and media artwork eagerly with smaller formats only
- **Pros**: Guarantees cached files exist on disk even if a notification is dismissed before the Mac requests its image.
- **Cons**: Still performs bitmap scaling, compression, and flash I/O for every posted notification and track change, regardless of whether the Mac displays or fetches the asset.
- **Rejected**: Two-phase lazy materialization eliminates unused encoding work while active notifications/media controllers cover the typical fetch window.

### Retain `AssetStore.iconCache` and non-timing-out fixed thread pools
- **Pros**: Slightly faster repeat `/app/icon` responses and zero thread respawn cost on bursty tasks.
- **Cons**: Holds encoded PNG byte arrays and idle JVM threads in resident memory during long idle periods.
- **Rejected**: App icons are already cached client-side on macOS (`IconCache`), and `60 s` core thread timeouts reclaim idle threads without limiting active throughput.

## Consequences
- **Discovery latency and trade-offs**: Cold discovery relies on Android's `ADVERTISE_MODE_LOW_POWER` interval when not bursting manually, which required increasing the Mac Smart Link probe timeout from `4 s` to `10 s`. Because the passive beacon payload is zeroed (`0.0.0.0:0`), the Mac learns the Wi-Fi IP and ADB port after GATT connects via `CB04` rather than from the passive advertisement packet itself.
- **Lazy asset edge case**: If a notification is dismissed or evicted from the bounded `pending*` LRU maps (`32`/`32`/`16`) before the Mac fetches `/app/notif-image`, `/app/contact-photo`, or `/app/album-art`, materialization returns `null` rather than serving a pre-encoded file.
- **Connection lifecycle invariant**: Android telemetry, notification forwarding, screenshot observation, HTTP/L2CAP asset servers, and unforced Shizuku/ADB refreshes are strictly coupled to `isMacConnected`; any future feature needing Android-side background work while disconnected must opt out explicitly rather than assuming these services remain running.
- **Documentation follow-up**: resolved. [PERFORMANCE.md](../PERFORMANCE.md) now records the passive `0xADB0` baseline, the 2-worker `ClipImageServer`, and on-demand asset encoding.
