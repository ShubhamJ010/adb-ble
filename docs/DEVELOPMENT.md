# Development

Build/check/version rules. Overview: [README](../README.md), [index](INDEX.md).

## Layout

`android/`(Java,no-Gradle) `mac/`(Swift/SwiftPM) `scripts/` `spec/`. Map: [ARCHITECTURE.md](ARCHITECTURE.md).

## Build requirements

| Tool | Version |
|------|---------|
| Xcode/Command Line Tools | 15+, Swift 5.9 |
| JDK | 17 |
| Android SDK | build-tools 35, platform 35 |
| `make` | recent |

## Build commands

```bash
make android   # build/android/adb-ble.apk
make cert      # optional: stable "AdbBle Signing" cert
make install   # build, sign, install /Applications/AdbBle.app
```

`make install` rejects other-signer APKs + APK/Mac/`SetupConfig` mismatches. No `make cert` = ad-hoc signed (Bluetooth re-asked/rebuild). `make android-cert` = Android release keystore. Keys local.

| Target | Command | Result |
|--------|---------|--------|
| Android APK | `make android` | `build/android/adb-ble.apk` |
| macOS app | `make mac` | `build/mac/AdbBle.app`, APK inside |
| Install | `make install` | `/Applications/AdbBle.app`, relaunched |
| Mac cert | `make cert` | `AdbBle Signing` identity |
| Android key | `make android-cert` | `~/.android/adbble-release.keystore` and `.pass` |
| Clean | `make clean` | drops `build/`, `android/build/`, `mac/.build/` |

## Checks

```bash
swift test --package-path mac
swiftlint lint --strict --config .swiftlint.yml
./scripts/check-version.sh
make android
```

CI adds `javac -Xlint:all -Werror`, Android unit test, SpotBugs/PMD/gitleaks. PRs touch `CHANGELOG.md` unless `skip-changelog`.

## Versioning

Same version everywhere. One PR = one bump + one `CHANGELOG.md` section.

| File | Fields |
|------|--------|
| `android/src/main/AndroidManifest.xml` | `versionName`, `versionCode` |
| `mac/Resources/Info.plist` | `CFBundleShortVersionString`, `CFBundleVersion` |
| `mac/Sources/AdbBle/Core/Setup/SetupConfig.swift` | `bundledAppVersionName`, `bundledAppVersionCode` |
| `mac/Sources/AdbBleControl/ControlProtocol.swift` | `schemaVersion` |
| `mac/APKQuickLook/Preview-Info.plist`, `Thumbnail-Info.plist`, `mac/ShareExtension/Info.plist` | `CFBundleShortVersionString`, `CFBundleVersion` |

Bump all + the `CHANGELOG.md` section for that version. `mac-build.sh`/`check-version.sh` fail on mismatch.

## Changing the link

Read [AGENTS.md](../AGENTS.md) first.

- No new characteristic/service/UUID/timer if one exists.
- No backward compatibility; ship both together.
- Android cheap: no polling/wake locks/extra threads/BLE-callback work.
- Mac owns retry/liveness; phone answers.

`CB04` opcodes/UUIDs fixed.
