# ADR-011: Mac to Phone Stream Offer and Media Mirror

## Status
Accepted (browser-tab reading and copied-link split amended by [ADR-017](0017-browser-link-timestamps-without-applescript.md))

## Date
2026-12-12

## Context
Phone→Mac media mirror exists (Mac widget shows phone playback, transport returns). Reverse missing: Mac playback (local file, browser video) cannot hand to phone. No phone media notification for Mac playback, phone keys/lock screen useless there.

Constraints: BLE control only, large bytes LAN HTTP when available (clipboard images already). Phone cheap: no polling/wake locks/BLE-callback work, no new permission prompts. Signed Mac app reads Now Playing as nothing on recent macOS (MediaRemote entitlement-gated), same problem phone→Mac bridge solved feeding Mac Now Playing from phone.

## Decision

### 1. One offer opcode, two content kinds

CB06 `0x18` offer, `0x19` cancel. Body `url/title/pos/mime`. Local file: LAN HTTP URL (`mime=video/*`). Web video link hint (`mime=text/html`): cancels `STREAM_ID` and updates `LINK_ID` directly with `"Resume m:ss"` / `"Open · m:ss"` instead of posting a second banner. No new characteristic/UUID/framework. Mac `NWListener` `MacStreamServer`, Range/206, Wi-Fi IPv4 only while local offer live.

`pos` seconds resume (gated on `streamSendResumePos` on Mac). CLI/control `posSec` wins. Else mirror agrees file/tab playing: Mac current `posSec` (YouTube watch/youtu.be URLs stamp `?t=<pos>s` when `pos>5`). Local banner shows `"resume M:SS"`; link notification shows `"Resume m:ss"` / `"Open · m:ss"`.

### 2. The token is in the path, per offer

Route `/stream/<token>/<name>`, fresh random token/offer. Phone player opens URL directly, cannot send per-install `X-Phone-Token` header other LAN routes use. Path token: wrong token 404, unauthenticated-by-mistake impossible, player does nothing. Server stops with offer. Window = offer life: `streamOfferTTLMinutes` (default 2 min) untapped, re-armed per GET (`streamIdleMinutes`, default 5 min) tapped.

### 3. The tap goes through the service, so the Mac learns first

Taps route `AdbPortService` (`ACTION_STREAM_OPEN`). Sends CB06 `0x0F` opened before player intent. Else Mac resume could cancel auto offer/server mid-launch. Copy (web only, local offers none) opens nothing: sends `0x0F {"dismissed":true}`, Mac cancels, stops server. Banner, mirror post, outbound frames on handover executor. Never BLE binder/UI thread (intents land there). Exception: mirror `MediaSession` callback explicit main-Looper `Handler`. Executor threads lack Looper, no-arg `setCallback` NPEs. Uncaught service crash force-stops process. Mac sees disconnect/reconnect loop.

Intent: MX Player standard (mpv-android verbatim). `ACTION_VIEW`, `position` Int ms, `title` extras, `#t=<sec>` fragment data URI (browser/HTML5). Ignoring players start 0:00. Accepted: no cross-player Android resume API.

### 4. Mac Now Playing is read by an event-only swift helper

`MediaRemoteSource`: long-lived `/usr/bin/swift` subprocess, MediaRemote change notifications, one JSON line/change. Signed swift driver not entitlement-gated like signed app binary, sees state app cannot. Stdin commands. Runs only mirror/auto-handover on. Respawn ≤ once/5 s crash. Off if `/usr/bin/swift` missing. Mac extrapolates position to send time (sample clock). Phone anchors at receive. No cross-device clock math.

Echo gate: `MacNowPlayingBridge` mirrors phone media → Mac Now Playing, MediaRemote reads back. Title+artist matching current phone state gated nil at `handleMediaRemoteInfo` entry. Never stash as Mac media, re-mirrored, or auto-handover edges.

### 5. Split settings across Stream and Notifications & Media

Amended (`9faafb6`): Smart Stream moved to its own **Stream** pane (local video files only, with configurable `streamOfferTTLMinutes`, `streamIdleMinutes`, `streamCancelOnResume`, and `streamSendResumePos`). Mirror Mac Media moved under **Notifications & Media**. Device tab stream button shows only when `isLocalStreamActive || isLocalMediaPlaying` (local players only, not browsers). Copied browser video links route through the clipboard-link notification (`LINK_ID`) with YouTube `?t=Ns` stamping or a `0x18` `mime=text/html` `"Resume m:ss"` / `"Open · m:ss"` hint.

Auto-handover event-only: `LocalMediaWatcher` CoreAudio device-running flip + screen sleep (debounced) → one look at local players (`lsof`, ~30 ms). No timers/polling.

## Alternatives considered

### Push the file bytes over BLE or the existing asset server
One transport. Film gigabytes, BLE minutes radio. Asset server serves phone→Mac, not Mac-owned files. Rejected: LAN HTTP Range zero-copy, native player seek.

### Reuse the per-install token header for the stream route
Stock players open URL as-is, cannot add headers. Rejected: per-offer path token (decision 2).

### Read Now Playing in-process (`MPNowPlayingInfoCenter` / MediaRemote dlopen)
No subprocess. Signed app macOS 15.4+ returns nothing (verified), silently no media. Rejected: swift helper (decision 4). Code shortcut: needs Command Line Tools swift, missing → mirror logs unavailable, stays off.

### Poll the Mac for pause state and Now Playing
Rejected: breaks no-polling both directions. MediaRemote notifications, CoreAudio listener are events. Polling buys nothing.

### Put the toggles in Settings with the other preferences
Initially rejected (Device shipped first), later adopted: Settings > Notification and Media (decision 5 amended). Gated button Device tab (decision 5, amended 0.0.63).

## Consequences

- Smart Stream on, Mac video paused → phone tap-to-stream notification. Mac resume withdraws untapped offer. Manual: Device button, `adbble stream <path-or-url>` / `stream stop`.
- Mirror Mac Media on: Mac playback (browser, Spotify, local) → native Android notification. Controls CB06 `0x0E` round-trip. Phone session filtered from phone→Mac forwarding, no echo.
- Wire: CB06 `0x18`/`0x19`/`0x1A` Mac→phone, `0x0E`/`0x0F` phone→Mac, `/stream/<token>/<name>` Mac-only LAN. PROTOCOL.md documented. No characteristic/UUID.
- Costs: optional swift subprocess (either toggle on), one `lsof`/pause event, LAN listener live offer only. Both toggles off + manual: neither.
- Limits: copied-link timestamp verification sends MediaRemote `title` + `posSec` over `0x18` `mime=text/html` (no AppleScript; works on Safari, Chromium, and Gecko browsers). Android verifies the page's Open Graph title (treating bare site/host titles as uninformative) before keeping `"Resume m:ss"` / `"Open · m:ss"` or appending YouTube `?t=Ns`. Position extrapolates between events, long gaps drift. Resume needs player honoring `position`/`#t=` (decision 3). Ignorers incl. some mpv forks start 0:00, banner only. Those players still receive the stream, so playback works, only the resume offset is lost for that playback session.
