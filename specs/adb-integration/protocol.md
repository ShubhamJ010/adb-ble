> Superseded by [spec/adb-integration.md](../../spec/adb-integration.md). Kept as history; the linked file is the contract both apps ship against.

# ADB Integration Protocol (CB04 / Discovery)

## Discovery

Phone advertises `0xADB0` service (`ADBB0000-CB00-4400-8000-ADB0CB000001`).
On GATT ready -> Mac reads `CB04` + `CB07`.

Passive beacon payload: `[IPv4 4B][port 2B BE]`
- `0.0.0.0:0` -> no active endpoint ("no ADB yet", not error).

## CB04 Write Opcodes (Mac -> Phone)

Characteristic: `…CB04…` in service `ADBB0000-CB00-4400-8000-ADB0CB000001`.

| Opcode | Payload | Action |
|--------|---------|--------|
| `0x01` | `[0x01]` | Enable wireless debugging if needed, resolve IP + port, notify result |
| `0x02` | `[0x02]` | Refresh status, IP, port without toggling wireless debugging |
| `0x03` | `[0x03]` | Disable wireless debugging via Shizuku |
| `0x04` | `[0x04]` | Mac holds ADB transport -> update phone card + tile |
| `0x05` | `[0x05]` | Mac holds no ADB transport -> update phone card + tile |
| `0x06` | `[0x06]` | Keepalive ping. Debug log + return. Zero thread hop or state change |
| `0x07` | `[0x07][8-byte token]` | Pair proof. Phone ignores other control opcodes until token matches |

## CB04 Notify Payload (Phone -> Mac)

```text
[status 1B][port 2B big-endian][ip 4B]
```

| Value | Name | Meaning |
|-------|------|---------|
| `0x01` | `ACTIVE` | Wireless debugging on + port listening |
| `0x02` | `READY` | Shizuku usable; wireless debugging off or no port yet |
| `0x03` | `NO_SHIZUKU_APP` | Shizuku not installed |
| `0x04` | `SHIZUKU_STOPPED` | Shizuku installed, not running |
| `0x05` | `SHIZUKU_NO_PERM` | Shizuku running, AdbBle lacks permission |
| `0x06` | `NO_WIFI` | No reachable Wi-Fi IPv4 |
| `0x07` | `ERROR` | Enable or port resolution failed |

Mac invariant: never connect to `0.0.0.0` or port `0`.

## Phone Endpoint Resolution

On `0x01` (off GATT callback thread):
1. Check Shizuku binder alive.
2. Check AdbBle holds Shizuku permission.
3. Check Wi-Fi transport + non-zero IPv4 exist.
4. Read `Settings.Global.adb_wifi_enabled`.
5. If off -> set `1` via Shizuku. If on with no port -> toggle off + on once.
6. Query live listening port via Shizuku:
   - `getprop service.adb.tls.port`
   - `netstat -tlnp`
   - `/proc/net/tcp` + `/proc/net/tcp6`
7. Re-check Wi-Fi IPv4; if gone -> publish `NO_WIFI`, leave ADB off.
8. Publish `ACTIVE` (IP + port) or `ERROR` if no port.

`AdbPortResolver` rejects ports `< 1025`, excluded port `51114`, and sockets owned by other named processes (pure parse, unit-tested).
`0x02` runs steps 1 to 4 and the port query without enabling or toggling.
