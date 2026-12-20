#!/bin/zsh
# Generates short test media in build/samples with the system ffmpeg (Homebrew, all encoders).
# Development tool only: the app and its own pipeline never use it. Re-run is idempotent.
set -euo pipefail
cd "$(dirname "$0")/.."
FF=${FFMPEG:-$(command -v ffmpeg)}
OUT=build/samples
mkdir -p "$OUT"
T=20
V="testsrc2=size=1920x1080:rate=25:duration=$T"
A="sine=frequency=440:duration=$T"
Q=(-nostdin -hide_banner -v error -y)

make() { # name, args...
	local name=$1; shift
	[ -s "$OUT/$name" ] || { echo "make $name"; "$FF" "${Q[@]}" "$@" "$OUT/$name"; }
}

X264=(-c:v libx264 -preset ultrafast -pix_fmt yuv420p -g 50)
make h264_aac.mkv -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a aac -b:a 192k -shortest
make h264_aac.mp4 -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a aac -b:a 192k -movflags +faststart -shortest
make h264_ac3_51.mkv -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a ac3 -b:a 640k -ac 6 -shortest
make h264_ac3.ts -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a ac3 -b:a 384k -shortest
make h264_ac3.m2ts -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a ac3 -b:a 384k -f mpegts -shortest
make h264_dts_51.mkv -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a dca -strict -2 -b:a 1509k -ac 6 -shortest
make h264_eac3_51.mkv -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a eac3 -b:a 640k -ac 6 -shortest
make mpeg2_ac3.mpg -f lavfi -i "$V" -f lavfi -i "$A" -c:v mpeg2video -b:v 8M -c:a ac3 -b:a 384k -shortest
make divx_ac3.avi -f lavfi -i "$V" -f lavfi -i "$A" -c:v mpeg4 -vtag DIVX -b:v 4M -c:a ac3 -b:a 384k -shortest
make hevc10_eac3_hdr.mkv -f lavfi -i "$V" -f lavfi -i "$A" -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le \
	-x265-params "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:log-level=error" \
	-c:a eac3 -b:a 640k -ac 6 -shortest
make hevc_4k.mkv -f lavfi -i "testsrc2=size=3840x2160:rate=25:duration=10" -c:v hevc_videotoolbox -b:v 25M -tag:v hvc1 -an
make audio.flac -f lavfi -i "$A" -c:a flac
make audio.m4a -f lavfi -i "$A" -c:a alac
make audio.opus -f lavfi -i "$A" -c:a libopus

# External and embedded subtitles
SRT=$OUT/sample.srt
[ -s "$SRT" ] || printf '1\n00:00:01,000 --> 00:00:03,000\nPrvní řádek\n\n2\n00:00:05,000 --> 00:00:08,000\nDruhý řádek\n' > "$SRT"
make h264_srt.mkv -f lavfi -i "$V" -f lavfi -i "$A" -i "$SRT" "${X264[@]}" -c:a aac -c:s srt -shortest

# A truncated file must be reported as unreadable or played as far as it goes, never crash.
[ -s "$OUT/broken.mkv" ] || { echo "make broken.mkv"; head -c 700000 "$OUT/h264_aac.mkv" > "$OUT/broken.mkv"; }
echo "samples in $OUT: $(ls "$OUT" | wc -l | tr -d ' ') files"
