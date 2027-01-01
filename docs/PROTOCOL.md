# Wire protocol

Contract between apps. Sequences: [FLOWS.md](FLOWS.md). ADB lifecycle: [spec/adb-integration.md](../spec/adb-integration.md).

Status: current. Version only in trio files (`scripts/check-version.sh`).

## Transports

| Transport | Used for | Auth |
|-----------|----------|------|
| BLE GATT, service `ADBB0000-CB00-4400-8000-ADB0CB000001` | Discovery/clipboard/control/telemetry/notification frames | Pair-token, CB04 `0x07` |
| BLE L2CAP CoC | >1-GATT-read reads, images Wi-Fi-down | `X-Phone-Token` |
| LAN HTTP | Clipboard-pull, image/asset-transfer | `X-Phone-Token` |
| Wireless ADB TCP | Shell-task/APK-install | ADB pairing, `adb connect` |

Mac: GATT client. Phone: GATT server.

## Characteristics

| Type | Dir | UUID / ID | Payload | Notes |
|------|-----|-----------|---------|-------|
| Beacon | Phone→Mac | `0xADB0` | 6B `[IPv4 4B][port 2B BE]` | `LOW_POWER` sends `0.0.0.0:0` disconnected, stops-on-connect. Short `BALANCED`/`TX_POWER_HIGH` burst (live-endpoint) post-install/update/setup (`fast_advertise`), Bluetooth-on. Quick-Settings tile: display-only, never bursts |
| Latest clip | Phone→Mac | CB01 | UTF-8 | Read/notify on phone-copy. Clamp 16 KiB + ellipsis. >512 B read or >ATT-notify copy: phone sends 1-byte `0x00` once L2CAP-ready; Mac fetches `/clip/latest`. Else GATT-by-offset |
| History | Phone→Mac | CB02 | CBOR page | SQLite-backed history (1–7 day TTL, default 24 h); delta sync uses `GET /clip/history` over HTTP/L2CAP |
| Write clip | Mac→Phone | CB03 | UTF-8 | Write-with-response; disconnected: handover-banner staged |
| ADB control | Both | CB04 | Command byte, 7B status | Ops below. Read/notify `[status 1B][port 2B BE][ip 4B]` |
| Image sync | Both | CB05 | Binary frame | Notify `0x01` `[port 2B][size 4B][sha256 32B][psm 2B][seq 8B][last_copied_at_ms 8B]`. `0x03` `[port 2B][psm 2B][token UTF-8]` |
| Notification, media, name | Both | CB06 | CBOR, or `[0x80][seq][idx][total]` frames | Chunked >ATT-MTU (4-byte header, max-250 chunks). Subscribed while-connected (`0x0E`/`0x0F` ride even forwarding-off). Direct read: CBOR config-map |
| Telemetry | Phone→Mac | CB07 | CBOR map | Keys below |

`0x2902` enables notify: CB01/CB04/CB05/CB06/CB07.

| Key | Type | Meaning |
|-----|------|---------|
| `bat` | int | Battery % |
| `chg` | bool | Charging |
| `rng` | int | Ringer mode |
| `nc` | int | Active notifications |
| `name` | string | Phone name |
| `scr` | bool | Screen-interactive; drives screen-gate |
| `lck` | bool | Keyguard-locked (`KeyguardManager.isKeyguardLocked`); screen/unlock-updated |
| `fg` | string | Frontmost (latest-resumed) package; Usage-Access needed; screen-off: last-resumed |
| `prev` | string | Distinct package resumed before `fg` |
| `used` | array | Top 10 launchable apps by 7-day foreground usage: `[{pkg, label, min}]`, descending; omitted without Usage Access. Refreshed on start/SCREEN_ON/refreshAccess only (no polling). CB07 payloads larger than the ATT payload are split into `[0x80][seq][idx][total][chunk]` notifications and reassembled by the Mac; the phone emits the current snapshot when the Mac subscribes |
| `vc`, `ver`, `bld` | int, string, string | Version code/name, APK build tag |
| `perm` | map | `bt`/`notif`/`media`/`shizuku`/`overlay`/`listener`/`usage`/`battery` |
| `thm` | map | Material-You wallpaper RGB ints (`p`/`pd`/`pc`/`s`/`t`/`sf`); cached-both-sides until wallpaper-change |

## CB04 control opcodes

| Opcode | Direction | Payload | Action |
|--------|-----------|---------|--------|
| `0x01` | Mac→phone | `[0x01]` | Enable-wireless-ADB if-needed; resolve IP/port; notify |
| `0x02` | Mac→phone | `[0x02]` | Refresh-status/IP/port; no-toggle |
| `0x03` | Mac→phone | `[0x03]` | Wireless-debugging-off via-Shizuku |
| `0x04` | Mac→phone | `[0x04]` | ADB transport present. Card/tile update |
| `0x05` | Mac→phone | `[0x05]` | ADB transport absent. Card/tile update |
| `0x06` | Mac→phone | `[0x06]` | Ping: debug-log/return; no thread-hop/state-change |
| `0x07` | Mac→phone | `[0x07][8-byte token]` | Pair-proof; other ops ignored-until-match |
| `0x08` | Mac→phone | `[0x08]` | Open/wake phone-file-server; notify `[0x08][port 2B BE][ip 4B][token UTF-8]` |
| `0x09` | Mac→phone | `[0x09]` | Close-file-server |
| `0x0A` | Mac→phone | `[0x0A]` | Ask pending-shared-file-count; notify `[0x0A][count 1B]` |
| `0x0B` | Mac→phone | `[0x0B][UTF-8 path]` | Install `/sdcard`-relative APK (`pm install -r -g` via Shizuku, temp-deleted); notify `[0x0B][0x00]`/`[0x0B][0x01][error UTF-8]` |
| `0x0C` | Mac→phone | `[0x0C][0x01\|0x00]` | Mirror-stream state (`0x01`=live, `0x00`=off). `live->off`/GATT-drop-live: pause-media (`KEYCODE_MEDIA_PAUSE` fallback) |

Phone pushes `0x0A` GATT-connect/slot-change; Mac never polls.

CB04 status notify payload:

```text
[status 1B][port 2B big-endian][ip 4B]
```

| Value | Name | Meaning |
|-------|------|---------|
| `0x01` | `ACTIVE` | Wireless-debugging on; port listening |
| `0x02` | `READY` | Shizuku-usable; wireless-debugging-off/no-port |
| `0x03` | `NO_SHIZUKU_APP` | No Shizuku-compatible service/known-manager package |
| `0x04` | `SHIZUKU_STOPPED` | Installed-not-running |
| `0x05` | `SHIZUKU_NO_PERM` | Running; AdbBle-unauthorized |
| `0x06` | `NO_WIFI` | No reachable Wi-Fi IPv4 |
| `0x07` | `ERROR` | Enable/port-resolution failed |

Mac rejects `0.0.0.0`/port `0` pre-`adb connect`.

## CB05 image opcodes

| Opcode | Direction | Payload | Action |
|--------|-----------|---------|--------|
| `0x01` | Phone→Mac | `[0x01][port 2B][size 4B][sha256 32B][psm 2B][seq 8B][last_copied_at_ms 8B]` | Image-ready; Mac fetches HTTP/L2CAP |
| `0x02` | Mac→phone | `[0x02]` | Ask port/PSM/token |
| `0x03` | Phone→Mac | `[0x03][port 2B][psm 2B][token UTF-8]` | Server ready |
| `0x04` | Mac→phone | `[0x04][0 or 1]` | Screenshot-sync on/off |
| `0x05` | Mac→phone | `[0x05][0 or 1]` | Clipboard-image-sync on/off |

## CB06 opcodes

Mac to phone:

| Opcode | Action |
|--------|--------|
| `0x03` | Refresh-top-apps + foreground-app (`CB07`); broadcast-config |
| `0x04` | Reset stats for one app |
| `0x05` | Pin/unpin one app (`{h, pkg, pin}`); pinned apps count outside top-N |
| `0x06` | Update-config flags incl. `forwarding`/`clipRetentionHours`/`clearClipHistory`/`autoCopySharedImage`/`bleHighTxPower`/`eventEnabled`/`eventToken`/`eventTargetPkg` |
| `0x14` | Grant-permissions (Shizuku/Android-settings) |
| `0x15` | Clear active notifications |
| `0x16` | Report screen state |
| `0x17` | Send Mac name |
| `0x18` | Stream offer (local LAN-HTTP file `mime=video/*`, or link-timestamp hint `mime=text/html`). Body `url/title/pos/mime`; `pos`=resume-seconds (when `streamSendResumePos` is on). For `mime=text/html`, `title` carries Mac MediaRemote `playing.title`; phone cancels `STREAM_ID`, dedupes the companion CB03 link, verifies the fetched Open Graph title matches, and only then updates `LINK_ID` with `"Resume m:ss"` / `"Open · m:ss"` (plus YouTube `?t=<pos>s` on tap) |
| `0x19` | Stream offer cancelled |
| `0x1A` | Mac-media-state mirror (`track/artist/playing/pos/dur`/`clear`); Mac extrapolates `pos`→send-time, phone anchors playback-state at receive-time (clock-skew-safe) |
| `0x1B` | Send phone→Mac WebDAV endpoint (`ip/port/user/pass`, ADR-010); phone posts Copy-Host/Copy-Pass notification |
| `0x1C` | Tap notification (`nk`): phone fires the notification's `contentIntent` (opens app/chat, e.g. WhatsApp conversation) then cancels it, mimicking a shade tap. Mac pairs it with single-app mirror open for the same package |
| `0x1D` | Generic event bridge (`{t, d?}`, ADR-019): phone broadcasts `in.sj010.adbble.EVENT_RECEIVED` (scoped to `eventTargetPkg` if set; never includes `eventToken`) |

Phone to Mac:

| Opcode | Action |
|--------|--------|
| `0x01` | Notification |
| `0x06` | Notification batch |
| `0x07` | Notification delta |
| `0x08` | Notification removed |
| `0x09` | Call state (`ended` also sent, with `nk`, when a non-default-dialer `category=call` notification is removed — VoIP end-detection) |
| `0x0A` | Media state |
| `0x0B` | Screen state |
| `0x0C` | Low battery |
| `0x0E` | Mac-media transport (`cmd`=play/pause/next/prev) |
| `0x0F` | Opened-on-phone for local stream offers (Mac stops resume-cancel). Web link hints (`mime=text/html`) update `LINK_ID` directly and do not send `0x0F` |
| `0x10` | Generic event bridge emit (`{t, d?}`, ADR-019): relayed from `in.sj010.adbble.EVENT_EMIT` after enabled/token/topic/size/rate-limit checks |
| `0x20` | Config map |

## LAN HTTP routes

LAN/L2CAP share route table (`TransferRoutes`).

| Route | Method | Result |
|-------|--------|--------|
| `/clip/latest` | GET | Latest-clipboard text |
| `/clip/history` | GET | CBOR delta history page (`sinceSeq`, `sinceTs`, `limit`, optional `beforeTs`/`beforeSeq`) |
| `/clip/image` | GET | Clipboard image (`?sha=<sha256>` lookup; `&thumb=1` returns low-def ≤160px JPEG thumbnail) |
| `/clip/image` | POST | Image from Mac |
| `/app/*` | GET | App-icon/notification-image/contact-photo/album-art/link-preview |
| `/notif/active` | GET | Lazy CBOR array (cap 40) of currently visible active notifications for apps outside pinned/top forwarding; muted view-only (no `ri`/`mr`, no images) |
| `/fs/*` | GET/PUT/POST/DELETE | Mac WebDAV-mount storage verbs (ADR-007). `PUT /fs/raw`+`X-AdbBle-Share: 1`=app-to-app-send; phone: `Receiving · N%` ongoing-card, finished-files banner |
| `/share` | GET | JSON manifest (single Share-Sheet batch): `batch`=human-folder-name, `live`=Mac-connected-at-send, `items` (ADR-008) |
| `/share/<id>` | GET | Stream file to Mac; phone drops when fully sent |
| `/share/<id>` | DELETE | Drop staged share (widget/Live Activity Cancel/Reject, cancelled download) |

Auth: per-install asset-token `X-Phone-Token` or `t` query; `HttpAuth` constant-time. Token: 16 random hex bytes, generated first-use, BLE-sent (CB05 `0x03`).

Separate `MacStreamServer` (serves one local-offered-video file): ephemeral Wi-Fi-bound port, `GET|HEAD /stream/<token>/<name>` Range/206. Path-token=auth (no `X-Phone-Token`). Web-link hints (`mime=text/html`): serverless; phone cancels `STREAM_ID` and posts/updates `LINK_ID` with `"Resume m:ss"` / `"Open · m:ss"` + optional Open Graph preview.

Tap: phone (`ACTION_STREAM_OPEN`) sends `0x0F`, then launches standard external-player `ACTION_VIEW` (MX-Player-API adopted by mpv-android): `position` Int=`pos` ms; `title` (local files); `#t=<pos>` URI-fragment if `pos>0`. Ignoring players start 0:00.

## Pair token

Setup ADB-writes 16-hex-character token→phone. Mac sends 8 raw bytes (CB04 `0x07`) every GATT-ready, pre-other-ops. Phone ignores ops except stateless `0x06` until match. Manual-no-token-setup: older open behavior retained.

## Invariants

- Fixed UUIDs/opcode-layout; no-new characteristic/opcode if-existing.
- CB04 `0x06`: phone no work, only acks write.
- Screen-gate holds clip: no write/upload.
- `adb connect`: reported IPv4 only.
- Fixed shell-strings/arrays; no-Mac-interpolation.
