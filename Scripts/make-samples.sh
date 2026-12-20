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
make h264_ac3.m2ts -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a ac3 -b:a 384k -f mpegts -mpegts_m2ts_mode 1 -shortest
make h264_dts_51.mkv -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a dca -strict -2 -b:a 1509k -ac 6 -shortest
make h264_eac3_51.mkv -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a eac3 -b:a 640k -ac 6 -shortest
make mpeg2_ac3.mpg -f lavfi -i "$V" -f lavfi -i "$A" -c:v mpeg2video -b:v 8M -c:a ac3 -b:a 384k -shortest
make divx_ac3.avi -f lavfi -i "$V" -f lavfi -i "$A" -c:v mpeg4 -vtag DIVX -b:v 4M -c:a ac3 -b:a 384k -shortest
make hevc10_eac3_hdr.mkv -f lavfi -i "$V" -f lavfi -i "$A" -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le \
	-x265-params "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:log-level=error" \
	-c:a eac3 -b:a 640k -ac 6 -shortest
make hevc_4k.mkv -f lavfi -i "testsrc2=size=3840x2160:rate=25:duration=10" -c:v hevc_videotoolbox -b:v 25M -tag:v hvc1 -an
make h264_flac.mkv -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a flac -shortest
make h264_opus.mkv -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a libopus -shortest
# Vorbis from libvorbis (brew install vorbis-tools): the ffmpeg encoder couples channels in a way other decoders do not agree on.
if [ ! -s "$OUT/h264_vorbis.mkv" ] && command -v oggenc >/dev/null; then
	echo "make h264_vorbis.mkv"
	tmp=$(mktemp -d)
	"$FF" "${Q[@]}" -f lavfi -i "sine=frequency=440:duration=$T" -f lavfi -i "sine=frequency=660:duration=$T" -filter_complex "[0][1]amerge=inputs=2[a]" -map "[a]" -c:a pcm_s16le "$tmp/a.wav"
	oggenc -Q -q 5 -o "$tmp/a.ogg" "$tmp/a.wav"
	"$FF" "${Q[@]}" -f lavfi -i "testsrc2=size=320x240:rate=25:duration=$T" -i "$tmp/a.ogg" -c:v libx264 -preset ultrafast -c:a copy -shortest "$OUT/h264_vorbis.mkv"
	rm -rf "$tmp"
fi
make audio.flac -f lavfi -i "$A" -c:a flac
make audio.aac -f lavfi -i "$A" -c:a aac -f adts
make audio.m4a -f lavfi -i "$A" -c:a alac
make audio.opus -f lavfi -i "$A" -c:a libopus

# Containers and codecs beyond the basics, tags and cover art
COVER=$OUT/cover.png
[ -s "$COVER" ] || "$FF" "${Q[@]}" -f lavfi -i "testsrc2=size=300x300:rate=1:duration=1" -frames:v 1 "$COVER"
TAGS=(-metadata title="Píseň č. 1" -metadata artist="Interpret" -metadata album_artist="Album Interpret" -metadata album="Album"
	-metadata genre="Rock" -metadata date=2019 -metadata track=3/12 -metadata disc=1/2)
make tagged.m4a -f lavfi -i "$A" -i "$COVER" -map 0:a -map 1:v -c:a aac -c:v mjpeg -disposition:v attached_pic "${TAGS[@]}"
make tagged.mp3 -f lavfi -i "$A" -i "$COVER" -map 0:a -map 1:v -c:a libmp3lame -b:a 192k -c:v copy -id3v2_version 3 "${TAGS[@]}"
make tagged.flac -f lavfi -i "$A" -i "$COVER" -map 0:a -map 1:v -c:a flac -c:v copy -disposition:v attached_pic "${TAGS[@]}"
make tagged.ogg -f lavfi -i "$A" -c:a libopus "${TAGS[@]}"
make plain.wav -f lavfi -i "$A" -c:a pcm_s16le
make h264_eac3.mp4 -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a eac3 -b:a 640k -ac 6 -shortest
make h264_aac_frag.mp4 -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a aac -b:a 192k -movflags frag_keyframe+empty_moov+default_base_moof -shortest
make hevc10.mp4 -f lavfi -i "$V" -f lavfi -i "$A" -c:v libx265 -preset ultrafast -pix_fmt yuv420p10le -tag:v hvc1 -x265-params log-level=error -c:a aac -shortest
make h264_aac.mov -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a aac -shortest
make h264_422_10bit.mkv -f lavfi -i "$V" -c:v libx264 -preset ultrafast -pix_fmt yuv422p10le -an
make vp9_opus.webm -f lavfi -i "$V" -f lavfi -i "$A" -c:v libvpx-vp9 -deadline realtime -cpu-used 8 -pix_fmt yuv420p10le -c:a libopus -shortest
make av1_aac.mp4 -f lavfi -i "$V" -f lavfi -i "$A" -c:v libsvtav1 -preset 12 -c:a aac -shortest
make msmpeg4_mp3.avi -f lavfi -i "$V" -f lavfi -i "$A" -c:v msmpeg4 -b:v 3M -c:a libmp3lame -b:a 128k -shortest

make hevc_eac3_51.ts -f lavfi -i "$V" -f lavfi -i "$A" -c:v libx265 -preset ultrafast -x265-params log-level=error -c:a eac3 -b:a 640k -ac 6 -shortest
make hevc_aac.ts -f lavfi -i "$V" -f lavfi -i "$A" -c:v libx265 -preset ultrafast -x265-params log-level=error:keyint=50 -c:a aac -b:a 192k -shortest
make mpeg2_mp2.ts -f lavfi -i "$V" -f lavfi -i "$A" -c:v mpeg2video -b:v 8M -c:a mp2 -b:a 256k -shortest
make h264_aac.ts -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a aac -b:a 192k -shortest
make h264_dts_51.ts -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a dca -strict -2 -b:a 1509k -ac 6 -shortest
make h264_mp3.ts -f lavfi -i "$V" -f lavfi -i "$A" "${X264[@]}" -c:a libmp3lame -b:a 192k -shortest

make wmv2_wmav2.wmv -f lavfi -i "$V" -f lavfi -i "$A" -c:v wmv2 -b:v 3M -c:a wmav2 -b:a 128k -shortest
make mpeg1_mp2.mpg -f lavfi -i "testsrc2=size=352x288:rate=25:duration=$T" -f lavfi -i "$A" -c:v mpeg1video -b:v 1500k -c:a mp2 -b:a 192k -shortest

# External and embedded subtitles
SRT=$OUT/sample.srt
[ -s "$SRT" ] || printf '1\n00:00:01,000 --> 00:00:03,000\nPrvní řádek\n\n2\n00:00:05,000 --> 00:00:08,000\nDruhý řádek\n' > "$SRT"
make h264_srt.mkv -f lavfi -i "$V" -f lavfi -i "$A" -i "$SRT" "${X264[@]}" -c:a aac -c:s srt -shortest

# A truncated file must be reported as unreadable or played as far as it goes, never crash.
[ -s "$OUT/broken.mkv" ] || { echo "make broken.mkv"; head -c 700000 "$OUT/h264_aac.mkv" > "$OUT/broken.mkv"; }
make dts_stereo.mkv -f lavfi -i "sine=frequency=440:duration=$T" -f lavfi -i "sine=frequency=660:duration=$T" -filter_complex "[0][1]amerge=inputs=2[a]" -map "[a]" -c:a dca -strict -2 -b:a 768k
make dts_51_tones.mka -f lavfi -i "sine=frequency=300:duration=$T" -f lavfi -i "sine=frequency=500:duration=$T" -f lavfi -i "sine=frequency=700:duration=$T" -f lavfi -i "sine=frequency=60:duration=$T" -f lavfi -i "sine=frequency=1100:duration=$T" -f lavfi -i "sine=frequency=1500:duration=$T" -filter_complex "amerge=inputs=6[a]" -map "[a]" -c:a dca -strict -2 -b:a 1411k

XVID=(-f lavfi -i "testsrc2=size=640x360:rate=25:duration=4" -f lavfi -i "sine=duration=4" -c:v mpeg4 -vtag XVID -g 25 -b:v 1M -c:a libmp3lame -shortest)
make xvid_b.avi "${XVID[@]}" -bf 2
make xvid_qb.avi "${XVID[@]}" -bf 2 -flags +qpel+mv4
make xvid_mq.avi "${XVID[@]}" -bf 0 -mpeg_quant 1

echo "samples in $OUT: $(ls "$OUT" | wc -l | tr -d ' ') files"
