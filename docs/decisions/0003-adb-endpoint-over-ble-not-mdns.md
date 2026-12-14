# ADR-003: Discover the wireless ADB endpoint over BLE CB04, not mDNS

## Status
Accepted

## Date
2026-11-30

## Context

Android 11+ wireless debugging uses a random port: `service.adb.tls.port`, mDNS `_adb-tls-connect._tcp`. Discovery options: mDNS (`adb mdns services` or browse), fixed port (`adb tcpip 5555` over USB), or existing out-of-band phone channel.

App already has BLE GATT (clipboard, notifications, telemetry, keepalive) and phone Shizuku (enable wireless debugging, read live port). Mac needs more than port: wireless debugging enabled?, Shizuku running?, AdbBle permission?, usable Wi-Fi address?. mDNS answers only port.

## Decision

Use existing CB04.

- Mac writes `0x01` need endpoint, `0x02` refresh.
- Phone checks Shizuku, permission, Wi-Fi transport, `adb_wifi_enabled`; enables wireless debugging if needed; resolves live port; notifies `[status][port BE][ip]`.
- Mac runs `adb connect ip:port` only on usable status.
- No mDNS browse, `adb mdns services`, or fixed port. `AdbRunner` keeps `ADB_MDNS_OPENSCREEN=0` (no adb mDNS advertiser for this app).

## Alternatives considered

### Browse mDNS with `adb mdns services`

No custom protocol, works with Android Studio/other adb clients. Needs same-LAN multicast, blocked by guest Wi-Fi, client isolation, VLANs, some mesh APs. Returns port only, no enablement/Shizuku state. Names/TXT vary by OEM/release. Adds second discovery path to debug. Rejected: BLE already connected, returns status/IP/port/failure reason in one trip. mDNS can return nothing while phone reachable.

### Fixed port with `adb tcpip 5555`

One known port, no discovery. Needs USB or root, leaves well-known port open, not Android 11 default. Rejected: product is cable-free, rootless.

### Manual port entry in the Mac app

No protocol or permission. User opens Developer options, reads random port, retypes after every restart (reboot, Wi-Fi change, app restart). Rejected: too much friction, breaks on-demand update.

### QR or pairing-code flow

Standard pairing. Needs camera/manual code, second pairing service, interaction on every lost pairing. Rejected: Shizuku already gives shell access to enable wireless debugging. Pairing adds second trust flow, removes nothing.

### Phone connects to the Mac

Phone could push endpoint to known Mac address. Mac needs listener/stable address. Retry/liveness move to phone, against Mac-owns-retry rule. Rejected: Mac is central.

## Consequences

- Endpoint path needs BLE+Shizuku. Either down, phone reports specific status, not empty mDNS result.
- ADB still needs phone Wi-Fi TCP. BLE only reports why transport cannot open.
- Discovery costs one GATT write + one notify. No scan, no polling.
- Port always live. Mac never assumes 5555 or parses mDNS.
- Phone must stay BLE-reachable while ADB opens, already true app-wide.
- mDNS could serve future non-Shizuku mode, under separate ADR and enablement flow. Any such mode would still need another way to report enablement, permission, and Shizuku state, because a port alone cannot explain why connecting failed.
