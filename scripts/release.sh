#!/usr/bin/env bash
# Parity release pipeline. Used by .github/workflows/release.yml; also runnable locally.
#
#   VERSION=v0.2.0 TEAM_ID=XXXXXXXXXX SPARKLE_PUBLIC_KEY=... ./scripts/release.sh build
#   ASC_KEY_ID=... ASC_ISSUER_ID=... ASC_KEY_P8="$(cat AuthKey.p8)" ./scripts/release.sh notarize
#   SPARKLE_PRIVATE_KEY=... ./scripts/release.sh appcast
set -euo pipefail

cd "$(dirname "$0")/.."
REPO="bencolson/Parity"
VERSION="${VERSION:?set VERSION, e.g. v0.2.0}"
MARKETING="${VERSION#v}"
BUILD_NUMBER="${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-$(date +%Y%m%d%H%M)}}"
OUT=build
ARCHIVE="$OUT/Parity.xcarchive"
APP="$OUT/export/Parity.app"
ZIP="$OUT/Parity-$MARKETING.zip"

build() {
  : "${TEAM_ID:?}" "${SPARKLE_PUBLIC_KEY:?}"
  mkdir -p "$OUT"
  xcodegen generate
  xcodebuild -project Parity.xcodeproj -scheme Parity -configuration Release \
    -archivePath "$ARCHIVE" -derivedDataPath "$OUT/dd" \
    DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" \
    MARKETING_VERSION="$MARKETING" CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    SPARKLE_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY" SENTRY_DSN="${SENTRY_DSN:-}" \
    OTHER_CODE_SIGN_FLAGS="--timestamp" \
    archive
  cat > "$OUT/ExportOptions.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>Developer ID Application</string>
</dict></plist>
EOF
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" -exportOptionsPlist "$OUT/ExportOptions.plist"
  codesign --verify --deep --strict --verbose=2 "$APP"
}

notarize() {
  : "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}" "${ASC_KEY_P8:?}"
  local key="$OUT/AuthKey.p8"
  printf '%s' "$ASC_KEY_P8" > "$key"
  ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
  xcrun notarytool submit "$OUT/notarize.zip" --key "$key" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait
  xcrun stapler staple "$APP"
  rm -f "$key" "$OUT/notarize.zip"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
}

appcast() {
  : "${SPARKLE_PRIVATE_KEY:?}"
  local tools="$OUT/sparkle"
  if [ ! -x "$tools/bin/generate_appcast" ]; then
    mkdir -p "$tools"
    local ver
    ver=$(grep -A3 'Sparkle' project.yml | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    curl -sL "https://github.com/sparkle-project/Sparkle/releases/download/$ver/Sparkle-$ver.tar.xz" | tar -xJ -C "$tools"
  fi
  local stage="$OUT/appcast-stage"
  rm -rf "$stage" && mkdir -p "$stage"
  cp "$ZIP" "$stage/"
  # Keep history: start from the currently published appcast if there is one.
  curl -sfL "https://github.com/$REPO/releases/latest/download/appcast.xml" -o "$stage/appcast.xml" || true
  printf '%s' "$SPARKLE_PRIVATE_KEY" | "$tools/bin/generate_appcast" --ed-key-file - \
    --download-url-prefix "https://github.com/$REPO/releases/download/$VERSION/" \
    --link "https://github.com/$REPO" "$stage"
  cp "$stage/appcast.xml" "$OUT/appcast.xml"
}

"${1:?usage: release.sh build|notarize|appcast}"
