# ADB integration spec

Status: current for `0.0.54` build `54`
Owners: Mac app (`mac/`), Android app (`android/`)
Related: [ADR-003](../docs/decisions/0003-adb-endpoint-over-ble-not-mdns.md), [ADR-004](../docs/decisions/0004-mac-owned-adb-lifecycle.md), [ADR-005](../docs/decisions/0005-shizuku-for-wireless-adb.md)

## Scope

Wireless ADB discovery/lifecycle on phone.

In scope:

- Endpoint discovery over BLE GATT.
- Enable/disable wireless debugging on phone.
- Mac transport lifecycle, validation, retries, cleanup.
- On-demand ADB for Android update.
- Version/update coupling.

Out of scope:

- Runtime USB management (wizard: initial install/pairing).
- Multi-phone runtime links. Discovery takes first `0xADB0` peripheral.
- Arbitrary port/device forwarding.
- mDNS discovery. See ADR-003.

## Roles

| Side | Owns |
|------|------|
| Mac | Scan, GATT connect, retry, liveness, `adb connect`, validation, daemon kill, ADB need decision |
| Phone | CB04, Shizuku/Wi-Fi checks, `adb_wifi_enabled`, live port, status/endpoint |

Phone never self-connects ADB. Mac never toggles wireless debugging without CB04 request.

## Transport independence

ADB is separate TCP transport. GATT never opens, closes, or restarts it.

- GATT connect: no `adb connect`.
- GATT drop: no `adb disconnect`. Live ADB stays up.
- ADB drop: GATT stays up.
- Launch: Mac never starts adb daemon.

Only auto connect: `Auto ADB`, usable endpoint only.

## Discovery

Phone advertises `0xADB0`. Post-GATT, Mac reads CB04/CB07. CB04: capability, endpoint.

Beacon: `[IPv4 4B][port 2B BE]`. Zeroed (`0.0.0.0:0`): no endpoint, "no ADB yet", not error.

## CB04 protocol

Characteristic `…CB04…`, service `ADBB0000-CB00-4400-8000-ADB0CB000001`.

One opcode byte, except `0x07` (+8-byte token).

| Opcode | Direction | Payload | Meaning |
|--------|-----------|---------|---------|
| `0x01` | Mac→phone | `[0x01]` | Enable wireless debugging if needed, resolve IP/port, notify result |
| `0x02` | Mac→phone | `[0x02]` | Refresh status/IP/port, no toggle |
| `0x03` | Mac→phone | `[0x03]` | Disable wireless debugging via Shizuku |
| `0x04` | Mac→phone | `[0x04]` | ADB transport present. Update phone card/tile |
| `0x05` | Mac→phone | `[0x05]` | No ADB transport. Update phone card/tile |
| `0x06` | Mac→phone | `[0x06]` | Keepalive ping. Phone debug-logs, returns. No thread hop/state change |
| `0x07` | Mac→phone | `[0x07][8-byte token]` | Pair proof. Other control opcodes ignored until match |

Phone notify, CB04:

```text
[status 1B][port 2B big-endian][ip 4B]
```

Status values:

| Value | Name | Meaning |
|-------|------|---------|
| `0x01` | ACTIVE | Wireless debugging on, port listening |
| `0x02` | READY | Shizuku usable, wireless debugging off/no port yet |
| `0x03` | NO_SHIZUKU_APP | No Shizuku-compatible service/recognized manager package |
| `0x04` | SHIZUKU_STOPPED | Shizuku installed, not running |
| `0x05` | SHIZUKU_NO_PERM | Shizuku running, AdbBle lacks permission |
| `0x06` | NO_WIFI | No reachable Wi-Fi address |
| `0x07` | ERROR | Enable/port resolution failed |

Mac must never use `0.0.0.0` host or port `0`.

## Phone endpoint resolution

On `0x01`, phone runs order below, off GATT callback thread:

1. Shizuku binder alive.
2. AdbBle has Shizuku permission.
3. Wi-Fi transport exists, non-zero IPv4 available.
4. Read `Settings.Global.adb_wifi_enabled`.
5. Off: set `1` via Shizuku. On but no port answers: toggle off/on once.
6. Resolve live port via Shizuku:
   - `getprop service.adb.tls.port`
   - `netstat -tlnp`
   - `/proc/net/tcp`, `/proc/net/tcp6`
7. Re-check Wi-Fi. Gone: publish `NO_WIFI`, leave ADB off.
8. Publish `ACTIVE` IP/port, else `ERROR`.

`AdbPortResolver` rejects <`1025`, `51114`, other-process sockets. Pure parse, unit tested.

`0x02` repeats steps 1-4 plus port query. No enable/toggle.

## Mac state machine

Header ADB control: one state-computed next action:

| Condition | Action |
|-----------|--------|
| Fetch in flight | `Fetching Port…`, disabled |
| Connect in flight | `Connecting…`, disabled |
| ADB connected | `Disconnect` |
| Scan in flight | `Cancel Scan` |
| No GATT link | `Scan Phone` |
| Refresh in flight | `Refreshing…`, disabled |
| Endpoint has port | `Connect` |
| Phone supports ADB | `Fetch Port` |
| Otherwise | `Refresh` |

`Fetch Port`: CB04 `0x01`, store endpoint. `Connect`: `adb connect ip:port`. `Disconnect`: close sequence.

## Manual flow, Auto ADB off

1. `Fetch Port` sends `0x01`.
2. Phone enables wireless debugging, returns `ACTIVE` IP/port.
3. Mac shows `Port ready`.
4. `Connect` runs `adb connect`.
5. Mac verifies `adb get-state` = `device`.
6. `Disconnect` closes.

Failed manual connect: back to `Fetch Port`. No silent refetch/reconnect, except persisted `AdbEndpointCache` (fresh port once if stale).

## Automatic flow, Auto ADB on

- Beacon/CB04 `ACTIVE`, nonzero port: `adb connect` if not connected/connecting.
- Failed auto connect may request fresh endpoint once (port changed after restart).
- Auto connect never interrupts manual/on-demand sessions.

## On-demand flow

Needed ADB, not kept open. Only task: bundled Android install.

1. BLE link if GATT down.
2. Reuse only if IP matches BLE phone, ADB-read hardware identity matches setup-saved phone, `adb get-state`=`device`. Identity via ADB only, none over BLE.
3. Else fresh session:
   - CB04 `0x01`
   - `adb connect`
   - Failure: ask once more, reconnect (no `adb kill-server` if `CB04 0x01` failed before touching `adb`)
4. Run task.
5. Close:
   - `adb disconnect`
   - `adb kill-server`
   - stop `adb track-devices`
   - clear `isAdbConnected`
   - CB04 `0x05`
   - CB04 `0x03` off
   - ignore auto connect 5 seconds

Install restarts app, may drop GATT pre-close. Wait ≤8 seconds, send `0x03`. No return: log wireless debugging stays on.

## Disconnect sequence

1. Stop `adb track-devices`.
2. `adb disconnect ip:port`.
3. `adb kill-server`.
4. Clear local state.
5. CB04 `0x05`.
6. CB04 `0x03` if GATT up.
7. Ignore auto connect 5 seconds.

`kill-server` stops all clients' daemon. Intentional (memory/route-cache). ADR-004.

## Validation and failure handling

| Case | Behavior |
|------|----------|
| `adb devices` = `device` | Reuse |
| Listed, `get-state` not `device` | Disconnect, reconnect |
| `No route to host`, TCP port answers | Kill daemon once, reconnect. Stale route |
| `No route to host`, TCP port silent | Same-network error. No restart |
| `Connection refused` | Phone Wi-Fi/wireless debugging error |
| Port `0`/`0.0.0.0` | Reject pre-connect |
| Failure after command ran | Surface error. No task replay |
| Transport vanishes alone | Stop tracking, kill daemon |
| Quit while tracking | Kill daemon synchronously |

Bounds: TCP 1.5s, `get-state` 3s, restart ≤1/attempt.

## Recovery rules

- `Auto ADB` off connect failure: show error, stop. No retry loop.
- `Auto ADB` on connect failure: BLE probe requests fresh endpoint.
- Out of range: same-network `adb connect` failure. Next manual/on-demand retries.
- BLE-down disconnect: transport/daemon stop, phone wireless debugging stays on (CB04 cannot land). Logged.
- Screen off: manual request waits, retries once on telemetry-on.

## Security

- Setup: 8-byte token over ADB. Mac sends `0x07` each GATT ready.
- Token present: CB04 controls ignored until `0x07` matches, except `0x06` ping.
- Manual setup, no token: older open behavior.
- Fixed strings/arrays. No user input in shell commands.
- `adb connect`: phone IPv4 only, never `0.0.0.0`.

## Performance rules

- No ADB work at launch.
- No `adb track-devices` unless session wanted.
- Phone service: no polling. Mac asks, phone answers.
- No BLE burst for CB04 `0x01`. Mac already on GATT.
- Phone card: no battery receiver, saver read on refresh only.
- Thread pools: 60 second idle timeout.

## Versioning and updates

Both apps: name `0.0.54`, build `54`.

| File | Fields |
|------|--------|
| `android/src/main/AndroidManifest.xml` | `versionName="0.0.54"`, `versionCode="54"` |
| `mac/Resources/Info.plist` | `CFBundleShortVersionString` `0.0.54`, `CFBundleVersion` `54` |
| `SetupConfig` | `bundledAppVersionName` `"0.0.54"`, `bundledAppVersionCode` `54` |

`scripts/mac-build.sh` fails on mismatch. Update if `versionCode` <bundled, or CB07 `bld` differs at same code.

## Acceptance tests

Link:

- Kill phone app mid-sync: re-detect ~24 seconds, replay one parked op.
- Reinstall phone app: same recovery.
- Screen off + battery saver: link survives, keepalive catches drop.
- Out of range 5 minutes: return <1 minute after return.
- Mac asleep 1 hour, wake: return, no manual click.

ADB:

- Auto off, fresh launch: no `adb` process.
- Auto off: `Fetch Port`→endpoint, `Connect`→`device`, `Disconnect`→no process, debugging off.
- Auto on: endpoint triggers one connect, not per callback.
- APK update, ADB off: one temporary session.
- APK update, ADB on: reuse session, wireless debugging stays on.
- Install kills transport: close still disables debugging, kills daemon.
- Wi-Fi off: `NO_WIFI`, same-network error, no `0.0.0.0`.
- Stale route: `No route to host` + reachable TCP recovers, one restart.
- Quit connected: no orphan `adb`/`track-devices` remains.

## Open items

- Multi-phone: first `0xADB0` peripheral wins.
- mDNS fallback: unimplemented, unplanned while Shizuku enables.
- `adb_wifi_enabled`, `service.adb.tls.port`: platform details, kept since 11, not public API.
