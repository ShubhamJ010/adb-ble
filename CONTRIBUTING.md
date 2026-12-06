# Contributing

Issues and pull requests are welcome. Both apps ship together, so a change to the wire protocol updates `mac/` and `android/` in one pull request.

## Before you start

- Read [AGENTS.md](AGENTS.md). It holds the rules that keep the link cheap and recoverable.
- Open an issue before a large change, so the approach is agreed first.
- Requirements and build commands are in the [README](README.md#requirements).

## Local checks

```bash
swift test --package-path mac
swiftlint lint --strict --config .swiftlint.yml
./scripts/check-version.sh
make android
```

CI also runs `javac -Xlint:all -Werror`, the Android unit test, SpotBugs, PMD and gitleaks. Run what your change touches; CI runs the rest.

## Pull requests

- Update `CHANGELOG.md`, or ask a maintainer for the `skip-changelog` label.
- Bump the version in all three files when a change ships. Both apps carry one version.
- No backward compatibility. No new characteristic, UUID, service or timer when one exists.
- Android stays cheap: no polling, wake locks, extra threads or work in a BLE callback.
- The Mac owns retry and liveness. The phone answers.
- Keep commits focused. Say why the change is needed, not only what moved.

## Security

Do not open a public issue for a vulnerability. Use [SECURITY.md](SECURITY.md).

## License

Contributions are accepted under the MIT license in [LICENSE](LICENSE).
