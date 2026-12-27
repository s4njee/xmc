#!/usr/bin/env python3
"""Histogram of the time between frames on screen. Usage: jitter.py STATS.json (from --stats-json)"""
import collections, json, sys

r = json.load(open(sys.argv[1]))
pts, host, refresh = r["presentations"]["pts"], r["presentations"]["host"], 1 / r["refreshHz"]
if len(host) < 3: sys.exit("No frames were shown")
counts, late = collections.Counter(), []
for i in range(1, len(host)):
    counts[round((host[i] - host[i - 1]) / refresh)] += 1
    late.append(abs((host[i] - host[i - 1]) - (pts[i] - pts[i - 1])) * 1000)
print(f'{r["file"]}: {len(host)} frames at {1 / refresh:.1f} Hz, judder {r["judderPercent"]:.1f}% (planned {r["plannedJudderPercent"]:.1f}%), late p50/p95 {r["lateMs"]["p50"]:.1f}/{r["lateMs"]["p95"]:.1f} ms, dropped {r["dropped"]}')
most = max(counts.values())
for n in sorted(counts): print(f"{n:4} refreshes {n * refresh * 1000:7.1f} ms {counts[n]:6}  {'#' * max(1, round(50 * counts[n] / most))}")
late.sort()
print(f"deviation from the video's own timing: median {late[len(late) // 2]:.2f} ms, p99 {late[len(late) * 99 // 100]:.2f} ms, worst {late[-1]:.2f} ms")
