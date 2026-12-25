# Troubleshooting

Log first: Mac link/ADB/transfer events; phone logcat `AdbPortService`/`BleClipboardServer`.

## The Mac does not find the phone

- `adb not found`: install platform-tools/set `ADB`.
- App running? `adb shell am start-foreground-service in.sj010.adbble/.service.AdbPortService`.
- Bluetooth on both; Mac Bluetooth-permission: System Settings.
- Phone advertises disconnected-only. Another GATT client holds beacon off.
- Vanished-undisconnected Mac: stale client; 60 s watchdog drops/resumes `0xADB0`.

## The link drops and reconnects late

Expected, not fault:

- Half-open: caught after 3 missed pings (~35 s).
- Backoff 1/2/5/10/30/60 s, then 60 s slow-probe. Never stops.
- Failed clip/image op: parked once, replayed post-reconnect; second failure reported.

Post-sleep: wake. App-Nap off while link wanted; idle-system-sleep still applies.

## `Fetch Port` fails

| Status | Meaning | Fix |
|--------|---------|-----|
| `READY` | Shizuku usable; wireless-debugging off | `Fetch Port` again; `Connect` on-port |
| `NO_SHIZUKU_APP` | No Shizuku/Sui detected | Install-Shizuku/start-Sui (live-API-detected) |
| `SHIZUKU_STOPPED` | Installed-not-running | Start-Shizuku; `Fetch Port` |
| `SHIZUKU_NO_PERM` | AdbBle unauthorized | Authorize-in-Shizuku |
| `NO_WIFI` | No reachable Wi-Fi IPv4 | Join-Wi-Fi; retry |
| `ERROR` | Enable/port lookup failed | Retry-once; logcat-resolver check |

`READY` no port: not error. Mac never connects `0.0.0.0`/port `0`.

## `adb connect` fails

| Message | Cause | Fix |
|---------|-------|-----|
| `Connection refused` | Debugging off/port changed | `Disconnect`/`Fetch Port`/`Connect` |
| `No route to host`, phone port answers | Stale daemon route | App-restarts-daemon once; reconnects |
| `No route to host`, phone port silent | Different network | Both-same-Wi-Fi; retry |
| `failed to authenticate` | Pairing incomplete | `Settings > Phones > Re-set up`; re-pair |

`Disconnect`→`adb kill-server` (adb stops, all Mac clients). Intentional: [ADR-004](decisions/0004-mac-owned-adb-lifecycle.md).

Link-down `Disconnect`: Mac stops transport/daemon, cannot-send CB04 `0x03`; phone debugging stays-on. Reconnect; disconnect again.

## Clipboard does not sync

- Phone→Mac fails, Mac→phone OK: background-capture needs Shizuku; tile/share-sheet/pull-refresh.
- Screen-off nothing-syncs: check `Copy Only When Screen On`; on = clips-wait Mac until wake.
- Old-text pull: no-Shizuku/overlay → `CB01` cache-answer. Grant-overlay/install-Shizuku.
- Locked-push fail: focus-window blocked; unlock/retry.
- Bounce: `ClipboardEchoGuard` suppresses 3000 ms/match, once.

## Images do not arrive

- LAN needed; no-Wi-Fi → BLE-L2CAP both-sides, slower.
- Both same-network, client-isolation-off.
- Per-request token: CB05 `0x03`→`X-Phone-Token`. Denied: CB05 `0x02` (new port/token).
- Limit 12 MB/image; larger rejected pre-transfer.
- Notification/media assets encode on-demand; pre-ask dismissal leaves nothing fetchable.

## Notifications do not appear

- `Notification Forwarding` on; grant notification-access.
- `Notification Apps & Sounds`: select apps; unchecked unforwarded.
- Quiet hours/DND sync may silence; check both.
- Link-up only; no queue.

## The Android app will not install or update

| Message | Cause | Fix |
|---------|-------|-----|
| `A copy signed with another key is already installed` | Debug/other-key build installed | `Replace installed app` (removes app/settings) |
| `This APK is signed by a different key` | Wrong APK signing key | `make android`; `make install` |
| Version mismatch at build time | Manifest/`Info.plist`/`SetupConfig` mismatch | `./scripts/check-version.sh`; named-file-fix |

Needs `Automatically update Android app`+live-ADB+bundled higher-`versionCode`/different-tag build.

## Manual phone bootstrap

Wizard-run; manual: outside-wizard APK/failed-grant-repeat.

```bash
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_CONNECT"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_SCAN"
adb shell "pm grant in.sj010.adbble android.permission.BLUETOOTH_ADVERTISE"
adb shell "pm grant in.sj010.adbble android.permission.POST_NOTIFICATIONS"
adb shell "pm grant in.sj010.adbble android.permission.READ_MEDIA_IMAGES"

adb shell "am start-foreground-service in.sj010.adbble/.service.AdbPortService"
adb shell "cmd statusbar add-tile in.sj010.adbble/.service.AdbTileService"
adb shell "cmd notification allow_listener in.sj010.adbble/.notify.NotificationForwarder"
adb shell "cmd deviceidle whitelist +in.sj010.adbble"
adb shell "appops set in.sj010.adbble GET_USAGE_STATS allow"
adb shell "appops set com.android.systemui TOAST_WINDOW deny"
```

No-Shizuku clipboard-read overlay fallback:

```bash
adb shell "appops set in.sj010.adbble SYSTEM_ALERT_WINDOW allow"
```

## Stream offer or Mac media mirror does nothing

- Stream-button dead: BLE-needed. Local-offer: same-Wi-Fi (Wi-Fi-IPv4-bound server). Log: `no LAN URL`/`phone BLE not connected`.
- No pause auto-offer: `Smart Stream` off (Settings > Stream) / local video not playing / offer-up. Toggle-on-paused: one offer, helper-next-emit. Browser videos use copied-link notifications instead of Smart Stream.
- Browser video timestamp missing: `stampCopiedLinkIfPlaying` uses MediaRemote (no AppleScript) and works on Safari, Chromium, and Gecko (Firefox/Zen/LibreWolf/Waterfox). It sends the hint only when that browser is frontmost. Android shows `"Resume m:ss"` / `"Open · m:ss"` immediately on `LINK_ID`, and drops it only if a fetched specific Open Graph title (not the bare site/host name) comes back and does not match `playing.title`.
- Mirror blank: `Mirror Mac Media` off (Settings > Notifications & Media) / disconnected / nothing playing. Subtitle identifies: `Nothing playing on this Mac`/track name/mirror off. Track-on-subtitle/phone-blank: Mac-helper log; `/usr/bin/swift` (Command-Line-Tools) needed, else off, unavailable-logged.
- 0:00 start: player must honor `position` extra (browser: `#t=` fragment). Players/mpv-forks ignore both. Chooser: vanilla-mpv-android/MX-Player/browser.
- Offer gone: untapped offer dies after `streamOfferTTLMinutes` (Settings > Stream, default 2 min); Mac-resume cancels an untapped auto-offer when `streamCancelOnResume` is on. Tap opens the local stream and stops resume-cancel.
- Mid-film stall/death: server re-arms `streamIdleMinutes` (default 5 min) post-last-GET; idle-paused-past-that stops. Re-tap from Mac.

## Finder froze / dead WebDAV mount

- Cause: crashed probe → `/Volumes/TestIcon` (`127.0.0.1:55223` dead), Finder+apps froze; `umount -f` blocks → kill `webdavfs_agent`.
- Fix: `scripts/mount-doctor.sh --fix` post-mount-experiments; never scratch-mount sans-`trap`; never remove `StorageMountDoctor` sweep.
- Main-thread: never `NetFSMountURLSync`/unbounded-`umount`/`waitUntilExit`; unguarded mount-path crashes/listeners-leaked → dead-mounts freeze Finder system-wide.

## APK Quick Look stale or wrong icon

- Cache `$(getconf DARWIN_USER_CACHE_DIR)/com.apple.quicklook.ThumbnailsAgent/com.apple.QuickLook.thumbnailcache` (not `~/Library/Caches/...`). Post-renderer-change: delete it+`$(getconf DARWIN_USER_CACHE_DIR)/com.apple.iconservices/*`; restart Finder.
- Design traps (UTI, container view, adaptive icon, bounded parse): [ARCHITECTURE.md](ARCHITECTURE.md#apk-quick-look-finder-icon-install).

## Build fails

- `Android build-tools not found`: install `build-tools;35.0.0`+`platforms;android-35` or-set `BUILD_TOOLS`/`PLATFORM`.
- `javac not found`: JDK-17 install; macOS-Java stub ≠ JDK.
- `release APK missing`: `make android` pre-`make install`.
- `swift: command not found`: install Xcode/Command-Line-Tools.
- Post-rebuild Bluetooth prompt every time: `make cert`.
