#!/usr/bin/env bash
# Parity release pipeline. Used by .github/workflows/release.yml and runnable locally on macOS.
#
#   VERSION=v0.2.0 ./scripts/release.sh build
#   VERSION=v0.2.0 ./scripts/release.sh notarize   # uses NOTARY_PROFILE or ASC_KEY_*
#   VERSION=v0.2.0 ./scripts/release.sh dsym       # uses SENTRY_ORG + SENTRY_PROJECT
#   VERSION=v0.2.0 ./scripts/release.sh appcast      # uses SPARKLE_PRIVATE_KEY or Keychain (--account Parity)
#   VERSION=v0.2.0b ./scripts/release.sh appcast-beta # generates build/appcast-beta.xml for beta opt-in users
#   VERSION=v0.2.0 ./scripts/release.sh all
set -euo pipefail

cd "$(dirname "$0")/.."
REPO="bencolson/Parity"
OUT=build
ARCHIVE="$OUT/Parity.xcarchive"
APP="$OUT/export/Parity.app"
SECRETS="Config/Secrets.xcconfig"

# Read a key from Config/Secrets.xcconfig if present, expanding xcconfig URL escape /$()/ -> //.
read_xcconfig() {
  local key="$1"
  [ -f "$SECRETS" ] || return 0
  awk -F'=' -v k="$key" '
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
      sub("^[^=]*=[[:space:]]*", "")
      sub("[[:space:]]*$", "")
      gsub("/\\$\\(\\)/", "//")
      print
      exit
    }
  ' "$SECRETS"
}

detect_team_id() {
  security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*Developer ID Application:.*(\([A-Z0-9]\{10\}\)).*/\1/p' \
    | head -1
}

VERSION="${VERSION:-v$(awk -F'"' '/MARKETING_VERSION:/ { print $2; exit }' project.yml)}"
MARKETING="${VERSION#v}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
DMG="$OUT/Parity-$MARKETING.dmg"

TEAM_ID="${TEAM_ID:-$(read_xcconfig DEVELOPMENT_TEAM)}"
[ -n "$TEAM_ID" ] || TEAM_ID="$(detect_team_id)"
SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-$(read_xcconfig SPARKLE_PUBLIC_KEY)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-$(read_xcconfig NOTARY_PROFILE)}"
SENTRY_DSN="${SENTRY_DSN:-$(read_xcconfig SENTRY_DSN)}"
SENTRY_ORG="${SENTRY_ORG:-$(read_xcconfig SENTRY_ORG)}"
SENTRY_PROJECT="${SENTRY_PROJECT:-$(read_xcconfig SENTRY_PROJECT)}"

# Fail if a candidate Sparkle build number isn't strictly greater than every version already
# published in the given appcast file(s), so Sparkle never silently skips an update.
verify_build_number_monotonic() {
  local candidate="$1"
  shift
  case "$candidate" in
    ''|*[!0-9]*)
      echo "error: BUILD_NUMBER ($candidate) must be numeric" >&2
      exit 1
      ;;
  esac
  local max_pub=0
  local xml v
  for xml in "$@"; do
    [ -f "$xml" ] || continue
    v=$(grep -oE 'sparkle:version(=["'\'']|>)([0-9]+)' "$xml" 2>/dev/null \
      | grep -oE '[0-9]+$' | sort -n | tail -1 || true)
    if [ -n "$v" ] && [ "$v" -gt "$max_pub" ]; then
      max_pub="$v"
    fi
  done
  if [ "$max_pub" -gt 0 ] && [ "$candidate" -le "$max_pub" ]; then
    echo "error: build number $candidate is not higher than published appcast max ($max_pub); set a higher BUILD_NUMBER" >&2
    exit 1
  fi
}

check_published_build_number() {
  local candidate="$1"
  local tmpdir
  tmpdir=$(mktemp -d)
  curl -sfL "https://github.com/$REPO/releases/latest/download/appcast.xml" -o "$tmpdir/stable.xml" || true
  curl -sfL "https://raw.githubusercontent.com/$REPO/beta-feed/appcast-beta.xml" -o "$tmpdir/beta.xml" || true
  verify_build_number_monotonic "$candidate" "$tmpdir/stable.xml" "$tmpdir/beta.xml"
  rm -rf "$tmpdir"
}

build() {
  : "${TEAM_ID:?set TEAM_ID or install a Developer ID Application certificate in your keychain}"
  check_published_build_number "$BUILD_NUMBER"
  mkdir -p "$OUT"
  xcodegen generate

  local args=(
    -project Parity.xcodeproj
    -scheme Parity
    -configuration Release
    -archivePath "$ARCHIVE"
    -derivedDataPath "$OUT/dd"
    DEVELOPMENT_TEAM="$TEAM_ID"
    CODE_SIGN_STYLE=Manual
    CODE_SIGN_IDENTITY="Developer ID Application"
    MARKETING_VERSION="$MARKETING"
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER"
    DEBUG_INFORMATION_FORMAT=dwarf-with-dsym
    OTHER_CODE_SIGN_FLAGS="--timestamp"
  )
  [ -n "$SPARKLE_PUBLIC_KEY" ] && args+=(SPARKLE_PUBLIC_KEY="$SPARKLE_PUBLIC_KEY")
  [ -n "$SENTRY_DSN" ] && args+=(SENTRY_DSN="$SENTRY_DSN")

  rm -rf "$ARCHIVE"
  xcodebuild "${args[@]}" archive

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

  rm -rf "$OUT/export"
  xcodebuild -exportArchive -archivePath "$ARCHIVE" -exportPath "$OUT/export" -exportOptionsPlist "$OUT/ExportOptions.plist"
  codesign --verify --deep --strict --verbose=2 "$APP"

  local dsyms="$ARCHIVE/dSYMs"
  if [ ! -d "$dsyms/Parity.app.dSYM" ]; then
    echo "error: expected dSYM missing at $dsyms/Parity.app.dSYM" >&2
    exit 1
  fi
  echo "Verified dSYM: $dsyms/Parity.app.dSYM"
  dwarfdump --uuid "$dsyms/Parity.app.dSYM"
}

dsym() {
  local dsyms="$ARCHIVE/dSYMs"
  if [ ! -d "$dsyms" ]; then
    echo "error: no dSYMs directory at $dsyms — run './scripts/release.sh build' first" >&2
    exit 1
  fi
  if ! command -v sentry-cli >/dev/null 2>&1; then
    echo "error: sentry-cli not found (brew install getsentry/tools/sentry-cli)" >&2
    exit 1
  fi
  : "${SENTRY_ORG:?set SENTRY_ORG in the environment or Config/Secrets.xcconfig}"
  : "${SENTRY_PROJECT:?set SENTRY_PROJECT in the environment or Config/Secrets.xcconfig}"

  SENTRY_ORG="$SENTRY_ORG" SENTRY_PROJECT="$SENTRY_PROJECT" \
    sentry-cli debug-files upload --include-sources "$dsyms"
}

# Submit a file to Apple's notary service and wait for the result.
notary_submit() {
  local file="$1"
  if [ -n "$NOTARY_PROFILE" ]; then
    xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" --wait
  else
    : "${ASC_KEY_ID:?set NOTARY_PROFILE or ASC_KEY_ID/ASC_ISSUER_ID/ASC_KEY_P8}" "${ASC_ISSUER_ID:?}" "${ASC_KEY_P8:?}"
    local key="$OUT/AuthKey.p8"
    (umask 077 && printf '%s' "$ASC_KEY_P8" > "$key")
    trap 'rm -f "$key"' RETURN EXIT INT TERM
    xcrun notarytool submit "$file" --key "$key" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait
  fi
}

notarize() {
  if [ ! -d "$APP" ]; then
    echo "error: exported app not found at $APP — run './scripts/release.sh build' first" >&2
    exit 1
  fi
  : "${TEAM_ID:?set TEAM_ID or install a Developer ID Application certificate in your keychain}"

  # 1. Notarize and staple the app itself, so it passes Gatekeeper offline once copied out of the DMG.
  rm -f "$OUT/notarize.zip" "$DMG"
  ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
  notary_submit "$OUT/notarize.zip"
  rm -f "$OUT/notarize.zip"
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
  spctl --assess --type exec --verbose=2 "$APP"

  # 2. Plain drag-to-install DMG: the app plus an Applications shortcut.
  local stage="$OUT/dmg-stage"
  rm -rf "$stage" && mkdir -p "$stage"
  ditto "$APP" "$stage/Parity.app"
  ln -s /Applications "$stage/Applications"
  hdiutil create -volname "Parity" -srcfolder "$stage" -fs HFS+ -format UDZO -ov "$DMG"
  rm -rf "$stage"

  # 3. Sign, notarize and staple the DMG.
  codesign --force --timestamp --sign "Developer ID Application" "$DMG"
  notary_submit "$DMG"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
  echo "Notarized disk image: $DMG"
}

appcast() {
  if [ ! -f "$DMG" ]; then
    echo "error: notarized disk image not found at $DMG — run './scripts/release.sh notarize' first" >&2
    exit 1
  fi
  local bin
  bin=$(find "$OUT/dd" .build ~/Library/Developer/Xcode/DerivedData -path '*artifacts/sparkle/Sparkle/bin/generate_appcast' -type f 2>/dev/null | head -1 || true)
  if [ -z "$bin" ]; then
    local tools="$OUT/sparkle"
    if [ ! -x "$tools/bin/generate_appcast" ]; then
      mkdir -p "$tools"
      local ver
      ver=$(grep -A3 'Sparkle' project.yml | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
      curl -sL "https://github.com/sparkle-project/Sparkle/releases/download/$ver/Sparkle-$ver.tar.xz" | tar -xJ -C "$tools"
    fi
    bin="$tools/bin/generate_appcast"
  fi

  local stage="$OUT/appcast-stage"
  rm -rf "$stage" && mkdir -p "$stage"
  cp "$DMG" "$stage/"
  # Keep history: start from the currently published appcast if there is one.
  curl -sfL "https://github.com/$REPO/releases/latest/download/appcast.xml" -o "$stage/appcast.xml" || true
  local app_build="$BUILD_NUMBER"
  if [ -f "$APP/Contents/Info.plist" ]; then
    app_build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist" 2>/dev/null || echo "$BUILD_NUMBER")
  fi
  verify_build_number_monotonic "$app_build" "$stage/appcast.xml"
  if [ -n "${SPARKLE_PRIVATE_KEY:-}" ]; then
    printf '%s' "$SPARKLE_PRIVATE_KEY" | "$bin" --ed-key-file - \
      --download-url-prefix "https://github.com/$REPO/releases/download/$VERSION/" \
      --link "https://github.com/$REPO" "$stage"
  else
    local gen
    gen="$(dirname "$bin")/generate_keys"
    if [ -x "$gen" ]; then
      local keydir
      keydir=$(mktemp -d)
      chmod 700 "$keydir"
      trap 'rm -rf "$keydir"' RETURN
      "$gen" --account Parity -x "$keydir/sparkle.key" >/dev/null
      "$bin" --ed-key-file "$keydir/sparkle.key" \
        --download-url-prefix "https://github.com/$REPO/releases/download/$VERSION/" \
        --link "https://github.com/$REPO" "$stage"
    else
      "$bin" --account Parity \
        --download-url-prefix "https://github.com/$REPO/releases/download/$VERSION/" \
        --link "https://github.com/$REPO" "$stage"
    fi
  fi
  cp "$stage/appcast.xml" "$OUT/appcast.xml"
  echo "Generated appcast: $OUT/appcast.xml"
}

appcast_beta() {
  if [ ! -f "$DMG" ]; then
    echo "error: notarized disk image not found at $DMG — run './scripts/release.sh notarize' first" >&2
    exit 1
  fi
  local bin
  bin=$(find "$OUT/dd" .build ~/Library/Developer/Xcode/DerivedData -path '*artifacts/sparkle/Sparkle/bin/generate_appcast' -type f 2>/dev/null | head -1 || true)
  if [ -z "$bin" ]; then
    local tools="$OUT/sparkle"
    if [ ! -x "$tools/bin/generate_appcast" ]; then
      mkdir -p "$tools"
      local ver
      ver=$(grep -A3 'Sparkle' project.yml | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
      curl -sL "https://github.com/sparkle-project/Sparkle/releases/download/$ver/Sparkle-$ver.tar.xz" | tar -xJ -C "$tools"
    fi
    bin="$tools/bin/generate_appcast"
  fi

  local stage="$OUT/appcast-beta-stage"
  rm -rf "$stage" && mkdir -p "$stage"
  cp "$DMG" "$stage/"
  # Seed from the existing beta feed, falling back to the stable feed so beta users see both.
  curl -sfL "https://raw.githubusercontent.com/$REPO/beta-feed/appcast-beta.xml" -o "$stage/appcast.xml" \
    || curl -sfL "https://github.com/$REPO/releases/latest/download/appcast.xml" -o "$stage/appcast.xml" \
    || true
  local app_build="$BUILD_NUMBER"
  if [ -f "$APP/Contents/Info.plist" ]; then
    app_build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP/Contents/Info.plist" 2>/dev/null || echo "$BUILD_NUMBER")
  fi
  verify_build_number_monotonic "$app_build" "$stage/appcast.xml"
  local channel_args=()
  case "$MARKETING" in
    *b|*beta*|*rc*) channel_args=(--channel beta) ;;
  esac
  if [ -n "${SPARKLE_PRIVATE_KEY:-}" ]; then
    printf '%s' "$SPARKLE_PRIVATE_KEY" | "$bin" --ed-key-file - \
      ${channel_args[@]+"${channel_args[@]}"} \
      --download-url-prefix "https://github.com/$REPO/releases/download/$VERSION/" \
      --link "https://github.com/$REPO" "$stage"
  else
    local gen
    gen="$(dirname "$bin")/generate_keys"
    if [ -x "$gen" ]; then
      local keydir
      keydir=$(mktemp -d)
      chmod 700 "$keydir"
      trap 'rm -rf "$keydir"' RETURN
      "$gen" --account Parity -x "$keydir/sparkle.key" >/dev/null
      "$bin" --ed-key-file "$keydir/sparkle.key" \
        ${channel_args[@]+"${channel_args[@]}"} \
        --download-url-prefix "https://github.com/$REPO/releases/download/$VERSION/" \
        --link "https://github.com/$REPO" "$stage"
    else
      "$bin" --account Parity \
        ${channel_args[@]+"${channel_args[@]}"} \
        --download-url-prefix "https://github.com/$REPO/releases/download/$VERSION/" \
        --link "https://github.com/$REPO" "$stage"
    fi
  fi
  cp "$stage/appcast.xml" "$OUT/appcast-beta.xml"
  echo "Generated beta appcast: $OUT/appcast-beta.xml"
}

case "${1:?usage: release.sh build|notarize|dsym|appcast|appcast-beta|all}" in
  build)        build ;;
  notarize)     notarize ;;
  dsym)         dsym ;;
  appcast)      appcast ;;
  appcast-beta) appcast_beta ;;
  all)          build && notarize && dsym && appcast ;;
  *)            echo "usage: release.sh build|notarize|dsym|appcast|appcast-beta|all" >&2; exit 1 ;;
esac
