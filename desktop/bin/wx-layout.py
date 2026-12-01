#!/usr/bin/env python3
# wx-layout.py —— 微信窗口摆位：登录框居中，主界面全屏
#
# 为什么不用 sway 的 for_window fullscreen enable：
#   那条规则在 map 那一瞬执行，此时 Wayland 客户端还没报出最终 committed size
#   （实测是 280x380 的登录页），sway 把 fullscreen_mode 记成 1 但 container 的
#   rect 停在小窗；等它按 output 铺满时，登录页里的二维码/按钮被摊到 2560x1440
#   的大画布上，人眼找不着。登录框就该按自己的尺寸待在屏幕正中间。
#
# 判据（只看窗口尺寸，不抓屏、不 OCR）：
#   小窗（w<800 且 h<600）= 登录页 → fullscreen disable + move 居中，尺寸不动
#   大窗                   = 主界面 → fullscreen enable（原来的直投体验）
# 实测：登录页 280x380；主界面启动参数 --window-size=1280,720。
#
# 为什么不像老 wx-center.py 那样 resize 1280x720：
#   登录页被 resize 后 Electron 会把内容重排，二维码周围的留白全变，登录框看着
#   是"放大"了但仍然不是它该有的样子；而且 resize 与 fullscreen 抢 configure，
#   会来回抖。这里只在尺寸真的变了的时候动手，稳定后不动。
#
# 为什么常驻 5 分钟而不是稳定就退：
#   登录页会停很久（等人扫码）。脚本退早了，扫码完主界面起来就没人把它全屏。
import glob, json, os, subprocess, sys, time

OUT = "HDMI-A-1"
DEADLINE = 300          # 最多盯 5 分钟（扫码一般在这之内）
SMALL_W, SMALL_H = 800, 600     # 小于这个算登录页

def msg(*a):
    return subprocess.run(['swaymsg', *a], capture_output=True, text=True).stdout

def tree():
    try:
        return json.loads(msg('-t', 'get_tree') or '{}')
    except Exception:
        return {}

def find():
    """返回 (output_rect, 微信 con)"""
    out, hit = {}, []

    def walk(n):
        if n.get('type') == 'output' and n.get('name') == OUT:
            out.update(n.get('rect') or {})
        if n.get('app_id') == 'wechat':
            hit.append(n)
        for c in n.get('nodes', []) + n.get('floating_nodes', []):
            walk(c)

    walk(tree())
    return out, (hit[0] if hit else None)

# 等 sway 的 IPC socket
s = None
while not s:
    g = glob.glob('/run/user/0/sway-ipc.*.sock')
    if g:
        s = g[0]
    else:
        time.sleep(0.3)
os.environ['SWAYSOCK'] = s

end = time.time() + DEADLINE
last = None          # 上一次做过的动作，避免每轮重复发命令
while time.time() < end:
    orect, con = find()
    ow, oh = orect.get('width'), orect.get('height')
    if con and ow and oh:
        r = con['rect']
        small = r['width'] < SMALL_W and r['height'] < SMALL_H
        if small:
            tx, ty = (ow - r['width']) // 2, (oh - r['height']) // 2
            if (r['x'], r['y']) != (tx, ty) or con.get('fullscreen_mode'):
                if con.get('fullscreen_mode'):
                    msg('[app_id=wechat] fullscreen disable')
                msg('[app_id=wechat] floating enable')
                msg('[app_id=wechat] move absolute position %d %d' % (tx, ty))
                if last != 'center':
                    print('login-centered %dx%d @ %d,%d (out %dx%d)' %
                          (r['width'], r['height'], tx, ty, ow, oh), flush=True)
                last = 'center'
        else:
            if (r['x'], r['y'], r['width'], r['height']) != (0, 0, ow, oh) or not con.get('fullscreen_mode'):
                msg('[app_id=wechat] fullscreen enable')
                if last != 'fs':
                    print('main-fullscreen %dx%d (was %dx%d @ %d,%d)' %
                          (ow, oh, r['width'], r['height'], r['x'], r['y']), flush=True)
                last = 'fs'
    time.sleep(0.5)
print('wx-layout exit (last=%s)' % last, flush=True)
