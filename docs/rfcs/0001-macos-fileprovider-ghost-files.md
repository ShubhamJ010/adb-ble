# RFC-0001: Native macOS Finder Ghost Files via FileProvider

- **Status:** Parked (Future Exploration)
- **Author:** Shubham Jha
- **Created:** 2026-12-08
- **Updated:** 2026-12-08
- **Related Issues / PRs:** #14, ADR-007

## Summary
Use `NSFileProviderReplicatedExtension` on macOS to render un-downloaded ("ghost") shared files from Android directly inside Finder with native cloud download badges, backed by on-demand fetching over `FsServer`.

## Problem / Motivation
When a user shares a file from Android while Mac is offline (or before accepting the transfer), we want a lightweight placeholder ("ghost" item) that only pulls file bytes over Wi-Fi when the user explicitly triggers download. Right now, Finder only shows native cloud-download badges for FileProvider domains; otherwise, ghost entries must live inside the AdbBle Mac app UI or be browsed lazily via the WebDAV mount (`ADR-007`).

## Proposed Approach
Add a sandboxed `.appex` (`NSFileProviderReplicatedExtension`) inside `AdbBle.app/Contents/PlugIns/` that registers a FileProvider domain under Finder Sidebar → Locations (`~/Library/CloudStorage/...`).

```text
Android Share Sheet
   └─> AdbPortService (queues metadata in memory; stages non-/sdcard content://)
          │
          ▼ (BLE sync when Mac online)
AdbBle.app (main process, unsandboxed)
   │  ▲ (App Group DB + Darwin notification / XPC)
   ▼  │
FileProvider .appex (sandboxed, spawned by fileproviderd)
   └─> Finder Sidebar ("Locations") shows ghost items;
       user clicks Download -> main app wakes FsServer (CB04 0x08) -> streams bytes
```

## Caveats & Why Parked
1. **Build system (`mac/Package.swift`):** SwiftPM cannot natively build `.appex` extension targets; requires migrating to an `.xcodeproj` / `xcodebuild` or custom `.appex` bundling in `scripts/mac-build.sh`.
2. **Sandbox & Code Signing:** `NSFileProviderReplicatedExtension` requires App Sandbox + App Groups (`com.apple.security.application-groups`). Local self-signed certs (`scripts/mac-setup-cert.sh`) risk `pluginkit` / `fileproviderd` registration failures without Apple Developer ID provisioning profiles. (Main app must stay unsandboxed for `adb` / `umount`.)
3. **Cross-process IPC:** `fileproviderd` runs the extension in a separate process with no direct access to `AppModel` or `BleHandshake`, requiring XPC (`NSFileProviderServicing`) or App Group shared storage + Darwin notifications.
4. **Fixed Finder location:** FileProvider domains only appear under Finder Sidebar → Locations (`~/Library/CloudStorage/`), never inside `~/Downloads` or Desktop.
5. **Protocol boilerplate & cache bugs:** Requires full `NSFileProviderReplicatedExtension` implementation (item lookup, enumerators, sync anchors, `fetchContents` with `Progress`); stale anchors can leave stuck badges in Finder.

## Current Alternative
Keep ghost items in the AdbBle Mac UI (or use the existing WebDAV Finder mount from PR #14 for lazy `/sdcard` browsing) and transfer directly via `FsServer` + `PhoneFs`.
