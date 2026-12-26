#!/bin/bash
# Installs a real update over a copy of dist/Downstream.app, and checks that a tampered one is refused.
# Uses a throwaway signing key, its own bundle identifier and a local feed.
set -euo pipefail
cd "$(dirname "$0")/.."
W=$(mktemp -d); PORT=${PORT:-41971}; ID=tech.farhanhameeth.downstream.updatetest; PIDS=()
cleanup() { for p in ${PIDS[@]+"${PIDS[@]}"}; do kill "$p" 2>/dev/null || true; done; pkill -f "$W/" 2>/dev/null || true; defaults delete $ID 2>/dev/null || true; rm -rf "$W" "$HOME/Library/Caches/$ID"; }
trap cleanup EXIT
node -e '
const {privateKey,publicKey}=require("crypto").generateKeyPairSync("ed25519"),fs=require("fs");
fs.writeFileSync(process.argv[1]+"/key",privateKey.export({format:"der",type:"pkcs8"}).subarray(-32).toString("base64"),{mode:0o600});
fs.writeFileSync(process.argv[1]+"/pub",publicKey.export({format:"der",type:"spki"}).subarray(-32).toString("base64"));' "$W"
make_app() { # version, destination
  mkdir -p "$(dirname "$2")"; cp -R dist/Downstream.app "$2"; P="$2/Contents/Info.plist"
  for kv in "CFBundleVersion=$1" "CFBundleShortVersionString=$1" "CFBundleIdentifier=$ID" "SUPublicEDKey=$(cat "$W/pub")" "SUFeedURL=http://127.0.0.1:$PORT/appcast.xml"; do plutil -replace "${kv%%=*}" -string "${kv#*=}" "$P"; done
  plutil -replace SUAutomaticallyUpdate -bool YES "$P"
  codesign --force --sign - "$2"
}
mkdir -p "$W/www"
make_app 99.0.0 "$W/new/Downstream.app"
hdiutil create -quiet -volname "DS update test" -srcfolder "$W/new" -format UDZO "$W/www/u.dmg"
VERSION_OVERRIDE=99.0.0 DMG="$W/www/u.dmg" URL="http://127.0.0.1:$PORT/u.dmg" KEY_FILE="$W/key" PUBLIC_KEY="$(cat "$W/pub")" OUT="$W/www/appcast.xml" scripts/publish-update.sh
python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$W/www" 2> "$W/http.log" & PIDS+=($!)
version() { plutil -extract CFBundleShortVersionString raw "$1/Contents/Info.plist"; }
try() { # name: launch the old version, let it fetch the update, quit, and report what is installed afterwards
  local app="$W/$1/Downstream.app"; make_app 1.0.0 "$app"; mkdir -p "$W/$1-home/files"; : > "$W/http.log"
  defaults delete $ID 2>/dev/null || true; rm -rf "$HOME/Library/Caches/$ID"
  DOWNSTREAM_HOME="$W/$1-home" DOWNSTREAM_PORT=$((PORT + 1)) DOWNSTREAM_YTDLP=/usr/bin/true DOWNSTREAM_UPDATES=1 "$app/Contents/MacOS/Downstream" 2> "$W/$1.log" & local pid=$!; PIDS+=($pid)
  for _ in $(seq 60); do grep -q "u.dmg" "$W/http.log" && break; sleep .5; done
  sleep 6; kill -0 $pid; osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid).terminate" >/dev/null
  for _ in $(seq 30); do [ "$(version "$app" 2>/dev/null)" = 99.0.0 ] && break; sleep .5; done
  RESULT=$(version "$app")
}
try good; [ "$RESULT" = 99.0.0 ] || { echo "FAIL the update wasn't installed ($RESULT)"; tail -5 "$W/good.log"; cat "$W/http.log"; exit 1; }
codesign --verify --deep --strict "$W/good/Downstream.app"
! xattr -pr com.apple.quarantine "$W/good/Downstream.app" 2>/dev/null | grep -q . || { echo "FAIL the updated app is quarantined"; exit 1; }
echo "PASS a signed update installs, and macOS won't block it"
printf 'x' | dd of="$W/www/u.dmg" bs=1 seek=200000 conv=notrunc 2>/dev/null
try bad; grep -q "u.dmg" "$W/http.log"; [ "$RESULT" = 1.0.0 ] || { echo "FAIL a tampered update was installed"; exit 1; }
echo "PASS a tampered update is refused"
