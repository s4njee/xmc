#!/bin/bash
# Performance over time: play fixed clips, append the results to benchmarks/history.csv and
# compare with the last run on this kind of Mac. Fails if something became much slower.
# Usage: scripts/bench.sh [LABEL]    Only meaningful on a Mac that is otherwise idle.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p benchmarks; OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
for file in h264_aac_24.mp4 hevc10_eac3_60.mkv av1_flac51_24.mkv prores422_pcm_25.mov; do
  for mode in metal direct; do
    build/xmc.app/Contents/MacOS/xmc --mute "--$mode" --exit-after 9 --stats-json "$OUT/$mode-$file.json" "samples/media/$file" 2>/dev/null
  done
done
python3 - "$OUT" "${1:-$(date +%Y-%m-%d)}" <<'P'
import csv, glob, json, os, subprocess, sys
folder, label = sys.argv[1:]
sysctl = lambda n: subprocess.run(["sysctl", "-n", n], capture_output=True, text=True).stdout.strip()
cpu, load, cores = sysctl("machdep.cpu.brand_string"), float(sysctl("vm.loadavg").split()[1]), int(sysctl("hw.ncpu"))
path, keys = "benchmarks/history.csv", ["label", "mac", "load", "clip", "mode", "cpu_seconds", "cpu_joules", "decode_ms", "gpu_ms", "dropped"]
old = list(csv.DictReader(open(path))) if os.path.exists(path) else []
rows, bad = [], []
for f in sorted(glob.glob(folder + "/*.json")):
    r = json.load(open(f)); mode = os.path.basename(f).split("-")[0]
    row = dict(label=label, mac=cpu, load=load, clip=r["file"], mode=mode, cpu_seconds=round(r["cpuSeconds"], 3), cpu_joules=round(r["cpuEnergyJoules"], 3),
               decode_ms=round(r["decodeMs"].get("p50", 0), 3), gpu_ms=round(r["gpuMs"].get("p50", 0), 3), dropped=r["dropped"])
    before = [o for o in old if (o["mac"], o["clip"], o["mode"]) == (cpu, r["file"], mode) and float(o["load"]) < cores]
    note = ""
    if before and load < cores:
        for k in ("cpu_seconds", "decode_ms", "gpu_ms"):
            was = float(before[-1][k])
            if was > 0.05 and row[k] > was * 1.25: note += f"  {k} was {was}"
        if note: bad.append(r["file"])
    rows.append(row); print(f'{row["clip"]:<22} {mode:<7} cpu {row["cpu_seconds"]:.2f} s  {row["cpu_joules"]:.2f} J  decode {row["decode_ms"]:.2f} ms  gpu {row["gpu_ms"]:.2f} ms  dropped {row["dropped"]}{note}')
with open(path, "a", newline="") as f:
    w = csv.DictWriter(f, keys)
    if not old: w.writeheader()
    w.writerows(rows)
if load >= cores: print(f"The load is {load:.0f} on {cores} cores, so nothing was compared and later runs will ignore these numbers.")
sys.exit(1 if bad else 0)
P
