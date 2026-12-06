> Superseded by [spec/adb-integration.md](../../spec/adb-integration.md). Kept as history; the linked file is the contract both apps ship against.

# ADB Integration Spec

Status: historical snapshot at `0.0.50` build `50`
Owners: Mac (`mac/`), Android (`android/`)
Refs: [ADR-003](../../docs/decisions/0003-adb-endpoint-over-ble-not-mdns.md), [ADR-004](../../docs/decisions/0004-mac-owned-adb-lifecycle.md), [ADR-005](../../docs/decisions/0005-shizuku-for-wireless-adb.md)

## Scope

In:
- Endpoint discovery over BLE GATT (`0xADB0`)
- Wireless debugging toggle + port resolution on phone
- Mac ADB transport lifecycle, validation, retries, teardown
- On-demand ADB for Android APK update
- Version + update coupling

Out:
- Runtime USB ADB management (Mac setup wizard handles initial USB/wireless install + pairing)
- Multi-phone runtime links (first `0xADB0` peripheral wins)
- Forwarding arbitrary port/device to another host
- mDNS discovery (see ADR-003)

## Roles

| Side | Owns |
|------|------|
| Mac | BLE scan, GATT connect, retry/liveness, `adb connect`, transport validation, `adb kill-server`, ADB demand decisions |
| Phone | CB04 replies, Shizuku + Wi-Fi checks, `adb_wifi_enabled` toggle, live port resolution, status + endpoint notify |

Phone never initiates ADB connect. Mac never toggles wireless debugging without CB04 req.

## Transport Independence

ADB = separate TCP transport. GATT link never opens/closes/restarts ADB.
- GATT connect -> no `adb connect`
- GATT drop -> no `adb disconnect` (live ADB stays up)
- ADB drop -> no GATT teardown
- Mac launch -> no `adb` daemon start

Only auto-connect = `Auto ADB` opt-in, triggered only when phone reports usable endpoint.

## Security

- Setup writes 8-byte pair token over ADB; Mac sends CB04 `0x07` on every GATT ready.
- If phone holds token -> all CB04 control opcodes except stateless `0x06` ping ignored until `0x07` matches.
- Manual setup with no token keeps open behavior.
- Shell cmds use fixed strings + arg arrays; zero user input interpolated.
- `adb connect` uses phone-reported IPv4 only; never `0.0.0.0` or port `0`.

## Performance Rules

- Zero ADB work at launch.
- No `adb track-devices` unless session wanted.
- Zero polling loops in phone service (Mac asks, phone answers).
- No BLE burst for CB04 `0x01` (Mac already on GATT).
- Phone card reads battery saver state on refresh only (no receiver).
- Thread pools keep 60s idle timeout.

## Versioning & Updates

Both apps match `0.0.50` build `50`:

| File | Fields |
|------|--------|
| `android/src/main/AndroidManifest.xml` | `versionName="0.0.50"`, `versionCode="50"` |
| `mac/Resources/Info.plist` | `CFBundleShortVersionString` `0.0.50`, `CFBundleVersion` `50` |
| `SetupConfig` | `bundledAppVersionName` `"0.0.50"`, `bundledAppVersionCode` `50` |

`scripts/mac-build.sh` fails on mismatch. Phone updates when `versionCode` < bundled, or same `versionCode` + different CB07 `bld` tag.

## Open Items

- Multi-phone discovery (first `0xADB0` peripheral wins).
- mDNS fallback unplanned while Shizuku handles enablement.
- `adb_wifi_enabled` + `service.adb.tls.port` = non-public platform details (present since Android 11).
