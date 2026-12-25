# Contributing

Issues and pull requests are welcome. Both apps ship together. A wire protocol change updates `mac/` and `android/` in one pull request.

## Before you start

- Read [AGENTS.md](AGENTS.md). It holds the rules that keep the link cheap and recoverable.
- Open an issue before a large change. Agree the approach first.
- Requirements and build commands are in the [README](README.md#requirements).

## Local checks

```bash
swift test --package-path mac
swiftlint lint --strict --config .swiftlint.yml
./scripts/check-version.sh
./scripts/check-changelog-format.sh
make android
```

CI also runs `javac -Xlint:all -Werror`, the Android unit test, SpotBugs, PMD and gitleaks. Run what your change touches; CI runs the rest.

## Verify (must hold)

- Kill phone app mid-sync -> redetect ~35 s + replay. Reinstall -> same. Screen-off+saver -> holds. Out-of-range 5 min -> reconnect <1 min. Sleep 1 h -> wake returns, no click.
- Auto ADB off, launch -> 0 `adb`. Fetch -> Connect -> Disconnect -> `device`, then 0 `adb` + wireless off. APK update temp/reuse rule holds ([spec/adb-integration.md](spec/adb-integration.md)). Quit connected -> no orphan `adb`/`track-devices`.
- Mount -> real `/sdcard`; 128 MiB `dd` ~10 MB/s md5-same; quit -> no mount/port closed. Drag -> widget/Live Activity -> `/sdcard/Download` md5-same, Cancel stops. Share live -> auto-accept -> tick -> `~/Downloads` md5-same, slot empty. Share off -> accept/reject, Reject empties. Multi -> 1 batch folder. Finder Share -> `Send to Android` works. Done -> tick + Finder reveal.
- Spacebar on APK in Finder -> card (icon, package, versions, SDKs, ABIs, size), icon preview = APK's own icon. No Android SDK needed.
- `files find pan --ext jpg,pdf` unmounted -> hits + `truncated`, no mount; repeat = cache; `--refresh` finds phone-side adds. `doctor` quit -> bounded nonzero naming socket; up+on -> `ready:true`.
- `download <hit>` md5-same; rerun without `--force` -> `file_exists`; `--force` overwrites. Mixed -> exit 1 `partial_failure`, split result/errors. `--waiting` drains slot. `upload --wait` exit 0 only post-settle; kill phone mid-transfer -> `transfer_failed` exit 1.
- `control.sock` externally deleted -> rebound <=30 s (wake/activate sooner), no Settings toggle needed.
- Mirror live check (gated): `ADBLE_LIVE_MIRROR=1 swift test --filter MirrorStreamLiveTests` ([spec/scrcpy-integration.md](spec/scrcpy-integration.md#verify)).

## Pull requests

- Add your change under `## [Unreleased]` in `CHANGELOG.md` (enforced by `scripts/check-changelog-unreleased.sh`), or ask a maintainer for the `skip-changelog` label. Follow the Kami format in `docs/CHANGELOG_TEMPLATE.md`: numbered `**Lead**: detail` entries under `### Breaking changes`, `### Features`, `### Fixes`, 1 to 8 entries, 200 characters max, no em or en dashes. `scripts/check-changelog-format.sh` runs in CI.
- Do not bump app versions on feature/fix PRs; versions are bumped across all carriers and `[Unreleased]` is promoted once at release time (`scripts/check-version.sh <tag>`).
- No backward compatibility. No new characteristic, UUID, service or timer when one exists.
- Android stays cheap: no polling, wake locks, extra threads or work in a BLE callback.
- The Mac owns retry and liveness. The phone answers.
- Keep commits focused. Say why the change is needed.

## Security

Do not open a public issue for a vulnerability. Use [SECURITY.md](SECURITY.md).

## License

Contributions are accepted under the MIT license in [LICENSE](LICENSE).
