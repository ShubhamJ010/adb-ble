# 0016 — Single-app mirror on an Android virtual display

- Status: Accepted
- Date: 2026-12-17
- Related: ADR-012 (mirror window), ADR-013 (control input), `spec/scrcpy-integration.md` → "Single-app mode"

## Context

Mirroring always captured the phone's main display, so using WhatsApp in the mirror took over the physical phone. Users need one app in the mirror while the phone stays usable for other apps. Stock scrcpy 5.0.1 has `new_display` on the server, but no server `start_app` option; `--start-app` is client-side.

## Decision

1. **Virtual display via stock server args:** append `new_display= vd_system_decorations=false vd_destroy_content=true` by default to the existing server command. The server creates and captures the virtual display with the same three sockets and handshake. `vd_destroy_content=true` closes the app task when the virtual display is destroyed; Settings → Mirror → `Close app when mirror closes` (default on) can turn it off, sending `vd_destroy_content=false` so the app returns to the main display instead.
2. **Launch app with control message `0x10` (`START_APP`):** after the control socket connects, send `u8 0x10`, `u8 UTF-8 length`, package bytes. The stock server's `Controller.startApp` starts the package on its virtual display. No display-id discovery or `am start --display` race.
3. **Target resolution and validation:** resolve `phoneForegroundApp` → `phonePreviousApp` → nil (full mirror), filtering launcher/SystemUI and screen-off telemetry; validate the package shape before it reaches the control message. Snapshot the target at click time; never retarget a live mirror.
4. **Physical phone untouched:** single-app mode skips display-power off/on, wake keycodes, and rotation commands, saves and forces `show_ime_with_hard_keyboard=1` for the session (restored on cleanup so the physical phone's soft keyboard stays available), and sets `stay_awake=false`. The UHID keyboard (`AdbBle Keyboard`) attaches lazily on the first Mac keystroke and detaches on blur, hover-exit, or pocket, so no hardware keyboard lingers while the user is not typing in the mirror. Cleanup stays the scoped `pkill -f scid=<hex>`; the server destroys the virtual display and leaves no orphan process.
5. **Dock identity (opt-in, default off):** Settings → Mirror → `Show mirrored app in Dock` controls it; with it off (default) the app stays menu-bar-only with no Dock icon in any mirror mode. When on, full mirror still stays menu-bar-only, and in single-app mode the app becomes a regular Dock app only once the mirrored app's icon (fetched through `IconCache`) is loaded — the Dock icon copies that app's icon and the AdbBle icon is never shown. If the icon fails to load, there is no Dock icon. Closing the mirror returns to menu-bar-only.

6. **Notification tap opens the app in mirror:** clicking a forwarded banner on the Mac makes the phone fire the notification's `contentIntent` (CB06 `0x1C`, mimicking a shade tap — opens e.g. the WhatsApp chat), then the Mac opens that package in single-app mirror so the task moves to the virtual display with the chat on top.

## Alternatives Considered

- **Discover the virtual display id and run `am start --display`:** rejected; timing/race with server creation and OEM display-id differences.
- **Mirror the main display and start the app there:** rejected; violates the phone-stays-usable requirement.
- **Modify scrcpy-server:** rejected; stock 5.0.1 already supports `new_display` and `START_APP`.

## Consequences

- Android task semantics move the app's existing task to the virtual display; one instance, not a second copy. Closing the mirror closes that task by default; the optional setting keeps it on the phone.
- Some apps may detect virtual displays or restrict capture (`FLAG_SECURE`); WhatsApp works on the test device (OnePlus 8T, Android 14).
- Rotation and screen-off power saving do not apply in single-app mode; they are ignored rather than fighting the physical display.
- No Android-side changes, no new BLE opcode, and no scrcpy version change.
