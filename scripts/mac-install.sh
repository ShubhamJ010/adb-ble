#!/usr/bin/env bash
# Install the built menubar app into /Applications and relaunch it.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/build/mac/AdbBle.app"
DEST="/Applications/AdbBle.app"

[[ -d "$SRC" ]] || { echo "error: run 'make mac' first ($SRC missing)" >&2; exit 1; }

osascript -e 'quit app "AdbBle"' >/dev/null 2>&1 || true
killall AdbBle >/dev/null 2>&1 || true
sleep 0.5
rm -rf "$DEST"
cp -R "$SRC" "$DEST"
touch "$DEST"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" >/dev/null 2>&1 || true

# Stage the release APK where the setup wizard looks for it.
APK="$ROOT/build/android/adb-ble.apk"
SUPPORT="$HOME/Library/Application Support/AdbBle"
if [[ -f "$APK" ]]; then
  mkdir -p "$SUPPORT"
  cp "$APK" "$SUPPORT/adb-ble.apk"
  echo "✅ apk staged: $SUPPORT/adb-ble.apk"
else
  echo "note: no APK at $APK, run 'make android' before adding a phone"
fi

open "$DEST"
echo "✅ installed: $DEST"
