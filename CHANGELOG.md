# Changelog

All notable changes to ADB BLE are documented in this file.

## 0.0.63 (12 Dec 2026)

- **APK Quick Look and Finder Icons**: `.apk` files no longer read as plain zip archives. Spacebar now opens a card with the app's own icon, label, package id, version (name and code), required and target Android versions, CPU architectures, signing schemes, file size, modified date, and DEX/permission counts. Finder and Open panels show the APK's own Android icon through a Quick Look thumbnail extension. Adaptive icons stack their background and foreground the way a launcher does, vector icons render as art, and APKs with no usable icon get a stable letter tile. The APK is read directly (zip, binary `AndroidManifest.xml`, `resources.arsc`) so it works with no Android SDK, no `aapt` and no network. Double-clicking an APK (AdbBle is the default opener) installs it on the phone over the transfer layer — the APK is PUT to `/Download` by the share engine, then the phone installs it locally via Shizuku (`pm install`), so no wireless-ADB transport is needed and a sleeping phone still installs — with pill feedback: `Sending %`, then `Installing…`, then the succeeded chip or the failure row instead of silence. Android posts its own `Installed`/`Updated` notification when an ADB-pushed install completes on the phone (Play/manual installs stay silent); tapping it opens the new app.

- **Stream Button Gate**: The Device tab stream button shows only while Mirror Mac Media has sent current Mac playback (same gate as the mirror send: toggle on, BLE live, non-call, non-echo) or a local stream is active as Stop. Hidden when nothing is playing, when Mirror is off, and on disconnect. No backward compatibility for the always-shown button.

## 0.0.61 (12 Dec 2026)

- **ADB Endpoint Cache, Stream Button Modes, Notification Forwarding Stop**: Connect and Auto ADB try the last phone-reported endpoint from `~/Library/Application Support/AdbBle/adb-endpoint.json` (survives reinstall/uninstall and reopen) before asking the phone again. Cmd+, opens Settings and an Edit menu is restored. Turning Notification Forwarding off now tells the phone to stop forwarding itself over CB06 and no longer hides the notification/media settings, app list, or history. The Device tab stream button is a plain send-link button for browser playback (YouTube etc.) and a start/stop toggle only for local file streams, which are the only ones that run the Mac LAN server. Manual stream taps fetch a fresh Now Playing sample so resume position (`?t=` for web, `position` for local) reaches the phone even when both media toggles are off.
- **Mac Drive for Phone**: Settings → Mac Drive for Phone shares Mac folders to third-party Android file managers (Solid Explorer, MiXplorer, Cx) over WebDAV. Server binds LAN only while paired phone BLE link is live. Port closes on disconnect, Mac sleep, or toggle off.
- Scopes: curated (Downloads, Desktop, Documents, Pictures), home folder, or one picked folder. Dotfiles hidden. Read-only on by default. Requests blocked while Mac screen locked when gate on.
- Random per-install password, user `adbble`. Not your Mac login password. Send to Phone pushes host and password over Bluetooth. Phone notification has Copy Host and Copy Pass actions. Paste into file manager once, save bookmark.
- Same WebDAV engine as Finder mount. New `LocalMacFs` backend, jailed to chosen root. See ADR-010.
- **Headless WebDAV, rclone sync**: `adbble mount --headless` serves `/sdcard` on a loopback-only WebDAV URL with no Finder mount (skips `webdavfs_agent`), so rclone `sync`/`bisync` can run headless against phone storage. Port ephemeral per run. Stop (`unmount --yes`) only if `alreadyServing:false` — `servingMode` (`finder|headless|starting`) says who owns live server. Numbers: `docs/PERFORMANCE.md`.
- **Headless Sync Card**: storage card morphs during headless transfers — session bytes, first folder + direction, live rate, hover popover = full paths, copy-URL + Stop buttons. Done after 5s quiet, card gone 10s after Done. Multi-folder/direction session: label `…`, totals only.
- **Mount/dry-run fixes**: dead listener never yields URL. Mount right after unmount retries once (headless + Finder; 500ms settle headless→Finder). Mount timeout cancels attempt — no orphan server. `mount --dry-run` preview: `headless`/`alreadyServing`/`url`/`path`. Files dry-run: no phone wake, stat only if already serving, 404 = `missing`, other failure = `phoneCheckError`.
- **`files stat` canonical path**: any-case input → exact-case full path, every component walked. Safe verbatim for WebDAV/rclone.
- **CLI**: `-q`/`--quiet`, `--no-color` accepted, richer `--help` (flags/examples/constraints).
- **Mac to Phone Stream Offer and Media Mirror (ADR-011)**: Stream the Mac's current video to the phone with a tap-to-stream banner — local files stream zero-copy from a token-guarded Mac LAN server with Range support, web pages open natively. Manual from the Device tab stream button (shown only while Mac media is known) or `adbble stream <path-or-url>` / `stream stop`; `Smart Stream` offers automatically when Mac playback pauses and withdraws on resume. `Mirror Mac Media` puts Mac playback (browser, Spotify, players) on the phone as a media notification whose play/pause/skip controls drive the Mac app. Both toggles live in Settings > Notification and Media, off by default, event-only with no polling.
- **Stream Resume Position + Bridge Echo Gate**: Local-file offers now carry the Mac playback position (explicit `posSec`, else mirror position when the title matches) and the phone launches the standard MX/mpv external-player intent (`position` Int ms + `title`, `#t=` fragment for browsers), so conforming players resume mid-video instead of starting at 0:00. Phone media echoed into Mac Now Playing by the bridge is gated out of the mirror, stream-button gate, and auto-handover edges. The mirror `MediaSession` callback now registers with an explicit main-Looper handler, fixing a crash-on-connect that force-restarted the phone app into a reconnect loop.
- **Docs**: ADR-011 added and amended (toggle placement, resume position, intent standard, bridge echo gate, web-only Copy-dismiss); ARCHITECTURE, FLOWS, PROTOCOL (status to 0.0.60, `/stream` route, `0x18` body/`0x0F` dismiss semantics), README and troubleshooting updated for the above. ADR list in ARCHITECTURE now runs 001 to 011.

## 0.0.60 (11 Dec 2026)

- **AI Agentic Local CLI (ADR-009)**: Opt-in Unix-socket control (`0600`, same-UID verified) with a bundled `adbble` CLI — auto-JSON when piped, server-side `--dry-run`, `--yes` for destructive commands, `--idempotency-key` replay-safe retries, typed `schema`, and exit codes `0` ok / `1` command error / `2` disabled-unreachable / `3` BLE disconnected. Covers status, wireless ADB fetch/connect/disconnect, `/sdcard` mount (waits and returns the path), logs, and display-awake caffeinate. Enable in Settings → AI Agentic → Local Agent Control.
- **Phone Storage Search + Transfer (`adbble files`)**: Read-only `files list/find/stat` over the existing phone file server — bounded metadata walk (concurrency 4, depth/result/time caps, junk-tree pruning, 5-min listing cache, `truncated`/`errors` in the result) with no new Android verb and no Finder mount required. `files download` takes multiple phone files/dirs with per-path results and collected errors, or `--waiting` to pull the Share Sheet batch; `files upload` sends local files/folders to any `/sdcard` folder (default `/Download`) through the transfer pill. Agents can answer content questions ("photo containing a kitten", "life-insurance PDF") by inspecting a capped shared shortlist locally on the Mac.
- **Control Socket Self-Heal**: `control.sock` no longer stays missing until Local Agent Control is toggled. The server now verifies the socket file is still the inode it bound and rebinds when it was unlinked or stolen underneath it (`cli · control socket rebound`), checked on system wake, app activation, and a 30s health check while enabled. A live foreign listener on the path makes a second instance stand down instead of stealing the socket back, and snapshot runs no longer touch the live app's socket.

## 0.0.57 (08 Dec 2026)

- **Transfer Pill Redesign**: A received transfer ends as a designed result card — green tick, file/folder name, `Saved to Downloads`, and a Finder button that reveals the landed item — while a send to the phone ends as a small chip of the file/folder symbol plus a green tick. Both share a matching red-tinted failure capsule (Retry + Dismiss). The tick and cross badges stuck to the file tile are gone, alongside a wider progress bar and a directional tint on the glass.
- **Release-to-Send Hint**: Dragging a file or folder onto the menu bar icon now shows a drop-target capsule — the item's symbol, its name and `Release to send` with a pulsing upload gem — that becomes the live transfer the moment it lands. Leaving the icon or cancelling the drag dismisses it.
- **Batch Folder Names**: Multi-item batches are named `<adjective>_<noun>_<timestamp>` (e.g. `calm_heron_20261208_143005`) on both sides instead of `Shared <timestamp>`, using one shared word list per platform and a filesystem-safe `yyyyMMdd_HHmmss` stamp.
- **Finder Share Extension Fix**: `Send to Android` now appears in Finder's Share menu for files, folders and multi-item selections. The extension declared `TRUEPREDICATE`, which macOS ignores when it builds the Share menu; it now ships a `public.file-url` SUBQUERY activation rule, loads providers that only register their own UTI, and falls back to LaunchServices when a share extension cannot forward `adbble://share` itself. macOS always presents a share extension's sheet, so it is now the hand-off itself instead of a duplicate status card: item symbol, name, size or `Folder`, and one status line (`Sending to Android…` → `Handed to AdbBle`, or a red `Couldn't open AdbBle`) that closes once the app owns the transfer. The transfer pill remains the only progress UI.

## 0.0.56 (07 Dec 2026)

- **Bidirectional Share (ADR-008)**: Phone Share Sheet keeps one batch in a single slot (files, multi-image, >12 MB images) in one human-readable `Shared <timestamp>` folder for multi-item sends, streamed over the existing `FsServer`/`PhoneFs` transport and CB04 `0x0A` count; Mac sends files and folders to `/sdcard/Download` by dragging onto the menu bar icon, through Finder's Share menu (`AdbBleShare.appex`), or via `adbble://share`.
- **Transfer Pill & Notification Progress**: The Mac's ghost Download card is replaced by a floating Liquid Glass pill like the call pill — live progress with red Cancel, then a compact file/folder capsule with a green tick, or a red cross with Retry. Batches shared while the Mac is offline wait as accept/reject; live shares auto-accept. The Android ongoing notification now shows `Sending · N%` with the same Cancel action, and `Receiving · N%` with a phone-side Cancel while the Mac pushes, followed by a tappable "files received" banner that opens the destination folder.
- **Phone Storage Mount over WebDAV**: Added BLE-authenticated phone file server (`FsServer`) and local Mac WebDAV server (`WebDavServer` / `StorageMount`) to mount `/sdcard` in Finder, with Device tab storage controls (`DeviceStorageCard`), stale-mount cleanup (`StorageMountDoctor` and `scripts/mount-doctor.sh`), and ADR-007.

## 0.0.54 (07 Dec 2026)

- **Repo Security Hardening**: `main` is PR-only with required checks, strict up-to-date enforcement, and no direct pushes or force-pushes. Release tags are protected, all GitHub Actions are pinned to commit SHAs with pinning enforced, the release job runs in a `release` environment limited to `v*` tags and `main`, and Dependabot opens weekly updates for Actions, Gradle and Swift.
- **Docs restructure**: README now covers install, setup, usage and development, with a demo GIF and architecture, flow, protocol and troubleshooting references split into `docs/`. Added a roadmap for scrcpy, storage mounting, Tasker and MacroDroid, and agent skills with MCP.

## 0.0.53 (06 Dec 2026)

- **Pairing Before GATT Access**: Android gates GATT operations until the Mac proves the pair token. The Mac sends the token before it subscribes or reads.
- **Shared Transfer Routes**: HTTP and L2CAP serve clipboard, image and app asset paths from one route table, and the transfer servers stay up for the life of the GATT link.

## 0.0.52 (05 Dec 2026)

- **Shizuku Setup Guidance**: Setup and the Device tab explain when Shizuku or Sui is required, what keeps working without it, and how clipboard reads and writes fall back. Both apps recognize every supported Shizuku manager package from one shared list.

## 0.0.51 (04 Dec 2026)

- **Tiered Android Clipboard Sync**: Added focus-based clipboard reads (`ClipboardSyncActivity`), share-sheet transfers (`ShareToMacActivity`), background Shizuku clipboard monitoring, and `ClipboardEchoGuard` echo-loop prevention.

## 0.0.50 (02 Dec 2026)

- **Menu Bar Setup Wizard & On-Demand ADB**: Guided onboarding in the menu bar for USB and wireless ADB pairing, Shizuku permission batching, and APK update verification against the pinned release signer.
- **BLE Keepalive & Recovery Hardening**: Added CB04 `0x06` ping keepalive, single-slot pending-op replay on GATT reconnect, exponential backoff (`1s..60s`) with slow probe, and Mac App Nap assertion while link wanted.
- **Independent ADB Transport**: Decoupled ADB daemon lifecycle from BLE connect/disconnect, added on-demand APK update sessions, and clean teardown on quit.
- **Rich Clipboard, Notifications & Media Controls**: Added L2CAP text/asset transfer, rich link previews, album art tinting on media controls, and Glass styling for history views.
