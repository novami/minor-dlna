#!/bin/zsh
# Fetches short VC-1 streams from the public FFmpeg sample collection into build/samples as Matroska (the form the app reads).
# Needed only by the VC-1 tests, which skip without them. ffmpeg (development tool) does the remux. Re-run is idempotent.
set -euo pipefail
cd "$(dirname "$0")/.."
FF=${FFMPEG:-$(command -v ffmpeg)}
OUT=build/samples
BASE=https://samples.mplayerhq.hu/V-codecs
mkdir -p "$OUT"

fetch() { # name, url, [curl range]
	local name=$1 url=$2 range=${3:-}
	[ -s "$OUT/$name" ] && return
	echo "fetch $name"
	local tmp=$(mktemp)
	curl -fsSL ${range:+-r $range} -o "$tmp" "$url"
	"$FF" -nostdin -hide_banner -v error -y -i "$tmp" -map 0:v:0 -c copy -frames:v 100 -f matroska "$OUT/$name"
	rm -f "$tmp"
}

# Main profile, I and P pictures with the loop filter and overlap smoothing.
fetch wmv3_main.mkv "$BASE/WMV9/nokia_n90.wmv"
# Main profile with B and BI pictures, variable size transforms and intensity compensation.
fetch wmv3_main_b.mkv "$BASE/WMV9/BI-frames/psychonauts.wmv"
# Advanced profile, progressive, with B pictures (the first 8 MB of the stream, which holds the first 100 pictures too).
fetch vc1_adv_b.mkv "$BASE/WVC1/Test_1440x576_WVC1_6Mbps.wmv" 0-8000000
# Advanced profile, interlaced frame pictures (I, P and B) from a transport stream.
fetch vc1_interlaced.mkv "$BASE/WVC1/vc1-interlaced-bframes.m2ts" 0-14000000
# Advanced profile, field pictures (I and P fields).
fetch vc1_field.mkv "$BASE/WVC1/glitch-ffvc1.avi"
# Advanced profile with B field pictures.
fetch vc1_field_b.mkv "$BASE/WVC1/VC1_interlaced_1080i60_with_artifacts_crashes.mkv"
