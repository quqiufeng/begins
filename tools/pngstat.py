#!/usr/bin/env python3
"""pngstat.py <png> [stride] — 整帧统计（不只前几行）：非零字节、色值种数、最亮像素。"""
import struct
import sys
import zlib

path = sys.argv[1]
stride = int(sys.argv[2]) if len(sys.argv) > 2 else 3
d = open(path, "rb").read()
w, h = struct.unpack(">II", d[16:24])
i, idat, chunks = 8, b"", []
while i < len(d):
    ln = struct.unpack(">I", d[i:i + 4])[0]
    typ = d[i + 4:i + 8]
    chunks.append(typ.decode())
    if typ == b"IDAT":
        idat += d[i + 8:i + 8 + ln]
    i += 12 + ln
raw = zlib.decompress(idat) if idat else b""
probe = raw[::stride]
nz = sum(1 for b in probe if b)
mx = max(probe) if probe else 0
print("%s %dx%d png=%dB chunks=%s raw=%dB sampled=%d nonzero=%d distinct=%d max=%d"
      % (path, w, h, len(d), ",".join(sorted(set(chunks))), len(raw),
         len(probe), nz, len(set(probe)), mx))
