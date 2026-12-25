#!/bin/bash
# Packs dist/Downstream.app into a drag-to-install disk image.
# Set NOTARY_PROFILE (from `xcrun notarytool store-credentials`) to notarize a Developer ID build.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(cat VERSION); OUT="dist/Downstream-$VERSION.dmg"; NAME="Downstream $VERSION"
[ -d dist/Downstream.app ] || { echo "Run scripts/build.sh first" >&2; exit 1; }
[ ! -e "/Volumes/$NAME" ] || { echo "Eject \"$NAME\" first" >&2; exit 1; }
W=$(mktemp -d); DEV=""
trap '[ -z "$DEV" ] || hdiutil detach "$DEV" -force >/dev/null 2>&1 || true; rm -rf "$W"' EXIT
mkdir -p "$W/root/.background"
cp -R dist/Downstream.app "$W/root/"
ln -s /Applications "$W/root/Applications"
swift scripts/dmg-background.swift "$W/1.png" 1; swift scripts/dmg-background.swift "$W/2.png" 2
tiffutil -cathidpicheck "$W/1.png" "$W/2.png" -out "$W/root/.background/background.tiff" 2>/dev/null
hdiutil create -quiet -volname "$NAME" -srcfolder "$W/root" -fs HFS+ -format UDRW "$W/rw.dmg"
DEV=$(hdiutil attach "$W/rw.dmg" -readwrite -noverify -nobrowse -noautoopen 2>/dev/null | awk '/^\/dev\// {print $1; exit}')
python3 scripts/dmg-layout.py "/Volumes/$NAME"
rm -rf "/Volumes/$NAME/.fseventsd"; sync
hdiutil detach "$DEV" -quiet || { sleep 2; hdiutil detach "$DEV" -force -quiet; }; DEV=""
rm -f "$OUT"; hdiutil convert "$W/rw.dmg" -quiet -format UDZO -imagekey zlib-level=9 -o "$OUT"
if [ -n "${SIGN_IDENTITY:-}" ]; then codesign --timestamp --sign "$SIGN_IDENTITY" "$OUT"; fi
if [ -n "${NOTARY_PROFILE:-}" ]; then xcrun notarytool submit "$OUT" --keychain-profile "$NOTARY_PROFILE" --wait; xcrun stapler staple "$OUT"; fi
(cd dist && shasum -a 256 "Downstream-$VERSION.dmg" | tee "Downstream-$VERSION.dmg.sha256")
