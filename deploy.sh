#!/bin/sh
# Assembles the download page in build/site and uploads it to a web server over SSH.
# Run ./build.sh release first.
#   ./deploy.sh local    only assemble, do not upload
#
# The server is read from DEPLOY_HOST (user@host) and DEPLOY_PATH (folder on the server),
# set in the environment or in a .deploy.env file next to this script (not committed).
set -e
cd "$(dirname "$0")"
[ -f .deploy.env ] && . ./.deploy.env

DMG=build/AlwaysOn.dmg
OUT=build/site
[ -f "$DMG" ] || { echo "Run ./build.sh release first"; exit 1; }

VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Info.plist)
SIZE=$(awk -v b="$(stat -f %z "$DMG")" 'BEGIN { printf "%.1f MB", b / 1000000 }')
SHA=$(shasum -a 256 "$DMG" | cut -d' ' -f1)

rm -rf "$OUT"
mkdir -p "$OUT"
cp -R site/ "$OUT/"
cp "$DMG" "$OUT/AlwaysOn.dmg"
sed -i '' -e "s/__VERSION__/$VERSION/g" -e "s/__SIZE__/$SIZE/g" -e "s/__SHA__/$SHA/g" "$OUT/index.html"
# The same page as one archive, for release uploads. Without macOS-only metadata,
# which would show up as stray "._" files on a Linux server.
COPYFILE_DISABLE=1 tar --no-xattrs -czf build/site.tar.gz -C "$OUT" .
echo "Assembled $OUT and build/site.tar.gz (version $VERSION, $SIZE)"
[ "$1" = "local" ] && exit 0

: "${DEPLOY_HOST:?Set DEPLOY_HOST=user@host in the environment or in .deploy.env}"
DEPLOY_PATH="${DEPLOY_PATH:-alwayson-site/www}"
rsync -az --delete "$OUT/" "$DEPLOY_HOST:$DEPLOY_PATH/"
echo "Uploaded to $DEPLOY_HOST:$DEPLOY_PATH"
