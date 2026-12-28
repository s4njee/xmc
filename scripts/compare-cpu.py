#!/usr/bin/env python3
"""CPU time of xmc and of the system's own player (AVKit, as in QuickTime Player) on one file.

They play in turns, there and back, so that a change in the load hits all of them. Counted are
the app and the helper processes that appear with it, not the window server. "in-process" is
xmc without its sandboxed service.
Usage: scripts/compare-cpu.py FILE [WIDTH HEIGHT]    The file must last 16 seconds.
"""
import os, subprocess, sys, tempfile, time

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
clip = sys.argv[1]
width, height = sys.argv[2:4] if len(sys.argv) > 3 else ("1920", "1080")
app = root + "/build/xmc.app/Contents/MacOS/xmc"
SECONDS = 12


def processes():
    out = subprocess.run(["ps", "-Axo", "pid=,time=,comm="], capture_output=True, text=True).stdout
    table = {}
    for line in out.splitlines():
        pid, used, name = line.split(None, 2)
        table[int(pid)] = (sum(float(x) * 60**i for i, x in enumerate(reversed(used.split(":")))), name.split("/")[-1])
    return table


def play(player, mode):
    before = processes()
    end = str(SECONDS + 4)
    command = [player, clip, width, height, end] if mode == "system" else [app, "--mute", *("--" + m for m in mode.split()), "--exit-after", end, clip]
    p = subprocess.Popen(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(3)
    first, start = processes(), time.time()
    time.sleep(SECONDS - 1)
    last, length = processes(), time.time() - start
    p.wait()
    def use(pid): return (last[pid][0] - first[pid][0]) / length * 100
    helpers = [q for q in last if q in first and q not in before and last[q][1] in ("VTDecoderXPCService", "XMCDecoder")]
    return use(p.pid) + sum(map(use, helpers))


with tempfile.TemporaryDirectory() as folder:
    player = folder + "/system-player"
    subprocess.run(["swiftc", "-O", "-o", player, root + "/scripts/system-player.swift"], check=True)
    modes = ["system", "direct", "direct in-process", "metal", "metal in-process"]
    results = {mode: [] for mode in modes}
    for mode in modes + modes[::-1]:
        results[mode].append(play(player, mode))
print("CPU, percent of one core, two runs each:")
for mode, runs in results.items():
    print(f"  {mode:<18}", "  ".join(f"{r:5.1f}" for r in runs))
