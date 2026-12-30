#!/bin/bash
# Build, sign with Developer ID, notarize and package FansCont as a DMG.
#
#   TEAM_ID=... ASC_KEY_PATH=... ASC_KEY_ID=... ASC_ISSUER_ID=... scripts/release-dmg.sh
#
# Builds the committed HEAD in a temporary copy, so TEAM_ID never has to be written to the checkout.
# Output: .build/release-dmg/FansCont-<version>-arm64.dmg and its .sha256
set -euo pipefail
cd "$(dirname "$0")/.."
: "${TEAM_ID:?}" "${ASC_KEY_PATH:?}" "${ASC_KEY_ID:?}" "${ASC_ISSUER_ID:?}"
identity="${SIGN_IDENTITY:-Developer ID Application}"

out="$PWD/.build/release-dmg"
mkdir -p "$out"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/src" "$work/dmg"
git archive HEAD | tar -x -C "$work/src"
sed -i '' -E "s/(static let teamID = \")[^\"]+/\1$TEAM_ID/" "$work/src/Sources/FanCore/Identity.swift"

SIGN_IDENTITY="$identity" TIMESTAMP_FLAG=--timestamp "$work/src/scripts/build-app.sh"
app="$work/src/.build/FansCont.app"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")
dmg="$out/FansCont-$version-arm64.dmg"

ditto "$app" "$work/dmg/FansCont.app"
ln -s /Applications "$work/dmg/Applications"
hdiutil create -volname "FansCont $version" -srcfolder "$work/dmg" -ov -format UDZO "$dmg" >/dev/null
codesign --force --timestamp --sign "$identity" "$dmg"

xcrun notarytool submit "$dmg" --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" --wait
xcrun stapler staple "$dmg"
(cd "$out" && shasum -a 256 "$(basename "$dmg")" | tee "$(basename "$dmg").sha256")
