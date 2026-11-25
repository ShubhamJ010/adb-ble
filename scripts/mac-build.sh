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
ICON_SRC="$ROOT/docs/Adble icns.icon"
if [[ -d "$ICON_SRC" ]] && xcrun --find actool >/dev/null 2>&1; then
  ICON_WORK="$(mktemp -d -t adbble-icon)"
  cp -R "$ICON_SRC" "$ICON_WORK/AppIcon.icon"
  xcrun actool "$ICON_WORK/AppIcon.icon" \
    --compile "$APP/Contents/Resources" \
    --app-icon AppIcon \
    --standalone-icon-behavior all \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --target-device mac \
    --output-partial-info-plist "$ICON_WORK/partial.plist" \
    --enable-on-demand-resources NO \
    --development-region en \
    --errors --warnings --output-format human-readable-text >/dev/null
  rm -rf "$ICON_WORK"
elif [[ -f "$ROOT/mac/Resources/AppIcon.icns" ]]; then
  cp "$ROOT/mac/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
chmod +x "$APP/Contents/MacOS/AdbBle"

echo "✍️  [3/3] sign (ad-hoc)"
codesign --force --deep --sign - "$APP"

echo "✅ mac: $APP"
