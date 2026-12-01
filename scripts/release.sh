#!/bin/bash
# Builds UniBuds and publishes it as a GitHub release: a zip that install.sh
# downloads and a DMG for direct download.
# Bump CFBundleShortVersionString (and CFBundleVersion) in Resources/Info.plist first.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
TAG="v$VERSION"
ZIP="build/UniBuds-$VERSION.zip"
# Versions before the rename (0.3.x) update from the first zip in the release and
# expect UnifiedBuds.app inside it. Ship the same app under that folder name for
# them; it renames itself to UniBuds.app on first launch.
LEGACY_ZIP="build/Legacy-UnifiedBuds.zip"

if gh release view "$TAG" >/dev/null 2>&1; then
    echo "Release $TAG already exists. Bump the version in Resources/Info.plist." >&2
    exit 1
fi

# The release tag must point at the code being built, so require it to be pushed.
if [ -n "$(git status --porcelain)" ]; then
    echo "Commit your changes before releasing." >&2
    exit 1
fi
git fetch -q origin
if [ "$(git rev-parse HEAD)" != "$(git rev-parse @{u})" ]; then
    echo "Push your commits before releasing." >&2
    exit 1
fi

scripts/build-app.sh
rm -f "$ZIP" "$LEGACY_ZIP"
ditto -c -k --keepParent build/UniBuds.noindex/UniBuds.app "$ZIP"
legacy=$(mktemp -d)
trap 'rm -rf "$legacy"' EXIT
ditto build/UniBuds.noindex/UniBuds.app "$legacy/UnifiedBuds.app"
ditto -c -k --keepParent "$legacy/UnifiedBuds.app" "$LEGACY_ZIP"
# The DMG keeps a fixed name so .../releases/latest/download/UniBuds.dmg always works.
scripts/make-dmg.sh

# GitHub lists assets by name, and old updaters take the first zip: the "Legacy-"
# prefix sorts it ahead of UniBuds-$VERSION.zip.
gh release create "$TAG" "$LEGACY_ZIP" --target "$(git rev-parse HEAD)" --title "UniBuds $VERSION" --generate-notes
gh release upload "$TAG" "$ZIP" build/UniBuds.dmg
echo "Published $TAG"
