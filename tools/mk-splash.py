#!/usr/bin/env python3
"""mk-splash.py —— 生成「浏览器加载中」启动画面（裸 RGBA，喂给 bin/splash）

用法:
    tools/mk-splash.py <输入.png> <输出.raw> [--w 2560] [--h 1440]

为什么单独一个脚本：desktop/bin/splash 只吃裸 RGBA（它只链 libwayland-client，
不带 png 解码，见 splash.c 头注释），而盒上没有 PIL。所以图在本机做完推过去：
    tools/mk-splash.py /tmp/home.png /tmp/splash.raw
    scp /tmp/splash.raw root@192.168.1.125:/opt/desktop/assets/splash.raw

输入一般就是首页快照（让用户看到「首页 + 加载中」，而不是黑屏或陌生图）。
"""
import argparse
import sys

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:
    sys.exit("需要 python3-pil：apt install python3-pil")

FONT_CANDIDATES = [
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc",
    "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc",
    "/usr/share/fonts/truetype/arphic/uming.ttc",
]
TEXT = "浏览器加载中…"


def load_font(px):
    for p in FONT_CANDIDATES:
        try:
            return ImageFont.truetype(p, px)
        except OSError:
            continue
    return ImageFont.load_default()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src")
    ap.add_argument("dst")
    ap.add_argument("--w", type=int, default=2560)
    ap.add_argument("--h", type=int, default=1440)
    ap.add_argument("--text", default=TEXT)
    # --png：同一张图另存 PNG。sway 这条路线不需要裸 RGBA —— 它用
    # ·output * bg <png>· 铺背景层（swaybg 自己解码），比 splash.c 那个
    # 独立窗口可靠：背景层永远在窗口下面，不会跟 chromium 抢「谁后 map」。
    ap.add_argument("--png", default="")
    a = ap.parse_args()

    im = Image.open(a.src).convert("RGB")
    if im.size != (a.w, a.h):
        im = im.resize((a.w, a.h), Image.LANCZOS)
    im = im.convert("RGBA")

    d = ImageDraw.Draw(im, "RGBA")
    font = load_font(max(40, a.h // 15))
    bbox = d.textbbox((0, 0), a.text, font=font)
    tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
    cx, cy = a.w // 2, a.h // 2
    pad_x, pad_y = max(40, tw // 12), max(24, th // 2)
    box = (cx - tw // 2 - pad_x, cy - th // 2 - pad_y,
           cx + tw // 2 + pad_x, cy + th // 2 + pad_y)
    d.rounded_rectangle(box, radius=max(12, th // 3), fill=(28, 24, 20, 205))
    d.text((cx - tw // 2 - bbox[0], cy - th // 2 - bbox[1]),
           a.text, font=font, fill=(250, 248, 244, 255))

    data = im.tobytes()          # RGBA，小端 8:8:8:8，splash.c 按这个顺序上传
    with open(a.dst, "wb") as f:
        f.write(data)
    if a.png:
        im.convert("RGB").save(a.png)
    print(f"{a.dst}: {len(data)}B ({a.w}x{a.h} RGBA), box={box}")


if __name__ == "__main__":
    main()
