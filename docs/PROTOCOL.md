# Wire protocol

The contract between the apps. Sequences in [FLOWS.md](FLOWS.md), ADB lifecycle in [spec/adb-integration.md](../spec/adb-integration.md).

Status: current. Version pinned only in trio files — see `scripts/check-version.sh`.

## Transports

| Transport | Used for | Auth |
|-----------|----------|------|
| BLE GATT, service `ADBB0000-CB00-4400-8000-ADB0CB000001` | Discovery, clipboard, control, telemetry, notification frames | Pair token, CB04 `0x07` |
| BLE L2CAP CoC | Reads too large for one GATT read, images when Wi-Fi is down | `X-Phone-Token` |
| LAN HTTP | Clipboard text pulls, image and asset transfer | `X-Phone-Token` |
| Wireless ADB TCP | Shell tasks, APK installs | ADB pairing and `adb connect` |

The Mac is the GATT client. The phone is the GATT server.

## Characteristics

| Type | Dir | UUID / ID | Payload | Notes |
|------|-----|-----------|---------|-------|
| Beacon | Phone to Mac | `0xADB0` | 6B `[IPv4 4B][port 2B BE]` | `LOW_POWER` sends `0.0.0.0:0` while disconnected, stops on connect. The service sends a short `BALANCED`/`TX_POWER_HIGH` burst with the live endpoint after install/update/setup (`fast_advertise`) and on Bluetooth-on; the Quick Settings tile is display-only and never bursts |
| Latest clip | Phone to Mac | CB01 | UTF-8 | Read, or notify on phone copy. Clamped to 16 KiB with an ellipsis. Above 512 B on a read, or above the ATT notify payload on a copy, the phone sends the 1-byte `0x00` marker once L2CAP is ready, and the Mac fetches `/clip/latest`. Otherwise GATT carries the text by offset |
| History | Phone to Mac | CB02 | `0x1E` delimited UTF-8 | Ring of 5 to 50 items (default 10), 16 KiB each. `0x1E` keeps multiline clips |
| Write clip | Mac to Phone | CB03 | UTF-8 | Write with response. Stages a handover banner when disconnected |
| ADB control | Both | CB04 | Command byte, 7B status | Ops below. Read or notify `[status 1B][port 2B BE][ip 4B]` |
| Image sync | Both | CB05 | Binary frame | Notify `0x01` `[port 2B][size 4B][sha256 32B][psm 2B]`. `0x03` `[port 2B][psm 2B][token UTF-8]` |
| Notification, media, name | Both | CB06 | CBOR, or `[0x80][seq][idx][total]` frames | Chunked above the ATT MTU, 4-byte header, at most 250 chunks. Stays subscribed while connected because `0x0E` and `0x0F` ride it even when forwarding is off. A direct read returns the CBOR config map |
| Telemetry | Phone to Mac | CB07 | CBOR map | Keys below |

Descriptor `0x2902` enables notify on CB01, CB04, CB05, CB06 and CB07.

| Key | Type | Meaning |
|-----|------|---------|
| `bat` | int | Battery percent |
| `chg` | bool | Charging |
| `rng` | int | Ringer mode |
| `nc` | int | Active notification count |
| `name` | string | Phone name |
| `scr` | bool | Screen interactive. Drives the screen gate |
| `lck` | bool | Keyguard lock state (`KeyguardManager.isKeyguardLocked`), updated on screen/unlock |
| `fg` | string | Frontmost (most recently resumed) package; needs Usage Access. Last-resumed while screen off |
| `prev` | string | Distinct package resumed before `fg` |
| `vc`, `ver`, `bld` | int, string, string | Version code, version name, APK build tag |
| `perm` | map | `bt`, `notif`, `media`, `shizuku`, `overlay`, `listener`, `usage`, `battery` |
| `thm` | map | Material You wallpaper RGB ints (`p`, `pd`, `pc`, `s`, `t`, `sf`); cached both sides until wallpaper changes |

## CB04 control opcodes

| Opcode | Direction | Payload | Action |
|--------|-----------|---------|--------|
| `0x01` | Mac to phone | `[0x01]` | Enable wireless ADB if needed, resolve IP and port, notify |
| `0x02` | Mac to phone | `[0x02]` | Refresh status, IP and port, no toggle |
| `0x03` | Mac to phone | `[0x03]` | Turn wireless debugging off through Shizuku |
| `0x04` | Mac to phone | `[0x04]` | Mac has an ADB transport. Updates card and tile |
| `0x05` | Mac to phone | `[0x05]` | Mac has no ADB transport. Updates card and tile |
| `0x06` | Mac to phone | `[0x06]` | Keepalive ping. Debug log and return, no thread hop, no state change |
| `0x07` | Mac to phone | `[0x07][8-byte token]` | Pair proof. Other control opcodes ignored until it matches |
| `0x08` | Mac to phone | `[0x08]` | Open or wake the phone file server; phone notifies `[0x08][port 2B BE][ip 4B][token UTF-8]` |
| `0x09` | Mac to phone | `[0x09]` | Close the phone file server |
| `0x0A` | Mac to phone | `[0x0A]` | Ask how many shared files wait; phone notifies `[0x0A][count 1B]` |
| `0x0B` | Mac to phone | `[0x0B][UTF-8 path]` | Install the APK at this `/sdcard`-relative path (phone `pm install -r -g` via Shizuku, temp file deleted); phone notifies `[0x0B][0x00]` or `[0x0B][0x01][error UTF-8]` |
| `0x0C` | Mac to phone | `[0x0C][0x01\|0x00]` | Mirror stream state (`0x01` = live, `0x00` = off). On `live -> off` or GATT drop while live, phone pauses active media (`KEYCODE_MEDIA_PAUSE` fallback) |

CB04 also carries fixed notify shapes: `[0x08][port 2B BE][ip 4B][token UTF-8]` for the file server, `[0x0A][count 1B]` for the share slot, and `[0x0B][status][error?]` for transfer-layer installs. The phone pushes `0x0A` on GATT connect and whenever the slot changes, so a reconnecting Mac never polls.

CB04 status notify payload:

```text
[status 1B][port 2B big-endian][ip 4B]
```

| Value | Name | Meaning |
|-------|------|---------|
| `0x01` | `ACTIVE` | Wireless debugging on, port listening |
| `0x02` | `READY` | Shizuku usable, wireless debugging off or no port yet |
| `0x03` | `NO_SHIZUKU_APP` | No Shizuku-compatible service or known manager package |
| `0x04` | `SHIZUKU_STOPPED` | Shizuku installed, not running |
| `0x05` | `SHIZUKU_NO_PERM` | Shizuku running, AdbBle not authorized |
| `0x06` | `NO_WIFI` | No reachable Wi-Fi IPv4 |
| `0x07` | `ERROR` | Enable or port resolution failed |

The Mac rejects `0.0.0.0` and port `0` before `adb connect`.

## CB05 image opcodes

| Opcode | Direction | Payload | Action |
|--------|-----------|---------|--------|
| `0x01` | Phone to Mac | `[0x01][port 2B][size 4B][sha256 32B][psm 2B]` | Image ready. Mac fetches over HTTP or L2CAP |
| `0x02` | Mac to phone | `[0x02]` | Ask for port, PSM and token |
| `0x03` | Phone to Mac | `[0x03][port 2B][psm 2B][token UTF-8]` | Server ready |
| `0x04` | Mac to phone | `[0x04][0 or 1]` | Screenshot sync on or off |
| `0x05` | Mac to phone | `[0x05][0 or 1]` | Clipboard image sync on or off |

## CB06 opcodes

Mac to phone:

| Opcode | Action |
|--------|--------|
| `0x03` | Refresh top apps, broadcast config |
| `0x04` | Toggle one app |
| `0x05` | Pin or unpin one app |
| `0x06` | Update config flags, including `forwarding` and `clipLimit` |
| `0x14` | Grant permissions, Shizuku or Android settings |
| `0x15` | Clear active notifications |
| `0x16` | Report screen state |
| `0x17` | Send Mac name |
| `0x18` | Stream offer (local file over LAN HTTP, or web link with `mime=text/html`); body `url/title/pos/mime` — `pos` is resume seconds: explicit CLI/control `posSec` if given, else the Mac's current playback position when the mirror info title matches the offered file/tab, else 0. YouTube watch URLs get `?t=<pos>s` stamped when `pos > 5` |
| `0x19` | Stream offer cancelled |
| `0x1A` | Mac media state mirror (`track/artist/playing/pos/dur`, or `clear`); Mac extrapolates `pos` to send time, phone anchors playback-state at receive time (clock-skew safe) |
| `0x1B` | Send phone→Mac WebDAV share endpoint (`ip/port/user/pass`, ADR-010); phone posts a notification with Copy Host / Copy Pass actions |

Phone to Mac:

| Opcode | Action |
|--------|--------|
| `0x01` | Notification |
| `0x06` | Notification batch |
| `0x07` | Notification delta |
| `0x08` | Notification removed |
| `0x09` | Call state |
| `0x0A` | Media state |
| `0x0B` | Screen state |
| `0x0C` | Low battery |
| `0x0E` | Mac media transport command (`cmd` = play/pause/next/prev) |
| `0x0F` | Stream offer opened on phone (Mac stops resume-cancel); body `{"dismissed":true}` when the user copies a web offer instead of opening it (web offers only — local offers have no Copy action; Mac cancels the offer and stops its server) |
| `0x20` | Config map |

## LAN HTTP routes

LAN and L2CAP share one route table (`TransferRoutes`).

| Route | Method | Result |
|-------|--------|--------|
| `/clip/latest` | GET | Latest clipboard text |
| `/clip/history` | GET | Delimited history |
| `/clip/image` | GET | Current clipboard image |
| `/clip/image` | POST | Image from the Mac |
| `/app/*` | GET | App icon, notification image, contact photo, album art, link preview |
| `/fs/*` | GET/PUT/POST/DELETE | Phone storage verbs used by the Mac WebDAV mount (ADR-007). A `PUT /fs/raw` carrying `X-AdbBle-Share: 1` is an app-to-app send: the phone shows `Receiving · N%` on the ongoing card and banners the finished files. |
| `/share` | GET | JSON manifest of the phone's single Share Sheet batch: `batch` (human folder name), `live` (Mac was connected at send time) and `items` (ADR-008) |
| `/share/<id>` | GET | Streams one shared file to the Mac; the phone drops it once fully sent |
| `/share/<id>` | DELETE | Drops one staged share (pill Cancel/Reject or a cancelled download) |

Auth is the per-install asset token in `X-Phone-Token`, or the `t` query parameter. `HttpAuth` compares it in constant time. The token is 16 random bytes in hex, generated on first use, sent over BLE in CB05 `0x03`.

Separate from this table, the Mac's `MacStreamServer` serves one offered local video file on its own ephemeral Wi-Fi-bound port: `GET|HEAD /stream/<token>/<name>` with HTTP Range/206. The per-offer random token in the path is the auth (no `X-Phone-Token`); web-link offers (`mime=text/html`) use no server — the phone opens the URL directly (its banner may gain a silent link-preview thumbnail upgrade, same as clipboard links).

On tap, the phone service (`ACTION_STREAM_OPEN`) sends `0x0F` first, then launches a standard external-player intent (`ACTION_VIEW`, MX Player API as adopted by mpv-android): `position` Int extra = `pos` in ms and `title` extra for local files, plus a `#t=<pos>` media fragment on the data URI when `pos > 0`. Players ignoring the standard start at 0:00.

## Pair token

Setup writes a 16-hex-character token to the phone over ADB. The Mac sends the 8 raw bytes as CB04 `0x07` on every GATT ready, before other control opcodes. The phone ignores every control opcode except the stateless `0x06` ping until the token matches. A phone set up manually with no token keeps the older open behavior.

## Invariants

- Fixed UUIDs and opcode layout. No new characteristic or opcode when one exists.
- CB04 `0x06` does no work on the phone. It only acks the write.
- No write or upload while the screen gate holds a clip.
- `adb connect` uses the reported IPv4 only.
- Shell commands are fixed strings and arrays. Nothing from the Mac is interpolated.
