# Agent Instructions

Mac (`mac/`, Swift) = BLE central. Android (`android/`, Java) = peripheral. Ship both.

## Commands

| Task | Command |
|---|---|
| Mac tests (scoped) | `swift test --package-path mac --filter ControlServerTests` |
| Lint | `swiftlint lint --strict --config .swiftlint.yml` |
| Version trio | `./scripts/check-version.sh` |
| Changelog format | `./scripts/check-changelog-format.sh` |
| Mac app | `make mac` / `make install` (`scripts/mac-build.sh`) |
| Android APK | `make android` / `make android-release` |
| Dead mount fix | `scripts/mount-doctor.sh --fix` |

## Hard rules

- No backward-compat/shims/legacy-paths. No new characteristic/UUID/service/timer/opcode if one exists. CB04 layout + UUIDs fixed.
- Android cheap: no polling/wake-locks/extra threads/BLE-callback work. Mac owns retry+liveness; phone answers.
- Version must match everywhere: `android/src/main/AndroidManifest.xml`, `mac/Resources/Info.plist`, `mac/Sources/AdbBle/Core/Setup/SetupConfig.swift`, `schemaVersion` in `mac/Sources/AdbBleControl/ControlProtocol.swift`, and the extension plists (`mac/APKQuickLook/*.plist`, `mac/ShareExtension/Info.plist`). Normal PRs add entries under `## [Unreleased]` in `CHANGELOG.md` without bumping the version; version bumps + promoting `[Unreleased]` happen once at release time (`release.yml` + `scripts/check-version.sh <tag>`).
- CHANGELOG.md uses the Kami format (https://github.com/tw93/Kami): numbered entries under `### Breaking changes`, `### Features`, `### Fixes` in that order, each `**Lead**: detail`, 1 to 8 entries in `[Unreleased]`, 200 characters max per entry, no em or en dashes. Group related work. Keep old release sections unchanged. Template: `docs/CHANGELOG_TEMPLATE.md`. Check: `./scripts/check-changelog-format.sh`.
- ADB independent of BLE: GATT connect/drop never opens/closes ADB. Launch starts no `adb` daemon.
- Android app updates are pushed by the Mac app, never installed by agents via `adb`.
- Never block main thread: `NetFSMountURLSync`, unbounded `umount`, `waitUntilExit`. Never scratch-mount WebDAV without `trap` cleanup, or dead mount freezes Finder. Fix: `scripts/mount-doctor.sh --fix`.

## Subsystems — read linked doc before touching

- BLE link (Mac owns): CB04 ping `0x06` only (never CB01), no payload; 1-slot replay; backoff + slow probe. Android ping = log+return, no thread hop. -> [ARCHITECTURE](docs/ARCHITECTURE.md#reliability-and-power), [FLOWS](docs/FLOWS.md), [PROTOCOL](docs/PROTOCOL.md)
- Mirror (`Core/Mirror/`, `App/Mirror/`): Mac-only scrcpy; `android/src/main/java/in/sj010/adbble/mirror/MicInjector.java` is only the shell-run Mac-mic injector (no service/BLE code). Native clipboard = sole auto-sync owner while live (`AppModel.setMirrorLive` pauses BLE). -> [spec/scrcpy-integration.md](spec/scrcpy-integration.md), ADR-012/013/014/015 in `docs/decisions/`
- Storage mount: Mac owns WebDAV/LOCK/mount; phone `FsServer` verbs only. `write(2)` only, never `FileHandle.write(contentsOf:)`. -> [ARCHITECTURE traps](docs/ARCHITECTURE.md#storage-mount-traps), ADR-007
- Share: 1 phone slot, CB04 `0x0A` = count only, bytes via `FsServer`. No offline queue. -> [ARCHITECTURE traps](docs/ARCHITECTURE.md#agent-searchcontrol--share-traps), ADR-008/010
- Agent CLI/control: bounded BFS over `PhoneFs.list()`, no new verb/mount. `control.sock` self-heals (inode rebind). -> [ARCHITECTURE traps](docs/ARCHITECTURE.md#agent-searchcontrol--share-traps), ADR-009, `skills/adbble/SKILL.md`
- APK Quick Look/install (`mac/APKQuickLook/`, `Core/APK/`): `public.archive.apk` + `public.data` export, bounded parse, CB04 `0x0B` transfer install (no ADB transport). -> [ARCHITECTURE](docs/ARCHITECTURE.md#apk-quick-look-finder-icon-install)

## External references

| Need | File |
|---|---|
| Architecture/modules/traps | `docs/ARCHITECTURE.md` |
| Opcodes/CB04/CB05/CB06/HTTP-routes | `docs/PROTOCOL.md` |
| Sequences/state-machines | `docs/FLOWS.md` |
| ADB lifecycle | `spec/adb-integration.md` |
| Mirror contract/verify | `spec/scrcpy-integration.md` |
| Decisions (why) | `docs/decisions/` (ADR-001..ADR-017) |
| Dead-mount/Quick-Look/build-link | `docs/TROUBLESHOOTING.md` |
| Resource costs | `docs/PERFORMANCE_V2.md` |
| `adbble files.*` | `skills/adbble/SKILL.md` |

## Verify

- `./scripts/check-version.sh`, `./scripts/check-changelog-format.sh` + scoped tests. Must-hold: [CONTRIBUTING.md](CONTRIBUTING.md#verify-must-hold).
- After any Mac UI/logic change, run `make install` so the user can test: it builds, installs to /Applications, quits the old instance, and relaunches the app.
- Mirror live (gated): `ADBLE_LIVE_MIRROR=1 swift test --filter MirrorStreamLiveTests`.
