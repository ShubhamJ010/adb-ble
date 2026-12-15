#!/usr/bin/env bash
# Build the macOS menubar app as a self-contained .app bundle.
# Output: build/mac/AdbBle.app (ad-hoc signed)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="$ROOT/build/mac/AdbBle.app"
CONFIG="${CONFIG:-release}"

# macOS 27.3 Live Activities (ActivityKit on Mac) live in the 27.3 SDK. The
# toolchain chosen by xcode-select can be older than the running OS, so keep
# it when it has that SDK and otherwise use the newest installed Xcode that
# does.
# Command-line tools ship no SwiftUI macro plugins, so only a full Xcode can
# build the app; its SDK must also carry the macOS 27.3 ActivityKit interface
# for the host architecture.
xcode_has_mac_activitykit() {
  local dev="$1" sdk interface
  [[ -d "$dev/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host/plugins" ]] || return 1
  sdk="$(DEVELOPER_DIR="$dev" xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  [[ -n "$sdk" ]] || return 1
  interface="$sdk/System/Library/Frameworks/ActivityKit.framework/Modules/ActivityKit.swiftmodule/arm64e-apple-macos.swiftinterface"
  [[ "$(uname -m)" == "x86_64" ]] && interface="$sdk/System/Library/Frameworks/ActivityKit.framework/Modules/ActivityKit.swiftmodule/x86_64-apple-macos.swiftinterface"
  [[ -f "$interface" ]] && grep -q "macOS 27.3" "$interface"
}

select_toolchain() {
  local current candidate
  current="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
  if [[ -n "$current" ]] && xcode_has_mac_activitykit "$current"; then
    return
  fi
  while IFS= read -r candidate; do
    if xcode_has_mac_activitykit "$candidate/Contents/Developer"; then
      export DEVELOPER_DIR="$candidate/Contents/Developer"
      echo "🧰 using $(basename "$candidate") (macOS 27.3 ActivityKit SDK)"
      return
    fi
  done < <(ls -d /Applications/Xcode*.app 2>/dev/null | sort -Vr)
  echo "warning: no Xcode with the macOS 27.3 ActivityKit SDK found; Live Activities will not compile" >&2
}
select_toolchain

MIN_MACOS="14.0"

# App Intents metadata: the system runs widget/Live Activity buttons from the
# intent index in the bundle (Metadata.appintents). Xcode writes it in a build
# step; a swiftc build must do the same or every gem button is dead.
TOOLCHAIN_DIR="$(dirname "$(dirname "$(dirname "$(xcrun --find swiftc)")")")"
APPINTENTS_PROTOCOLS="$TOOLCHAIN_DIR/usr/share/swift/SwiftConstantValues/AppIntents.json"

# The frontend wants a bare JSON array of protocol names, not the toolchain's
# versioned object, and records constant values per module.
intents_const_values() {
  local work="$1" module="$2" triple="$3"; shift 3
  python3 - "$APPINTENTS_PROTOCOLS" "$work/protocols.json" <<'PY'
import json, sys
json.dump(json.load(open(sys.argv[1]))["constValueProtocols"], open(sys.argv[2], "w"))
PY
  printf '%s\n' "$@" > "$work/sources.txt"
  xcrun swiftc -c -O -wmo -parse-as-library -module-name "$module" -target "$triple" \
    -Xfrontend -const-gather-protocols-file -Xfrontend "$work/protocols.json" \
    -emit-const-values-path "$work/const.swiftconstvalues" \
    -o "$work/module.o" "$@"
  printf '%s\n' "$work/const.swiftconstvalues" > "$work/const-list.txt"
}

intents_metadata() {
  local work="$1" output="$2" module="$3" bundle_id="$4" deployment="$5" triple="$6" binary="$7"
  xcrun appintentsmetadataprocessor \
    --output "$output" \
    --toolchain-dir "$TOOLCHAIN_DIR" \
    --module-name "$module" \
    --sdk-root "$(xcrun --show-sdk-path)" \
    --xcode-version "$(defaults read "${DEVELOPER_DIR:-$(xcode-select -p)}/../version.plist" ProductBuildVersion 2>/dev/null || echo unknown)" \
    --platform-family macos \
    --deployment-target "$deployment" \
    --target-triple "$triple" \
    --source-file-list "$work/sources.txt" \
    --swift-const-vals-list "$work/const-list.txt" \
    --bundle-identifier "$bundle_id" \
    --binary-file "$binary" \
    --force
}

emit_intents_metadata() {
  local output="$1" module="$2" bundle_id="$3" deployment="$4" triple="$5" binary="$6"; shift 6
  local work
  work="$(mktemp -d -t adbble-intents)"
  if intents_const_values "$work" "$module" "$triple" "$@" \
    && intents_metadata "$work" "$output" "$module" "$bundle_id" "$deployment" "$triple" "$binary" >/dev/null; then
    :
  else
    echo "warning: App Intents metadata not written for $module (Live Activity buttons may not run)" >&2
  fi
  rm -rf "$work"
}
SDK_VERSION="$(xcrun --show-sdk-version --sdk macosx 2>/dev/null || true)"
BUILD_FLAGS=(-c "$CONFIG")
if [[ -n "$SDK_VERSION" ]]; then
  # Xcode 27's SwiftPM build system stamps LC_BUILD_VERSION.sdk with minos (14.0)
  # unless -platform_version passes the active SDK, keeping macOS in legacy UI mode.
  BUILD_FLAGS+=(-Xlinker -platform_version -Xlinker macos -Xlinker "$MIN_MACOS" -Xlinker "$SDK_VERSION")
fi

# apksigner needs a real JDK; macOS ships a java stub on PATH.
for java_home in \
  "${JAVA_HOME:-}" \
  /opt/homebrew/opt/openjdk \
  /usr/local/opt/openjdk \
  "$(/usr/libexec/java_home 2>/dev/null || true)"; do
  if [[ -n "$java_home" && -x "$java_home/bin/java" ]]; then
    export PATH="$java_home/bin:$PATH"
    break
  fi
done

resolve_apksigner() {
  if [[ -n "${APKSIGNER:-}" ]]; then
    echo "$APKSIGNER"
    return
  fi
  local roots=(
    "${ANDROID_HOME:-}"
    "${ANDROID_SDK_ROOT:-}"
    "$HOME/Library/Android/sdk"
    /opt/homebrew/share/android-commandlinetools
    /usr/local/share/android-commandlinetools
  )
  local root version
  for root in "${roots[@]}"; do
    [[ -n "$root" && -d "$root/build-tools" ]] || continue
    while IFS= read -r version; do
      if [[ -x "$root/build-tools/$version/apksigner" ]]; then
        echo "$root/build-tools/$version/apksigner"
        return
      fi
    done < <(ls -1 "$root/build-tools" | sort -Vr)
  done
  command -v apksigner 2>/dev/null || true
}

echo "🏗️  [1/3] swift build ($CONFIG)"
swift build --package-path "$ROOT/mac" "${BUILD_FLAGS[@]}"

BIN_DIR="$(swift build --package-path "$ROOT/mac" "${BUILD_FLAGS[@]}" --show-bin-path)"
BIN="$BIN_DIR/AdbBle"
CLI_BIN="$BIN_DIR/adbble-cli"
[[ -x "$BIN" ]] || { echo "error: binary not found at $BIN" >&2; exit 1; }
[[ -x "$CLI_BIN" ]] || { echo "error: CLI binary not found at $CLI_BIN" >&2; exit 1; }

echo "📦 [2/3] bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/AdbBle"
cp "$CLI_BIN" "$APP/Contents/Helpers/adbble"
[[ -f "$ROOT/skills/adbble/SKILL.md" ]] || { echo "error: skills/adbble/SKILL.md missing — CLI skill must bundle" >&2; exit 1; }
cp "$ROOT/skills/adbble/SKILL.md" "$APP/Contents/Resources/SKILL.md"
cp "$ROOT/mac/Resources/scrcpy.svg" "$APP/Contents/Resources/scrcpy.svg"
cp "$ROOT/mac/Resources/Info.plist" "$APP/Contents/Info.plist"
ICON_SRC="$ROOT/mac/Resources/AppIcon.icon"
ICON_ICNS="$ROOT/mac/Resources/AppIcon.icns"
ICON_COMPILED=0
if [[ -d "$ICON_SRC" ]] && xcrun --find actool >/dev/null 2>&1; then
  PARTIAL_PLIST="$(mktemp -t adbble-icon).plist"
  if xcrun actool "$ICON_SRC" \
    --compile "$APP/Contents/Resources" \
    --app-icon AppIcon \
    --standalone-icon-behavior all \
    --platform macosx \
    --minimum-deployment-target 14.0 \
    --target-device mac \
    --output-partial-info-plist "$PARTIAL_PLIST" \
    --enable-on-demand-resources NO \
    --development-region en \
    --errors --warnings --output-format human-readable-text >/dev/null 2>&1; then
    ICON_COMPILED=1
  fi
  rm -f "$PARTIAL_PLIST"
fi
if [[ "$ICON_COMPILED" -eq 0 && -f "$ICON_ICNS" ]]; then
  cp "$ICON_ICNS" "$APP/Contents/Resources/AppIcon.icns"
fi

# Share extension (ADR-008): Finder's Share menu drops paths into the app's
# inbox file. Built with swiftc because SwiftPM cannot produce an .appex.
SHARE_SRC="$ROOT/mac/ShareExtension"
if [[ -f "$SHARE_SRC/ShareViewController.swift" ]]; then
  echo "🧩 [2/3] share extension"
  SHARE_APPEX="$APP/Contents/PlugIns/AdbBleShare.appex"
  rm -rf "$SHARE_APPEX"
  mkdir -p "$SHARE_APPEX/Contents/MacOS"
  cp "$SHARE_SRC/Info.plist" "$SHARE_APPEX/Contents/Info.plist"
  xcrun swiftc -O -parse-as-library -application-extension \
    -target "$(uname -m)-apple-macos14.0" \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -framework AppKit -framework UniformTypeIdentifiers \
    -o "$SHARE_APPEX/Contents/MacOS/AdbBleShare" \
    "$SHARE_SRC/ShareViewController.swift"
  chmod +x "$SHARE_APPEX/Contents/MacOS/AdbBleShare"
fi

# APK Quick Look extensions: the preview card and the Finder thumbnail that
# carries the APK's own icon. Built with swiftc for the same reason as the share
# extension, and signed on their own with sandbox entitlements.
APK_QL_SRC="$ROOT/mac/APKQuickLook"
APK_CORE="$ROOT/mac/Sources/AdbBle/Core/APK"
build_apk_appex() {
  local name="$1" plist="$2" main="$3"; shift 3
  local appex="$APP/Contents/PlugIns/$name.appex"
  rm -rf "$appex"
  mkdir -p "$appex/Contents/MacOS"
  cp "$APK_QL_SRC/$plist" "$appex/Contents/Info.plist"
  xcrun swiftc -O -parse-as-library -application-extension \
    -target "$(uname -m)-apple-macos14.0" \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -framework AppKit "$@" \
    -o "$appex/Contents/MacOS/$name" \
    "$APK_QL_SRC/$main" \
    "$APK_CORE/ApkMetadata.swift" \
    "$APK_CORE/ApkVectorIcon.swift" \
    "$APK_CORE/FrameworkColors.swift" \
    "$APK_CORE/ApkIconRenderer.swift"
  chmod +x "$appex/Contents/MacOS/$name"
}
if [[ -f "$APK_QL_SRC/APKPreview.swift" || -f "$APK_QL_SRC/APKThumbnail.swift" ]]; then
  echo "🔎 [2/3] apk quick look extensions"
  if [[ -f "$APK_QL_SRC/APKPreview.swift" ]]; then
    build_apk_appex AdbBleAPKPreview Preview-Info.plist APKPreview.swift \
      -framework SwiftUI -framework QuickLookUI
  fi
  if [[ -f "$APK_QL_SRC/APKThumbnail.swift" ]]; then
    build_apk_appex AdbBleAPKThumbnail Thumbnail-Info.plist APKThumbnail.swift \
      -framework QuickLookThumbnailing
  fi
fi

# Live Activities (macOS 27.3+): widget extension with media/call/transfer
# activities. Built with swiftc like the other appex; minimum OS 27.3 so it
# simply never loads on older systems (the main app gates ActivityKit too).
LA_SRC="$ROOT/mac/LiveActivityExtension"
if [[ -f "$LA_SRC/LiveActivities.swift" ]]; then
  echo "🟢 [2/3] live activities widget extension"
  LA_APPEX="$APP/Contents/PlugIns/AdbBleLiveActivities.appex"
  rm -rf "$LA_APPEX"
  mkdir -p "$LA_APPEX/Contents/MacOS"
  cp "$LA_SRC/Info.plist" "$LA_APPEX/Contents/Info.plist"
  # -module-name AdbBle (not the appex name): intent types must mangle
  # identically in app and extension, or the system cannot resolve the
  # button intents in the app process and every button is dead.
  xcrun swiftc -O -parse-as-library -application-extension -module-name AdbBle \
    -target "$(uname -m)-apple-macos27.3" \
    -Xlinker -e -Xlinker _NSExtensionMain \
    -framework AppKit -framework SwiftUI -framework WidgetKit -framework ActivityKit \
    -o "$LA_APPEX/Contents/MacOS/AdbBleLiveActivities" \
    "$LA_SRC/LiveActivities.swift" \
    "$ROOT/mac/Sources/AdbBle/Core/LiveActivity/LiveActivityAttributes.swift" \
    "$ROOT/mac/Sources/AdbBle/Core/LiveActivity/LiveActivityIntents.swift" \
    "$ROOT/mac/Sources/AdbBle/Core/LiveActivity/LiveActivityViews.swift"
  chmod +x "$LA_APPEX/Contents/MacOS/AdbBleLiveActivities"
  mkdir -p "$LA_APPEX/Contents/Resources"
  emit_intents_metadata \
    "$LA_APPEX/Contents/Resources" AdbBle in.sj010.adbble.mac.liveactivities 27.3 \
    "$(uname -m)-apple-macos27.3" "$LA_APPEX/Contents/MacOS/AdbBleLiveActivities" \
    "$LA_SRC/LiveActivities.swift" \
    "$ROOT/mac/Sources/AdbBle/Core/LiveActivity/LiveActivityAttributes.swift" \
    "$ROOT/mac/Sources/AdbBle/Core/LiveActivity/LiveActivityIntents.swift" \
    "$ROOT/mac/Sources/AdbBle/Core/LiveActivity/LiveActivityViews.swift"
fi

# The release APK ships inside the bundle, so the app signature covers it.
# Refuse any APK whose signer is not the pinned release key.
APK_SRC="$ROOT/build/android/adb-ble.apk"
[[ -f "$APK_SRC" ]] || {
  echo "error: release APK missing at $APK_SRC" >&2
  echo "       run 'make android' to build it, then 'make install'" >&2
  exit 1
}
PINNED="$(sed -n 's/.*releaseSignerSHA256 = "\([0-9a-f]*\)".*/\1/p' "$ROOT/mac/Sources/AdbBle/Core/Setup/SetupConfig.swift")"
[[ -n "$PINNED" ]] || { echo "error: pinned signer digest not found in SetupConfig.swift" >&2; exit 1; }
SIGNER_TOOL="$(resolve_apksigner)"
[[ -n "$SIGNER_TOOL" ]] || { echo "error: apksigner not found; install Android build-tools or set APKSIGNER" >&2; exit 1; }
APK_SIGNER="$("$SIGNER_TOOL" verify --print-certs "$APK_SRC" 2>/dev/null \
  | sed -n 's/.*certificate SHA-256 digest: *//p' \
  | head -n 1 | tr -d ': ' | tr 'A-F' 'a-f')"
if [[ "$APK_SIGNER" != "$PINNED" ]]; then
  echo "error: APK signer mismatch" >&2
  echo "       expected $PINNED" >&2
  echo "       got      ${APK_SIGNER:-none}" >&2
  exit 1
fi
APK_VERSION="$(sed -n 's/.*android:versionCode="\([0-9]*\)".*/\1/p' "$ROOT/android/src/main/AndroidManifest.xml" | head -n 1)"
APK_VERSION_NAME="$(sed -n 's/.*android:versionName="\([^"]*\)".*/\1/p' "$ROOT/android/src/main/AndroidManifest.xml" | head -n 1)"
PINNED_VERSION="$(sed -n 's/.*bundledAppVersionCode = \([0-9]*\).*/\1/p' "$ROOT/mac/Sources/AdbBle/Core/Setup/SetupConfig.swift" | head -n 1)"
PINNED_VERSION_NAME="$(sed -n 's/.*bundledAppVersionName = "\([^"]*\)".*/\1/p' "$ROOT/mac/Sources/AdbBle/Core/Setup/SetupConfig.swift" | head -n 1)"
MAC_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT/mac/Resources/Info.plist" 2>/dev/null || true)"
MAC_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ROOT/mac/Resources/Info.plist" 2>/dev/null || true)"

[[ -n "$APK_VERSION" ]] || { echo "error: android:versionCode missing" >&2; exit 1; }
if [[ "$APK_VERSION" != "$PINNED_VERSION" ]]; then
  echo "error: bundled APK is versionCode $APK_VERSION but SetupConfig.bundledAppVersionCode is ${PINNED_VERSION:-missing}" >&2
  echo "       update bundledAppVersionCode so the Mac only offers updates it ships" >&2
  exit 1
fi
if [[ -z "$APK_VERSION_NAME" || "$APK_VERSION_NAME" != "$PINNED_VERSION_NAME" ]]; then
  echo "error: Android versionName ${APK_VERSION_NAME:-missing} does not match SetupConfig.bundledAppVersionName ${PINNED_VERSION_NAME:-missing}" >&2
  exit 1
fi
if [[ "$MAC_VERSION" != "$APK_VERSION_NAME" || "$MAC_BUILD" != "$APK_VERSION" ]]; then
  echo "error: Mac app is ${MAC_VERSION:-missing} (${MAC_BUILD:-missing}) but Android is $APK_VERSION_NAME ($APK_VERSION)" >&2
  echo "       keep Info.plist, AndroidManifest.xml, and SetupConfig on one version" >&2
  exit 1
fi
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
echo "   apk bundled: release signer ${PINNED:0:12}…, version $APK_VERSION_NAME ($APK_VERSION) [${APK_BUILD_TAG:-none}], Mac $MAC_VERSION ($MAC_BUILD)"
chmod +x "$APP/Contents/MacOS/AdbBle" "$APP/Contents/Helpers/adbble"

# Extensions follow the app version, so a release cannot ship stale plists.
for plist in "$APP"/Contents/PlugIns/*.appex/Contents/Info.plist; do
  [[ -f "$plist" ]] || continue
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $MAC_VERSION" "$plist" >/dev/null
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $MAC_BUILD" "$plist" >/dev/null
done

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

# The app process runs the Live Activity intents, so its own bundle needs the
# intent index too (the intent types live in Core/LiveActivity).
emit_intents_metadata \
  "$APP/Contents/Resources" AdbBle in.sj010.adbble.mac "$MIN_MACOS" \
  "$(uname -m)-apple-macos$MIN_MACOS" "$APP/Contents/MacOS/AdbBle" \
  "$ROOT/mac/Sources/AdbBle/Core/LiveActivity/LiveActivityIntents.swift"

IDENTITY="$(resolve_sign_identity)"
# PlugInKit refuses an appex that is not sandboxed, so it is signed on its own
# with entitlements before the app. Do not use --deep after this: it would
# replace the extension signature without its entitlements.
if [[ -d "$APP/Contents/PlugIns/AdbBleShare.appex" ]]; then
  codesign --force --sign "$IDENTITY" \
    --entitlements "$SHARE_SRC/AdbBleShare.entitlements" \
    "$APP/Contents/PlugIns/AdbBleShare.appex"
fi
for name in AdbBleAPKPreview AdbBleAPKThumbnail; do
  if [[ -d "$APP/Contents/PlugIns/$name.appex" ]]; then
    codesign --force --sign "$IDENTITY" \
      --entitlements "$APK_QL_SRC/AdbBleAPK.entitlements" \
      "$APP/Contents/PlugIns/$name.appex"
  fi
done
if [[ -d "$APP/Contents/PlugIns/AdbBleLiveActivities.appex" ]]; then
  codesign --force --sign "$IDENTITY" \
    --entitlements "$LA_SRC/AdbBleLiveActivities.entitlements" \
    "$APP/Contents/PlugIns/AdbBleLiveActivities.appex"
fi
codesign --force --sign "$IDENTITY" "$APP/Contents/Helpers/adbble"
if [[ "$IDENTITY" == "-" ]]; then
  echo "✍️  [3/3] sign (ad-hoc — run 'make cert' to keep Bluetooth permission across installs)"
else
  echo "✍️  [3/3] sign ($IDENTITY)"
fi
codesign --force --sign "$IDENTITY" "$APP"

echo "✅ mac: $APP"
