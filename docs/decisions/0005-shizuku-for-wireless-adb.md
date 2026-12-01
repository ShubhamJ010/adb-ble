# ADR-005: Use Shizuku to control wireless debugging

## Status
Accepted

## Date
2026-11-30

## Context

Enabling wireless debugging and reading its random port needs shell-level access. The options are root, USB, manual developer settings, accessibility automation, or Shizuku.

The app is cable-free and must work on a stock phone. The user installs the Android app once, grants access, and then uses the Mac menu bar.

Shizuku provides an ADB-level service through a user-granted binder. It does not need root. It can run `settings`, `getprop`, `netstat`, and read `/proc` with shell UID.

## Decision

Use Shizuku as the only privilege path for wireless ADB.

- Enable with `settings put global adb_wifi_enabled 1`.
- Disable with `settings put global adb_wifi_enabled 0`.
- Read the port from `service.adb.tls.port`, then confirm it against `netstat` and `/proc/net/tcp*`.
- Report `NO_SHIZUKU_APP`, `SHIZUKU_STOPPED`, or `SHIZUKU_NO_PERM` so the Mac can show a specific fix.
- Keep every shell command a fixed string. No value from the Mac is interpolated into a command.

Shizuku commands run on the existing bounded I/O executor, off the GATT callback thread. The 0x06 keepalive returns before any executor work.

## Alternatives Considered

### Root

- **Pros**: Direct access, no extra app.
- **Cons**: Not available on most retail phones. Requires unlocking and a security tradeoff users should not need for clipboard sync.
- **Rejected**: Cannot be the default path.

### `adb tcpip 5555` over USB

- **Pros**: Standard adb command, well understood.
- **Cons**: Needs a cable for every phone and every reset. Opens a fixed, well-known port. Does not match Android 11 wireless debugging.
- **Rejected**: The product is specifically cable-free.

### Ask the user to toggle Wireless debugging by hand

- **Pros**: No extra permission or app.
- **Cons**: Multiple taps in Developer options, per session. The port changes each time. The on-demand APK update cannot run unattended.
- **Rejected**: Breaks the on-demand update and the menu bar flow.

### Accessibility automation

- **Pros**: No Shizuku.
- **Cons**: Fragile across OEM settings layouts and languages. Can break on any Settings redesign. Often blocked or discouraged by OEMs.
- **Rejected**: Too brittle for a core transport.

## Consequences

- The user must install Shizuku and authorize AdbBle. Setup grants Shizuku's permission over ADB when possible, and the Device tab reports it when missing.
- Shizuku must be running after a reboot. The phone reports `SHIZUKU_STOPPED` until it is.
- `adb_wifi_enabled` and `service.adb.tls.port` are platform details, not public API. They have been stable since Android 11, but a future release could change them. The resolver already falls back from the property to `netstat` and `/proc`.
- No root, no USB, no accessibility service.
- If Shizuku is missing or unauthorized, ADB stays off and the Mac shows the exact fix instead of a generic connect error.
