#!/bin/zsh
# Builds Superdive.app (and the superdive CLI) into dist/.
#   scripts/bundle.sh            release build, ad-hoc signed
#   scripts/bundle.sh debug      debug build
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${1:-release}"
APP="dist/Superdive.app"
ICON_SVG="Sources/Superdive/Resources/AppIcon.svg"

swift build -c "$CONFIG" --product Superdive
swift build -c "$CONFIG" --product superdive-cli
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Superdive" "$APP/Contents/MacOS/Superdive"
cp "Sources/Superdive/Info.plist" "$APP/Contents/Info.plist"
cp "$BIN/superdive-cli" "dist/superdive"

# App icon: render the SVG into an .icns when the source exists (qlmanage renders SVG without extra tools).
if [[ -f "$ICON_SVG" ]]; then
    WORK="$(mktemp -d)"
    trap 'rm -rf "$WORK"' EXIT
    qlmanage -t -s 1024 -o "$WORK" "$ICON_SVG" >/dev/null 2>&1 || true
    PNG="$WORK/$(basename "$ICON_SVG").png"
    if [[ -f "$PNG" ]]; then
        SET="$WORK/AppIcon.iconset"
        mkdir -p "$SET"
        for size in 16 32 128 256 512; do
            sips -z $size $size "$PNG" --out "$SET/icon_${size}x${size}.png" >/dev/null
            sips -z $((size * 2)) $((size * 2)) "$PNG" --out "$SET/icon_${size}x${size}@2x.png" >/dev/null
        done
        iconutil -c icns "$SET" -o "$APP/Contents/Resources/AppIcon.icns"
        /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist" 2>/dev/null \
            || /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile AppIcon" "$APP/Contents/Info.plist"
    fi
fi

# Ad-hoc signature so macOS can remember the privacy permissions for this build.
codesign --force --deep --sign - "$APP" >/dev/null
echo "Built $APP and dist/superdive"
