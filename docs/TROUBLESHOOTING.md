# Troubleshooting

Start with the log. The Mac app records link, ADB and transfer events. The phone writes to logcat under `AdbPortService` and `BleClipboardServer`.

## The Mac does not find the phone

- Setup reports `adb not found`: install platform-tools, or set `ADB` to the binary.
- Check the phone app is running: `adb shell am start-foreground-service in.sj010.adbble/.service.AdbPortService`.
- Check Bluetooth on both, and the Mac app's Bluetooth permission in System Settings.
- The phone advertises only while disconnected. Another GATT client holds the beacon off.
- A Mac that vanishes without disconnecting leaves a stale client. A 60 s watchdog drops it and resumes `0xADB0`.

## The link drops and reconnects late

Expected, not a fault:

- A half-open link is caught after 2 missed pings, about 24 s.
- Backoff is 1, 2, 5, 10, 30, 60 s, then a 60 s slow probe. It never stops probing.
- A failed clipboard or image op is parked once and replayed after reconnect. A second failure reports the error.

After Mac sleep, wake it. App Nap is held off while a link is wanted, but idle system sleep still applies.

## `Fetch Port` fails

| Status | Meaning | Fix |
|--------|---------|-----|
| `READY` | Shizuku usable, wireless debugging off | `Fetch Port` again, or `Connect` when a port appears |
| `NO_SHIZUKU_APP` | No Shizuku or Sui detected | Install Shizuku, or start Sui (detected through its live API) |
| `SHIZUKU_STOPPED` | Installed, not running | Start Shizuku, then `Fetch Port` |
| `SHIZUKU_NO_PERM` | AdbBle not authorized | Authorize AdbBle in Shizuku |
| `NO_WIFI` | No reachable Wi-Fi IPv4 | Join Wi-Fi, retry |
| `ERROR` | Enable or port lookup failed | Retry once, then check logcat for the resolver |

`READY` with no port is not an error. The Mac never connects to `0.0.0.0` or port `0`.

## `adb connect` fails

| Message | Cause | Fix |
|---------|-------|-----|
| `Connection refused` | Wireless debugging off, or port changed | `Disconnect`, then `Fetch Port` and `Connect` |
| `No route to host`, phone port answers | Stale adb daemon route | App restarts the daemon once, then reconnects |
| `No route to host`, phone port silent | Not on the same network | Put both on the same Wi-Fi, retry |
| `failed to authenticate` | Pairing never completed | `Settings > Phones > Re-set up`, pair again |

`Disconnect` runs `adb kill-server`, which stops adb for every client on the Mac. Intentional, see [ADR-004](decisions/0004-mac-owned-adb-lifecycle.md).

If the link is down on `Disconnect`, the Mac stops its own transport and daemon but cannot send CB04 `0x03`. The phone keeps wireless debugging on. Reconnect and disconnect again.

## Clipboard does not sync

- Mac to phone works, phone to Mac does not: background capture needs Shizuku. Use the tile, the share sheet, or pull to refresh.
- Nothing syncs with the screen off: check `Copy Only When Screen On`. With it on, clips wait on the Mac until the screen wakes.
- A pull returns old text: without Shizuku and overlay, `CB01` answers from cache. Grant the overlay permission or install Shizuku.
- Pushes fail while locked: the focus window cannot open. Unlock and push again.
- A clip bounces: `ClipboardEchoGuard` suppresses it for 3000 ms, once per match.

## Images do not arrive

- Images need a LAN path. Without Wi-Fi, both sides use BLE L2CAP, which is slower.
- Both devices must share a network with client isolation off.
- Each request carries the token from CB05 `0x03` in `X-Phone-Token`. Rejected transfer: ask for a new port and token with CB05 `0x02`.
- Cap is 12 MB per image. Larger payloads are rejected before transfer.
- Notification and media assets encode on demand. A dismissed notification before the Mac asks leaves nothing to fetch.

## Notifications do not appear

- Turn on `Notification Forwarding`, then grant notification access.
- Select apps in `Notification Apps & Sounds`. Unchecked apps are not forwarded.
- Quiet hours and DND sync can silence them. Check both.
- Forwarding runs only while the link is up. It does not queue.

## The Android app will not install or update

| Message | Cause | Fix |
|---------|-------|-----|
| `A copy signed with another key is already installed` | Debug build or another key on the phone | `Replace installed app`. Removes the old app and its settings |
| `This APK is signed by a different key` | APK not built with the pinned key | `make android`, then `make install` |
| Version mismatch at build time | Manifest, `Info.plist` and `SetupConfig` disagree | Run `./scripts/check-version.sh`, fix the named file |

Automatic updates need `Automatically update Android app`, a live ADB session, and a bundled build with a higher `versionCode` or a different build tag.

## Manual phone bootstrap

The wizard runs these. Use them by hand for an APK installed outside the wizard, or to repeat a failed grant.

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

Overlay fallback for clipboard reads without Shizuku:

```bash
adb shell "appops set in.sj010.adbble SYSTEM_ALERT_WINDOW allow"
```

## Stream offer or Mac media mirror does nothing

- No stream button action: the button needs the BLE link. Local file offers also need Mac and phone on the same Wi-Fi (the server binds the Wi-Fi IPv4 only). The Mac log line names the failure (`no LAN URL`, `phone BLE not connected`).
- No auto offer on pause: `Smart Stream` is off (Settings > Notification and Media), or the paused item is a video call (call sites and titles are excluded), or an offer is already up. Turning the toggle on while already paused offers once, from the helper's next emit.
- Mirror blank on the phone: `Mirror Mac Media` off (Settings > Notification and Media), phone disconnected, or nothing playing on the Mac. The toggle subtitle says which (`Nothing playing on this Mac`, track name, or mirror off). If the subtitle shows a track but the phone shows nothing, check the Mac log for the helper: it needs `/usr/bin/swift` (Command Line Tools). Without it the mirror stays off and logs unavailable.
- Video starts at 0:00 on the phone: resume needs the player to honor the standard `position` intent extra (or `#t=` fragment in a browser). Some players and mpv forks ignore both — pick a conforming player in the chooser (vanilla mpv-android, MX Player, browser).
- Offer vanished: untapped offers expire after 2 minutes, and resuming playback on the Mac cancels an untapped auto offer. Tapping (or Copy) settles it: tap opens and stops resume-cancel, Copy cancels the server at once.
- Stream stalls or dies mid-film: the server re-arms 5 minutes after the last GET, so a paused player left idle past that stops. Re-tap the offer flow from the Mac.

## Finder froze / dead WebDAV mount

- Cause: crashed probe left `/Volumes/TestIcon` (`127.0.0.1:55223` dead) -> Finder+apps froze; `umount -f` blocks -> kill `webdavfs_agent`.
- Fix: `scripts/mount-doctor.sh --fix` after mount experiments. Never scratch-mount without `trap` cleanup. Never remove `StorageMountDoctor` sweep.
- Never `NetFSMountURLSync`/unbounded `umount`/`waitUntilExit` on main thread. Unguarded crashes/leaked listeners in mount paths -> dead mounts freeze Finder system-wide.

## APK Quick Look stale or wrong icon

- Cache: `$(getconf DARWIN_USER_CACHE_DIR)/com.apple.quicklook.ThumbnailsAgent/com.apple.QuickLook.thumbnailcache` (`~/Library/Caches/...` wrong). After renderer change: remove it + `$(getconf DARWIN_USER_CACHE_DIR)/com.apple.iconservices/*`, restart Finder.
- Design traps (UTI, container view, adaptive icon, bounded parse): [ARCHITECTURE.md](ARCHITECTURE.md#apk-quick-look-finder-icon-install).

## Build fails

- `Android build-tools not found`: install `build-tools;35.0.0` and `platforms;android-35`, or set `BUILD_TOOLS` and `PLATFORM`.
- `javac not found`: install JDK 17. The macOS Java stub is not a JDK.
- `release APK missing`: run `make android` before `make install`.
- `swift: command not found`: install Xcode or the Command Line Tools.
- Bluetooth permission prompt after every rebuild: `make cert`.
