#!/bin/bash
# Play clips in the real app, muted, and print one line of timing results for each.
# Usage: [XMC_ARGS=--direct|--metal] scripts/measure.sh [seconds per clip] [file...]
set -euo pipefail
cd "$(dirname "$0")/.."
SECONDS_EACH="${1:-8}"; shift || true
[ $# -gt 0 ] || set -- samples/media/{h264_aac_24.mp4,hevc10_eac3_60.mkv,prores422_pcm_25.mov,av1_flac51_24.mkv,h264_silent_50.mp4}
OUT="$(mktemp -d)"; trap 'rm -rf "$OUT"' EXIT
echo "load average: $(sysctl -n vm.loadavg)"
for file in "$@"; do
  build/xmc.app/Contents/MacOS/xmc --mute ${XMC_ARGS:-} --exit-after "$SECONDS_EACH" --stats-json "$OUT/r.json" "$file" 2>/dev/null || { echo "$file: exited with $?"; continue; }
  python3 - "$OUT/r.json" <<'P'
import json,sys
r=json.load(open(sys.argv[1])); e,i,d,g=(r[k] for k in("avErrorMs","intervalMs","decodeMs","gpuMs"))
f=lambda s,*k:"/".join(f"{s[x]:.1f}" for x in k) if s else "-"
if r["direct"]:
  print(f'{r["file"]:<22} {r["state"]:<8} {"visible" if r["windowVisible"] else "COVERED"} {"hw" if r["hardware"] else "sw"} t={r["clock"]:5.2f}s direct frames={r["directFrames"]} dropped={r["dropped"]} hidden={r["hidden"]} underrun={r["underrunFrames"]} worst clock error={r["directClockErrorMs"]:.1f} ms cpu={r["cpuSeconds"]:.2f}s {r["cpuEnergyJoules"]:.2f}J')
  sys.exit()
print(f'{r["file"]:<22} {r["state"]:<8} {"visible" if r["windowVisible"] else "COVERED"} {"hw" if r["hardware"] else "sw"} t={r["clock"]:5.2f}s shown={r["presented"]:<4} dropped={r["dropped"]:<3} hidden={r["hidden"]:<3} underrun={r["underrunFrames"]:<5} judder={r["judderPercent"]:.1f}%@{r["refreshHz"]:.0f}Hz '
      f'av error ms p05/p50/p95={f(e,"p05","p50","p95")}  interval p05/p50/p95/max={f(i,"p05","p50","p95","max")}  decode p50/p95={f(d,"p50","p95")}  gpu={f(g,"p50")} cpu={r["cpuSeconds"]:.2f}s {r["cpuEnergyJoules"]:.2f}J')
P
done
