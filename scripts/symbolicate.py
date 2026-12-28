#!/usr/bin/env python3
"""Print the crashed thread of a report with names and lines. Usage: symbolicate.py REPORT.ips xmc-VERSION.dSYM"""
import json, subprocess, sys

lines = open(sys.argv[1]).read().split("\n", 1)
report = json.loads(lines[1])
images = report["usedImages"]
program = "XMCDecoder" if any(i.get("name") == "XMCDecoder" for i in images) else "xmc"
binary = sys.argv[2] + "/Contents/Resources/DWARF/" + program
known = subprocess.run(["dwarfdump", "--uuid", binary], capture_output=True, text=True).stdout.lower()
print(report.get("exception", {}).get("type"), report.get("termination", {}).get("indicator", ""), "in version", json.loads(lines[0]).get("app_version"))
thread = next(t for t in report["threads"] if t.get("triggered"))
for i, frame in enumerate(thread["frames"]):
    image = images[frame["imageIndex"]]
    name = frame.get("symbol", "?")
    if image.get("name") == program:
        if image["uuid"].lower() not in known: sys.exit("These symbols belong to another build")
        address = image["base"] + frame["imageOffset"]
        name = subprocess.run(["atos", "-o", binary, "-arch", "arm64", "-l", hex(image["base"]), hex(address)], capture_output=True, text=True).stdout.strip()
    print(f"{i:3} {image.get('name', '?'):<24} {name}")
