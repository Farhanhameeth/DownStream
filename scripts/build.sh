#!/bin/bash
# Builds dist/Downstream.app for Apple silicon and Intel.
# Set SIGN_IDENTITY to a "Developer ID Application" certificate to sign for distribution.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(cat VERSION)
ARCHS=(--arch arm64 --arch x86_64)
scripts/ffmpeg.sh
swift build -c release --product Downstream "${ARCHS[@]}"
BIN=$(swift build -c release --product Downstream "${ARCHS[@]}" --show-bin-path)
APP=dist/Downstream.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
ICONS=$(mktemp -d)
swift scripts/icon.swift "$ICONS"
iconutil -c icns "$ICONS/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
mkdir -p extension/icons && cp "$ICONS"/extension/*.png extension/icons/
rm -rf "$ICONS"
cp "$BIN/Downstream" "$APP/Contents/MacOS/"
strip -x "$APP/Contents/MacOS/Downstream"
cp vendor/ffmpeg "$APP/Contents/MacOS/"
cp vendor/ffmpeg-LICENSE.txt "$APP/Contents/Resources/"
cp -R extension "$APP/Contents/Resources/extension"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Downstream</string>
<key>CFBundleIdentifier</key><string>tech.farhanhameeth.downstream</string>
<key>CFBundleName</key><string>Downstream</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>$VERSION</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
<key>NSHumanReadableCopyright</key><string>© 2026 Farhan Hameeth. MIT licence.</string>
<key>LSFileQuarantineEnabled</key><true/>
<key>NSDownloadsFolderUsageDescription</key><string>Downstream saves your downloads here.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict></plist>
P
if [ -n "${SIGN_IDENTITY:-}" ]; then
  for f in "$APP/Contents/MacOS/ffmpeg" "$APP"; do codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$f"; done
else
  for f in "$APP/Contents/MacOS/ffmpeg" "$APP"; do codesign --force --sign - "$f"; done   # runs on this Mac; downloads will need "Open Anyway"
fi
echo "Built $APP $VERSION ($(lipo -archs "$APP/Contents/MacOS/Downstream"))"
