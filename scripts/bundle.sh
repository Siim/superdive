#!/bin/zsh
# Builds Superdive.app (and the superdive CLI) into dist/.
#   scripts/bundle.sh            release build, ad-hoc signed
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

# Ad-hoc signature so macOS can remember the privacy permissions for this build.
codesign --force --deep --sign - "$APP" >/dev/null
echo "Built $APP and dist/superdive"
