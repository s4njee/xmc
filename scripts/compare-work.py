#!/usr/bin/env python3
"""Counts the CPU instructions that xmc and mpv need for the same clips, start included.
Usage: scripts/compare-work.py FILE...    Needs build/xmc.app, and mpv from Homebrew.

Counts for xmc the app and its sandboxed decoder. The system's own helper for the hardware decoder
is left out for both. Instructions hardly depend on how busy the Mac is."""
import json, os, re, subprocess, sys, tempfile

app = os.path.dirname(os.path.dirname(os.path.abspath(__file__))) + "/build/xmc.app/Contents/MacOS/xmc"


def xmc(clip, *options):
    report = tempfile.mktemp()
    subprocess.run([app, "--mute", *options, "--exit-after", "9", "--stats-json", report, clip], stderr=subprocess.DEVNULL)
    result = json.load(open(report)); os.remove(report)
    return result["cpuInstructions"]


def mpv(clip):
    out = subprocess.run(["/usr/bin/time", "-l", "mpv", "--no-config", "--hwdec=videotoolbox", "--mute", "--length=8.5", clip], capture_output=True, text=True)
    return int(re.search(r"(\d+)\s+instructions retired", out.stderr)[1])


for clip in sys.argv[1:]:
    print(os.path.basename(clip), "- billions of instructions, two runs")
    for name, run in [("direct", lambda: xmc(clip, "--direct")), ("direct, in one process", lambda: xmc(clip, "--direct", "--in-process")),
                      ("Metal", lambda: xmc(clip, "--metal")), ("Metal, in one process", lambda: xmc(clip, "--metal", "--in-process")), ("mpv", lambda: mpv(clip))]:
        print(f"  {name:<24}" + "".join(f"{run() / 1e9:7.2f}" for _ in range(2)), flush=True)
