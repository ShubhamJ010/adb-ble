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
# PlugInKit keeps hosting the old widget extension process across installs;
# kill it so the next Live Activity loads the new binary instead of the old UI.
pkill -f "AdbBleLiveActivities.appex/Contents/MacOS" >/dev/null 2>&1 || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" >/dev/null 2>&1 || true

open "$DEST"
echo "✅ installed: $DEST"
