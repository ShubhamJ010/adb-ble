> Superseded by [spec/adb-integration.md](../../spec/adb-integration.md). Kept as history; the linked file is the contract both apps ship against.

# ADB Integration Acceptance Criteria

## BLE Link & Recovery

- Kill phone app mid-sync -> Mac re-detects ~24s, replays 1 parked op.
- Reinstall phone app -> same recovery.
- Screen off + battery saver -> link holds; 12s/4s ping catches real drop.
- Phone out of range 5m -> reconnects `< 1m` on return.
- Mac sleep 1h + wake -> link returns without manual click.

## ADB Transport

- `Auto ADB` off, fresh launch -> 0 `adb` processes.
- `Auto ADB` off: `Fetch Port` returns endpoint -> `Connect` reaches `device` -> `Disconnect` leaves 0 `adb` processes + phone wireless debugging off.
- `Auto ADB` on: phone endpoint triggers 1 connect (not 1 per callback).
- APK update with ADB off -> 1 temp session opens + closes cleanly.
- APK update with ADB on -> existing session reused; phone keeps wireless debugging on.
- Install kills transport -> close still disables phone wireless debugging + kills daemon.
- Wi-Fi off -> phone reports `NO_WIFI`; Mac shows same-network error; never `0.0.0.0`.
- Stale route -> `No route to host` with reachable TCP port recovers via 1 daemon restart.
- Quit while connected -> 0 orphan `adb` or `track-devices` processes.
