> Superseded by [spec/adb-integration.md](../../spec/adb-integration.md). Kept as history; the linked file is the contract both apps ship against.

# ADB Integration Lifecycle & State Machine

## Mac Header State Machine

Header ADB control exposes single next action from state:

| Condition | Action |
|-----------|--------|
| Fetch in flight | `Fetching Port…` (disabled) |
| Connect in flight | `Connecting…` (disabled) |
| ADB connected | `Disconnect` |
| Scan in flight | `Cancel Scan` |
| No GATT link | `Scan Phone` |
| Refresh in flight | `Refreshing…` (disabled) |
| Endpoint has port | `Connect` |
| Phone supports ADB | `Fetch Port` |
| Otherwise | `Refresh` |

- `Fetch Port` -> sends CB04 `0x01`, stores endpoint, no `adb connect`.
- `Connect` -> runs `adb connect ip:port`.
- `Disconnect` -> runs disconnect sequence.

## Flows

### Manual Flow (`Auto ADB` off)
1. `Fetch Port` -> CB04 `0x01` -> phone enables wireless ADB, notifies `ACTIVE` + IP/port.
2. Mac shows `Port ready`.
3. `Connect` -> `adb connect ip:port` -> verify `adb get-state` == `device`.
4. `Disconnect` -> close sequence.

Failed manual connect returns to `Fetch Port` (no silent refetch/reconnect).

### Automatic Flow (`Auto ADB` on)
- Beacon or CB04 `ACTIVE` with nonzero port -> `adb connect` if not connected/connecting.
- Failed auto connect may request fresh endpoint once (handles port change after app restart).
- Manual + on-demand sessions never interrupted by auto connect.

### On-Demand Flow (APK Update)
1. Link BLE if GATT down.
2. If ADB connected + `adb get-state` == `device` -> reuse session, keep open after task.
3. Else open temp session: CB04 `0x01` -> `adb connect` -> on fail, retry fresh endpoint once.
4. Run task.
5. Run disconnect sequence.

Install restarts phone app and can drop GATT before close: Mac waits up to 8s for link, then sends `0x03`. If link stays down, log notes wireless debugging stays on.

## Disconnect Sequence

1. Stop `adb track-devices`.
2. `adb disconnect ip:port`.
3. `adb kill-server` (intentional across all adb clients on Mac for memory + route-cache; see ADR-004).
4. Clear `isAdbConnected` + local state.
5. Send CB04 `0x05`.
6. Send CB04 `0x03` if GATT up (wireless debugging off).
7. Ignore auto-connect snapshots for 5s.

## Validation & Failure Handling

| Case | Behavior |
|------|----------|
| `adb devices` lists endpoint as `device` | Reuse |
| `adb devices` lists endpoint, `get-state` != `device` | Disconnect, then reconnect |
| `No route to host` + TCP probe succeeds | Kill daemon once, reconnect (stale route) |
| `No route to host` + TCP probe fails | Report same-network error; no daemon restart |
| `Connection refused` | Report phone Wi-Fi / wireless debugging error |
| Port `0` or host `0.0.0.0` | Reject before connect |
| Failure after command ran | Surface error; no task replay |
| Transport drops on its own | Stop tracking + kill daemon |
| Mac app quits while tracking | Kill daemon synchronously |

Bounds: TCP probe `1.5s`, `get-state` `3s`, daemon restart max `1` per connect attempt.
