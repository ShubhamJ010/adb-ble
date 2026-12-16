#!/usr/bin/env bash
# Fast dev loop: debug swift build, swap binary into the existing .app
# bundle, re-sign main app only, relaunch. Skips Android APK rebuild,
# release -O, appex compiles, and bundle rebuild. Run `make mac` once
# first so build/mac/AdbBle.app exists.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/mac/AdbBle.app"

[[ -d "$APP" ]] || {
  echo "error: $APP missing — run 'make mac' once to create the bundle" >&2
  exit 1
}

echo "🏗️  swift build (debug)"
swift build --package-path "$ROOT/mac"
BIN_DIR="$(swift build --package-path "$ROOT/mac" --show-bin-path)"

cp "$BIN_DIR/AdbBle" "$APP/Contents/MacOS/AdbBle"
cp "$BIN_DIR/adbble-cli" "$APP/Contents/Helpers/adbble"
chmod +x "$APP/Contents/MacOS/AdbBle" "$APP/Contents/Helpers/adbble"

# Keep the bundled APK (and its build tag) in sync with build/android so the
# Mac never auto-updates the phone backwards to a stale bundled APK.
APK_SRC="$ROOT/build/android/adb-ble.apk"
if [[ -f "$APK_SRC" ]]; then
  cp "$APK_SRC" "$APP/Contents/Resources/adb-ble.apk"
  APK_BUILD_TAG="$(python3 - "$APK_SRC" <<'PY' 2>/dev/null || true
import hashlib, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as zf:
    parts = [
        f"{i.filename}:{i.CRC}"
        for i in sorted(zf.infolist(), key=lambda x: x.filename)
        if i.filename in ("AndroidManifest.xml", "resources.arsc")
        or (i.filename.startswith("classes") and i.filename.endswith(".dex"))
    ]
if parts:
    print(hashlib.sha256(";".join(parts).encode()).hexdigest()[:8])
PY
)"
  if [[ -n "$APK_BUILD_TAG" ]]; then
    /usr/libexec/PlistBuddy -c "Delete :AdbBleBundledApkBuild" "$APP/Contents/Info.plist" >/dev/null 2>&1 || true
    /usr/libexec/PlistBuddy -c "Add :AdbBleBundledApkBuild string $APK_BUILD_TAG" "$APP/Contents/Info.plist"
  fi
fi

IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
  | grep -F 'AdbBle Signing' | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
[[ -n "$IDENTITY" ]] || IDENTITY="-"
codesign --force --sign "$IDENTITY" "$APP/Contents/Helpers/adbble"
codesign --force --sign "$IDENTITY" "$APP"

pkill -f "$APP/Contents/MacOS/AdbBle" 2>/dev/null || true
sleep 1
open "$APP"
echo "✅ fast: $APP (sign: $IDENTITY)"
