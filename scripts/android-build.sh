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

echo "📚 [2/5] unzip Shizuku AARs"
mkdir -p "$OUT/unpacked_libs"
for aar in "$LIBS"/*.aar; do
  name="$(basename "$aar" .aar)"
  mkdir -p "$OUT/unpacked_libs/$name"
  (cd "$OUT/unpacked_libs/$name" && unzip -qo "$aar" classes.jar)
done

echo "☕ [3/5] compile Java"
CP="$PLATFORM:$LIBS/annotation-1.3.0.jar:$OUT/gen"
for jar in "$OUT"/unpacked_libs/*/classes.jar; do CP="$CP:$jar"; done
SOURCES=()
while IFS= read -r f; do
  SOURCES+=("$f")
done < <(find "$ANDROID/src/main/java" -name '*.java' | sort)
javac -cp "$CP" -d "$OUT/obj" \
  "$OUT/gen/in/sj010/adbble/R.java" \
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
KEYSTORE="${KEYSTORE:-$HOME/.android/debug.keystore}"
[[ -f "$KEYSTORE" ]] || {
  echo "error: debug keystore missing at $KEYSTORE (set KEYSTORE)" >&2
  exit 1
}
"$BUILD_TOOLS/zipalign" -f -p 4 "$OUT/base.apk" "$OUT/adb-ble.apk"
"$BUILD_TOOLS/apksigner" sign \
  --ks "$KEYSTORE" --ks-pass "pass:${KEYSTORE_PASS:-android}" \
  "$OUT/adb-ble.apk"

echo "✅ android: $OUT/adb-ble.apk"
