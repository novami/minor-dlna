#!/usr/bin/env python3
"""Measures the app's media pipeline on build/samples (see make-samples.sh) and writes build/benchmark/<label>.tsv.

Builds Scripts/native-tool.swift with the app's own container code and runs the scenarios on the samples.
Usage: Scripts/benchmark.py [--label native] [--runs 3] [--only scenario,...]
"""
import argparse, os, shutil, statistics, subprocess, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SAMPLES = os.path.join(ROOT, "build", "samples")

S = lambda n: os.path.join(SAMPLES, n)
# (scenario, sample). Samples missing on disk are skipped with a note.
SCENARIOS = []
for f in sorted(os.listdir(SAMPLES)) if os.path.isdir(SAMPLES) else []:
    if f.endswith((".mkv", ".mp4", ".ts", ".m2ts", ".mpg", ".avi", ".flac", ".m4a", ".opus")):
        SCENARIOS.append(("probe", f))
for f in ["h264_aac.mkv", "h264_ac3_51.mkv", "hevc10_eac3_hdr.mkv", "hevc_4k.mkv", "h264_aac.mp4", "h264_ac3.ts"]:
    SCENARIOS.append(("ts_copy", f))
for f in ["h264_ac3_51.mkv", "hevc_4k.mkv"]:
    SCENARIOS.append(("ts_copy_seek", f))
for f in ["h264_aac.mkv", "h264_aac.mp4", "hevc10.mp4"]:
    SCENARIOS.append(("mp4_copy", f))
SCENARIOS.append(("ts_aac", "h264_ac3_51.mkv"))
for f in ["h264_aac.mkv", "hevc10_eac3_hdr.mkv", "hevc_4k.mkv", "mpeg2_ac3.mpg"]:
    SCENARIOS.append(("ts_h264", f))


def run_once(cmd):
    """Returns (first byte s, wall s, cpu s, max RSS MB, output bytes, exit code)."""
    t0 = time.perf_counter()
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
    first, size = None, 0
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
NATIVE_SOURCES = ["Features/Container", "Features/Media/Probe.swift"]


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
    ap.add_argument("--label", default="native")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    only = set(filter(None, a.only.split(",")))
    build_native()
    os.makedirs(os.path.join(ROOT, "build", "benchmark"), exist_ok=True)
    out = os.path.join(ROOT, "build", "benchmark", f"{a.label}.tsv")
    rows = [("scenario", "sample", "first_byte_s", "wall_s", "cpu_s", "rss_mb", "out_mb", "ok")]
    for name, sample in SCENARIOS:
        if only and name not in only:
            continue
        if not os.path.exists(S(sample)):
            print(f"skip {name} {sample}: no sample")
            continue
        cmd = native_command(name, sample)
        if cmd is None:
            continue
        res = [run_once(cmd) for _ in range(a.runs)]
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
