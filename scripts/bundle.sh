#!/bin/zsh
# Builds Superdive.app (and the superdive CLI, and the bgcheck fixture app) into dist/.
#   scripts/bundle.sh                release build, signed with your Developer ID (else Apple Development, else ad-hoc)
#   scripts/bundle.sh debug          debug build
#   scripts/bundle.sh --notarize     release build, notarized and stapled, zipped to dist/Superdive.zip
#   scripts/bundle.sh --dmg          release build packaged into dist/Superdive.dmg
#   scripts/bundle.sh --release      shorthand for --notarize --dmg (notarized, stapled .app, .zip, and .dmg), and the
#                                    signed dist/appcast.xml that installed copies update from (scripts/appcast.sh;
#                                    without the project's signing key the feed is skipped)
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="release"
NOTARIZE=false
DMG=false
for arg in "$@"; do
    case "$arg" in
        --notarize) NOTARIZE=true ;;
        --dmg) DMG=true ;;
        --release) NOTARIZE=true; DMG=true ;;
        debug|release) CONFIG="$arg" ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done
APP="dist/Superdive.app"
CLI="dist/superdive"
CLI_ID="com.haugas.superdive.cli"
ICNS="assets/icons/macos/AppIcon.icns"
DMG_OUT="dist/Superdive.dmg"
DMG_BG="assets/dmg/dmg-background.png"
PROFILE="${SUPERDIVE_NOTARY_PROFILE:-superscribe-notarize-2}"

if [[ "$DMG" == true ]]; then
    if ! command -v create-dmg >/dev/null 2>&1; then
        echo "Error: create-dmg is required for --dmg/--release. Install it with: brew install create-dmg" >&2
        exit 1
    fi
    if [[ ! -f "$DMG_BG" ]]; then
        echo "Error: missing DMG background asset: $DMG_BG" >&2
        exit 1
    fi
fi

# The update feed comes last, so what it needs is checked first.
FEED=false
if [[ "$NOTARIZE" == true && "$DMG" == true ]]; then
    code=0
    scripts/appcast.sh --check || code=$?
    case "$code" in
        0) FEED=true ;;
        3) echo "Going on without the update feed." ;;
        *) exit "$code" ;;
    esac
fi

SUBMIT_DIR=""
DMG_STAGE=""
DMG_MOUNT=""
cleanup() {
    if [[ -n "$DMG_MOUNT" ]]; then
        hdiutil detach "$DMG_MOUNT" -quiet 2>/dev/null || hdiutil detach "$DMG_MOUNT" -force -quiet 2>/dev/null || true
        rmdir "$DMG_MOUNT" 2>/dev/null || true
    fi
    [[ -z "$SUBMIT_DIR" ]] || rm -rf "$SUBMIT_DIR"
    [[ -z "$DMG_STAGE" ]] || rm -rf "$DMG_STAGE"
    rm -f dist/rw.*.Superdive.dmg(N)
}
trap cleanup EXIT

swift build -c "$CONFIG" --product Superdive
swift build -c "$CONFIG" --product superdive-cli
swift build -c "$CONFIG" --product BackgroundFixture
BIN="$(swift build -c "$CONFIG" --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN/Superdive" "$APP/Contents/MacOS/Superdive"
cp "Sources/Superdive/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "$BIN/superdive-cli" "$CLI"

# Sparkle (automatic updates). Its XPC services are only for sandboxed apps, which Superdive can't be; headers and
# module maps are only for building.
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
ditto .build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework "$SPARKLE"
for extra in XPCServices Headers PrivateHeaders Modules; do
    rm -rf "$SPARKLE/Versions/B/$extra" "$SPARKLE/$extra"
done

# The licenses of everything inside the app.
cp LICENSE "$APP/Contents/Resources/LICENSE.txt"
cp THIRD-PARTY-NOTICES.txt "$APP/Contents/Resources/THIRD-PARTY-NOTICES.txt"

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
    for nested in "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app" "$SPARKLE" "$APP"; do
        codesign --force --sign - "$nested" >/dev/null
    done
    codesign --force --identifier "$CLI_ID" --sign - "$CLI" >/dev/null
    echo "Signed ad-hoc: macOS asks for the permissions again after each rebuild."
else
    # The hardened runtime (notarization requires it) refuses the microphone without its entitlement.
    TIMESTAMP="--timestamp=none"
    [[ "$NOTARIZE" == false ]] || TIMESTAMP="--timestamp"
    # Nested code first, each with the hardened runtime and this team: updates check that the team stays the same.
    for nested in "$SPARKLE/Versions/B/Autoupdate" "$SPARKLE/Versions/B/Updater.app" "$SPARKLE"; do
        codesign --force --options runtime "$TIMESTAMP" --sign "$IDENTITY" "$nested" >/dev/null
    done
    codesign --force --options runtime "$TIMESTAMP" --entitlements "Sources/Superdive/Superdive.entitlements" \
        --sign "$IDENTITY" "$APP" >/dev/null
    # The command line runs the same code, so it gets the same signature and entitlements (microphone, calendars). It
    # needs no others: MLX makes no code at run time, every library but macOS's own is linked in, and the Apple events of
    # `superdive eval` are osascript's.
    codesign --force --options runtime "$TIMESTAMP" --entitlements "Sources/Superdive/Superdive.entitlements" \
        --identifier "$CLI_ID" --sign "$IDENTITY" "$CLI" >/dev/null
    echo "Signed with $(codesign -dvv "$APP" 2>&1 | awk -F= '/^Authority=/ {print $2; exit}')"
fi
codesign --verify --deep --strict "$APP"
codesign --verify --strict "$CLI"

# The test app `superdive bgcheck` launches without activation (LaunchServices launches only bundles).
FIXTURE="dist/BackgroundFixture.app"
rm -rf "$FIXTURE"
mkdir -p "$FIXTURE/Contents/MacOS"
cp "$BIN/BackgroundFixture" "$FIXTURE/Contents/MacOS/BackgroundFixture"
cp "Sources/BackgroundFixture/Info.plist" "$FIXTURE/Contents/Info.plist"
codesign --force --sign - "$FIXTURE" >/dev/null

if [[ "$NOTARIZE" == true ]]; then
    # notarytool's stored credentials: `xcrun notarytool store-credentials <profile>` once per Mac.
    # The submission goes from a temporary archive: dist/Superdive.zip only ever holds the stapled, assessed app.
    # Notarize and staple the app first so the copy staged into Superdive.dmg also carries its own offline ticket.
    ZIP="dist/Superdive.zip"
    SUBMIT_DIR="$(mktemp -d)"
    SUBMIT="$SUBMIT_DIR/Superdive.zip"
    rm -f "$ZIP"
    ditto -c -k --keepParent "$APP" "$SUBMIT"
    xcrun notarytool submit "$SUBMIT" --keychain-profile "$PROFILE" --wait
    xcrun stapler staple "$APP"
    spctl --assess --type execute --verbose=2 "$APP"
    ditto -c -k --keepParent "$APP" "$ZIP"
    echo "Notarized and stapled: $APP, $ZIP"
fi

if [[ "$DMG" == true ]]; then
    # Unmount any stale volume from an interrupted run and remove stale temporary images.
    hdiutil detach "/Volumes/Superdive" -quiet 2>/dev/null || true
    rm -f "$DMG_OUT" dist/rw.*.Superdive.dmg(N)

    # Stage with ditto so Contents/MacOS/mlx.metallib -> ../Resources/mlx.metallib and the CodeResources seal stay intact.
    DMG_STAGE="$(mktemp -d)"
    ditto "$APP" "$DMG_STAGE/Superdive.app"

    create-dmg \
        --volname "Superdive" \
        --volicon "$ICNS" \
        --background "$DMG_BG" \
        --window-pos 200 120 \
        --window-size 600 400 \
        --icon-size 100 \
        --icon "Superdive.app" 150 190 \
        --hide-extension "Superdive.app" \
        --app-drop-link 450 190 \
        --no-internet-enable \
        "$DMG_OUT" \
        "$DMG_STAGE"

    if [[ "$IDENTITY" != "-" ]]; then
        codesign --force "$TIMESTAMP" --sign "$IDENTITY" "$DMG_OUT"
        codesign --verify --verbose=2 "$DMG_OUT"
    fi

    if [[ "$NOTARIZE" == true ]]; then
        xcrun notarytool submit "$DMG_OUT" --keychain-profile "$PROFILE" --wait
        xcrun stapler staple "$DMG_OUT"
        xcrun stapler validate "$DMG_OUT"
        spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG_OUT"
    fi

    # Smoke-check the packaged DMG: verify the mlx.metallib symlink and sealed app signature inside the read-only mount.
    DMG_MOUNT="$(mktemp -d)"
    hdiutil attach "$DMG_OUT" -readonly -nobrowse -mountpoint "$DMG_MOUNT" >/dev/null
    METALLIB_LINK="$(readlink "$DMG_MOUNT/Superdive.app/Contents/MacOS/mlx.metallib" || true)"
    if [[ "$METALLIB_LINK" != "../Resources/mlx.metallib" ]]; then
        echo "Error: expected Contents/MacOS/mlx.metallib -> ../Resources/mlx.metallib in $DMG_OUT, got '${METALLIB_LINK}'" >&2
        exit 1
    fi
    codesign --verify --deep --strict "$DMG_MOUNT/Superdive.app"
    hdiutil detach "$DMG_MOUNT" -quiet || hdiutil detach "$DMG_MOUNT" -force -quiet
    rmdir "$DMG_MOUNT" 2>/dev/null || true
    DMG_MOUNT=""

    if [[ "$NOTARIZE" == true ]]; then
        echo "Notarized and stapled DMG: $DMG_OUT"
    else
        echo "Packaged DMG: $DMG_OUT"
    fi
fi

if [[ "$FEED" == true ]]; then
    scripts/appcast.sh
elif [[ "$NOTARIZE" == true && "$DMG" == true ]]; then
    # A feed from an earlier build would describe another zip.
    rm -f dist/appcast.xml
    echo "Skipped the update feed (dist/appcast.xml): it needs the project's signing key. The DMG and zip are complete."
fi

echo "Built $APP, $FIXTURE, dist/superdive and dist/mlx.metallib"
