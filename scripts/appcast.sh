#!/bin/zsh
# Writes dist/appcast.xml, the signed feed that installed copies update from, for the notarized dist/Superdive.zip.
# Upload both to the GitHub release (tag v<version>): the app reads releases/latest/download/appcast.xml.
#   scripts/appcast.sh
# Release notes come from docs/releases/<version>.md. The signing key is in the login Keychain (account "superdive",
# made once with Sparkle's generate_keys; `generate_keys --account superdive -x <file>` backs it up).
#   SUPERDIVE_APPCAST_ZIP, SUPERDIVE_APPCAST_URL_PREFIX, SUPERDIVE_APPCAST_OUT, SUPERDIVE_APPCAST_KEY_FILE
#   override the archive, where it is downloaded from, the output and the key (used by scripts/test-update.sh).
set -euo pipefail
cd "$(dirname "$0")/.."

ZIP="${SUPERDIVE_APPCAST_ZIP:-dist/Superdive.zip}"
OUT="${SUPERDIVE_APPCAST_OUT:-dist/appcast.xml}"
TOOLS=.build/artifacts/sparkle/Sparkle/bin
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir "$WORK/feed" "$WORK/app"
cp "$ZIP" "$WORK/feed/Superdive.zip"
ditto -x -k "$ZIP" "$WORK/app"
PLIST="$WORK/app/Superdive.app/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
NOTES="docs/releases/$VERSION.md"
if [[ -f "$NOTES" ]]; then
    cp "$NOTES" "$WORK/feed/Superdive.md"
elif [[ -z "${SUPERDIVE_APPCAST_ZIP:-}" ]]; then
    echo "Missing $NOTES: the update window shows these notes." >&2
    exit 1
fi

KEY=(--account superdive)
[[ -z "${SUPERDIVE_APPCAST_KEY_FILE:-}" ]] || KEY=(--ed-key-file "$SUPERDIVE_APPCAST_KEY_FILE")
"$TOOLS/generate_appcast" "${KEY[@]}" --maximum-deltas 0 --embed-release-notes \
    --link https://github.com/Siim/superdive \
    --download-url-prefix "${SUPERDIVE_APPCAST_URL_PREFIX:-https://github.com/Siim/superdive/releases/download/v$VERSION/}" \
    -o "$WORK/appcast.xml" "$WORK/feed"

# An unsigned feed or archive would strand every installed copy, so refuse to write one.
grep -q 'sparkle:edSignature=' "$WORK/appcast.xml" || { echo "The archive in the feed isn't signed." >&2; exit 1; }
grep -q "<sparkle:version>$BUILD</sparkle:version>" "$WORK/appcast.xml" || { echo "The feed lacks build $BUILD." >&2; exit 1; }
"$TOOLS/sign_update" "${KEY[@]}" --verify "$WORK/appcast.xml" >/dev/null || { echo "The feed's signature is wrong." >&2; exit 1; }
cp "$WORK/appcast.xml" "$OUT"
echo "Wrote $OUT for $VERSION ($BUILD)"
