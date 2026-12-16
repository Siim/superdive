#!/bin/zsh
# Builds Superdive.app (and the superdive CLI, and the bgcheck fixture app) into dist/.
#   scripts/bundle.sh                release build, signed with your Developer ID (else Apple Development, else ad-hoc)
#   scripts/bundle.sh debug          debug build
#   scripts/bundle.sh --notarize     release build, notarized and stapled, zipped to dist/Superdive.zip
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="release"
NOTARIZE=false
for arg in "$@"; do
    case "$arg" in
        --notarize) NOTARIZE=true ;;
        debug|release) CONFIG="$arg" ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done
APP="dist/Superdive.app"
ICNS="assets/icons/macos/AppIcon.icns"

swift build -c "$CONFIG" --product Superdive
swift build -c "$CONFIG" --product superdive-cli
swift build -c "$CONFIG" --product BackgroundFixture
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

# MLX Apple Silicon Metal shader library (content-hashed cache in .build/mlx-metallib-cache/).
# MLX searches colocated `mlx.metallib` beside the executable first (`device.cpp:load_default_library`).
# Inside Superdive.app we place the real metallib in Contents/Resources/ and symlink Contents/MacOS/mlx.metallib
# -> ../Resources/mlx.metallib so codesign seals both cleanly in CodeResources (without nested-code errors or
# xattrs on a non-Mach-O file in Contents/MacOS/) and avoids duplicating 4.4 MB inside the app bundle.
scripts/build-mlx-metallib.sh "dist/mlx.metallib"
cp "dist/mlx.metallib" "$APP/Contents/Resources/mlx.metallib"
ln -s "../Resources/mlx.metallib" "$APP/Contents/MacOS/mlx.metallib"

# Sign with a stable identity, so macOS keeps the privacy permissions across rebuilds: an ad-hoc signature changes with
# every build, and macOS then forgets Screen Recording and Accessibility. Developer ID first (the one the shipped apps
# use; its requirement names the team, so grants survive certificate renewals too), then Apple Development.
# SUPERDIVE_SIGN_IDENTITY overrides the choice ("-" signs ad-hoc).
IDENTITY="${SUPERDIVE_SIGN_IDENTITY:-}"
if [[ -z "$IDENTITY" ]]; then
    IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    IDENTITY="$(print -r -- "$IDENTITIES" | awk '/"Developer ID Application:/ {print $2; exit}')"
    [[ -n "$IDENTITY" ]] || IDENTITY="$(print -r -- "$IDENTITIES" | awk '/"Apple Development:/ {print $2; exit}')"
    [[ -n "$IDENTITY" ]] || IDENTITY="-"
fi
if [[ "$IDENTITY" == "-" ]]; then
    [[ "$NOTARIZE" == false ]] || { echo "Notarizing needs a Developer ID identity." >&2; exit 1; }
    codesign --force --sign - "$APP" >/dev/null
    echo "Signed ad-hoc: macOS asks for the permissions again after each rebuild."
else
    # The hardened runtime (notarization requires it) refuses the microphone without its entitlement.
    TIMESTAMP="--timestamp=none"
    [[ "$NOTARIZE" == false ]] || TIMESTAMP="--timestamp"
    codesign --force --options runtime "$TIMESTAMP" --entitlements "Sources/Superdive/Superdive.entitlements" \
        --sign "$IDENTITY" "$APP" >/dev/null
    echo "Signed with $(codesign -dvv "$APP" 2>&1 | awk -F= '/^Authority=/ {print $2; exit}')"
fi
codesign --verify --deep --strict "$APP"

# The test app `superdive bgcheck` launches without activation (LaunchServices launches only bundles).
FIXTURE="dist/BackgroundFixture.app"
rm -rf "$FIXTURE"
mkdir -p "$FIXTURE/Contents/MacOS"
cp "$BIN/BackgroundFixture" "$FIXTURE/Contents/MacOS/BackgroundFixture"
cp "Sources/BackgroundFixture/Info.plist" "$FIXTURE/Contents/Info.plist"
codesign --force --sign - "$FIXTURE" >/dev/null

if [[ "$NOTARIZE" == true ]]; then
    # notarytool's stored credentials: `xcrun notarytool store-credentials <profile>` once per Mac.
    PROFILE="${SUPERDIVE_NOTARY_PROFILE:-superscribe-notarize-2}"
    # The submission goes from a temporary archive: dist/Superdive.zip only ever holds the stapled, assessed app.
    ZIP="dist/Superdive.zip"
    SUBMIT_DIR="$(mktemp -d)"
    trap 'rm -rf "$SUBMIT_DIR"' EXIT
    SUBMIT="$SUBMIT_DIR/Superdive.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$SUBMIT"
    xcrun notarytool submit "$SUBMIT" --keychain-profile "$PROFILE" --wait
    xcrun stapler staple "$APP"
    spctl --assess --type execute --verbose=2 "$APP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    echo "Notarized and stapled: $APP, $ZIP"
fi
echo "Built $APP, $FIXTURE, dist/superdive and dist/mlx.metallib"
