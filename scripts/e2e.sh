#!/bin/bash
# End-to-end tests. Needs node and ffmpeg; uses only temporary files and local connections.
set -euo pipefail
cd "$(dirname "$0")/.."
W=$(mktemp -d); PORT=${PORT:-41999}
trap 'kill $SRV 2>/dev/null || true; rm -rf "$W"' EXIT
SRC=(-f lavfi -i testsrc2=s=640x360:r=25:d=8 -f lavfi -i sine=440:d=8)
X264=(-c:v libx264 -preset ultrafast -g 50 -pix_fmt yuv420p -c:a aac)
mkdir -p "$W"/{hls,aes,fmp4,dash}
ff() { ffmpeg -v error -y "$@"; }
ff "${SRC[@]}" "${X264[@]}" "$W/v360.mp4"
ff -i "$W/v360.mp4" "${X264[@]}" -vf scale=320:180 "$W/v180.mp4"
for h in 360 180; do ff -i "$W/v$h.mp4" -an -c copy -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_filename "$W/hls/v${h}_seg%d.ts" "$W/hls/$h.m3u8"; done
ff -i "$W/v360.mp4" -vn -c copy -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_filename "$W/hls/a_seg%d.ts" "$W/hls/audio.m3u8"
printf '#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="en",DEFAULT=YES,URI="audio.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=320x180,AUDIO="a"\n180.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=640x360,AUDIO="a"\n360.m3u8\n' > "$W/hls/master.m3u8"
openssl rand 16 > "$W/aes/k.key"; printf 'k.key\n%s\n' "$W/aes/k.key" > "$W/aes/info"
ff -i "$W/v360.mp4" -c copy -f hls -hls_time 2 -hls_playlist_type vod -hls_key_info_file "$W/aes/info" -hls_segment_filename "$W/aes/seg%d.ts" "$W/aes/a.m3u8"
ff -i "$W/v360.mp4" -c copy -f hls -hls_time 2 -hls_playlist_type vod -hls_segment_type fmp4 -hls_flags single_file "$W/fmp4/f.m3u8"
ff -i "$W/v360.mp4" -i "$W/v180.mp4" -map 0:v -map 1:v -map 0:a -c copy -seg_duration 2 -init_seg_name 'i$RepresentationID$.m4s' -media_seg_name 'seg$RepresentationID$-$Number%05d$.m4s' -f dash "$W/dash/m.mpd"
printf '#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES,URI="skd://x"\n#EXTINF:4,\na.ts\n#EXT-X-ENDLIST\n' > "$W/drm.m3u8"
printf '#EXTM3U\n#EXTINF:4,\na.ts\n' > "$W/live.m3u8"
echo '<p>hi' > "$W/page.html"
node scripts/test-server.mjs "$W" "$PORT" & SRV=$!
sleep 1
# Test with the ffmpeg that ships in the app; the system one only makes and checks test videos.
scripts/ffmpeg.sh; export DOWNSTREAM_FFMPEG="$PWD/vendor/ffmpeg"
export DOWNSTREAM_YTDLP="$PWD/scripts/fake-yt-dlp"
export DOWNSTREAM_TEST_SERVER="http://127.0.0.1:$PORT"
swift build --build-tests 2>&1 | grep -E "error:" || true
# The groups are independent, so run them side by side.
pids=()
for t in $(sed -nE 's/^    func (test[A-Za-z]+)\(\).*/\1/p' Tests/DownstreamCoreTests/EndToEndTests.swift | grep -v testFreshInstall); do swift test --skip-build --filter "EndToEndTests/$t" > "$W/$t.log" 2>&1 & pids+=($!); done
status=0; for p in "${pids[@]}"; do wait "$p" || status=1; done
grep -hE "error:|passed \(|failed \(|took" "$W"/*.log || cat "$W"/*.log
if [ $status != 0 ] && [ -n "${GITHUB_ACTIONS:-}" ]; then
  grep -hE "error:|Fatal|crash" "$W"/*.log | sed -E 's/.*error: /::error::/' | cut -c1-900 | head -10
  tail -n 3 "$W"/*.log
fi
exit $status
