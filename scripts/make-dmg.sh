#!/bin/bash
# Packages build/UniBuds.noindex/UniBuds.app into build/UniBuds.dmg: the app next to an
# Applications shortcut to drag it onto. Uses only the built-in hdiutil.
set -euo pipefail
cd "$(dirname "$0")/.."

[ -d build/UniBuds.noindex/UniBuds.app ] || scripts/build-app.sh
staging=$(mktemp -d)
trap 'rm -rf "$staging"' EXIT
ditto build/UniBuds.noindex/UniBuds.app "$staging/UniBuds.app"
ln -s /Applications "$staging/Applications"

rm -f build/UniBuds.dmg
hdiutil create -quiet -volname "UniBuds" -srcfolder "$staging" -fs HFS+ -format UDZO -ov build/UniBuds.dmg
echo "Built build/UniBuds.dmg"
