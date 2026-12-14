#!/bin/bash
# Builds build/UniBuds.noindex/UniBuds.app, signed with the "UniBuds Signing" certificate
# when it's in the keychain, otherwise ad-hoc. Set SIGN_IDENTITY to override.
#
# macOS remembers Bluetooth and system-audio permissions by the app's signing identity.
# An ad-hoc signature changes with every build, so each update loses those permissions;
# the certificate keeps the identity the same across builds, updates and Macs.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
if [ -z "${SIGN_IDENTITY:-}" ]; then
    SIGN_IDENTITY=$(security find-identity -p codesigning | awk -F'"' '/"UniBuds Signing"/ { split($0, f, " "); print f[2]; exit }')
    SIGN_IDENTITY="${SIGN_IDENTITY:--}"
fi
# Spotlight skips folders ending in .noindex, so the dev build doesn't show up in
# Launchpad next to the installed app.
APP="build/UniBuds.noindex/UniBuds.app"

if [ -z "${SDKROOT:-}" ] && [ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX14.5.sdk" ]; then
    export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX14.5.sdk"
fi

swift build -c "$CONFIG" --build-system native
BIN="$(swift build -c "$CONFIG" --build-system native --show-bin-path)/UniBuds"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/UniBuds"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

codesign --force --options runtime --timestamp=none \
    --entitlements Resources/UniBuds.entitlements \
    --sign "$SIGN_IDENTITY" "$APP"

echo "Built $APP"
