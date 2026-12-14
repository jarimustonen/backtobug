#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-0.2.0}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "VERSION must be a semantic version such as 0.1.0" >&2
    exit 1
fi
if [[ -n "${NOTARY_PROFILE:-}" && -z "${SIGNING_IDENTITY:-}" ]]; then
    echo "SIGNING_IDENTITY is required for notarization" >&2
    exit 1
fi
APP="dist/Back to Bug.app"
if [[ "${1:-}" == "--local" ]]; then
    identity="$(git config --local --get backtobug.signingIdentity || true)"
    bundle_id="$(git config --local --get backtobug.bundleID || true)"
    if [[ -z "$identity" || "$identity" == "-" || -z "$bundle_id" ]]; then
        echo "Configure backtobug.signingIdentity and backtobug.bundleID in local Git config." >&2
        exit 1
    fi
    APP=".build/local/Back to Bug.app"
fi
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swift build --configuration release --arch arm64 --arch x86_64
BIN_PATH="$(swift build --configuration release --arch arm64 --arch x86_64 --show-bin-path)"
cp "$BIN_PATH/BackToBug" "$APP/Contents/MacOS/BackToBug"
lipo "$APP/Contents/MacOS/BackToBug" -verify_arch arm64
lipo "$APP/Contents/MacOS/BackToBug" -verify_arch x86_64
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp LICENSE "$APP/Contents/Resources/LICENSE"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD_NUMBER:-1}" "$APP/Contents/Info.plist"
swift scripts/make-icon.swift .build/AppIcon.iconset
iconutil -c icns .build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
if [[ "${1:-}" == "--local" ]]; then
    plutil -replace CFBundleIdentifier -string "$bundle_id" "$APP/Contents/Info.plist"
    for key in CFBundleName CFBundleDisplayName; do
        plutil -replace "$key" -string "Back to Bug Editor" "$APP/Contents/Info.plist"
    done
    codesign --force --timestamp=none --sign "$identity" "$APP"
    codesign --verify --deep --strict "$APP"
    echo "Built $APP"
    exit 0
fi
if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$APP"
else
    codesign --force --sign - "$APP"
fi
codesign --verify --deep --strict "$APP"
plutil -lint "$APP/Contents/Info.plist"

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/Back to Bug.app"
ln -s /Applications "$STAGING/Applications"
DMG="dist/BackToBug-${VERSION}-universal.dmg"
rm -f "$DMG"
hdiutil create -volname "Back to Bug" -srcfolder "$STAGING" -ov -format UDZO "$DMG"
if [[ -n "${SIGNING_IDENTITY:-}" ]]; then
    codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$DMG"
    codesign --verify --strict "$DMG"
fi
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait --timeout 1h
    xcrun stapler staple "$DMG"
    xcrun stapler validate "$DMG"
    spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
fi
(cd dist && shasum -a 256 "$(basename "$DMG")") > "$DMG.sha256"
echo "Built $DMG"
