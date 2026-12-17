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
4. **Physical phone untouched:** single-app mode skips display-power off/on, wake keycodes, and rotation commands. Cleanup stays the scoped `pkill -f scid=<hex>`; the server destroys the virtual display and leaves no orphan process.
5. **Dock identity:** while the mirror window is open the app is a regular Dock app; in single-app mode the Dock icon copies the mirrored app's icon (fetched through `IconCache`), and returns to the AdbBle icon when the mirror closes.

## Alternatives Considered

- **Discover the virtual display id and run `am start --display`:** rejected; timing/race with server creation and OEM display-id differences.
- **Mirror the main display and start the app there:** rejected; violates the phone-stays-usable requirement.
- **Modify scrcpy-server:** rejected; stock 5.0.1 already supports `new_display` and `START_APP`.

## Consequences

- Android task semantics move the app's existing task to the virtual display; one instance, not a second copy. Closing the mirror closes that task by default; the optional setting keeps it on the phone.
- Some apps may detect virtual displays or restrict capture (`FLAG_SECURE`); WhatsApp works on the test device (OnePlus 8T, Android 14).
- Rotation and screen-off power saving do not apply in single-app mode; they are ignored rather than fighting the physical display.
- No Android-side changes, no new BLE opcode, and no scrcpy version change.
