# Security policy

## Supported versions

The latest release is supported. Both apps update together, and older builds are not patched.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting. Open the Security tab on the repository, then `Report a vulnerability`. Do not open a public issue.

Include:

- The Mac app version from the menu bar, and the phone app version from `Settings > Phones`.
- Phone model and Android version.
- Steps to reproduce, and which app or transport is involved.

## Scope

In scope:

- The BLE link: pair token checks, CB04 control opcodes, GATT writes.
- Asset transfer: the per-install token, HTTP and L2CAP path handling.
- The ADB flow: fixed shell commands, endpoint validation.
- The Mac bundle and the signed APK.

Out of scope:

- A Mac or phone that is already compromised.
- Shizuku itself, or an adb daemon the app did not start.
- Physical access attacks.

## Design notes

- No account, cloud or analytics. Data stays on your devices.
- Clipboard and control traffic depends on the 8-byte pair token over GATT. The app does not add its own encryption on top of BLE.
- Images and screenshots use plain HTTP on your LAN with a per-install token. Use a trusted network.
- Shell commands are fixed strings and argument arrays. Nothing from the Mac is interpolated.

## License

The app is MIT licensed and comes with no warranty. See [LICENSE](LICENSE).
