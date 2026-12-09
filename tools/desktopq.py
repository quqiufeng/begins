import socket, json, sys

SOCK = "/tmp/desktop-automation.sock"


def q(obj):
    s = socket.socket(socket.AF_UNIX)
    s.settimeout(10)
    s.connect(SOCK)
    s.sendall((json.dumps(obj, ensure_ascii=False) + "\n").encode())
    buf = b""
    while not buf.endswith(b"\n"):
        d = s.recv(65536)
        if not d:
            break
        buf += d
    s.close()
    return json.loads(buf.decode().strip().split("\n")[0])


what = sys.argv[1] if len(sys.argv) > 1 else "apps"
if what == "apps":
    r = q({"cmd": "call", "fn": "app.apps"})
    print("ok=", r.get("ok"), "hidden=", r.get("hidden"))
    print("可见=", [a["name"] for a in r["apps"] if a["visible"]])
    print("全部=", [(a["name"], a["visible"], a["icon"]) for a in r["apps"]])
elif what == "state":
    r = q({"cmd": "state"})
    print("count=", r["state"]["count"], "dir=", r["state"]["dir"])
elif what == "shot":
    r = q({"cmd": "call", "fn": "app.capture", "args": {"path": sys.argv[2]}})
    print("path=", r.get("path"), "ok=", r.get("ok"))
elif what == "toggle":
    verb, name = sys.argv[2], sys.argv[3]
    r = q({"cmd": "click", "id": "app.%s.%s" % (verb, name)})
    print(verb, name, "->", json.dumps(r, ensure_ascii=False)[:200])
