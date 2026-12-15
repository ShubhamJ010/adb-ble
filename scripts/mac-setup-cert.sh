#!/usr/bin/env bash
# Create and trust a local self-signed Code Signing certificate ("AdbBle Signing")
# in the login keychain so macOS TCC (Bluetooth permission, etc.) stays valid
# across local rebuilds and reinstalls.
set -euo pipefail

CERT_NAME="${1:-AdbBle Signing}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"$CERT_NAME\""; then
  echo "✅ code signing identity already exists: $CERT_NAME"
  exit 0
fi

TMP="$(mktemp -d -t adbble-cert)"
trap 'rm -rf "$TMP"' EXIT

cat > "$TMP/cert.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = dn
x509_extensions    = ext
prompt             = no

[ dn ]
CN = $CERT_NAME
OU = ADBLE12345

[ ext ]
basicConstraints = critical,CA:false
keyUsage         = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF

# Use system LibreSSL so PKCS#12 import works cleanly with macOS Keychain.
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
  -keyout "$TMP/key.pem" \
  -out "$TMP/cert.pem" \
  -days 3650 \
  -config "$TMP/cert.cnf" >/dev/null 2>&1

PASS="$(/usr/bin/openssl rand -hex 16)"
/usr/bin/openssl pkcs12 -export \
  -inkey "$TMP/key.pem" \
  -in "$TMP/cert.pem" \
  -passout "pass:$PASS" \
  -out "$TMP/cert.p12"

security import "$TMP/cert.p12" \
  -k "$KEYCHAIN" \
  -P "$PASS" \
  -T /usr/bin/codesign \
  -T /usr/bin/security

echo "🔐 trusting '$CERT_NAME' for Code Signing (approve macOS prompt if asked)..."
security add-trusted-cert -r trustRoot -p codeSign -k "$KEYCHAIN" "$TMP/cert.pem"

security find-identity -v -p codesigning "$KEYCHAIN" | grep -F "\"$CERT_NAME\""
echo "✅ ready: $CERT_NAME"
