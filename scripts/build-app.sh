#!/bin/bash
# Builds build/UniBuds.noindex/UniBuds.app. Set SIGN_IDENTITY to a "Developer ID Application"
# identity for distribution; defaults to ad-hoc signing for local use.
set -euo pipefail
cd "$(dirname "$0")/.."

CONFIG="${CONFIG:-release}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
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
