#!/bin/zsh
# Builds "IPTV Player.app" in this folder using Apple's command line tools.
set -e
cd "${0:A:h}"
APP="IPTV Player.app"; W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
mkdir -p "$W/$APP/Contents/MacOS" "$W/$APP/Contents/Frameworks" "$W/$APP/Contents/Resources" "$W/AppIcon.iconset"
# Newer SDKs need a plugin that only full Xcode includes, so prefer the 26.x SDK when it is there.
SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX26*.sdk(N) | tail -1); [[ -n "$SDK" ]] || SDK=$(xcrun --show-sdk-path)
swiftc -O -wmo -sdk "$SDK" -swift-version 5 -target arm64-apple-macosx14.0 -F Vendor -framework VLCKit \
  Sources/*.swift -o "$W/$APP/Contents/MacOS/IPTVPlayer"
cp Info.plist "$W/$APP/Contents/"
ditto Vendor/VLCKit.framework "$W/$APP/Contents/Frameworks/VLCKit.framework"
V="$W/$APP/Contents/Frameworks/VLCKit.framework/Versions/A/VLCKit"
lipo "$V" -thin arm64 -output "$V.thin" && mv "$V.thin" "$V"
cp Vendor/VLCKit-COPYING.txt "$W/$APP/Contents/Resources/"
if [[ ! -f AppIcon.icns ]]; then
  swift -sdk "$SDK" make-icon.swift "$W/AppIcon.iconset" && iconutil -c icns "$W/AppIcon.iconset" -o AppIcon.icns
fi
cp AppIcon.icns "$W/$APP/Contents/Resources/"
xattr -cr "$W/$APP"
codesign --force -s - "$W/$APP/Contents/Frameworks/VLCKit.framework"
codesign --force -s - "$W/$APP"
codesign --verify --deep --strict "$W/$APP"
rm -rf "$APP"; ditto "$W/$APP" "$APP"
echo "Built $APP"
