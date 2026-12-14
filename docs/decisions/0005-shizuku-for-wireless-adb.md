# ADR-005: Use Shizuku to control wireless debugging

## Status
Accepted

## Date
2026-11-30

## Context

Enabling wireless debugging, reading its random port, needs shell access: root, USB, manual settings, accessibility automation, or Shizuku. App is cable-free, stock-phone only. User installs Android app once, grants access, uses Mac menu bar.

Shizuku gives ADB-level service via user-granted binder, no root. Runs `settings`, `getprop`, `netstat`, reads `/proc` as shell UID.

## Decision

Shizuku is sole privilege path for wireless ADB.

- Enable: `settings put global adb_wifi_enabled 1`. Disable: `settings put global adb_wifi_enabled 0`.
- Port: read `service.adb.tls.port`, confirm via `netstat` and `/proc/net/tcp*`.
- Status: report `NO_SHIZUKU_APP`, `SHIZUKU_STOPPED`, or `SHIZUKU_NO_PERM` for a specific Mac fix.
- Commands are fixed strings. No Mac value is interpolated.
- Commands run on bounded I/O executor, off GATT callback. `0x06` keepalive returns before executor work.

## Alternatives considered

### Root

Direct, no extra app. Unavailable on most retail phones, needs unlocking/security tradeoff unjustified for clipboard sync. Rejected: cannot be default.

### `adb tcpip 5555` over USB

Standard command. Needs cable per phone and reset, opens fixed well-known port, does not match Android 11 wireless debugging. Rejected: product is cable-free.

### Ask the user to toggle Wireless debugging by hand

No extra permission or app. Multiple Developer options taps per session, port changes each time, on-demand APK update cannot run unattended. Rejected: breaks that update and menu bar flow.

### Accessibility automation

No Shizuku. Fragile across OEM layouts, languages, Settings redesigns. Often blocked by OEMs. Rejected: too brittle for core transport.

## Consequences

- User installs Shizuku, authorizes AdbBle. Setup grants its ADB permission when possible. Device tab reports missing.
- After reboot Shizuku must restart. Phone reports `SHIZUKU_STOPPED` until then.
- `adb_wifi_enabled`, `service.adb.tls.port`: platform details, not public API, stable since Android 11, changeable. Resolver falls back to `netstat`, `/proc`.
- No root/USB/accessibility service.
- Missing or unauthorized Shizuku keeps ADB off. Mac shows exact fix, not generic connect error.
