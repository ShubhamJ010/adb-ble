#!/usr/bin/env bash
# Build the macOS menubar app as a self-contained .app bundle.
# Output: build/mac/AdbBle.app (ad-hoc signed)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/mac/AdbBle.app"
CONFIG="${CONFIG:-release}"

echo "🏗️  [1/3] swift build ($CONFIG)"
swift build --package-path "$ROOT/mac" -c "$CONFIG"

BIN="$(swift build --package-path "$ROOT/mac" -c "$CONFIG" --show-bin-path)/AdbBle"
[[ -x "$BIN" ]] || { echo "error: binary not found at $BIN" >&2; exit 1; }

echo "📦 [2/3] bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AdbBle"
cp "$ROOT/mac/Resources/Info.plist" "$APP/Contents/Info.plist"
[[ -f "$ROOT/mac/Resources/AppIcon.icns" ]] && cp "$ROOT/mac/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
chmod +x "$APP/Contents/MacOS/AdbBle"

echo "✍️  [3/3] sign (ad-hoc)"
codesign --force --deep --sign - "$APP"

echo "✅ mac: $APP"
