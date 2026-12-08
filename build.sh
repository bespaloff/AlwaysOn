#!/bin/sh
# ./build.sh            builds build/AlwaysOn.app (Apple silicon + Intel), signed for this Mac only
# ./build.sh install    ...then copies it to /Applications and launches it
# ./build.sh release    ...signed with Developer ID and notarized, packed as build/AlwaysOn.dmg for sharing
set -e
cd "$(dirname "$0")"

APP=build/AlwaysOn.app
IDENTITY="${ALWAYSON_SIGN_IDENTITY:-Developer ID Application}"
NOTARY_PROFILE="${ALWAYSON_NOTARY_PROFILE:-notarytool}"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for arch in arm64 x86_64; do
	swiftc -O -target "$arch-apple-macos13.0" main.swift -o "build/AlwaysOn-$arch"
done
lipo -create build/AlwaysOn-arm64 build/AlwaysOn-x86_64 -output "$APP/Contents/MacOS/AlwaysOn"
rm build/AlwaysOn-arm64 build/AlwaysOn-x86_64
cp Info.plist "$APP/Contents/Info.plist"
cp assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

if [ "$1" = "release" ]; then
	codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
	DMG=build/AlwaysOn.dmg
	STAGE=build/dmg
	rm -rf "$STAGE" "$DMG"
	mkdir -p "$STAGE"
	ditto "$APP" "$STAGE/AlwaysOn.app"
	ln -s /Applications "$STAGE/Applications"
	hdiutil create -quiet -volname "Always On" -srcfolder "$STAGE" -ov -format UDZO "$DMG"
	rm -rf "$STAGE"
	codesign --force --timestamp --sign "$IDENTITY" "$DMG"
	# Apple checks the disk image and everything in it; the ticket is then attached to the image.
	xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
	xcrun stapler staple "$DMG"
	echo "Built $DMG"
	exit 0
fi

codesign --force --sign - "$APP"
echo "Built $APP"

if [ "$1" = "install" ]; then
	# Ask a running copy to quit cleanly so it restores normal sleep first.
	pkill -TERM -x AlwaysOn 2>/dev/null && sleep 1
	rm -rf /Applications/AlwaysOn.app
	cp -R "$APP" /Applications/AlwaysOn.app
	open /Applications/AlwaysOn.app
	echo "Installed and launched /Applications/AlwaysOn.app"
fi
