# ADR-010: Phone-to-Mac WebDAV share, BLE-gated LAN server

## Status
Accepted

## Date
2026-12-12

## Context
Third-party Android file managers (Solid Explorer, MiXplorer, Cx File Explorer) mount standard WebDAV servers well. The Finder mount already proves `WebDavServer` speaks every verb they need. Sharing Mac folders the other way reused that engine instead of a second server (SMB is always on and asks for the macOS login password).

Plain HTTP on LAN has two real risks. Any device on the same Wi-Fi can reach the port, and credentials cross the network unencrypted. The design answers both without TLS, which Android file-manager clients reject or nag about with self-signed certs.

## Decision

- **One engine, two backends.** `WebDavServer` takes any `WebDavBackend` (6 verbs). `PhoneFs` serves the Finder mount as before. `LocalMacFs` serves Mac folders for this share. No protocol fork.
- **BLE proximity gate.** The LAN listener exists only while the paired phone's GATT link is live, the setting is on, and the Mac is awake. Disconnect, sleep, or toggle off closes the port. Idle cost is zero.
- **Random per-install password.** HTTP Basic, user `adbble`, 128-bit random hex stored on the Mac. Never the macOS login password. Wrong or missing auth gets 401 with a `Basic` realm challenge.
- **Lock-screen gate.** While the Mac screen is locked, every request gets 403, so an unlocked phone near a locked Mac cannot browse it. Unlock restores service without rebinding.
- **Polling throttle, no phone-screen gate.** Listing cache is 15s while the phone screen is open (tracked by existing `isPhoneScreenOn` telemetry), 3s otherwise. Serving is never gated on phone screen state: the phone is the only client, and a hard gate only produced telemetry-lag 403 errors.
- **Jail by construction.** Scope is curated (Downloads, Desktop, Documents, Pictures), home, or one picked folder. Dotfiles never list. `..` and symlink escapes resolve outside the root and get 404. The share root itself is never deletable.
- **Read-only default.** PUT, DELETE, MKCOL, and MOVE get 403 until the user turns read-only off.
- **Stable port, ephemeral fallback.** Preferred port 52811 keeps the phone bookmark valid across restarts. If taken, the listener falls back to an ephemeral port and the UI shows the actual URL.
- **Zero-typing setup.** "Send to Phone" pushes ip, port, user, and password over CB06 opcode `0x1B` (moved from `0x18` when the stream-offer opcodes landed on the same branch). The phone posts one notification with Copy Host and Copy Pass actions. Copy Host stages the bare IP because standard file-manager forms (Material Files, Solid, MiXplorer) take hostname and port in separate fields and reject a full URL in Hostname. The port and username are listed in the notification text. The user pastes each value once and saves the bookmark.
- **No new Android screens.** Credential delivery is a notification plus a small copy receiver. Browsing stays in the file manager the user already picked.

## Consequences

- Saved bookmarks break when the Mac LAN address changes. Re-send from Settings, or use the shown URL. Automatic IP-change push is deferred until watchers prove simpler than manual resend. *(Update 2026-12-14: shipped — a Mac-side `NWPathMonitor` rebinds the single-IP listener when `lanIPv4()` changes, and a start whose IP differs from the last pushed endpoint re-sends CB06 `0x1B`. The third-party bookmark still needs the new Copy Host pasted once; the phone cannot edit another app's stored server. Second update same day: a `.local` Bonjour host variant was implemented and tested on the paired OnePlus 8T — Material Files there fails with `Unable to resolve host "…local": No address associated with hostname` (no `.local` variant resolves on that device), so it was rolled back the same day; pushed host remains the LAN IP.)*
- USB `adb reverse` fallback for AP-isolated Wi-Fi is deferred. It needs reverse-rule lifecycle plumbing in the ADB runner.
- HTTPS is out of scope. Basic credentials and file bytes cross LAN Wi-Fi unencrypted. The BLE gate, lock gate, read-only default, and random password bound who can reach the port and what they can do. Untrusted Wi-Fi remains a known exposure.
