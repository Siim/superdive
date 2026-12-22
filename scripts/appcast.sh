#!/bin/zsh
# Writes dist/appcast.xml, the signed feed that installed copies update from, for the notarized dist/Superdive.zip.
# Upload both to the GitHub release (tag v<version>): the app reads releases/latest/download/appcast.xml.
#   scripts/appcast.sh
#   scripts/appcast.sh --check   only says whether a feed can be made here, before a long build: 0 yes, 3 without the
#                                project's signing key (the app can still be built and shared), 1 when something is missing
# Release notes come from docs/releases/<version>.md. The signing key is in the login Keychain (account "superdive",
# made once with Sparkle's generate_keys; `generate_keys --account superdive -x <file>` backs it up).
#   SUPERDIVE_APPCAST_ZIP, SUPERDIVE_APPCAST_URL_PREFIX, SUPERDIVE_APPCAST_OUT, SUPERDIVE_APPCAST_KEY_FILE
#   override the archive, where it is downloaded from, the output and the key (used by scripts/test-update.sh).
set -euo pipefail
cd "$(dirname "$0")/.."

# Whether the key is there, without reading it (generate_keys keeps it under this service name). Only "no such item" (44)
# means no key: with a locked Keychain, say, signing itself reports what is wrong.
have_key() {
    [[ -n "${SUPERDIVE_APPCAST_KEY_FILE:-}" ]] && return 0
    local code=0
    security find-generic-password -s "https://sparkle-project.org" -a superdive >/dev/null 2>&1 || code=$?
    (( code != 44 ))
}
need_notes() { # version
    [[ -f "docs/releases/$1.md" ]] && return 0
    echo "Missing docs/releases/$1.md: the update window shows these notes." >&2
    return 1
}
if ! have_key; then
    echo "No update feed: it needs the project's signing key (Keychain account \"superdive\")." >&2
    exit 3
fi
if [[ "${1:-}" == --check ]]; then
    need_notes "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Sources/Superdive/Info.plist)"
    exit 0
fi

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
    need_notes "$VERSION"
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
