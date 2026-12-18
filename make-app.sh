#!/bin/zsh
# make-app.sh [out folder]: puts Wilco together as Wilco.app (default: ./dist/Wilco.app), with its menu-bar app, the two
# helpers and the scripts, and zips it for a release. Needs Xcode's command line tools (xcode-select --install).
set -e
cd "${0:A:h}"
OUT="${1:-dist}"; APP="$OUT/Wilco.app"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' VERSION 2>/dev/null)"; VERSION="${VERSION:-0.1.0}"
./build.sh
swiftc -O -target arm64-apple-macos14.0 menubar.swift -o Wilco.arm64
swiftc -O -target x86_64-apple-macos14.0 menubar.swift -o Wilco.x86_64
lipo -create Wilco.arm64 Wilco.x86_64 -output Wilco.new && rm -f Wilco.arm64 Wilco.x86_64
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/wilco"
mv Wilco.new "$APP/Contents/MacOS/Wilco"
cp vd ears hear.py wake.py instant.py talk.sh listen.sh prompt.txt LICENSE "$APP/Contents/Resources/wilco/"
# The icon, from brand/icon.svg
ICON="$(mktemp -d)/Wilco.iconset"; mkdir -p "$ICON"
for s in 16 32 128 256 512; do
  swift brand/svg2png.swift brand/icon.svg "$ICON/icon_${s}x${s}.png" $s
  swift brand/svg2png.swift brand/icon.svg "$ICON/icon_${s}x${s}@2x.png" $((s * 2))
done
iconutil -c icns "$ICON" -o "$APP/Contents/Resources/Wilco.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Wilco</string>
  <key>CFBundleDisplayName</key><string>Wilco</string>
  <key>CFBundleIdentifier</key><string>io.github.stopbanning.wilco</string>
  <key>CFBundleExecutable</key><string>Wilco</string>
  <key>CFBundleIconFile</key><string>Wilco</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSSpeechRecognitionUsageDescription</key><string>Wilco turns what you say into words on this Mac, with the Mac's own speech recognition.</string>
  <key>NSMicrophoneUsageDescription</key><string>Wilco listens for what you ask it to do. Your speech is turned into words on this Mac and the sound is not kept.</string>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
PLIST
# Signed on this Mac only (no Apple developer account yet): the first open needs right-click > Open.
codesign --force --deep --sign - "$APP"
( cd "$OUT" && rm -f Wilco.zip && ditto -c -k --keepParent Wilco.app Wilco.zip )
echo "made: $APP and $OUT/Wilco.zip ($(du -sh "$OUT/Wilco.zip" | cut -f1))"
