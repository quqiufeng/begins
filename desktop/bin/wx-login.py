#!/usr/bin/env python3
"""wx-login.py - WeChat 登录状态机：认状态、该点就点、然后等人、直到主界面。

为什么需要它：123 上微信登录有两种形态，画面完全不同，能自动化的程度也不同。

  ① 扫码（QR）
     中间一大块黑白二维码，必须人拿手机拍。程序做不了，只能把话说清楚、
     别让窗口被挡、然后盯着画面等人扫完。

  ② 点头像登录（LOGIN）
     头像 + 绿色 Log In 按钮。点它 → 手机上点确认 → 进主界面。这一段能全自动。

状态判定不用 OCR、不用模型，只做颜色统计：抓一帧，裁出中间的对话框，
缩到 320x180，数白/绿/黑像素。四态实测分离度很大（1280x720 原图与
320x180 缩略图两套都量过，结论一致）：

    状态      near-white   wechat-green   中心 80x80 黑占比
    MAIN        0.997          0           0.0002     ← 全屏灰白聊天区
    LOGIN       0.380        0.0063         0.036     ← 绿按钮是唯一绿源
    CONFIRM     0.395        0.0000         0.018
    ENTERING    0.389        0.0000         0.036
    QR          0.317        0           0.487      ← 差一个量级

所以：white>0.95 判 MAIN，green>0.0025 判 LOGIN，中心黑占比>0.15 判 QR，其余 WAIT。

鼠标点击这件事有个坑，记在这里：这台机器上 uinput 造出来的指针设备
BTN_LEFT 位没被内核接受，真的按下去不会产生点击（lite-click.py 里有一模一样
的注释）。能用的只有两条：
    - 移动指针：swaymsg seat seat0 cursor set X Y（绝对定位，实测 success）
    - 按键：uinput 键盘（ENTER/TAB 可靠）
所以"点 Log In"的实际做法是：把指针放到绿按钮重心上，再发 ENTER。
指针悬停会影响 Electron 内部的 hover 焦点，配合 ENTER 就是实测走通那条路。

用法：
    wx-login.py                 跑完整流程（默认）
    wx-login.py --state         只报当前状态，不点不动
    wx-login.py --json          机器可读输出
    wx-login.py --launch        微信没起时先拉起（dbus-run-session -- sway -c ...）
    wx-login.py --timeout 300   等主界面的总时限（秒）
    wx-login.py --scan-timeout  等扫码的时限（秒，默认 180）

退出码：0 到主界面 / 2 仍在扫码 / 3 仍在等手机确认 / 4 认不出 / 5 微信没运行
"""

import fcntl
import json
import os
import struct
import subprocess
import sys
import time

# ---- 盒上固定路径 ---------------------------------------------------------
GRAB = os.environ.get("WX_GRAB", "/root/grabplane-aarch64")
FFMPEG = os.environ.get("WX_FFMPEG", "/usr/bin/ffmpeg")
PLANE = os.environ.get("WX_FAKE_PLANE", "/tmp/plane.raw")
# WX_FAKE_PLANE：测试钩子。设为合成帧就跳过 grabplane，用来在不登出微信的前提下
# 验证 ffmpeg+统计+判定+坐标映射整条链路。
LOCK = "/tmp/wx-login.lock"
LOG = os.environ.get("WX_LOGIN_LOG", "/tmp/wx-login.log")
_EVENTS = []          # --json 时最后整体吐一次，见 __main__

# ---- 判定阈值（见文件头实测表）-------------------------------------------
T_MAIN = 0.95        # near-white 占比
T_GREEN = 0.0025     # wechat 绿占比
T_QR = 0.15          # 中心方块黑占比
THUMB = (320, 180)   # 缩略图尺寸，纯 python 统计的输入

# 绿色判定：微信绿 #07C160，缩略图双线性插值后允许偏移
def _is_green(r, g, b):
    return g > 150 and r < 120 and 60 < b < 160 and g - r > 70 and g - b > 40


def log(msg):
    line = "[%s] %s\n" % (time.strftime("%m-%d %H:%M:%S"), msg)
    try:
        with open(LOG, "a") as f:
            f.write(line)
    except OSError:
        pass
    sys.stderr.write(line)


def sh(cmd, timeout=20, binary=False):
    """binary=True 拿走原始字节（ffmpeg 的 rgb24 输出，绝不能被当文本解码）。"""
    try:
        p = subprocess.run(cmd, capture_output=True, timeout=timeout,
                           text=not binary)
        return p.returncode, p.stdout, p.stderr
    except (subprocess.TimeoutExpired, FileNotFoundError) as e:
        return 127, (b"" if binary else ""), str(e)


def sway(cmd, timeout=15):
    rc, out, err = sh(["swaymsg", "-t", "command", cmd], timeout)
    return rc == 0


def ensure_swaysock():
    """swaymsg 需要 SWAYSOCK。desktop 起的进程、cron 里通常没有，这里补上。"""
    if os.environ.get("SWAYSOCK"):
        return True
    import glob
    for pat in ("/run/user/%d/sway-ipc.*.sock" % os.getuid(),
                "/run/user/0/sway-ipc.*.sock"):
        c = sorted(glob.glob(pat))
        if c:
            os.environ["SWAYSOCK"] = c[-1]
            return True
    return False


# ---- 几何 -----------------------------------------------------------------
def screen_size():
    """输出分辨率。grabplane 抓的是 plane，尺寸等于输出，所以必须问 sway 而不是写死。"""
    rc, out, _ = sh(["swaymsg", "-t", "get_outputs"])
    if rc == 0:
        try:
            for o in json.loads(out):
                m = o.get("current_mode") or {}
                if m.get("width") and m.get("height"):
                    return m["width"], m["height"]
        except ValueError:
            pass
    return 2560, 1440


def wechat_win():
    """返回 {'rect':..., 'title':...} 或 None。app_id 是权威判据，比看像素可靠。"""
    rc, out, _ = sh(["swaymsg", "-t", "get_tree"])
    if rc != 0:
        return None
    try:
        tree = json.loads(out)
    except ValueError:
        return None
    hit = []

    def walk(n):
        if n.get("app_id") == "wechat" or n.get("name") == "Weixin":
            hit.append(n)
        for c in n.get("nodes", []) + n.get("floating_nodes", []):
            walk(c)

    walk(tree)
    if not hit:
        return None
    n = hit[0]
    return {"rect": n.get("rect"), "title": n.get("name")}


# ---- 抓图 + 统计 ----------------------------------------------------------
def grab(W, H):
    if os.environ.get("WX_FAKE_PLANE"):
        return True, None          # 用合成帧，不碰真实屏幕
    rc, out, err = sh([GRAB], timeout=30)
    if rc != 0:
        return None, "grabplane 失败 rc=%d %s" % (rc, err.strip()[:200])
    return True, None


def stats(rgb, tw, th):
    """纯 python 数像素。172800 字节量级，几十毫秒，盒上没 numpy/PIL 也能跑。"""
    n = tw * th
    white = green = dark = 0
    gx = gy = gn = 0
    for i in range(0, len(rgb), 3):
        r = rgb[i]
        g = rgb[i + 1]
        b = rgb[i + 2]
        if r > 235 and g > 235 and b > 235:
            white += 1
        elif _is_green(r, g, b):
            green += 1
            px = (i // 3) % tw
            py = (i // 3) // tw
            gx += px
            gy += py
            gn += 1
        if r < 60 and g < 60 and b < 60:
            dark += 1

    # 中心 80x80 方块：二维码有大量黑白翻转，其余状态基本是纯白
    bw, bh = 80, 80
    x0 = (tw - bw) // 2
    y0 = (th - bh) // 2
    cb = cw = tot = trans = 0
    for y in range(y0, y0 + bh):
        prev = None
        base = y * tw
        for x in range(x0, x0 + bw):
            i = (base + x) * 3
            gray = (rgb[i] + rgb[i + 1] + rgb[i + 2]) / 3.0
            tot += 1
            if gray < 80:
                cb += 1
            if gray > 170:
                cw += 1
            if prev is not None and abs(gray - prev) > 60:
                trans += 1
            prev = gray

    return {
        "white": round(white / n, 4),
        "green": round(green / n, 5),
        "dark": round(dark / n, 4),
        "c_black": round(cb / max(tot, 1), 4),
        "c_white": round(cw / max(tot, 1), 4),
        "trans": trans,
        "green_n": gn,
        "green_xy": (round(gx / gn, 1), round(gy / gn, 1)) if gn else None,
    }


def classify(f):
    """feature dict -> 状态名。顺序有意义：绿色按钮比白色更专属，放最前判。"""
    if f["green"] > T_GREEN:
        return "LOGIN"
    if f["white"] > T_MAIN:
        return "MAIN"
    if f["c_black"] > T_QR and f["trans"] > 400:
        return "QR"
    if f["trans"] > 300 or f["c_black"] > 0.10:
        return "QR"          # 黑白翻转多的，宁可当二维码让人看一眼
    return "WAIT"


# ---- uinput 键盘（一次性创建设备，整个流程共用）---------------------------
EV_SYN, EV_KEY = 0, 1
UI_DEV_CREATE, UI_DEV_DESTROY = 0x5501, 0x5502
KEYS = {"TAB": 15, "ENTER": 28, "ESC": 1, "SPACE": 57}


class KeyDev(object):
    """uinput 键盘。3.5s 的创建设备等待是实测值：更早发的事件会被丢掉。"""

    def __init__(self, dry=False):
        self.fd = None
        self.dry = dry
        self.delay = float(os.environ.get("WX_KEY_DELAY", "3.5"))

    def __enter__(self):
        if not self.dry:
            self.open()
        return self

    def __exit__(self, *a):
        self.close()

    def open(self):
        if self.fd is not None:
            return
        fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
        fcntl.ioctl(fd, 0x40045564, EV_KEY)
        for c in KEYS.values():
            fcntl.ioctl(fd, 0x40045565, c)
        name = b"wx-login-key"
        os.write(fd, (name.ljust(80, b"\0")
                      + struct.pack("4H", 3, 0x1234, 0x7779, 1)
                      + b"\0\0\0\0").ljust(1116, b"\0"))
        fcntl.ioctl(fd, UI_DEV_CREATE)
        time.sleep(self.delay)
        self.fd = fd

    def close(self):
        if self.fd is None:
            return
        try:
            fcntl.ioctl(self.fd, UI_DEV_DESTROY)
        except OSError:
            pass
        os.close(self.fd)
        self.fd = None

    def _ev(self, t, c, v):
        os.write(self.fd, struct.pack("@llHHi", 0, 0, t, c, v))

    def press(self, name, gap=0.12):
        if self.dry:
            log("dry: 本应按下 %s" % name)
            return
        c = KEYS[name.upper()] if isinstance(name, str) else int(name)
        self._ev(EV_KEY, c, 1)
        self._ev(EV_SYN, 0, 0)
        time.sleep(gap)
        self._ev(EV_KEY, c, 0)
        self._ev(EV_SYN, 0, 0)
        time.sleep(gap)


def move_pointer(W, H, x, y):
    """绝对定位。缩略图坐标 -> 屏幕坐标由调用方换算好。"""
    x = max(0, min(W - 1, int(x)))
    y = max(0, min(H - 1, int(y)))
    return sway("seat seat0 cursor set %d %d" % (x, y))


def click_login(W, H, f, dry=False):
    """把指针放到绿按钮重心，再发 ENTER。

    坐标换算：缩略图 tw x th 对应屏幕上的 crop 区域 (cx,cy,cw,ch)。
    """
    cx, cy = f["green_xy"]
    tw, th = THUMB
    cw, ch = min(1280, W), min(720, H)
    ox, oy = (W - cw) // 2, (H - ch) // 2
    sx = ox + cx * cw / tw
    sy = oy + cy * ch / th
    if not dry:
        move_pointer(W, H, sx, sy)
        time.sleep(0.35)
    return sx, sy


# ---- 启动 -----------------------------------------------------------------
def wechat_cmd():
    return ["dbus-run-session", "--", "sway", "-c", "/opt/desktop/wechat.conf"]


def launch():
    """和桌面入口同一条命令（config.lua 的 wechat cmd），不是另起一套。"""
    log("launch: " + " ".join(wechat_cmd()))
    subprocess.Popen(wechat_cmd(), stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL, start_new_session=True)
    for _ in range(40):
        time.sleep(0.5)
        if wechat_win():
            return True
    return False


# ---- 主流程 ---------------------------------------------------------------
def fmt(f):
    return ("white=%.3f green=%.4f c_black=%.3f trans=%d"
            % (f["white"], f["green"], f["c_black"], f["trans"]))


def main(argv):
    as_json = "--json" in argv
    only_state = "--state" in argv
    do_launch = "--launch" in argv
    dry = "--dry" in argv
    timeout = 240.0
    scan_timeout = 180.0
    if "--timeout" in argv:
        timeout = float(argv[argv.index("--timeout") + 1])
    if "--scan-timeout" in argv:
        scan_timeout = float(argv[argv.index("--scan-timeout") + 1])

    events = _EVENTS

    def emit(kind, **kw):
        rec = {"t": round(time.time(), 2), "event": kind}
        rec.update(kw)
        events.append(rec)
        if not as_json:
            print(json.dumps(rec, ensure_ascii=False), flush=True)

    ensure_swaysock()

    lk = os.open(LOCK, os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lk = None
        log("warning: 另一个 wx-login 正在跑，仍然继续（抓图可能串）")

    with KeyDev(dry=dry) as key:
        W, H = screen_size()
        log("screen %dx%d" % (W, H))

        win = wechat_win()
        if not win:
            if do_launch:
                emit("launch")
                if not launch():
                    emit("result", ok=False, code=5, state="NOAPP",
                         msg="微信没起来")
                    return 5
                win = wechat_win()
            if not win:
                emit("result", ok=False, code=5, state="NOAPP",
                     msg="微信没运行（加 --launch 可拉起）")
                return 5

        last = None
        st = None
        # 阶段一：拿到一个确定的状态（必要时点 Log In）
        deadline = time.time() + timeout
        clicked = 0
        while time.time() < deadline:
            s = probe_frame(W, H)
            if s.get("state") == "ERROR":
                emit("error", msg=s.get("error"))
                time.sleep(1.0)
                continue
            st = s["state"]
            f = s["features"]
            if st != last:
                emit("state", state=st, **{"feat": f})
                last = st

            if st == "MAIN":
                emit("result", ok=True, code=0, state="MAIN", msg="已进入主界面")
                return 0

            if st == "LOGIN":
                if only_state:
                    emit("result", ok=True, code=0, state="LOGIN",
                         msg="可一键登录（未执行）")
                    return 0
                if clicked >= 3:
                    emit("error", msg="点了 3 次仍是 LOGIN，停手")
                    break
                clicked += 1
                x, y = click_login(W, H, f, dry=dry)
                emit("click", attempt=clicked, x=round(x), y=round(y),
                     dry=dry, green_xy=f.get("green_xy"))
                if dry:
                    emit("result", ok=True, code=0, state="LOGIN",
                         msg="dry：只算坐标，不点不动")
                    return 0
                key.press("ENTER")
                time.sleep(2.0)
                s2 = probe_frame(W, H)
                if s2.get("state") not in (None, "LOGIN", "ERROR"):
                    emit("state", state=s2["state"], **{"feat": s2["features"]})
                    last = s2["state"]
                    st = s2["state"]
                    break
                continue

            if st == "QR":
                emit("scan", msg="画面是二维码，需要手机微信扫码")
                if only_state:
                    emit("result", ok=True, code=2, state="QR", msg="等待扫码")
                    return 2
                # 等人扫，盯着画面
                sd = time.time() + scan_timeout
                while time.time() < sd:
                    time.sleep(3.0)
                    s2 = probe_frame(W, H)
                    if s2.get("state") not in ("QR", "ERROR", None):
                        emit("state", state=s2["state"], **{"feat": s2["features"]})
                        last = s2["state"]
                        st = s2["state"]
                        break
                else:
                    emit("result", ok=False, code=2, state="QR",
                         msg="%.0fs 内没等到扫码" % scan_timeout)
                    return 2
                break

            if st == "WAIT":
                if only_state:
                    emit("result", ok=True, code=3, state="WAIT", msg="等手机确认")
                    return 3
                time.sleep(1.5)
                continue

            time.sleep(1.0)

        # 阶段二：等主界面（手机确认可能要几十秒）
        if st != "MAIN":
            emit("wait", state=st, msg="等手机上点确认")
            while time.time() < deadline:
                time.sleep(2.0)
                s2 = probe_frame(W, H)
                st = s2.get("state")
                if st != last:
                    emit("state", state=st, **{"feat": s2.get("features", {})})
                    last = st
                if st == "MAIN":
                    emit("result", ok=True, code=0, state="MAIN", msg="已进入主界面")
                    return 0

        code = {"MAIN": 0, "QR": 2, "WAIT": 3}.get(st, 4)
        emit("result", ok=False, code=code, state=st,
             msg="超时，最后状态 %s" % st)
        return code


def probe_frame(W, H):
    ok, err = grab(W, H)
    if not ok:
        return {"state": "ERROR", "error": err}
    cw, ch = min(1280, W), min(720, H)
    cx, cy = (W - cw) // 2, (H - ch) // 2
    tw, th = THUMB
    rc, out, err = sh([FFMPEG, "-v", "error", "-f", "rawvideo", "-pix_fmt", "bgr0",
                       "-s", "%dx%d" % (W, H), "-i", PLANE,
                       "-vf", "crop=%d:%d:%d:%d,scale=%d:%d" % (cw, ch, cx, cy, tw, th),
                       "-f", "rawvideo", "-pix_fmt", "rgb24", "-"], binary=True)
    if rc != 0:
        return {"state": "ERROR", "error": "ffmpeg rc=%d %s" % (rc, err.strip()[:200])}
    want = tw * th * 3
    if len(out) != want:
        return {"state": "ERROR",
                "error": "ffmpeg 截断 %d/%d 字节" % (len(out), want)}
    f = stats(out, tw, th)
    return {"state": classify(f), "features": f}


if __name__ == "__main__":
    code = 130
    try:
        code = main(sys.argv[1:])
    except KeyboardInterrupt:
        pass
    finally:
        if "--json" in sys.argv[1:]:
            json.dump({"code": code, "events": _EVENTS}, sys.stdout, ensure_ascii=False)
            sys.stdout.write("\n")
    sys.exit(code)
