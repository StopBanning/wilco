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
cp vd ears chatvoice hear.py as_claude.py gemini.py chatgpt.py chatgpt_account.py chatgpt_voice.py wake.py instant.py commands.py plat.py talk.sh listen.sh prompt.txt LICENSE "$APP/Contents/Resources/wilco/"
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
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSSpeechRecognitionUsageDescription</key><string>Wilco turns what you say into words on this Mac, with the Mac's own speech recognition.</string>
  <key>NSMicrophoneUsageDescription</key><string>Wilco listens for what you ask it to do. Your speech is turned into words on this Mac and the sound is not kept.</string>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
</dict></plist>
PLIST
# Signed with Wilco's own key when it is on this Mac (~/work/wilco-signing, or WILCO_SIGN_DIR). macOS ties a person's
# permissions to the key, so they carry over to every update. Without the key, it is signed for this Mac only, and
# every update needs the permissions again. Either way Apple hasn't checked it, so a browser download asks once.
SIGN_DIR="${WILCO_SIGN_DIR:-$HOME/work/wilco-signing}"
KC="$SIGN_DIR/wilco-signing.keychain-db"
if [[ -f "$KC" ]]; then
  security unlock-keychain -p "$(cat "$SIGN_DIR/keychain-password.txt")" "$KC"
  ID="$(security find-identity -p codesigning "$KC" | awk '/"Wilco Code Signing"/ {print $2; exit}')"
  for f in "$APP/Contents/Resources/wilco/vd" "$APP/Contents/Resources/wilco/ears" "$APP/Contents/Resources/wilco/chatvoice"; do
    codesign --force --keychain "$KC" --sign "$ID" -i "io.github.stopbanning.wilco.$(basename "$f")" "$f"
  done
  codesign --force --keychain "$KC" --sign "$ID" "$APP"
  echo "signed with Wilco's key ($ID)"
else
  echo "note: Wilco's signing key isn't on this Mac; signing for this Mac only (updates will need permissions again)"
  codesign --force --deep --sign - "$APP"
fi
codesign --verify --strict "$APP"
( cd "$OUT" && rm -f Wilco.zip && ditto -c -k --keepParent Wilco.app Wilco.zip )
# The zip on its own, away from this folder, as it will be on someone's Mac: hear.py finds every file it needs, and
# running it leaves the app as it was signed. 21 Dec 2026: plat.py was missing from the list above, so the next release
# would not have started for anyone, and no test noticed, because tests run from this folder, which has the file.
TRY="$(mktemp -d)"; ditto -x -k "$OUT/Wilco.zip" "$TRY"
( cd "$TRY" && VD_HOME="$TRY/home" python3 -I Wilco.app/Contents/Resources/wilco/hear.py --help >/dev/null ) \
  || { echo "the app does not start on its own: is a file missing from the list above?" >&2; rm -rf "$TRY"; exit 1; }
codesign --verify --strict "$TRY/Wilco.app" \
  || { echo "running the app changes what is in it, which breaks its signature" >&2; rm -rf "$TRY"; exit 1; }
rm -rf "$TRY"
echo "made: $APP and $OUT/Wilco.zip ($(du -sh "$OUT/Wilco.zip" | cut -f1))"
