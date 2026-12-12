#!/usr/bin/env bash
# One-time: create Parity's Sparkle EdDSA signing key (stored in your login keychain) and print what
# to put in GitHub secrets. Run after building once so SwiftPM has downloaded Sparkle's tools.
set -euo pipefail
cd "$(dirname "$0")/.."

GEN=$(find .build build ~/Library/Developer/Xcode/DerivedData -path '*artifacts/sparkle/Sparkle/bin/generate_keys' -type f 2>/dev/null | head -1)
if [ -z "$GEN" ]; then
  echo "Sparkle tools not found — build the app once first (xcodegen generate && xcodebuild ...)." >&2
  exit 1
fi

"$GEN" --account Parity >/dev/null 2>&1 || true
PUB=$("$GEN" --account Parity -p)
PRIV_DIR=$(mktemp -d)
chmod 700 "$PRIV_DIR"
PRIV_FILE="$PRIV_DIR/sparkle.key"
"$GEN" --account Parity -x "$PRIV_FILE" >/dev/null

echo "SPARKLE_PUBLIC_KEY  = $PUB"
echo
echo "Add both as GitHub secrets (gh secret set …), then delete $PRIV_DIR:"
echo "  gh secret set SPARKLE_PUBLIC_KEY --body '$PUB'"
echo "  gh secret set SPARKLE_PRIVATE_KEY < '$PRIV_FILE'"
echo "  rm -rf '$PRIV_DIR'"
echo
echo "For local signed builds, add to Config/Secrets.xcconfig:"
echo "  SPARKLE_PUBLIC_KEY = $PUB"
