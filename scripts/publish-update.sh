#!/bin/bash
# Offers a published release to everyone who already has the app.
# Run after GitHub has finished the release. Checks the public installer, signs it with the key in this
# Mac's Keychain, and writes appcast.xml. Commit and push that file to announce the update.
# The end-to-end test overrides DMG, URL, KEY_FILE, PUBLIC_KEY and OUT.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=${VERSION_OVERRIDE:-$(cat VERSION)}
URL=${URL:-https://github.com/Farhanhameeth/DownStream/releases/download/v$VERSION/Downstream-$VERSION.dmg}
PUBLIC_KEY=${PUBLIC_KEY:-$(cat scripts/update-key.pub)}
OUT=${OUT:-appcast.xml}
SIGN=.build/artifacts/sparkle/Sparkle/bin/sign_update
[ -x "$SIGN" ] || swift package resolve
W=$(mktemp -d); trap 'hdiutil detach "$W/m" -force -quiet 2>/dev/null || true; rm -rf "$W"' EXIT
if [ -z "${DMG:-}" ]; then
  DMG="$W/Downstream-$VERSION.dmg"
  curl -sfL -o "$DMG" "$URL"; curl -sfL -o "$DMG.sha256" "$URL.sha256"
  (cd "$W" && shasum -a 256 -c "$DMG.sha256")
fi
hdiutil attach "$DMG" -readonly -nobrowse -noautoopen -quiet -mountpoint "$W/m"
APP="$W/m/Downstream.app"
codesign --verify --deep --strict "$APP"
[ "$(defaults read "$APP/Contents/Info" CFBundleShortVersionString)" = "$VERSION" ] || { echo "The installer isn't version $VERSION" >&2; exit 1; }
[ "$(defaults read "$APP/Contents/Info" SUPublicEDKey)" = "$PUBLIC_KEY" ] || { echo "The installer has a different update key" >&2; exit 1; }
KEY=(); [ -z "${KEY_FILE:-}" ] || KEY=(--ed-key-file "$KEY_FILE")
SIGNATURE=$("$SIGN" ${KEY[@]+"${KEY[@]}"} -p "$DMG")
"$SIGN" ${KEY[@]+"${KEY[@]}"} --verify "$DMG" "$SIGNATURE"
VERSION="$VERSION" URL="$URL" SIGNATURE="$SIGNATURE" LENGTH=$(stat -f %z "$DMG") python3 - "$OUT" <<'P'
import email.utils, html, os, re, sys
e = {k: html.escape(os.environ[k]) for k in ("VERSION", "URL", "SIGNATURE", "LENGTH")}
section = re.search(r"^## " + re.escape(os.environ["VERSION"]) + r"\n(.*?)(?=^## |\Z)", open("CHANGELOG.md").read(), re.S | re.M)
notes = "".join(f"<li>{html.escape(l[2:])}</li>" for l in (section.group(1) if section else "").splitlines() if l.startswith("- "))
open(sys.argv[1], "w").write(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Downstream</title>
    <item>
      <title>Downstream {e['VERSION']}</title>
      <pubDate>{email.utils.formatdate()}</pubDate>
      <sparkle:version>{e['VERSION']}</sparkle:version>
      <sparkle:shortVersionString>{e['VERSION']}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description><![CDATA[<ul>{notes}</ul>]]></description>
      <enclosure url="{e['URL']}" length="{e['LENGTH']}" type="application/octet-stream" sparkle:edSignature="{e['SIGNATURE']}"/>
    </item>
  </channel>
</rss>
""")
P
echo "Wrote $OUT for $VERSION. Commit and push it to announce the update."
