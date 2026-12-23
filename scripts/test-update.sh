#!/bin/zsh
# Proves automatic updates end to end, without touching your Superdive: makes two copies of dist/Superdive.app under a
# test bundle ID (an old 0.0.1 and a new 9.9.9), serves a signed feed for the new one on this Mac, starts the old one and
# waits until it has replaced itself and opened again. Then it serves tampered updates, and one from another developer,
# which must change nothing.
#   scripts/bundle.sh && scripts/test-update.sh
set -euo pipefail
cd "$(dirname "$0")/.."

ID=com.haugas.superdive.updatetest
PORT=8793
W="$(mktemp -d /tmp/superdive-update.XXXXXX)"
IDENTITY="${SUPERDIVE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Developer ID Application:/ {print $2; exit}')}"
[[ -n "$IDENTITY" ]] || { echo "Needs a Developer ID identity." >&2; exit 1; }
SERVER=""
quit_copies() { pkill -f "$W/Applications/" 2>/dev/null || true; }
cleanup() {
    quit_copies
    [[ -z "$SERVER" ]] || kill "$SERVER" 2>/dev/null || true
    defaults delete "$ID" 2>/dev/null || true
    rm -rf "$W" "$HOME/Library/Caches/$ID" "$HOME/Library/HTTPStorages/$ID"
}
trap cleanup EXIT

# A throwaway signing key: the real one never signs a test.
swift -e 'import CryptoKit; import Foundation
let key = Curve25519.Signing.PrivateKey()
print(key.rawRepresentation.base64EncodedString()); print(key.publicKey.rawRepresentation.base64EncodedString())' > "$W/keys"
sed -n 1p "$W/keys" > "$W/private"; chmod 600 "$W/private"
PUBLIC="$(sed -n 2p "$W/keys")"

copy() { # version, build, folder, [who signs it]
    local app="$3/Superdive.app" plist="$3/Superdive.app/Contents/Info.plist"
    mkdir -p "$3"
    ditto dist/Superdive.app "$app"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $ID" -c "Set :CFBundleShortVersionString $1" -c "Set :CFBundleVersion $2" \
        -c "Set :SUFeedURL http://127.0.0.1:$PORT/appcast.xml" -c "Set :SUPublicEDKey $PUBLIC" \
        -c "Add :NSAppTransportSecurity dict" -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$plist"
    codesign --force --options runtime --timestamp=none --entitlements Sources/Superdive/Superdive.entitlements \
        --sign "${4:-$IDENTITY}" "$app" 2>/dev/null
}
installed() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$W/Applications/Superdive.app/Contents/Info.plist"; }
start_old() {
    quit_copies
    defaults delete "$ID" 2>/dev/null || true
    rm -rf "$W/Applications" "$HOME/Library/Caches/$ID"
    copy 0.0.1 1 "$W/Applications"
    : > "$W/server.log"
    open -g -n "$W/Applications/Superdive.app" --args --show none --panel orb --update-quiet-seconds 0
}

copy 9.9.9 999 "$W/new"
mkdir "$W/web"
ditto -c -k --keepParent "$W/new/Superdive.app" "$W/web/Superdive.zip"
SUPERDIVE_APPCAST_ZIP="$W/web/Superdive.zip" SUPERDIVE_APPCAST_URL_PREFIX="http://127.0.0.1:$PORT/" \
    SUPERDIVE_APPCAST_OUT="$W/web/appcast.xml" SUPERDIVE_APPCAST_KEY_FILE="$W/private" scripts/appcast.sh
cp "$W/web/appcast.xml" "$W/good.xml"; cp "$W/web/Superdive.zip" "$W/good.zip"
python3 -u -m http.server "$PORT" --bind 127.0.0.1 --directory "$W/web" > "$W/server.log" 2>&1 &
SERVER=$!
curl -fsS -o /dev/null --retry 20 --retry-delay 1 --retry-connrefused "http://127.0.0.1:$PORT/appcast.xml"

echo "1. A signed update installs and opens again"
start_old
for _ in {1..${WAIT:-60}}; do
    [[ "$(installed 2>/dev/null)" == 9.9.9 ]] && pgrep -f "$W/Applications/Superdive.app/Contents/MacOS/Superdive" >/dev/null && break
    sleep 1
done
[[ "$(installed)" == 9.9.9 ]] || { echo "FAILED: still $(installed)"; cat "$W/server.log"; exit 1; }
sleep 3
PID="$(pgrep -f "$W/Applications/Superdive.app/Contents/MacOS/Superdive" | head -1)" || { echo "FAILED: it didn't open again"; exit 1; }
codesign --verify --deep --strict "$W/Applications/Superdive.app"
! defaults read "$ID" updateHandoff >/dev/null 2>&1 || { echo "FAILED: the new version didn't read how the old one looked"; exit 1; }
ORB="$(swift -e 'import CoreGraphics; import Foundation
let pid = Int(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
print(list.filter { $0[kCGWindowOwnerPID as String] as? Int == pid && ($0[kCGWindowLayer as String] as? Int ?? 0) < 25 }.count)' "$PID")"
(( ORB > 0 )) || { echo "FAILED: the session panel didn't come back"; exit 1; }
echo "   ok: 0.0.1 became 9.9.9 by itself, opened again (pid $PID) with its session panel"

refused() { # what, [the file it must have fetched]
    start_old
    for _ in {1..25}; do sleep 1; [[ "$(installed)" == 0.0.1 ]] || { echo "FAILED: $1 was installed"; exit 1; }; done
    grep -q "GET /${2:-appcast.xml}" "$W/server.log" || { echo "FAILED: $1: it never fetched ${2:-appcast.xml}"; exit 1; }
    # An update Sparkle still holds installs when the app quits.
    quit_copies
    sleep 5
    [[ "$(installed)" == 0.0.1 ]] || { echo "FAILED: $1 was installed on quitting"; exit 1; }
    echo "   ok: $1 was refused"
}
echo "2. Anything else is refused"
sed 's/9\.9\.9/9.9.8/' "$W/good.xml" > "$W/web/appcast.xml"
refused "a feed changed after signing"
cp "$W/good.xml" "$W/web/appcast.xml"
printf 'x' >> "$W/web/Superdive.zip"
refused "an archive changed after signing" Superdive.zip
# The feed and archive are signed with the right update key, but the app isn't this team's. Sparkle alone takes it: the
# refusal is UpdateVetting's. Signed ad hoc, or by another team with SUPERDIVE_OTHER_IDENTITY.
copy 9.9.9 999 "$W/other" "${SUPERDIVE_OTHER_IDENTITY:--}"
rm "$W/web/Superdive.zip" "$W/web/appcast.xml"
ditto -c -k --keepParent "$W/other/Superdive.app" "$W/web/Superdive.zip"
SUPERDIVE_APPCAST_ZIP="$W/web/Superdive.zip" SUPERDIVE_APPCAST_URL_PREFIX="http://127.0.0.1:$PORT/" \
    SUPERDIVE_APPCAST_OUT="$W/web/appcast.xml" SUPERDIVE_APPCAST_KEY_FILE="$W/private" scripts/appcast.sh
refused "an app from another developer, in a properly signed feed" Superdive.zip
echo "All update checks passed."
