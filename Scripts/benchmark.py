#!/usr/bin/env python3
"""Measures the media pipeline on build/samples (see make-samples.sh) and writes build/benchmark/<label>.tsv.

Backend "ffmpeg" runs the bundled ffmpeg/ffprobe with the same arguments as the app. Backend "native" builds
Scripts/native-tool.swift with the app's own container code and runs the scenarios it covers, so the same samples
give a before/after table.
Usage: Scripts/benchmark.py [--label baseline] [--backend ffmpeg|native] [--runs 3] [--only scenario,...]
"""
import argparse, os, resource, shutil, statistics, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SAMPLES = os.path.join(ROOT, "build", "samples")
BIN = os.path.join(ROOT, "build", "ffmpeg", "out")
FFMPEG, FFPROBE = os.path.join(BIN, "ffmpeg"), os.path.join(BIN, "ffprobe")

BASE = ["-nostdin", "-hide_banner", "-v", "error", "-fflags", "+genpts"]
TS_MUX = ["-sn", "-dn", "-f", "mpegts", "-muxdelay", "0", "-muxpreload", "0", "pipe:1"]
MAPS = ["-map", "0:v:0", "-map", "0:a:0?"]
H264_ENC = ["-c:v", "h264_videotoolbox", "-profile:v", "high", "-b:v", "10M", "-maxrate", "15M", "-bufsize", "20M",
            "-force_key_frames", "expr:gte(t,n_forced*2)", "-g", "600"]
SCALE = "scale=w='min(1920,iw)':h=-2,format=yuv420p"
SDR = "scale_vt=w='min(1920,iw)':h=-2:color_matrix=bt709:color_primaries=bt709:color_transfer=bt709"


def seek(s):
    return ["-ss", str(s)] if s else []


def ts_copy(f, s=0):
    return [FFMPEG, *BASE, *seek(s), "-i", f, *MAPS, "-c:v", "copy", "-c:a", "copy", *TS_MUX]


def ts_audio(f, codec):
    audio = ["-c:a", "ac3", "-b:a", "640k", "-ac", "6"] if codec == "ac3" else ["-c:a", "aac", "-b:a", "192k", "-ac", "2"]
    return [FFMPEG, *BASE, "-i", f, *MAPS, "-c:v", "copy", *audio, *TS_MUX]


def ts_h264(f, hw, sdr=False):
    pre = []
    if hw and sdr:
        pre = ["-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld"]
    elif hw:
        pre = ["-hwaccel", "videotoolbox"]
    vf = SDR if sdr else SCALE
    return [FFMPEG, *BASE, *pre, "-i", f, *MAPS, "-vf", vf, *H264_ENC, "-c:a", "aac", "-b:a", "192k", "-ac", "2", *TS_MUX]


def mp4_copy(f):
    return [FFMPEG, *BASE, "-i", f, "-map", "0:v:0", "-map", "0:a:0?", "-c:v", "copy", "-c:a", "copy", "-sn", "-dn", "-avoid_negative_ts", "make_zero",
            "-f", "mp4", "-movflags", "frag_keyframe+empty_moov+default_base_moof", "pipe:1"]


def audio_flac(f):
    return [FFMPEG, "-nostdin", "-hide_banner", "-v", "error", "-i", f, "-map", "0:a:0", "-vn", "-c:a", "flac", "-f", "flac", "pipe:1"]


def probe(f):
    return [FFPROBE, "-v", "error", "-print_format", "json", "-show_entries",
            "format=format_name,duration,bit_rate:format_tags:stream=codec_type,codec_name,width,height,pix_fmt,channels:stream_disposition=attached_pic", f]


def thumb(f):
    return [FFMPEG, "-nostdin", "-v", "error", "-ss", "5", "-i", f, "-map", "0:v:0", "-frames:v", "1", "-vf",
            "scale=w=640:h=360:force_original_aspect_ratio=decrease", "-q:v", "4", "-f", "image2", "-y", "pipe:1"]


def hls(f, transcode, d):
    a = [FFMPEG, *BASE, "-readrate", "2", "-readrate_initial_burst", "60", "-i", f, *MAPS]
    a += (["-vf", SCALE, *H264_ENC, "-c:a", "aac", "-b:a", "192k", "-ac", "2"] if transcode else ["-c:v", "copy", "-c:a", "copy"])
    a += ["-sn", "-dn", "-avoid_negative_ts", "make_zero", "-f", "hls", "-hls_time", "4", "-hls_list_size", "0",
          "-hls_playlist_type", "event", "-hls_segment_type", "fmp4", "-hls_flags", "independent_segments+temp_file",
          "-hls_fmp4_init_filename", "init.mp4", "-hls_segment_filename", os.path.join(d, "s%05d.m4s"), os.path.join(d, "index.m3u8")]
    return a


# (scenario, sample, command builder). Samples missing on disk are skipped with a note.
S = lambda n: os.path.join(SAMPLES, n)
SCENARIOS = []
for f in sorted(os.listdir(SAMPLES)) if os.path.isdir(SAMPLES) else []:
    if f.endswith((".mkv", ".mp4", ".ts", ".m2ts", ".mpg", ".avi", ".flac", ".m4a", ".opus")):
        SCENARIOS.append(("probe", f, lambda p, d, f=f: probe(S(f))))
for f in ["h264_aac.mkv", "hevc10_eac3_hdr.mkv", "hevc_4k.mkv", "h264_aac.mp4", "mpeg2_ac3.mpg", "divx_ac3.avi"]:
    SCENARIOS.append(("thumb", f, lambda p, d, f=f: thumb(S(f))))
for f in ["h264_aac.mkv", "h264_ac3_51.mkv", "hevc10_eac3_hdr.mkv", "hevc_4k.mkv", "h264_aac.mp4", "h264_ac3.ts"]:
    SCENARIOS.append(("ts_copy", f, lambda p, d, f=f: ts_copy(S(f))))
for f in ["h264_ac3_51.mkv", "hevc_4k.mkv"]:
    SCENARIOS.append(("ts_copy_seek", f, lambda p, d, f=f: ts_copy(S(f), 8)))
for f in ["h264_aac.mkv", "h264_aac.mp4", "hevc10.mp4"]:
    SCENARIOS.append(("mp4_copy", f, lambda p, d, f=f: mp4_copy(S(f))))
for f in ["h264_dts_51.mkv", "h264_eac3_51.mkv"]:
    SCENARIOS.append(("ts_ac3", f, lambda p, d, f=f: ts_audio(S(f), "ac3")))
SCENARIOS.append(("ts_aac", "h264_ac3_51.mkv", lambda p, d: ts_audio(S("h264_ac3_51.mkv"), "aac")))
for f, hw, sdr in [("h264_aac.mkv", True, False), ("hevc10_eac3_hdr.mkv", True, True), ("hevc_4k.mkv", True, True),
                   ("mpeg2_ac3.mpg", False, False), ("divx_ac3.avi", False, False)]:
    SCENARIOS.append(("ts_h264", f, lambda p, d, f=f, hw=hw, sdr=sdr: ts_h264(S(f), hw, sdr)))
for f in ["audio.flac", "audio.m4a", "audio.opus"]:
    SCENARIOS.append(("audio_flac", f, lambda p, d, f=f: audio_flac(S(f))))
SCENARIOS.append(("hls_copy", "h264_aac.mkv", lambda p, d: hls(S("h264_aac.mkv"), False, d)))
SCENARIOS.append(("hls_h264", "mpeg2_ac3.mpg", lambda p, d: hls(S("mpeg2_ac3.mpg"), True, d)))


def run_once(cmd, hls_dir=None):
    """Returns (first byte s, wall s, cpu s, max RSS MB, output bytes, exit code)."""
    t0 = time.perf_counter()
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
    first, size = None, 0
    if hls_dir:  # file output: the first byte is the first finished segment
        while p.poll() is None and first is None:
            if os.path.exists(os.path.join(hls_dir, "s00000.m4s")):
                first = time.perf_counter() - t0
            time.sleep(0.005)
        size = sum(os.path.getsize(os.path.join(hls_dir, n)) for n in os.listdir(hls_dir))
    else:
        while True:
            chunk = p.stdout.read(1 << 16)
            if not chunk:
                break
            if first is None:
                first = time.perf_counter() - t0
            size += len(chunk)
    _, status, ru = os.wait4(p.pid, 0)
    wall = time.perf_counter() - t0
    p.returncode = os.waitstatus_to_exitcode(status)
    return first, wall, ru.ru_utime + ru.ru_stime, ru.ru_maxrss / 1e6, size, p.returncode


NATIVE = os.path.join(ROOT, "build", "benchmark", "native-tool")
NATIVE_SOURCES = ["Features/Container", "Features/Media/Probe.swift", "Core/Server/FFmpegTools.swift"]


def build_native():
    files = []
    for p in NATIVE_SOURCES:
        path = os.path.join(ROOT, p)
        files += sorted(os.path.join(path, f) for f in os.listdir(path)) if os.path.isdir(path) else [path]
    os.makedirs(os.path.dirname(NATIVE), exist_ok=True)
    # Several files need the entry point to be called main.swift.
    main = os.path.join(os.path.dirname(NATIVE), "main.swift")
    shutil.copyfile(os.path.join(ROOT, "Scripts", "native-tool.swift"), main)
    subprocess.run(["swiftc", "-O", "-o", NATIVE, *files, main], check=True)


def native_command(name, sample):
    f = S(sample)
    if name == "probe":
        return [NATIVE, "probe", f]
    if name == "ts_copy":
        return [NATIVE, "ts", f]
    if name == "ts_copy_seek":
        return [NATIVE, "ts", f, "8"]
    if name == "mp4_copy":
        return [NATIVE, "mp4", f]
    if name == "ts_aac":
        return [NATIVE, "ts", f, "0", "aac"]
    if name == "ts_h264":
        return [NATIVE, "ts", f, "0", "aac", "sdr" if sample.startswith("hevc") else "h264"]
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--backend", default="ffmpeg", choices=["ffmpeg", "native"])
    ap.add_argument("--label", default="baseline")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    only = set(filter(None, a.only.split(",")))
    if a.backend == "native":
        build_native()
    else:
        for tool in (FFMPEG, FFPROBE):
            if not os.path.exists(tool):
                sys.exit(f"missing {tool}: run Scripts/build-ffmpeg.sh")
    os.makedirs(os.path.join(ROOT, "build", "benchmark"), exist_ok=True)
    out = os.path.join(ROOT, "build", "benchmark", f"{a.label}.tsv")
    rows = [("scenario", "sample", "first_byte_s", "wall_s", "cpu_s", "rss_mb", "out_mb", "ok")]
    for name, sample, build in SCENARIOS:
        if only and name not in only:
            continue
        if not os.path.exists(S(sample)):
            print(f"skip {name} {sample}: no sample")
            continue
        res = []
        for _ in range(a.runs):
            d = tempfile.mkdtemp(prefix="bench") if name.startswith("hls") else None
            try:
                cmd = native_command(name, sample) if a.backend == "native" else build(None, d)
                if cmd is None:
                    break
                res.append(run_once(cmd, d))
            finally:
                if d:
                    shutil.rmtree(d, ignore_errors=True)
        if not res:
            continue
        ok = all(r[5] == 0 and r[4] > 0 for r in res)
        med = lambda i: statistics.median(r[i] if r[i] is not None else float("nan") for r in res)
        rows.append((name, sample, f"{med(0):.3f}", f"{med(1):.3f}", f"{med(2):.3f}", f"{med(3):.0f}", f"{med(4) / 1e6:.2f}", "ok" if ok else "FAIL"))
        print("\t".join(rows[-1]), flush=True)
    with open(out, "w") as f:
        f.write("\n".join("\t".join(r) for r in rows) + "\n")
    print("written", out)


main()
