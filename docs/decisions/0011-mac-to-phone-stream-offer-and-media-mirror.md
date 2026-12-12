# ADR-011: Mac to Phone Stream Offer and Media Mirror

## Status
Accepted

## Date
2026-12-12

## Context
Phone media already mirrors to the Mac: the Mac shows phone playback in its
media widget and sends transport commands back. The reverse direction did not
exist. Playback on the Mac (a local player file, or a video page in a browser
tab) could not be handed to the phone, and the phone had no media notification
for what the Mac was playing, so phone-side media keys and the lock screen did
nothing for Mac playback.

Constraints from the existing system:

- BLE is the control channel. Large bytes never ride BLE when LAN HTTP is
  available (clipboard images already stream that way).
- The phone stays cheap: no polling, no wake locks, no work in a BLE
  callback, and no permission prompts beyond what the service already holds.
- Reading the Mac's Now Playing state from a signed app returns nothing on
  recent macOS (MediaRemote is entitlement-gated), which is the same problem
  the phone-to-Mac bridge solved by feeding Mac Now Playing from the phone.

## Decision

### 1. One offer opcode, two content kinds

CB06 `0x18` offers content, `0x19` cancels it. The body carries
`url/title/pos/mime`. A local file gets a LAN HTTP URL; a web page gets its
own URL with `mime=text/html` and opens natively on the phone. No new
characteristic, UUID, or server framework: the Mac side is a small
`NWListener` server (`MacStreamServer`) with Range/206 support, bound to the
Wi-Fi IPv4 only while an offer is live.

`pos` is the resume position in seconds. Explicit CLI/control `posSec`
wins; otherwise, when the mirror info agrees the offered file/tab is what
is playing, the Mac's current `posSec` is sent for local files and web
pages alike (YouTube watch URLs also get `?t=<pos>s` stamped). The phone
banner shows "resume M:SS" when `pos > 0`.

### 2. The token is in the path, per offer

The stream route is `/stream/<token>/<name>` with a fresh random token per
offer. The phone's player opens the URL directly, so it cannot send the
per-install `X-Phone-Token` header the other LAN routes use. A per-offer
path token keeps the route unauthenticated-by-mistake impossible (wrong
token gets 404) without asking the player to do anything. The server stops
with the offer, so the exposure window is the offer's life: 2 minutes
untapped, re-armed per GET while tapped.

### 3. The tap goes through the service, so the Mac learns first

Every stream tap routes through `AdbPortService` (`ACTION_STREAM_OPEN`),
which sends CB06 `0x0F` (opened) before launching the player intent. Without
this, resuming playback on the Mac could cancel an auto offer and its server
while the phone player was still launching. Copy (web offers only; local
offers have no Copy action) does not open anything, so it sends
`0x0F {"dismissed":true}` instead and the Mac cancels the offer and stops
the server. Posting the banner, posting the mirror, and sending the
outbound frames all run on the existing handover executor, never on the BLE
binder thread or the phone UI thread (service intents land there). One
exception: the mirror `MediaSession` callback is registered with an
explicit main-Looper `Handler`, because executor threads have no Looper
and the no-arg `setCallback` NPEs there — an uncaught crash in the service
force-stops the process, which the Mac sees as a disconnect/reconnect loop.

The launch intent follows the MX Player external-player standard (adopted
verbatim by mpv-android): `ACTION_VIEW` with `position` (Int, ms) and
`title` extras, plus a `#t=<sec>` media fragment on the data URI for
browser/HTML5 players. Players that ignore the standard start at 0:00;
that is accepted — there is no cross-player resume API on Android.

### 4. Mac Now Playing is read by an event-only swift helper

`MediaRemoteSource` runs a long-lived `/usr/bin/swift` subprocess that
registers for MediaRemote change notifications and prints one JSON line per
change. The Apple-signed swift driver is not entitlement-gated the way a
signed app binary is, so it sees Now Playing state where the app cannot.
Commands ride its stdin. It runs only while the mirror or auto-handover is
on, respawns at most once per 5 s after a crash, and stays off if
`/usr/bin/swift` is missing. Position is extrapolated to send time on the
Mac (same clock as the sample); the phone anchors the playback state at
receive time. No cross-device clock math.

Bridge echo gate: `MacNowPlayingBridge` mirrors phone media into Mac Now
Playing, so MediaRemote reads it straight back. Emits matching the current
phone media state (title + artist) are gated to nil at the
`handleMediaRemoteInfo` entry — they must not be stashed as Mac media,
re-mirrored to the phone, or drive auto-handover play/pause edges.

### 5. Both features are opt-in toggles in Settings > Notification and Media

Smart Stream (auto stream handover) and Mirror Mac Media default off. They first shipped
on the Device tab next to the stream button; placement moved to the
Settings "Notification and Media" section (with the "Now: …" media subtitle),
while the manual stream button stays on the Device tab. Turning Auto off
withdraws an untapped auto offer. Turning Mirror on re-sends current playback
immediately. The manual stream button shows on the Device tab only while
the mirror has sent current Mac media (`macMediaState != nil` — Mirror on,
GATT live, non-call, non-echo, the same gate as the mirror send) or a
local stream is active, so Stop stays reachable when playback ends (a
local stream turns it into Stop; browser playback keeps it a plain
send-link button): each tap fetches one Now Playing sample for resume
offset and scans running players / browser tabs on demand. Amended
0.0.63: the always-shown button read as a playback indicator while idle;
visibility now rides existing observable state (event-only, no polling).

Auto-handover detection is event-only: `LocalMediaWatcher` listens for the
CoreAudio device-running flip and screen sleep (debounced), then looks once
at running players (`lsof`, one event, ~30 ms) or the active browser tab
(literal AppleScript strings, no interpolation). No timers, no polling.
Video-call sites and titles are excluded on both paths.

## Alternatives considered

### Push the file bytes over BLE or the existing asset server
- **Pros:** one transport.
- **Cons:** a film is gigabytes; BLE throughput makes it minutes of radio
  time, and the phone-side asset server is built for sending to the Mac, not
  serving files the Mac owns.
- **Rejected:** LAN HTTP Range streaming from the Mac is zero-copy and the
  player seeks natively.

### Reuse the per-install token header for the stream route
- **Cons:** stock Android players open the URL as-is and cannot add headers.
- **Rejected:** per-offer path token (decision 2).

### Read Now Playing in-process (`MPNowPlayingInfoCenter` / MediaRemote dlopen)
- **Pros:** no subprocess.
- **Cons:** returns nothing from a signed app on macOS 15.4+ (verified);
  the app would silently show no media.
- **Rejected:** swift helper subprocess (decision 4). Shortcut noted in
  code: needs Command Line Tools' swift; if missing, mirror logs
  unavailable and stays off.

### Poll the Mac for pause state and Now Playing
- **Rejected:** violates the no-polling rule both directions already keep.
  MediaRemote change notifications and the CoreAudio property listener are
  both event sources, so polling buys nothing.

### Put the toggles in Settings with the other preferences
- **Initially rejected** (Device tab placement shipped first), **later
  adopted**: toggles and the media subtitle now live in Settings > Notification
  and Media (decision 5, amended). The gated stream button (decision 5,
  amended 0.0.63) remains on the Device tab.

## Consequences

- Pause a Mac video with Smart Stream on, and a tap-to-stream
  notification appears on the phone. Resuming on the Mac withdraws an
  untapped offer. The same flow works manually from the Device tab stream
  button and from `adbble stream <path-or-url>` / `stream stop`.
- With Mirror Mac Media on, Mac playback (browser, Spotify, local players)
  shows as a native Android media notification; its controls round-trip over
  CB06 `0x0E`. The phone's own media session is filtered out of phone-to-Mac
  forwarding so the mirror never echoes back.
- New wire surface: CB06 `0x18`/`0x19`/`0x1A` (Mac to phone) and `0x0E`/`0x0F`
  (phone to Mac), plus the Mac-only `/stream/<token>/<name>` LAN route.
  Documented in PROTOCOL.md; no new characteristic or UUID.
- Costs: one optional swift subprocess while either toggle is on; one
  `lsof` scan per pause event; one LAN listener only during a live offer.
  Manual streaming with both toggles off costs neither.
- Known limits: browser tab reads cover six named browsers via AppleScript;
  self-hosted call rooms on unknown hosts can slip the host-list call guard
  (title guard is the backup); the mirror position extrapolates between
  MediaRemote change events, so long pauses between events can drift until
  the next event; resume-on-open depends on the phone player honoring the
  standard `position` extra / `#t=` fragment (decision 3) — players that
  ignore both, including some mpv forks, start at 0:00 and show no resume
  time beyond the banner text.
