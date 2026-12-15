#!/bin/zsh
# Builds Superdive.app (and the superdive CLI) into dist/.
#   scripts/bundle.sh            release build, signed with your Apple Development identity (else ad-hoc)
#   scripts/bundle.sh debug      debug build
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
APP="dist/Superdive.app"
ICNS="assets/icons/macos/AppIcon.icns"

swift build -c "$CONFIG" --product Superdive
swift build -c "$CONFIG" --product superdive-cli
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Superdive" "$APP/Contents/MacOS/Superdive"
cp "Sources/Superdive/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN/superdive-cli" "dist/superdive"

# App icon: the committed .icns (Ink variant, Apple margins, hand-tuned 16/32 px slots).
# Regenerate it with `python3 -I tools/icons/make_icons.py`.
cp "$ICNS" "$APP/Contents/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile AppIcon" "$APP/Contents/Info.plist"

# Sign with a stable identity when the keychain has one, so macOS keeps the privacy permissions across rebuilds: an
# ad-hoc signature changes with every build, and macOS then forgets Screen Recording, Accessibility and the rest.
# SUPERDIVE_SIGN_IDENTITY overrides the choice ("-" signs ad-hoc).
IDENTITY="${SUPERDIVE_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    IDENTITY="$(print -r -- "$IDENTITIES" | awk '/"Apple Development:/ {print $2; exit}')"
    [[ -n "$IDENTITY" ]] || IDENTITY="$(print -r -- "$IDENTITIES" | awk '/"Developer ID Application:/ {print $2; exit}')"
    [[ -n "$IDENTITY" ]] || IDENTITY="-"
fi
codesign --force --deep --sign "$IDENTITY" "$APP" >/dev/null
if [[ "$IDENTITY" == "-" ]]; then
    echo "Signed ad-hoc: macOS asks for the permissions again after each rebuild."
else
    echo "Signed with $(codesign -dvv "$APP" 2>&1 | awk -F= '/^Authority=/ {print $2; exit}')"
fi
echo "Built $APP and dist/superdive"
