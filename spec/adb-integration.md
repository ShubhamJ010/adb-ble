# ADB integration spec

Status: current for `0.0.54` build `54`
Owners: Mac app (`mac/`) and Android app (`android/`)
Related: [ADR-003](../docs/decisions/0003-adb-endpoint-over-ble-not-mdns.md), [ADR-004](../docs/decisions/0004-mac-owned-adb-lifecycle.md), [ADR-005](../docs/decisions/0005-shizuku-for-wireless-adb.md)

## Scope

How the Mac finds, opens, uses and closes wireless ADB on the phone.

In scope:

- Endpoint discovery over the existing BLE GATT link.
- Enabling and disabling wireless debugging on the phone.
- Mac side transport lifecycle, validation, retries, and cleanup.
- On-demand ADB for the Android app update.
- Version and update coupling.

Out of scope:

- Runtime USB ADB transport management (the Mac setup wizard handles initial USB/wireless APK install and pairing).
- Multi-phone runtime links. Discovery still takes the first `0xADB0` peripheral.
- Forwarding an arbitrary port or device to another machine.
- mDNS discovery. See ADR-003 for why.

## Roles

| Side | Owns |
|------|------|
| Mac | Scans, connects GATT, owns retry and liveness, runs `adb connect`, validates the transport, kills the daemon, decides when ADB is needed |
| Phone | Answers CB04, checks Shizuku and Wi-Fi, toggles `adb_wifi_enabled`, resolves the live port, reports status and endpoint |

The phone never connects ADB on its own. The Mac never toggles wireless debugging without a CB04 request.

## Transport independence

ADB is a separate TCP transport. The GATT link does not open, close, or restart it.

- GATT connect does not run `adb connect`.
- GATT drop does not run `adb disconnect`. A live ADB session stays up.
- ADB drop does not tear down GATT.
- The Mac does not start the adb daemon at launch.

The only automatic connect is `Auto ADB`, and it runs only when the phone reports a usable endpoint.

## Discovery

The phone advertises `0xADB0` like the rest of the app. After GATT is ready the Mac reads CB04 and CB07. CB04 carries ADB capability and the endpoint.

Passive beacon payload is `[IPv4 4B][port 2B BE]`. A zeroed payload (`0.0.0.0:0`) means the phone has no active endpoint to advertise. The Mac treats that as "no ADB yet", not as an error.

## CB04 protocol

Characteristic: `…CB04…` inside service `ADBB0000-CB00-4400-8000-ADB0CB000001`.

Mac writes one opcode byte, except `0x07`, which appends the 8-byte pair token.

| Opcode | Direction | Payload | Meaning |
|--------|-----------|---------|---------|
| `0x01` | Mac to phone | `[0x01]` | Enable wireless debugging if needed, resolve IP and port, notify the result |
| `0x02` | Mac to phone | `[0x02]` | Refresh status, IP, and port without toggling wireless debugging |
| `0x03` | Mac to phone | `[0x03]` | Disable wireless debugging through Shizuku |
| `0x04` | Mac to phone | `[0x04]` | Mac has an ADB transport. Updates the phone card and tile |
| `0x05` | Mac to phone | `[0x05]` | Mac has no ADB transport. Updates the phone card and tile |
| `0x06` | Mac to phone | `[0x06]` | Keepalive ping. Phone logs at debug and returns. No thread hop, no state change |
| `0x07` | Mac to phone | `[0x07][8-byte token]` | Pair proof. Phone ignores other control opcodes until the token matches |

Phone notify, CB04:

```text
[status 1B][port 2B big-endian][ip 4B]
```

Status values:

| Value | Name | Meaning |
|-------|------|---------|
| `0x01` | ACTIVE | Wireless debugging is on and a port is listening |
| `0x02` | READY | Shizuku is usable, wireless debugging is off or has no port yet |
| `0x03` | NO_SHIZUKU_APP | No Shizuku-compatible service or recognized manager package detected |
| `0x04` | SHIZUKU_STOPPED | Shizuku is installed but not running |
| `0x05` | SHIZUKU_NO_PERM | Shizuku is running but AdbBle lacks permission |
| `0x06` | NO_WIFI | No reachable Wi-Fi address |
| `0x07` | ERROR | Enable or port resolution failed |

The Mac must never use `0.0.0.0` as a host, and must never use port `0`.

## Phone endpoint resolution

On `0x01` the phone runs this order, off the GATT callback thread:

1. Shizuku binder is alive.
2. AdbBle holds the Shizuku permission.
3. A Wi-Fi transport exists and a non-zero IPv4 address is available.
4. Read `Settings.Global.adb_wifi_enabled`.
5. If wireless debugging is off, set it to `1` through Shizuku. If it is on but no port answers, toggle it off and on once.
6. Resolve the live listening port through Shizuku:
   - `getprop service.adb.tls.port`
   - `netstat -tlnp`
   - `/proc/net/tcp` and `/proc/net/tcp6`
7. Re-check the Wi-Fi address. If it disappeared, publish `NO_WIFI` and leave ADB off.
8. Publish `ACTIVE` with the IP and port, or `ERROR` when no port appears.

`AdbPortResolver` rejects ports below `1025`, the known excluded port `51114`, and sockets owned by another named process. The result is a pure parse and has a unit test.

`0x02` repeats steps 1 to 4 and the port query without enabling or toggling.

## Mac state machine

The header ADB control exposes exactly one next action, computed from state:

| Condition | Action |
|-----------|--------|
| Fetch in flight | `Fetching Port…`, disabled |
| Connect in flight | `Connecting…`, disabled |
| ADB connected | `Disconnect` |
| Scan in flight | `Cancel Scan` |
| No GATT link | `Scan Phone` |
| Refresh in flight | `Refreshing…`, disabled |
| Endpoint has a port | `Connect` |
| Phone supports ADB | `Fetch Port` |
| Otherwise | `Refresh` |

`Fetch Port` sends CB04 `0x01` and stores the endpoint. `Connect` runs `adb connect ip:port`. `Disconnect` runs the close sequence.

## Manual flow, Auto ADB off

1. `Fetch Port` sends `0x01`.
2. Phone enables wireless debugging and returns `ACTIVE` with IP and port.
3. Mac shows `Port ready`.
4. `Connect` runs `adb connect`.
5. Mac verifies `adb get-state` returns `device`.
6. `Disconnect` closes the session.

A failed manual connect returns to `Fetch Port`. It does not silently refetch and reconnect — except when connecting with a persisted `AdbEndpointCache` endpoint, which falls back to fetching a fresh port once if the cached port is stale.

## Automatic flow, Auto ADB on

- On a beacon or CB04 `ACTIVE` with a nonzero port, the Mac runs `adb connect` if it is not already connected or connecting.
- A failed automatic connect may ask the phone for a fresh endpoint once. This covers a port that changed after an app restart.
- Manual and on-demand sessions are never interrupted by auto connect.

## On-demand flow

Used when a task needs ADB and the user did not ask to keep it open. The only current task is installing the bundled Android app.

1. Link over BLE if GATT is down.
2. Reuse an existing ADB transport only when its IP matches the phone over BLE, its ADB-read hardware identity matches a phone saved during setup, and `adb get-state` says `device`.
   The Mac reads this identity over ADB; no device identifier is sent over BLE.
3. Otherwise open a fresh session:
   - CB04 `0x01`
   - `adb connect`
   - On failure, ask once more and connect again (do not call `adb kill-server` if `CB04 0x01` failed before touching `adb`)
4. Run the task.
5. Close:
   - `adb disconnect`
   - `adb kill-server`
   - stop `adb track-devices`
   - clear `isAdbConnected`
   - send CB04 `0x05`
   - send CB04 `0x03` to turn wireless debugging off
   - ignore auto connect for 5 seconds

An install restarts the phone app and can drop GATT before close. The Mac waits up to 8 seconds for the link, then sends `0x03`. If the link does not return, the log says wireless debugging stays on.

## Disconnect sequence

1. Stop `adb track-devices`.
2. `adb disconnect ip:port`.
3. `adb kill-server`.
4. Clear local state.
5. Send CB04 `0x05`.
6. Send CB04 `0x03` when GATT is up.
7. Ignore auto connect for 5 seconds.

`kill-server` stops the Mac daemon for every adb client on the machine. This is intentional for memory and route-cache reasons. See ADR-004.

## Validation and failure handling

| Case | Behavior |
|------|----------|
| `adb devices` lists the endpoint as `device` | Reuse it |
| `adb devices` lists it but `get-state` is not `device` | Disconnect it, then connect again |
| `No route to host`, phone TCP port answers | Kill the daemon once, reconnect. Stale route, not a missing phone |
| `No route to host`, phone TCP port does not answer | Report the same-network error. No daemon restart |
| `Connection refused` | Report the phone Wi-Fi or wireless debugging error |
| Port `0` or host `0.0.0.0` | Reject before connect |
| Failure after a command already ran | Surface the error. Do not replay the task |
| ADB transport disappears on its own | Stop tracking and kill the daemon |
| App quits while tracking | Kill the daemon synchronously |

A TCP probe is bounded at 1.5 seconds. `get-state` is bounded at 3 seconds. The daemon restart is capped at one per connect attempt.

## Recovery rules

- A connect failure with `Auto ADB` off shows the error and stops. No retry loop.
- A connect failure with `Auto ADB` on lets the normal BLE probe ask for a fresh endpoint.
- Phone out of Wi-Fi range: `adb connect` fails with a same-network message. The next manual connect or on-demand task asks again.
- Disconnect while the BLE link is down: the local transport and daemon stop, but the phone keeps wireless debugging on because the CB04 write cannot land. The log says so.
- Phone screen off: a manual ADB request waits for the screen, then retries once when telemetry reports it on.

## Security

- Setup writes an 8-byte pair token over ADB. The Mac sends it as `0x07` on every GATT ready.
- If the phone has a token, every other CB04 control opcode (except the stateless `0x06` keepalive ping) is ignored until `0x07` matches.
- A phone set up manually with no token keeps the older open behavior.
- Commands are fixed strings and argument arrays. No user input is interpolated into a shell command.
- `adb connect` uses the phone-reported IPv4 address only. It never uses `0.0.0.0`.

## Performance rules

- No ADB work at launch.
- No `adb track-devices` unless a session is wanted.
- No polling loop in the phone service. The Mac asks, the phone answers.
- No BLE burst for CB04 `0x01`, because the Mac is already on GATT.
- The phone card does not run a battery receiver. It reads battery saver state only when the card refreshes.
- Thread pools keep a 60 second idle timeout.

## Versioning and updates

Both apps carry one version: name `0.0.54`, build `54`.

| File | Fields |
|------|--------|
| `android/src/main/AndroidManifest.xml` | `versionName="0.0.54"`, `versionCode="54"` |
| `mac/Resources/Info.plist` | `CFBundleShortVersionString` `0.0.54`, `CFBundleVersion` `54` |
| `SetupConfig` | `bundledAppVersionName` `"0.0.54"`, `bundledAppVersionCode` `54` |

`scripts/mac-build.sh` fails when any of these differ. The phone updates when its `versionCode` is lower than the bundled one, or when its CB07 `bld` build tag differs at the same `versionCode`.

## Acceptance tests

Link:

- Kill the phone app mid-sync. Mac re-detects in about 24 seconds and replays one parked op.
- Reinstall the phone app. Same recovery.
- Screen off plus battery saver. The link survives, and the keepalive catches a real drop.
- Phone out of range for 5 minutes. Link returns under a minute after return.
- Mac asleep for 1 hour, then wake. Link returns without a manual click.

ADB:

- Auto ADB off, fresh launch: no `adb` process exists.
- Auto ADB off: `Fetch Port` returns an endpoint, `Connect` reaches `device`, `Disconnect` leaves no adb process and turns phone wireless debugging off.
- Auto ADB on: the phone endpoint triggers one connect, not one per callback.
- APK update with ADB off: one temporary session opens and closes.
- APK update with ADB on: the existing session is reused, and the phone keeps wireless debugging on.
- Install kills the transport: close still disables phone wireless debugging and kills the daemon.
- Wi-Fi off: phone reports `NO_WIFI`, Mac shows the same-network error, no `0.0.0.0`.
- Stale route: `No route to host` with a reachable TCP port recovers with one daemon restart.
- Quit while connected: no orphan `adb` or `track-devices` process remains.

## Open items

- Multi-phone discovery. The first `0xADB0` peripheral still wins.
- mDNS fallback is not implemented and is not planned while Shizuku is the enablement path.
- `adb_wifi_enabled` and `service.adb.tls.port` are platform details. Every Android release since 11 has kept them, but they are not a public API.
