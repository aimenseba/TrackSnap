#!/bin/bash
# Builds TrackSnap.app next to this script.
# Needs the Xcode Command Line Tools (install with: xcode-select --install).
set -e
cd "$(dirname "$0")"
APP="TrackSnap.app"
ARCH="$(uname -m)"   # arm64 on Apple silicon, x86_64 on Intel

echo "Building TrackSnap for $ARCH..."
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 \
  -target "$ARCH-apple-macos13.0" \
  Sources/main.swift \
  -framework Cocoa -framework ApplicationServices -framework ServiceManagement \
  -o "$APP/Contents/MacOS/TrackSnap"

cp Info.plist "$APP/Contents/Info.plist"

# --- Code signing -----------------------------------------------------------
# macOS ties the Accessibility permission to the app's signature. An ad-hoc
# signature changes on every build, which silently breaks the permission.
# So we create a self-signed certificate once, on this Mac only, and reuse it.
# The private key never leaves your login keychain.
ID="TrackSnap Signing"
KC="$HOME/Library/Keychains/login.keychain-db"
if ! security find-certificate -c "$ID" >/dev/null 2>&1; then
  echo "Creating a local code-signing certificate (one time only)..."
  TMP="$(mktemp -d)"
  cat > "$TMP/cert.cnf" <<'EOF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = TrackSnap Signing
[ext]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
EOF
  if /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$TMP/cert.cnf" \
        -keyout "$TMP/key.pem" -out "$TMP/cert.pem" >/dev/null 2>&1 \
     && /usr/bin/openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$TMP/cert.pem" \
        -name "$ID" -out "$TMP/id.p12" -passout pass:tracksnap >/dev/null 2>&1; then
    security import "$TMP/id.p12" -k "$KC" -P tracksnap -T /usr/bin/codesign >/dev/null || true
  fi
  rm -f "$TMP"/*; rmdir "$TMP"
fi

if codesign --force --deep --sign "$ID" "$APP" 2>/dev/null; then
  echo "Signed with the local \"$ID\" certificate."
else
  codesign --force --deep --sign - "$APP"
  echo "Signed ad-hoc. After each rebuild, remove and re-add TrackSnap in"
  echo "System Settings > Privacy & Security > Accessibility."
fi

echo ""
echo "Done: $(pwd)/$APP"
echo "Install:  mv TrackSnap.app /Applications/ && open /Applications/TrackSnap.app"
