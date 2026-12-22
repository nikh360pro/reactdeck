#!/bin/bash
# Builds dist/ReactDeck.app and dist/ReactDeck.dmg.
# SIGN_ID is the SHA-1 of a code signing certificate. Without it the app is signed ad hoc, and
# macOS forgets the screen recording permission on every update.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${VERSION:-1.0.0}"
APP=dist/ReactDeck.app

swift build -c release --arch arm64 --arch x86_64 --product ReactDeck
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"

rm -rf dist && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/ReactDeck" "$APP/Contents/MacOS/"
swift scripts/make_icon.swift dist/AppIcon.iconset
iconutil -c icns dist/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf dist/AppIcon.iconset

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>app.reactdeck.mac</string>
<key>CFBundleName</key><string>ReactDeck</string>
<key>CFBundleExecutable</key><string>ReactDeck</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.video</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSCameraUseContinuityCameraDeviceType</key><true/>
<key>NSCameraUsageDescription</key><string>Records your face for your reaction videos.</string>
<key>NSMicrophoneUsageDescription</key><string>Records your voice for your reaction videos.</string>
<key>NSScreenCaptureUsageDescription</key><string>Records the video you are reacting to.</string>
<key>NSAudioCaptureUsageDescription</key><string>Records the sound of the video you are reacting to.</string>
</dict></plist>
PLIST

codesign --force --sign "${SIGN_ID:--}" --identifier app.reactdeck.mac "$APP"
codesign --verify --strict --verbose=2 "$APP"
codesign -d -r- "$APP"

mkdir -p dist/dmg && cp -R "$APP" dist/dmg/ && ln -s /Applications dist/dmg/Applications
hdiutil create -volname ReactDeck -srcfolder dist/dmg -ov -format UDZO dist/ReactDeck.dmg
rm -rf dist/dmg
