# ADR-003: Discover the wireless ADB endpoint over BLE CB04, not mDNS

## Status
Accepted

## Date
2026-11-30

## Context

Android 11 and later run wireless debugging on a random port. The port is exposed through `service.adb.tls.port` and the ADB mDNS service `_adb-tls-connect._tcp`. A Mac can find it in three common ways:

1. mDNS, through `adb mdns services` or a direct browse of `_adb-tls-connect._tcp`.
2. A fixed port, usually by running `adb tcpip 5555` over USB.
3. An out-of-band channel that already talks to the phone.

The app already has a BLE GATT link for clipboard, notifications, telemetry, and keepalive. It also already has Shizuku on the phone, which can turn wireless debugging on and read the live port.

The endpoint alone is not enough. The Mac also needs to know whether wireless debugging is enabled, whether Shizuku is running, whether AdbBle has permission, and whether the phone has a usable Wi-Fi address. mDNS answers only the port question.

## Decision

Use the existing CB04 characteristic for ADB discovery.

- The Mac writes `0x01` when it needs an endpoint, or `0x02` to refresh.
- The phone checks Shizuku, permission, Wi-Fi transport, and `adb_wifi_enabled`.
- The phone enables wireless debugging when needed, resolves the live listening port, and notifies `[status][port BE][ip]`.
- The Mac runs `adb connect ip:port` only after it receives a usable status.
- No mDNS browse, no `adb mdns services`, no fixed port.

`AdbRunner` keeps `ADB_MDNS_OPENSCREEN=0`, so adb does not start its own mDNS advertiser for this app.

## Alternatives Considered

### Browse mDNS with `adb mdns services`

- **Pros**: No custom protocol. Works with Android Studio and other adb clients.
- **Cons**: Requires multicast on the same LAN. Guest Wi-Fi, client isolation, VLANs, and some mesh APs block it. It returns a port without enablement or Shizuku state. Service names and TXT records vary by OEM and Android release. It adds a second discovery path to debug when the port changes.
- **Rejected**: The BLE link is already connected and can return status, IP, port, and the reason it failed in one round trip. mDNS can still return nothing while the phone is reachable.

### Fixed port with `adb tcpip 5555`

- **Pros**: One known port, no discovery.
- **Cons**: Needs a USB connection to run the command, or root. Port 5555 is a well-known target and stays open after the command. Android 11 wireless debugging does not use it by default.
- **Rejected**: The product is cable-free and must work without root.

### Manual port entry in the Mac app

- **Pros**: No protocol, no extra permission.
- **Cons**: The user has to open Developer options, read a random port, and retype it every time wireless debugging restarts. The port changes on reboot, Wi-Fi change, and app restart.
- **Rejected**: Too much friction for a menu bar app and it breaks the on-demand update path.

### QR or pairing-code flow

- **Pros**: Standard Android wireless debugging pairing.
- **Cons**: Requires a camera or manual code entry on the Mac, a second pairing service, and user interaction every time the pairing is lost.
- **Rejected**: Shizuku already grants the shell-level access needed to enable wireless debugging. Pairing would add a second trust flow without removing the Shizuku requirement.

### Phone connects to the Mac

- **Pros**: The phone could push its endpoint to a known Mac address.
- **Cons**: The Mac would need a listener and a stable address. Retry and liveness would move to the phone, against the project rule that the Mac owns retry.
- **Rejected**: The Mac is central by design.

## Consequences

- The endpoint path needs BLE and Shizuku. If either is down, the phone reports a specific status instead of a generic empty mDNS result.
- Phone Wi-Fi is still required for ADB itself. BLE does not replace the TCP transport, it only reports why the transport cannot be opened.
- Discovery adds one GATT write and one notify, not a scan or a polling loop.
- The port is always the live port, so the Mac never needs to assume 5555 or parse mDNS records.
- The phone must stay reachable over BLE while ADB is being opened. That is already true for the rest of the app.
- mDNS remains an option for a future non-Shizuku mode, but it would be a separate ADR and a separate enablement flow.
