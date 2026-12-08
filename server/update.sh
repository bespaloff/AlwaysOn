#!/bin/bash
# Keeps a web server's copy of the Always On download page in step with the latest GitHub release.
# Run it from cron every few minutes, for example:
#   */5 * * * * $HOME/alwayson-site/update.sh >> $HOME/alwayson-site/update.log 2>&1
#
# It only downloads static files and copies them into the web folder. Nothing it downloads is
# ever executed, and nothing on GitHub needs a way into this server.
set -euo pipefail

REPO="${ALWAYSON_REPO:-bespaloff/AlwaysOn}"
DIR="${ALWAYSON_DIR:-$HOME/alwayson-site}"
WWW="$DIR/www"
STATE="$DIR/current-release"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }

# The "latest" link redirects to the newest release, which tells us its tag without an API key.
tag=$(curl -fsSI -m 30 "https://github.com/$REPO/releases/latest" | tr -d '\r' | sed -n 's#^[Ll]ocation: .*/releases/tag/##p')
if [ -z "$tag" ]; then
	log "could not read the latest release of $REPO"
	exit 1
fi
if [ -f "$STATE" ] && [ "$tag" = "$(cat "$STATE")" ]; then
	exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if ! curl -fsSL -m 120 -o "$tmp/site.tar.gz" "https://github.com/$REPO/releases/download/$tag/site.tar.gz"; then
	log "release $tag has no site.tar.gz (yet); keeping the current page"
	exit 0
fi

mkdir "$tmp/site"
tar -xzf "$tmp/site.tar.gz" -C "$tmp/site" --no-same-owner --no-same-permissions --warning=no-unknown-keyword
find "$tmp/site" -name '._*' -delete

# Refuse anything that does not look like the page: missing files, links or other special
# files, or a download whose checksum is not the one printed on the page.
if [ ! -s "$tmp/site/index.html" ] || [ ! -s "$tmp/site/AlwaysOn.dmg" ]; then
	log "release $tag: page or download missing; keeping the current page"
	exit 1
fi
if [ -n "$(find "$tmp/site" ! -type f ! -type d)" ]; then
	log "release $tag: unexpected file types in the archive; keeping the current page"
	exit 1
fi
sum=$(sha256sum "$tmp/site/AlwaysOn.dmg" | cut -d' ' -f1)
if ! grep -q "$sum" "$tmp/site/index.html"; then
	log "release $tag: the checksum on the page does not match the download; keeping the current page"
	exit 1
fi

mkdir -p "$WWW"
rsync -a --delete "$tmp/site/" "$WWW/"
echo "$tag" > "$STATE"
log "published $tag"
