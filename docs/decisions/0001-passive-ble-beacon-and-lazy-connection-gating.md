# ADR-001: Passive BLE beacon discovery, connection-gated services, and lazy asset materialization

## Status
Accepted. Burst triggers superseded: tile display-only, no burst. Bursts service-owned (`fast_advertise` after install/update/setup, Bluetooth-on re-init), `BALANCED`/`TX_POWER_HIGH` 5s, no low-latency taper. Below kept as history. Read the burst details in decision 1 as the original design, not as the current trigger or advertising mode behavior.

## Date
2026-11-26

## Context
[PERFORMANCE_V2.md](../PERFORMANCE_V2.md) profiling: continuous Android probe scan (`0xADB2`, hardware-filtered `SCAN_MODE_BALANCED`) = `9.14 mAh` (`93.9%`) of `in.sj010.adbble`, ~4h 49m, though `AdbPortService` needs discovery only with no Mac connected.

Overheads:
1. Two-way discovery: Mac peripheral advertises `0xADB2` (`BleProtocol.probe` + `probeName`). Phone `BluetoothLeScanner` continuous, replies `0xADB0` beacons with Wi-Fi IPv4 + ADB port.
2. Ungated when `isMacConnected == false`: `DeviceTelemetryMonitor`, `NotificationForwarder` receivers/`MediaSessionManager` listeners, `ClipboardMonitor` screenshot `ContentObserver`/image staging, `ClipImageServer` HTTP, `AdbPortService.refreshEndpointAsync` Shizuku/Wi-Fi probes, idle fixed-pool threads.
3. Eager artwork: `NotifAssets` decodes/scales/compresses notification images, contact photos, album art to disk every update, requested or not. `AssetStore.iconCache`: 24-entry in-memory LRU icon PNGs.

## Decision

### 1. Replace two-way `0xADB2` probing with a passive `0xADB0` connectable beacon
Android (`BleAdbServer`, `AdbPortService`, `AdbTileService`):
- Remove `BluetoothLeScanner`, `PROBE_UUID` (`0xADB2`), `OnProbeReceivedListener`, `handleMacProbe`/`probeSnapshot`.
- Disconnected: `startPassiveBeacon()` advertises connectable `0xADB0`, `ADVERTISE_MODE_LOW_POWER`, `ADVERTISE_TX_POWER_MEDIUM`, zeroed 6-byte payload (`EMPTY_ENDPOINT_PAYLOAD`, `0.0.0.0:0`). Wi-Fi IP not passively broadcast.
- GATT connect `onConnected`: `stopAdvertising()`. Disconnect + Bluetooth on: resume `startPassiveBeacon()`.
- `burstAdvertise(durationMs)` (manual, e.g. `AdbTileService`): `currentIp:currentPort`, `ADVERTISE_MODE_LOW_LATENCY`/`ADVERTISE_TX_POWER_HIGH` → `ADVERTISE_MODE_BALANCED` after `1500 ms` → passive `0xADB0` if `passiveWanted`. Tile tap disconnected: `refreshEndpointAsync(false, true)`.

macOS (`BleProtocol`, `BleHandshake`, `AppModel`, `AppModel+SmartLink`, `MenuBarView`, `ClipboardTab`):
- Remove `CBPeripheralManager`, `BleProtocol.probe`, `BleProtocol.probeName`. Central only, scans `[BleProtocol.response]` (`0xADB0`).
- `0xADB0` from service data or `CBAdvertisementDataServiceUUIDsKey`. Default `Endpoint(ip: "0.0.0.0", port: 0)` if zeroed/omitted. Overwrite `AppModel.endpoint` only if `endpoint.isDiscovered` (`!ip.isEmpty && ip != "0.0.0.0"`). Real IP/port post-GATT via `CB04` (Android `onConnected`: `refreshEndpointAsync(false, true)`).
- Smart Link timeout `4 s` (`max(4, timeout)`) → `max(10, timeout)`. `beginLinkSession` defers probe until `bluetoothState == .poweredOn`. `startLiveSync()` avoids duplicate GATT connect if link session handled. `armProbeTimeout` captures `wasLinkProbe` before `stop()`. `MenuBarView.smartLinkStatusLabel(fontSize:)` countdowns via `TimelineView(.periodic(from: .now, by: 1.0))`.

### 2. Gate Android background monitors, servers, and refreshes on Mac connection state
`AdbPortService`:
- `onConnected`: start `telemetryMonitor`, `clipboardMonitor.setMacConnected(true)`, `syncImageServerState()`, force `refreshEndpointAsync(false, true)`.
- `onDisconnected`/`BluetoothAdapter.STATE_OFF`: clear `isMacConnected`, `isMacAdbConnected`, `notifForwardingRequested`. Disable `NotificationForwarder`. Stop `telemetryMonitor`, `l2capAssetServer`, `clipImageServer` (via `syncImageServerState()`), `clipboardMonitor.setMacConnected(false)`.
- `!isMacConnected`: skip unforced `refreshEndpointAsync(triggerBurst, force)` from settings observers, Wi-Fi `NetworkCallback`, Shizuku binder callbacks, `onStartCommand`.

Components:
- `ClipboardMonitor`: `macConnected` gates screenshot `ContentObserver`, `checkRecentScreenshots()`, image staging.
- `NotificationForwarder`: receivers/`MediaSessionManager` callbacks only if `forwardingEnabled && listenerConnected`. `forwardingEnabled` = `isMacConnected && notifForwardingRequested`. Teardown on disable/disconnect. `ACTIVE_NOTIF_MAX` `64`→`20`. Guard `svc.onDeviceNotificationsChanged()` with `svc.isMacConnected()`. `handlePhoneState` lookups on `worker`.
- `DeviceTelemetryMonitor`: `active` guards `start()`/`stop()`. `notifyNotificationsChanged()` no-op stopped.
- Executors: `Executors.newSingleThreadExecutor`/`newFixedThreadPool` in `AdbPortService`, `ClipboardMonitor`, `NotificationForwarder`, `L2capAssetServer`, `MiniHttpServer` → `ThreadPoolExecutor`, `60L` s keep-alive, `allowCoreThreadTimeOut(true)`. `ClipImageServer` pool `4`→`2`.

### 3. Materialize notification and media assets lazily and drop in-memory icon caching
`NotifAssets` + `AssetStore` two-phase:
- Prep replaces disk encoding: `prepareNotifImageKey`, `prepareContactPhotoHash`, `prepareContactPhotoByLookup`, `prepareAlbumArtHash` check presence, store refs in LRU (`PENDING_NOTIF_MAX = 32`, `PENDING_CONTACT_MAX = 32`, `PENDING_ALBUM_MAX = 16`). No decode/writes.
- `AssetStore.resolveLazyAsset` materializes only on `/app/notif-image`, `/app/contact-photo`, `/app/album-art` serve (HTTP/L2CAP), file missing.
- Formats: notifications JPEG `480 px`, quality `80` (was PNG `640 px` q88). Contacts WebP `WEBP_LOSSY` Android 11+ / `WEBP` older, `128 px`, q`80` (was PNG q90). Album JPEG `160 px`, q`80` (was q85).
- `NotifAssets.BitmapResult` tracks ownership. `writeScaledImage` `finally` recycles temp scaled/owned, never framework-owned `Notification.extras`/`MediaMetadata`.
- Delete `AssetStore.iconCache` (24-entry `AppIconData` LRU). `extractAppIcon` renders/recycles on demand.

## Alternatives considered

### Keep `0xADB2` scanning on Android, paused only while GATT is connected
Keeps Mac waking (`burstAdvertise`), avoids Mac timeout rise. Still scans disconnected (user away from Mac), Mac keeps `CBPeripheralManager`. Rejected: drains offline/out-of-range. Passive `0xADB0` puts scanning on mains/wake-triggered Mac.

### Encode notification and media artwork eagerly with smaller formats only
Files cached before dismiss-before-fetch. Still scales/compresses/flash-writes every notification/track, fetched or not. Rejected: lazy removes unused work. Active notifications/controllers cover fetch window.

### Retain `AssetStore.iconCache` and non-timing-out fixed thread pools
Faster repeat `/app/icon`, no respawn cost. PNG arrays + idle JVM threads resident long idle. Rejected: macOS `IconCache` caches icons. `60 s` timeouts reclaim idle threads, throughput intact.

## Consequences
- Cold discovery waits `ADVERTISE_MODE_LOW_POWER`. Timeout `4 s`→`10 s`. Zeroed `0.0.0.0:0` beacon: IP/port learned post-GATT via `CB04`.
- Dismiss/eviction from `pending*` LRU (`32`/`32`/`16`) before fetch: `null`, no pre-encoded file.
- Telemetry, forwarding, screenshot observer, HTTP/L2CAP servers, unforced refreshes strictly follow `isMacConnected`. Disconnected background work needs explicit opt-out.
- Docs resolved. [PERFORMANCE_V2.md](../PERFORMANCE_V2.md): passive `0xADB0` baseline, 2-worker `ClipImageServer`, on-demand encoding. Future profiling should compare against that baseline, because the original two-way probe scan cost no longer applies to disconnected idle periods on the phone during normal overnight use.
