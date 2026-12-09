#!/usr/bin/env python3
"""bgra2png 的零依赖版（盒上没有 PIL）：裸 BGRA -> RGB PNG，只用标准库 zlib。"""
import sys, zlib, struct

src, dst = sys.argv[1], sys.argv[2]
w = int(sys.argv[3]) if len(sys.argv) > 3 else 2560
h = int(sys.argv[4]) if len(sys.argv) > 4 else 1440

data = open(src, "rb").read()
assert len(data) >= w * h * 4, (len(data), w * h * 4)

rows = []
stride = w * 4
for y in range(h):
    px = data[y * stride:(y + 1) * stride]
    rgb = bytearray(w * 3)
    rgb[0::3] = px[2::4]
    rgb[1::3] = px[1::4]
    rgb[2::3] = px[0::4]
    rows.append(b"\x00" + bytes(rgb))
raw = b"".join(rows)


def chunk(tag, body):
    return (struct.pack(">I", len(body)) + tag + body
            + struct.pack(">I", zlib.crc32(tag + body) & 0xFFFFFFFF))


png = (b"\x89PNG\r\n\x1a\n"
       + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
       + chunk(b"IDAT", zlib.compress(raw, 6))
       + chunk(b"IEND", b""))
open(dst, "wb").write(png)
print("%s %dx%d %d bytes" % (dst, w, h, len(png)))
