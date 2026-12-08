#!/usr/bin/env python3
"""vdevprobe.py — 问驱动「你到底能解什么」，输出一行 JSON/设备。

为什么不用 v4l2-ctl：125 的 v4l2-ctl 版本太老，--list-formats-out 静默返回空，
ENUM_FMT 只能自己打 ioctl。

判什么：
  device_caps 的 M2M / M2M_MPLANE        → 单平面 cedrus 还是多平面 meson
  OUTPUT 队列 ENUM_FMT                   → 整帧 HEVC/H264（stateful）还是 *_SLICE（stateless）
  CAPTURE 队列 REQBUFS.capabilities      → V4L2_BUF_CAP_SUPPORTS_REQUESTS = 2（request API）
  CAPTURE 队列 ENUM_FMT                  → NV12（单平面）还是 NV12M（MPLANE）
"""
import fcntl, json, os, struct, sys

VIDIOC_QUERYCAP = 0x80685600
VIDIOC_ENUM_FMT = 0xC0405602
VIDIOC_REQBUFS  = 0xC0145608

M2M        = 0x00000800
M2M_MPLANE = 0x00004000
OUT        = 2                 # V4L2_BUF_TYPE_VIDEO_OUTPUT
CAP        = 9                 # V4L2_BUF_TYPE_VIDEO_CAPTURE
OUT_MPLANE = 10
CAP_MPLANE = 11
SUPPORTS_REQUESTS = 2

def fourcc(b):
    return b.decode("latin1").rstrip("\0")

def caps_of(fd):
    buf = bytearray(104)
    fcntl.ioctl(fd, VIDIOC_QUERYCAP, buf, True)
    drv, card, bus, ver, cap, dcaps = struct.unpack_from("16s32s32sIII", buf, 0)
    return drv.rstrip(b"\0").decode(), card.rstrip(b"\0").decode(), cap, dcaps

def enum_fmt(fd, typ):
    out, i = [], 0
    while True:
        buf = bytearray(64)
        struct.pack_into("II", buf, 0, i, typ)
        try:
            fcntl.ioctl(fd, VIDIOC_ENUM_FMT, buf, True)
        except OSError:
            break
        flags, desc, pix = struct.unpack_from("I32sI", buf, 8)
        out.append({"fourcc": fourcc(struct.pack("I", pix)), "desc": desc.rstrip(b"\0").decode()})
        i += 1
        if i > 64:
            break
    return out

def req_caps(fd, typ):
    buf = bytearray(20)
    struct.pack_into("III", buf, 0, 0, typ, 1)   # count=0, memory=MMAP
    try:
        fcntl.ioctl(fd, VIDIOC_REQBUFS, buf)
    except OSError:
        return -1
    return struct.unpack_from("I", buf, 12)[0]

def probe(path):
    try:
        fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
    except OSError as e:
        return {"dev": path, "error": str(e)}
    try:
        drv, card, cap, dcaps = caps_of(fd)
        mp = bool(dcaps & M2M_MPLANE)
        d = {
            "dev": path, "driver": drv, "card": card,
            "caps": hex(cap), "device_caps": hex(dcaps),
            "m2m": bool(dcaps & M2M), "mplane": mp,
            "out": enum_fmt(fd, OUT_MPLANE if mp else OUT),
            "cap": enum_fmt(fd, CAP_MPLANE if mp else CAP),
            "cap_req_caps": req_caps(fd, CAP_MPLANE if mp else CAP),
        }
        outs = {f["fourcc"] for f in d["out"]}
        stateful = bool(outs & {"HEVC", "H264", "VP9", "MPG2", "VP80"})
        stateless = any(f.endswith("SLICE") or f.endswith("FRAME") for f in outs) \
                    or bool(d["cap_req_caps"] & SUPPORTS_REQUESTS)
        d["mode"] = "stateful" if stateful else ("stateless" if stateless else "unknown")
        return d
    finally:
        os.close(fd)

def main():
    devs = sys.argv[1:] or sorted(
        os.path.join("/dev", n) for n in os.listdir("/dev")
        if n.startswith("video") and n[5:].isdigit())
    for p in devs:
        print(json.dumps(probe(p), ensure_ascii=False))

main()
