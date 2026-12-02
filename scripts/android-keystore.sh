#!/usr/bin/env bash
# Create the local release signing key for the Android APK.
# The Mac setup flow pins this key's SHA-256 certificate digest, so only an APK
# signed here is installed over ADB.
set -euo pipefail

ALIAS="${ALIAS:-adbble}"
KEYSTORE="${KEYSTORE:-$HOME/.android/adbble-release.keystore}"
PASSFILE="${PASSFILE:-$HOME/.android/adbble-release.pass}"

# macOS keeps a java stub on PATH; use a real JDK when one is installed.
KEYTOOL="$(command -v keytool || true)"
for candidate in \
  "${JAVA_HOME:+$JAVA_HOME/bin/keytool}" \
  /opt/homebrew/opt/openjdk/bin/keytool \
  /usr/local/opt/openjdk/bin/keytool \
  "$(/usr/libexec/java_home 2>/dev/null)/bin/keytool"; do
  if [[ -n "$candidate" && -x "$candidate" ]]; then
    KEYTOOL="$candidate"
    break
  fi
done
[[ -x "$KEYTOOL" ]] || { echo "error: keytool not found (install a JDK)" >&2; exit 1; }

fingerprint() {
  "$KEYTOOL" -exportcert -rfc -alias "$ALIAS" -keystore "$KEYSTORE" \
      -storepass "$(cat "$PASSFILE")" 2>/dev/null \
    | /usr/bin/openssl x509 -noout -fingerprint -sha256 \
    | sed -E 's/.*=//; s/://g' | tr 'A-F' 'a-f'
}

if [[ -f "$KEYSTORE" && -f "$PASSFILE" ]]; then
  echo "release keystore exists: $KEYSTORE"
  echo "cert SHA-256: $(fingerprint)"
  exit 0
fi

mkdir -p "$(dirname "$KEYSTORE")"
PASS="$(/usr/bin/openssl rand -hex 24)"
umask 077
printf '%s' "$PASS" > "$PASSFILE"

"$KEYTOOL" -genkeypair \
  -keystore "$KEYSTORE" -alias "$ALIAS" \
  -keyalg RSA -keysize 4096 -validity 10000 \
  -storepass "$PASS" -keypass "$PASS" \
  -dname "CN=AdbBle Release, O=AdbBle, C=IN"

echo "created: $KEYSTORE"
echo "cert SHA-256: $(fingerprint)"
