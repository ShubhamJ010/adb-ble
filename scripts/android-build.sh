#!/usr/bin/env bash
# Build the Android APK with the platform tools directly (no Gradle build).
# Output: build/android/adb-ble.apk
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ANDROID="$ROOT/android"
OUT="$ROOT/build/android"
LIBS="$ANDROID/libs"
CONFIG="${CONFIG:-release}"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
BUILD_TOOLS="${BUILD_TOOLS:-$(ls -d "$SDK"/build-tools/* 2>/dev/null | sort -V | tail -1)}"
PLATFORM="${PLATFORM:-$(ls -d "$SDK"/platforms/android-* 2>/dev/null | sort -V | tail -1)/android.jar}"

[[ -n "$BUILD_TOOLS" && -x "$BUILD_TOOLS/aapt2" ]] || {
  echo "error: Android build-tools not found (set BUILD_TOOLS)" >&2
  exit 1
}
[[ -f "$PLATFORM" ]] || {
  echo "error: android.jar not found (set PLATFORM)" >&2
  exit 1
}

echo "🔨 [1/5] resources (aapt2)"
rm -rf "$OUT"
mkdir -p "$OUT/gen" "$OUT/obj" "$OUT/dex"
"$BUILD_TOOLS/aapt2" compile --dir "$ANDROID/src/main/res" -o "$OUT/res.zip"
"$BUILD_TOOLS/aapt2" link -o "$OUT/base.apk" -I "$PLATFORM" \
  --manifest "$ANDROID/src/main/AndroidManifest.xml" \
  --java "$OUT/gen" \
  --auto-add-overlay \
  "$OUT/res.zip"

# macOS keeps java/javac stubs on PATH; prefer a real JDK for javac and apksigner.
for java_home in \
  "${JAVA_HOME:-}" \
  /opt/homebrew/opt/openjdk \
  /usr/local/opt/openjdk \
  "$(/usr/libexec/java_home 2>/dev/null || true)"; do
  if [[ -n "$java_home" && -x "$java_home/bin/javac" ]]; then
    export JAVA_HOME="$java_home"
    export PATH="$JAVA_HOME/bin:$PATH"
    break
  fi
done

[[ -x "$(command -v javac)" ]] || { echo "error: javac not found (install a JDK)" >&2; exit 1; }

echo "📚 [2/5] unzip Shizuku AARs"
mkdir -p "$OUT/unpacked_libs"
for aar in "$LIBS"/*.aar; do
  name="$(basename "$aar" .aar)"
  mkdir -p "$OUT/unpacked_libs/$name"
  (cd "$OUT/unpacked_libs/$name" && unzip -qo "$aar" classes.jar)
done

echo "☕ [3/5] compile Java"
# SetupConfig.swift is the package-ID source of truth; generate Android's
# package-check list from it so the two apps cannot drift.
python3 - "$ROOT/mac/Sources/AdbBle/Core/Setup/SetupConfig.swift" "$OUT/gen/in/sj010/adbble/adb/ShizukuPackageIndex.java" <<'PY'
import pathlib
import re
import sys

source = pathlib.Path(sys.argv[1]).read_text()
match = re.search(r"static let shizukuManagerPackages\s*=\s*\[(.*?)\]", source, re.S)
if match is None:
    raise SystemExit("error: Shizuku manager package index missing from SetupConfig.swift")

packages = re.findall(r'"([^"]+)"', match.group(1))
if not packages or any(not re.fullmatch(r"[A-Za-z0-9_]+(?:\.[A-Za-z0-9_]+)+", p) for p in packages):
    raise SystemExit("error: invalid Shizuku manager package index")

target = pathlib.Path(sys.argv[2])
target.parent.mkdir(parents=True, exist_ok=True)
entries = ",\n        ".join(f'"{package}"' for package in packages)
target.write_text(
    "package in.sj010.adbble.adb;\n\n"
    "public final class ShizukuPackageIndex {\n"
    "    public static final String[] PACKAGES = {\n"
    f"        {entries}\n"
    "    };\n"
    "    private ShizukuPackageIndex() {}\n"
    "}\n"
)
PY
CP="$PLATFORM:$LIBS/annotation-1.3.0.jar:$OUT/gen"
for jar in "$OUT"/unpacked_libs/*/classes.jar; do CP="$CP:$jar"; done
SOURCES=()
while IFS= read -r f; do
  SOURCES+=("$f")
done < <(find "$ANDROID/src/main/java" -name '*.java' | sort)
javac --release 17 -cp "$CP" -d "$OUT/obj" \
  "$OUT/gen/in/sj010/adbble/R.java" \
  "$OUT/gen/in/sj010/adbble/adb/ShizukuPackageIndex.java" \
  "${SOURCES[@]}"

echo "📦 [4/5] dex (d8: $CONFIG)"
DEX_INPUT=()
while IFS= read -r f; do
  [[ -n "$f" ]] && DEX_INPUT+=("$f")
done < <(find "$OUT/obj" -name '*.class')
for jar in "$OUT"/unpacked_libs/*/classes.jar "$LIBS/annotation-1.3.0.jar"; do
  DEX_INPUT+=("$jar")
done
D8_FLAGS=()
if [[ "$CONFIG" == "release" ]]; then
  D8_FLAGS+=("--release")
else
  D8_FLAGS+=("--debug")
fi
"$BUILD_TOOLS/d8" "${D8_FLAGS[@]}" --output "$OUT/dex" "${DEX_INPUT[@]}" --lib "$PLATFORM"
(cd "$OUT/dex" && zip -q -u ../base.apk classes*.dex)

echo "✍️  [5/5] align + sign"
if [[ "$CONFIG" == "release" ]]; then
  # Release builds use the local release key the Mac setup flow pins.
  KEYSTORE="${KEYSTORE:-$HOME/.android/adbble-release.keystore}"
  PASSFILE="${PASSFILE:-$HOME/.android/adbble-release.pass}"
  if [[ ! -f "$KEYSTORE" || ! -f "$PASSFILE" ]]; then
    echo "   release key missing, creating it (scripts/android-keystore.sh)"
    "$ROOT/scripts/android-keystore.sh" >/dev/null
  fi
  SIGN_ARGS=(--ks "$KEYSTORE" --ks-pass "file:$PASSFILE" --ks-key-alias "${KEY_ALIAS:-adbble}")
else
  KEYSTORE="${KEYSTORE:-$HOME/.android/debug.keystore}"
  [[ -f "$KEYSTORE" ]] || {
    echo "error: debug keystore missing at $KEYSTORE (set KEYSTORE)" >&2
    exit 1
  }
  SIGN_ARGS=(--ks "$KEYSTORE" --ks-pass "pass:${KEYSTORE_PASS:-android}")
fi
"$BUILD_TOOLS/zipalign" -f -p 4 "$OUT/base.apk" "$OUT/adb-ble.apk"
"$BUILD_TOOLS/apksigner" sign "${SIGN_ARGS[@]}" "$OUT/adb-ble.apk"

echo "✅ android: $OUT/adb-ble.apk"
