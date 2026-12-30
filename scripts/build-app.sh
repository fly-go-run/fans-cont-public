#!/bin/bash
# Build, assemble and sign FansCont.app.
#
#   scripts/build-app.sh             build into .build/FansCont.app
#   scripts/build-app.sh --install   also copy to /Applications and link `fan` into ~/.local/bin
#
# Signing identity: $SIGN_IDENTITY, or the first "Apple Development" identity of TEAM_ID.
# $TIMESTAMP_FLAG: "--timestamp" for notarized releases (release-dmg.sh sets it).
set -euo pipefail
cd "$(dirname "$0")/.."

identity_file=Sources/FanCore/Identity.swift
value() { sed -nE "s/.*static let $1 = \"([^\"]+)\".*/\1/p" "$identity_file"; }
TEAM_ID=$(value teamID)
BUNDLE_ID=$(value bundleID)
CLI_ID=$(value cliID)
HELPER_ID=$(value helperID)
AGENT_ID=$(value agentID)
VERSION=$(sed -nE 's/.*static let version = "([^"]+)".*/\1/p' Sources/FanCore/HelperCore.swift)
BUILD=$(date +%Y%m%d%H%M)

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY=$(security find-identity -v -p codesigning | awk '/"Apple Development/ { print $2; exit }')
fi
[[ -n "$SIGN_IDENTITY" ]] || { echo "No Apple Development identity for team $TEAM_ID. Set SIGN_IDENTITY." >&2; exit 1; }

echo "==> swift build (release)"
swift build -c release --product fan
swift build -c release --product fanhelperd
swift build -c release --product FansCont
swift build -c release --product fanagent
BIN=$(swift build -c release --show-bin-path)

APP=.build/FansCont.app
echo "==> assemble $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Library/LaunchDaemons" "$APP/Contents/Library/LaunchAgents"
cp "$BIN/FansCont" "$BIN/fan" "$BIN/fanhelperd" "$BIN/fanagent" "$APP/Contents/MacOS/"
sed -e "s/__BUNDLE_ID__/$BUNDLE_ID/g" -e "s/__VERSION__/$VERSION/g" -e "s/__BUILD__/$BUILD/g" \
  Packaging/Info.plist > "$APP/Contents/Info.plist"
sed -e "s/__BUNDLE_ID__/$BUNDLE_ID/g" -e "s/__HELPER_ID__/$HELPER_ID/g" \
  Packaging/helper.plist > "$APP/Contents/Library/LaunchDaemons/$HELPER_ID.plist"
sed -e "s/__BUNDLE_ID__/$BUNDLE_ID/g" -e "s/__AGENT_ID__/$AGENT_ID/g" \
  Packaging/agent.plist > "$APP/Contents/Library/LaunchAgents/$AGENT_ID.plist"
plutil -lint -s "$APP/Contents/Info.plist" "$APP/Contents/Library/LaunchDaemons/$HELPER_ID.plist" \
  "$APP/Contents/Library/LaunchAgents/$AGENT_ID.plist"

echo "==> codesign with $SIGN_IDENTITY"
sign() { codesign --force --options runtime "${TIMESTAMP_FLAG:---timestamp=none}" --sign "$SIGN_IDENTITY" "$@"; }
sign --identifier "$HELPER_ID" "$APP/Contents/MacOS/fanhelperd"
sign --identifier "$CLI_ID" "$APP/Contents/MacOS/fan"
sign --identifier "$AGENT_ID" "$APP/Contents/MacOS/fanagent"
sign --identifier "$BUNDLE_ID" "$APP"
codesign --verify --strict --deep "$APP"
# The XPC code-signing requirements pin TEAM_ID, so a different team would build an app that can't talk to itself.
for bin in "" /Contents/MacOS/fan /Contents/MacOS/fanhelperd /Contents/MacOS/fanagent; do
  team=$(codesign -dv "$APP$bin" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  [[ "$team" == "$TEAM_ID" ]] || { echo "$APP$bin is signed by team '$team', expected $TEAM_ID" >&2; exit 1; }
done

if [[ "${1:-}" == "--install" ]]; then
  DEST=/Applications/FansCont.app
  echo "==> install to $DEST"
  # Let a running helper hand the fans back before its binary is replaced.
  if [[ -x "$DEST/Contents/MacOS/fan" ]]; then
    "$DEST/Contents/MacOS/fan" debug restart-helper >/dev/null 2>&1 || true
  fi
  # Update in place (rsync writes each file then renames it) so the app keeps its identity
  # in Login Items and running binaries aren't overwritten mid-flight.
  rsync -a --delete "$APP/" "$DEST/"
  mkdir -p "$HOME/.local/bin"
  ln -sf "$DEST/Contents/MacOS/fan" "$HOME/.local/bin/fan"
  # Register anything new (first install, or a newly added launchd plist).
  "$DEST/Contents/MacOS/FansCont" register || true
  # Restart the agent on the new binary; the helper restarts on demand.
  launchctl kickstart -k "gui/$(id -u)/$AGENT_ID" >/dev/null 2>&1 || true
  # Relaunch the menu bar app if it was running, so it isn't left on the old binary.
  if pkill -f "^$DEST/Contents/MacOS/FansCont\$"; then
    sleep 1
    open -g "$DEST"
  fi
  echo "Installed. Check with: fan status"
fi
