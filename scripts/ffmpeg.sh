#!/bin/bash
# Builds the small ffmpeg that ships inside the app: vendor/ffmpeg, for Apple silicon and Intel.
# It only joins and repackages media. LGPL parts only, no network access, no outside libraries.
set -euo pipefail
cd "$(dirname "$0")/.."
V=9.1; SHA=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
mkdir -p vendor; cd vendor
STAMP="$V $(shasum ../scripts/ffmpeg.sh | cut -c1-12)"
[ "$(cat ffmpeg.stamp 2>/dev/null)" = "$STAMP" ] && [ -x ffmpeg ] && exit 0
TAR="ffmpeg-$V.tar.xz"
[ -f "$TAR" ] || curl -fsSL -o "$TAR" "https://ffmpeg.org/releases/$TAR"
echo "$SHA  $TAR" | shasum -a 256 -c - >/dev/null
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
tar -xf "$TAR" -C "$W"
build() {
  mkdir "$W/$1"; cd "$W/$1"
  "$W/ffmpeg-$V/configure" --arch="$1" --target-os=darwin --enable-cross-compile --cc="clang -arch $1" --disable-x86asm \
    --extra-cflags=-mmacosx-version-min=14.0 --extra-ldflags=-mmacosx-version-min=14.0 \
    --disable-everything --disable-autodetect --disable-network --disable-doc --disable-debug --enable-small \
    --disable-ffplay --disable-ffprobe --disable-avdevice \
    --enable-protocol=file,pipe,crypto \
    --enable-demuxer=hls,mov,mpegts,matroska,aac,mp3,ac3,eac3,flac,ogg,wav,concat \
    --enable-muxer=mp4,mov,ipod,matroska,webm,mpegts,adts,mp3,ogg,opus,null \
    --enable-parser=h264,hevc,av1,vp8,vp9,aac,aac_latm,mpegaudio,ac3,opus,vorbis,flac \
    --enable-bsf=aac_adtstoasc,h264_mp4toannexb,hevc_mp4toannexb,extract_extradata,vp9_superframe,vp9_superframe_split,av1_frame_merge,setts \
    --enable-decoder=h264,hevc,aac,mp3,opus,vorbis,ac3,eac3,flac --enable-encoder=aac \
    --enable-filter=aresample,aformat,anull,null,format,atrim,trim > configure.log 2>&1 || { tail -20 configure.log; return 1; }
  make -j"$(( ($(sysctl -n hw.ncpu) + 1) / 2 ))" ffmpeg > make.log 2>&1 || { tail -20 make.log; return 1; }
  strip ffmpeg
}
(build arm64) & A=$!; (build x86_64) & B=$!
wait $A; wait $B
lipo -create "$W/arm64/ffmpeg" "$W/x86_64/ffmpeg" -output ffmpeg
cp "$W/ffmpeg-$V/COPYING.LGPLv2.1" ffmpeg-LICENSE.txt
echo "$STAMP" > ffmpeg.stamp
