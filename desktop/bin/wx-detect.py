#!/usr/bin/env python3
"""微信新消息检测 —— 只认数据库页内容变化，不靠 OCR、不靠截图。

判据(经实测标定):
  message_0.* 在【空闲 95 秒零事件】, 而 biz_message_0.* / session.* 每 10 秒
  就有后台刷写噪声 -> 所以只盯 message 目录下的 message_0 和 message_fts。

  再进一步, 只盯两个 -wal, 不盯主 .db: 新消息先落 WAL, 约 10 秒后 checkpoint
  会把同样那些页拷进主 .db —— 主库 body 是真的变了(头过滤挡不住), 于是同一条
  消息被数两次。实测 jsonl 里的事件严格成对(<wal,wal> 然后 <db,db>, 互不混),
  就是"到达"和"checkpoint"两步。

  另外 WAL checkpoint 会重写 32 字节文件头(seq/salt 变, 帧页没换), 这不是新
  消息。因此比较【跳过 32 字节文件头之后的整段 body hash】, body 变了才算。
"""
import ctypes, hashlib, json, os, select, socket, struct, subprocess, sys, time

BASE = "/root/xwechat_files/quqiufeng272097579_1782/db_storage/message"
# 只盯 -wal: 主 .db 只在 checkpoint 时变, 盯它等于同一条消息数两次
FILES = [BASE + "/message_0.db-wal", BASE + "/message_fts.db-wal"]
NOATIME = getattr(os, "O_NOATIME", 0o1000000)

LOG     = "/tmp/wx-detect.log"
STATE   = "/run/wx-detect.state"
EVENTS  = "/run/wx-newmsg.jsonl"
VFD     = "/run/x98h-vfd.sock"
LITE    = "/usr/local/bin/lite-send"

IN_MODIFY, IN_CLOSE_WRITE = 0x2, 0x8
WATCH_MASK = IN_MODIFY | IN_CLOSE_WRITE      # 绝不带 IN_ATTRIB(0x4): 读文件会改 atime
IN_IGNORED, IN_DELETE_SELF, IN_MOVE_SELF = 0x8000, 0x400, 0x800
DEBOUNCE = 1.5        # 同一次落库的多事件合并窗口(秒)

def log(m):
    line = "[%s] %s" % (time.strftime("%m-%d %H:%M:%S"), m)
    with open(LOG, "a") as f:
        f.write(line + "\n")
    pass  # stdout 交给 systemd, 不再重复落盘

def body_hash(path):
    """跳过 32 字节 WAL header 的 body 哈希; header 只有 seq/salt, checkpoint 会改它。"""
    try:
        fd = os.open(path, os.O_RDONLY | NOATIME)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if st.st_size <= 32:
            return "small:%d" % st.st_size
        os.lseek(fd, 32, os.SEEK_SET)
        h = hashlib.md5()
        while True:
            b = os.read(fd, 1 << 20)
            if not b:
                break
            h.update(b)
        return h.hexdigest()
    finally:
        os.close(fd)

def panel(n):
    req = {"op": "show", "text": "WX %d" % n, "priority": 20, "duration": 20}
    try:
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(3)
        s.connect(VFD)
        s.sendall((json.dumps(req) + "\n").encode())
        r = s.recv(200).decode().strip()
        s.close()
        log("panel 'WX %d' -> %s" % (n, r))
    except Exception as e:
        log("panel FAILED: %r" % (e,))

def load_state():
    try:
        d = json.load(open(STATE))
    except Exception:
        d = {}
    today = time.strftime("%Y-%m-%d")
    if d.get("day") != today:
        d = {"day": today, "n": 0}
    d.setdefault("hashes", {})
    return d

def save_state(d):
    tmp = STATE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f)
    os.replace(tmp, STATE)

def main():
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
    fd = libc.inotify_init1(os.O_NONBLOCK)
    if fd < 0:
        log("inotify_init1 failed")
        return 1
    wd2 = {}
    for p in FILES:
        w = libc.inotify_add_watch(fd, p.encode(), WATCH_MASK | IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF)
        if w > 0:
            wd2[w] = p
            log("watch + %s (wd=%d)" % (os.path.basename(p), w))
        else:
            log("watch FAILED %s" % p)
    if not wd2:
        return 1
    log("start watching %d/%d files" % (len(wd2), len(FILES)))

    st = load_state()
    # 记录基线 body hash, 避免启动瞬间把既有内容当成新消息
    for p in FILES:
        st["hashes"][p] = body_hash(p)
    save_state(st)
    log("baseline body hashes recorded, n=%d" % st["n"])

    pending_until = 0.0
    dirty = set()
    while True:
        r, _, _ = select.select([fd], [], [], 0.5)
        now = time.time()
        if r:
            try:
                buf = os.read(fd, 1 << 16)
            except OSError:
                time.sleep(0.2)
                continue
            i = 0
            while i + 16 <= len(buf):
                wd, mask, _ck, ln = struct.unpack_from("iIII", buf, i)
                i += 16 + ln
                if mask & (IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF):
                    log("watch lost wd=%d" % wd)
                    continue
                if mask & WATCH_MASK and wd in wd2:
                    dirty.add(wd2[wd])
                    pending_until = now + DEBOUNCE

        if dirty and now >= pending_until:
            changed = []
            for p in sorted(dirty):
                h = body_hash(p)
                if h and h != st["hashes"].get(p):
                    st["hashes"][p] = h
                    changed.append(os.path.basename(p))
            dirty.clear()
            if changed:
                st["n"] += 1
                rec = {"t": time.strftime("%Y-%m-%d %H:%M:%S"), "n": st["n"],
                       "files": changed, "src": "db-body"}
                with open(EVENTS, "a") as f:
                    f.write(json.dumps(rec, ensure_ascii=False) + "\n")
                save_state(st)
                log("new message #%d via %s" % (st["n"], ",".join(changed)))
                panel(st["n"])
            else:
                log("event(s) settled but body unchanged (checkpoint) -> ignored")

if __name__ == "__main__":
    sys.exit(main() or 0)
