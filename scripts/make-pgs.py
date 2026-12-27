#!/usr/bin/env python3
"""Write a small Blu-ray (PGS) subtitle file: python3 make-pgs.py OUT.sup

Two solid boxes on a 1920x1080 canvas: red from 1 s to 3 s, green from 5 s to 6 s."""
import struct, sys

def segment(kind, pts, body):
    return b"PG" + struct.pack(">IIBH", int(pts * 90000), 0, kind, len(body)) + body

def shown(pts, number, x, y, w, h, colour):
    row = b"\x00" + bytes([0xC0 | w >> 8, w & 255, 1]) + b"\x00\x00"  # w pixels of colour 1, end of line
    data = row * h
    composition = struct.pack(">HHBHBBBB", 1920, 1080, 0x10, number, 0x80, 0, 0, 1) + struct.pack(">HBBHH", 0, 0, 0, x, y)
    window = struct.pack(">BBHHHH", 1, 0, x, y, w, h)
    palette = bytes([0, 0, 1, *colour, 255])  # id, version, entry, Y, Cr, Cb, alpha
    pixels = struct.pack(">HBB", 0, 0, 0xC0) + (len(data) + 4).to_bytes(3, "big") + struct.pack(">HH", w, h) + data
    return b"".join(segment(k, pts, b) for k, b in ((0x16, composition), (0x17, window), (0x14, palette), (0x15, pixels), (0x80, b"")))

def cleared(pts, number, x, y, w, h):
    composition = struct.pack(">HHBHBBBB", 1920, 1080, 0x10, number, 0, 0, 0, 0)
    return segment(0x16, pts, composition) + segment(0x17, pts, struct.pack(">BBHHHH", 1, 0, x, y, w, h)) + segment(0x80, pts, b"")

box = (760, 900, 400, 60)
with open(sys.argv[1], "wb") as f:
    f.write(cleared(0, 9, *box))  # FFmpeg would otherwise move the first event to 0 when muxing
    f.write(shown(1, 0, *box, (63, 240, 102)) + cleared(3, 1, *box))   # BT.709 red
    f.write(shown(5, 2, *box, (173, 26, 42)) + cleared(6, 3, *box))    # BT.709 green
