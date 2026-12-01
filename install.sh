#!/bin/bash
# Installs (or updates) UniBuds from the latest GitHub release.
#
#   Install: curl -fsSL https://raw.githubusercontent.com/amitdeb9/unibuds/main/install.sh | bash
#   Update:  curl -fsSL https://raw.githubusercontent.com/amitdeb9/unibuds/main/install.sh | bash -s -- --update
#
# --update skips the download when the installed version is already the latest.
set -euo pipefail

REPO="amitdeb9/unibuds"
APP="UniBuds.app"
# The app was called UnifiedBuds before 0.4; an old copy is replaced, not kept beside the new one.
OLD_APP="UnifiedBuds.app"
DEST="/Applications"

update_only=false
[ "${1:-}" = "--update" ] && update_only=true

[ "$(uname)" = "Darwin" ] || { echo "UniBuds runs on macOS only." >&2; exit 1; }

echo "==> Checking the latest UniBuds release..."
# Query GitHub API with cache-busting to always get the freshest release tag
release=$(curl -fsSL -H "Cache-Control: no-cache" "https://api.github.com/repos/$REPO/releases/latest?t=$(date +%s)" 2>/dev/null || true)
latest=$(printf '%s' "$release" | grep -o '"tag_name": *"[^"]*"' | head -1 | sed 's/.*"v\{0,1\}\([^"]*\)"$/\1/' || true)
url=$(printf '%s' "$release" | grep -o '"browser_download_url": *"[^"]*/UniBuds-[^"]*\.zip"' | head -1 | sed 's/.*"\(https[^"]*\)"$/\1/' || true)

# If GitHub API is rate-limited or unavailable, fall back to the release redirect URL
if [ -z "$latest" ] || [ -z "$url" ]; then
    loc=$(curl -sIL "https://github.com/$REPO/releases/latest" 2>/dev/null | grep -i "^location:" | head -1 | tr -d '\r\n' | awk '{print $2}' || true)
    if [ -n "$loc" ]; then
        latest=$(basename "$loc" | sed 's/^v//')
        url="https://github.com/$REPO/releases/download/v${latest}/UniBuds-${latest}.zip"
    fi
fi

[ -n "$latest" ] && [ -n "$url" ] || { echo "Could not determine the latest release for $REPO. Check internet connection." >&2; exit 1; }

# Semantic version comparison: returns 0 if $1 >= $2
version_ge() {
    [ "$1" = "$2" ] && return 0
    local lowest
    lowest=$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)
    [ "$lowest" != "$1" ]
}

installed=""
for existing in "$DEST/$APP" "$DEST/$OLD_APP"; do
    if [ -z "$installed" ] && [ -d "$existing" ]; then
        installed=$(defaults read "$existing/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)
    fi
done

# Always protect against downgrades: if installed is >= latest, never downgrade
if [ -n "${installed}" ] && version_ge "${installed}" "${latest}"; then
    echo "UniBuds ${installed} is already up to date (latest release is ${latest})."
    exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo "==> Downloading UniBuds ${latest}..."
curl -fL --progress-bar "$url" -o "$tmp/UniBuds.zip"
ditto -x -k "$tmp/UniBuds.zip" "$tmp"
[ -d "$tmp/$APP" ] || { echo "The download didn't contain $APP." >&2; exit 1; }

# Quit a running copy so it can be replaced.
for name in UniBuds UnifiedBuds; do
    if pgrep -x "$name" >/dev/null; then
        osascript -e "quit app \"$name\"" >/dev/null 2>&1 || true
        sleep 1
        pkill -x "$name" 2>/dev/null || true
    fi
done

sudo_cmd=""
[ -w "$DEST" ] || sudo_cmd="sudo"
echo "==> Installing to $DEST..."
$sudo_cmd rm -rf "$DEST/$APP" "$DEST/$OLD_APP"
$sudo_cmd ditto "$tmp/$APP" "$DEST/$APP"
$sudo_cmd xattr -dr com.apple.quarantine "$DEST/$APP" 2>/dev/null || true

open "$DEST/$APP"
if [ -n "${installed}" ] && [ "${installed}" != "${latest}" ]; then
    echo "UniBuds updated from ${installed} to ${latest}."
else
    echo "UniBuds ${latest} installed. Allow Bluetooth access when macOS asks."
fi
