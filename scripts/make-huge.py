#!/usr/bin/env python3
"""Spread the chunks of a small single-track MP4 over a file of 120 GB, most of it holes that take
no disk space. For testing 64-bit offsets and seeking. Usage: make-huge.py IN.mp4 OUT.mp4 [GB]"""
import struct, sys

data = open(sys.argv[1], "rb").read()
size = int(float(sys.argv[3]) * 1e9) if len(sys.argv) > 3 else 120 * 10**9
PARENTS = {b"moov", b"trak", b"mdia", b"minf", b"stbl"}

def boxes(start, end):
    while start < end:
        n, kind = struct.unpack(">I4s", data[start:start + 8])
        head = 8
        if n == 1: n, head = struct.unpack(">Q", data[start + 8:start + 16])[0], 16
        yield kind, start, head, n
        start += n

chunks = None
def rebuild(start, head, n, kind):
    global chunks
    if kind == b"stco":
        count = struct.unpack(">I", data[start + 12:start + 16])[0]
        old = struct.unpack(f">{count}I", data[start + 16:start + 16 + 4 * count])
        assert chunks is None, "one track only"
        chunks = list(zip(old, old[1:] + (mdat_end,)))
        step = (size - 2**24) // count
        new = [2**24 + i * step for i in range(count)]
        chunks = list(zip(chunks, new))
        return struct.pack(">I4sII", 16 + 8 * count, b"co64", 0, count) + struct.pack(f">{count}Q", *new)
    if kind in PARENTS:
        body = b"".join(rebuild(s, h, m, k) for k, s, h, m in boxes(start + head, start + n))
        return struct.pack(">I4s", len(body) + 8, kind) + body
    return data[start:start + n]

top = {k: (s, h, n) for k, s, h, n in boxes(0, len(data))}
mdat_end = top[b"mdat"][0] + top[b"mdat"][2]
start = data[:top[b"ftyp"][2]] + rebuild(*top[b"moov"], b"moov")
with open(sys.argv[2], "wb") as out:
    out.write(start + struct.pack(">I4sQ", 1, b"mdat", size - len(start)))
    for (a, b), at in chunks:
        out.seek(at); out.write(data[a:b])
    out.truncate(size)
