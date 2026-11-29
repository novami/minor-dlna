#!/bin/bash
# Builds the LGPL ffmpeg and ffprobe bundled in Contents/Helpers (arm64, macOS 26). Output: build/ffmpeg/out/.
# The source tarball is pinned by version and SHA-256; nothing GPL or nonfree is enabled.
# Run by the "Build ffmpeg" phase of the app target; does nothing when the build is current.
set -euo pipefail

VERSION=9.1
SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
URL="https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz"
TARGET=26.0

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="${FFMPEG_BUILD_DIR:-$ROOT/build/ffmpeg}"
OUT="$WORK/out"
STAMP="$OUT/.stamp"
WANT="$VERSION $SHA256 $TARGET $(shasum -a 256 "$0" | cut -d' ' -f1)"

if [ -x "$OUT/ffmpeg" ] && [ -x "$OUT/ffprobe" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$WANT" ]; then
	exit 0
fi

mkdir -p "$WORK"
TARBALL="$WORK/ffmpeg-$VERSION.tar.xz"
if [ ! -f "$TARBALL" ] || [ "$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)" != "$SHA256" ]; then
	echo "Downloading ffmpeg $VERSION"
	curl -fsSL -o "$TARBALL" "$URL"
fi
[ "$(shasum -a 256 "$TARBALL" | cut -d' ' -f1)" = "$SHA256" ] || { echo "error: ffmpeg tarball SHA-256 mismatch" >&2; exit 1; }

SRC="$WORK/src"
rm -rf "$SRC" "$OUT"
mkdir -p "$SRC" "$OUT"
tar -xJf "$TARBALL" -C "$SRC" --strip-components=1

# Only what the app uses: reading the library's containers and codecs, converting to H.264/AAC/AC-3/FLAC in
# MPEG-TS, fragmented MP4 and HLS, thumbnails, and the test sources (lavfi).
DEMUXERS=aac,ac3,aiff,amr,ape,asf,avi,dts,dtshd,eac3,flac,flv,h264,hevc,image2,image_jpeg_pipe,image_png_pipe,matroska,mjpeg,mlp,mov,mp3,mpegps,mpegts,mpegvideo,ogg,srt,truehd,w64,wav,wv
MUXERS=adts,flac,hls,image2,ipod,matroska,mjpeg,mp4,mov,mpegts,wav,null
ENCODERS=aac,ac3,flac,h264_videotoolbox,hevc_videotoolbox,mjpeg,pcm_s16le,wmav2,wrapped_avframe,rawvideo
VIDEO=av1,bmp,cinepak,dvvideo,flv,gif,h263,h263i,h263p,h264,hevc,indeo2,indeo3,indeo4,indeo5,mjpeg,mjpegb,mpeg1video,mpeg2video,mpeg4,mpegvideo,msmpeg4v1,msmpeg4v2,msmpeg4v3,msvideo1,png,prores,rawvideo,rv10,rv20,rv30,rv40,svq1,svq3,theora,tscc,vc1,vc1image,vp6,vp6a,vp6f,vp8,vp9,wmv1,wmv2,wmv3,wmv3image,wrapped_avframe,zlib
AUDIO=aac,aac_latm,ac3,adpcm_ima_qt,adpcm_ima_wav,adpcm_ms,adpcm_swf,alac,amrnb,amrwb,ape,atrac3,cook,dca,eac3,flac,mlp,mp1,mp2,mp3,mp3float,opus,ra_144,ra_288,sipr,truehd,vorbis,wavpack,wmalossless,wmapro,wmav1,wmav2,wmavoice
PCM=pcm_alaw,pcm_bluray,pcm_dvd,pcm_f32be,pcm_f32le,pcm_f64le,pcm_mulaw,pcm_s16be,pcm_s16le,pcm_s16le_planar,pcm_s24be,pcm_s24le,pcm_s32be,pcm_s32le,pcm_s8,pcm_u8
HWACCELS=av1_videotoolbox,h263_videotoolbox,h264_videotoolbox,hevc_videotoolbox,mpeg1_videotoolbox,mpeg2_videotoolbox,mpeg4_videotoolbox,prores_videotoolbox,vp9_videotoolbox
FILTERS=aformat,anull,anullsrc,aresample,asetpts,atrim,color,copy,crop,format,fps,hflip,hwdownload,hwupload,null,pad,rotate,scale,scale_vt,setpts,sine,testsrc,testsrc2,transpose,transpose_vt,trim,vflip

cd "$SRC"
export MACOSX_DEPLOYMENT_TARGET="$TARGET"
./configure \
	--arch=arm64 --cc=clang \
	--extra-cflags="-arch arm64 -mmacosx-version-min=$TARGET" \
	--extra-ldflags="-arch arm64 -mmacosx-version-min=$TARGET" --extra-libs="-liconv" \
	--disable-gpl --disable-nonfree --disable-autodetect \
	--disable-shared --enable-static \
	--disable-doc --disable-debug --disable-ffplay --disable-network \
	--disable-everything --enable-protocol=file,pipe \
	--enable-demuxer="$DEMUXERS" --enable-muxer="$MUXERS" \
	--enable-encoder="$ENCODERS" --enable-decoder="$VIDEO,$AUDIO,$PCM" \
	--enable-parsers --enable-bsfs --enable-hwaccel="$HWACCELS" \
	--enable-filter="$FILTERS" --enable-indev=lavfi \
	--enable-ffmpeg --enable-ffprobe \
	--enable-videotoolbox --enable-audiotoolbox \
	--enable-zlib --enable-bzlib --enable-iconv
make -j"$(sysctl -n hw.ncpu)"
cp ffmpeg ffprobe "$OUT/"
strip -x "$OUT/ffmpeg" "$OUT/ffprobe"

# Checks: LGPL only, arm64 only, no libraries outside the system.
if "$OUT/ffmpeg" -buildconf | grep -q -e '--enable-gpl' -e '--enable-nonfree' -e 'libx26'; then
	echo "error: the build is not LGPL" >&2
	exit 1
fi
[ "$(lipo -archs "$OUT/ffmpeg")" = "arm64" ] || { echo "error: ffmpeg is not arm64" >&2; exit 1; }
if otool -L "$OUT/ffmpeg" | tail -n +2 | grep -v -e '^[[:space:]]*/usr/lib/' -e '^[[:space:]]*/System/Library/'; then
	echo "error: ffmpeg links a library outside the system" >&2
	exit 1
fi

cp COPYING.LGPLv2.1 "$OUT/FFMPEG-LICENSE.txt"
echo "$WANT" > "$STAMP"
echo "ffmpeg $VERSION ready in $OUT"
