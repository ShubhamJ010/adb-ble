#!/usr/bin/env bash
# Build the macOS menubar app as a self-contained .app bundle.
# Output: build/mac/AdbBle.app (ad-hoc signed)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/mac/AdbBle.app"
CONFIG="${CONFIG:-release}"

MIN_MACOS="14.0"
SDK_VERSION="$(xcrun --show-sdk-version --sdk macosx 2>/dev/null || true)"
BUILD_FLAGS=(-c "$CONFIG")
if [[ -n "$SDK_VERSION" ]]; then
  # Xcode 27's SwiftPM build system stamps LC_BUILD_VERSION.sdk with minos (14.0)
  # unless -platform_version passes the active SDK, keeping macOS in legacy UI mode.
  BUILD_FLAGS+=(-Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS" -Xlinker "$SDK_VERSION")
fi

echo "🏗️  [1/3] swift build ($CONFIG)"
swift build --package-path "$ROOT/mac" "${BUILD_FLAGS[@]}"

BIN="$(swift build --package-path "$ROOT/mac" "${BUILD_FLAGS[@]}" --show-bin-path)/AdbBle"
[[ -x "$BIN" ]] || { echo "error: binary not found at $BIN" >&2; exit 1; }

echo "📦 [2/3] bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AdbBle"
cp "$ROOT/mac/Resources/Info.plist" "$APP/Contents/Info.plist"
ICON_SRC="$ROOT/mac/Resources/AppIcon.icon"
if [[ -d "$ICON_SRC" ]] && xcrun --find actool >/dev/null 2>&1; then
  PARTIAL_PLIST="$(mktemp -t adbble-icon).plist"
  xcrun actool "$ICON_SRC" \
    --compile "$APP/Contents/Resources" \
    --app-icon AppIcon \
    --standalone-icon-behavior all \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --target-device mac \
    --output-partial-info-plist "$PARTIAL_PLIST" \
    --enable-on-demand-resources NO \
    --development-region en \
    --errors --warnings --output-format human-readable-text >/dev/null
  rm -f "$PARTIAL_PLIST"
elif [[ -f "$ROOT/mac/Resources/AppIcon.icns" ]]; then
  cp "$ROOT/mac/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi
chmod +x "$APP/Contents/MacOS/AdbBle"

resolve_sign_identity() {
  if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    echo "$SIGN_IDENTITY"
    return
  fi
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  for candidate in "AdbBle Signing" "Apple Development" "Developer ID Application"; do
    local match
    match="$(echo "$identities" | grep -F "$candidate" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    if [[ -n "$match" ]]; then
      echo "$match"
      return
    fi
  done
  echo "-"
}

IDENTITY="$(resolve_sign_identity)"
if [[ "$IDENTITY" == "-" ]]; then
  echo "✍️  [3/3] sign (ad-hoc — run 'make cert' to keep Bluetooth permission across installs)"
else
  echo "✍️  [3/3] sign ($IDENTITY)"
fi
codesign --force --deep --sign "$IDENTITY" "$APP"

echo "✅ mac: $APP"
