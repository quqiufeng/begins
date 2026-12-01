#!/usr/bin/env python3
"""wx-notify - own org.freedesktop.Notifications so WeChat's messages land on the
front 7-segment panel.

Why: the box has no notification daemon at all.  WeChat (Electron) calls
org.freedesktop.Notifications.Notify() when a message arrives; with nobody
owning that name the call just fails and nothing happens.  The desktop already
runs WeChat inside `dbus-run-session -- sway -c /opt/desktop/wechat.conf`, so
this process only has to claim the name on the session bus and forward every
notification to vfdd over /run/x98h-vfd.sock.

The panel is 4 digits, 7-segment: only ASCII from x98h_vfd.FONT will light up.
Chinese sender names therefore render as blanks, so the fallback is the marker
`WX` plus a rolling counter; ASCII summaries scroll instead.

Testing without WeChat:
    dbus-run-session -- bash -c './wx-notify.py & sleep 1;
        dbus-send --session --dest=org.freedesktop.Notifications \\
            /org/freedesktop/Notifications \\
            org.freedesktop.Notifications.Notify \\
            string:x uint32:0 string:"" string:"Li Si" string:"hi" \\
            array:string:"" dict:string:variant: int32:5000'
"""

import asyncio
import json
import os
import socket
import sys
import time

from dbus_next import Variant
from dbus_next.aio import MessageBus
from dbus_next.constants import BusType, RequestNameReply
from dbus_next.service import ServiceInterface, method, signal

SOCK = "/run/x98h-vfd.sock"
BUS_NAME = "org.freedesktop.Notifications"
OBJ_PATH = "/org/freedesktop/Notifications"

# 10 = vfdd's NORMAL (the clock counts as 0, alerts as 20)
PRIORITY = int(os.environ.get("WX_NOTIFY_PRIORITY", "10"))
# how long one notification keeps the panel before the clock comes back
DURATION = float(os.environ.get("WX_NOTIFY_DURATION", "20"))
# notifications arriving closer than this to each other only bump the counter
MERGE_WINDOW = float(os.environ.get("WX_NOTIFY_MERGE", "90"))
# panel blink for the alert? keep it steady: the clock blinks already
BRIGHT = int(os.environ.get("WX_NOTIFY_BRIGHT", "7"))

ASCII = set("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
            "abcdefghijklmnopqrstuvwxyz -_.:+/\\*()!?'=")


LOG = os.environ.get("WX_NOTIFY_LOG", "/tmp/wx-notify.log")


def log(msg):
    line = "[%s] %s\n" % (time.strftime("%m-%d %H:%M:%S"), msg)
    try:
        with open(LOG, "a") as f:
            f.write(line)
    except OSError:
        sys.stderr.write(line)


def vfdd(req, timeout=2.0):
    """One JSON line to vfdd; returns the reply dict or None if it is not up."""
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect(SOCK)
        s.sendall((json.dumps(req) + "\n").encode())
        data = s.recv(4096).decode().strip()
    except OSError:
        return None
    finally:
        s.close()
    try:
        return json.loads(data)
    except ValueError:
        return {"ok": False, "error": data}


def ascii_of(text):
    """Keep only characters the panel can actually light up."""
    out = "".join(c for c in text if c in ASCII)
    return " ".join(out.split()).strip()


def panel_text(summary, body, count):
    """Notification -> something a 4-digit 7-segment panel can show.

    ASCII summary wins (it identifies the sender), otherwise the message count.
    """
    a = ascii_of(summary)
    # a single stray letter is noise; require at least two meaningful chars
    if len(a.replace(" ", "")) >= 2:
        return a, True
    a = ascii_of(body)
    if len(a.replace(" ", "")) >= 4:
        return a, True
    return "WX%d" % min(count, 99), False


class Notifier(ServiceInterface):
    def __init__(self):
        super().__init__(BUS_NAME)
        self._id = 0
        self.count = 0
        self.last = 0.0

    # -- org.freedesktop.Notifications ------------------------------------
    @method()
    def GetCapabilities(self) -> "as":
        log("probe: GetCapabilities")
        return ["body", "body-markup", "persistence", "icon-static"]

    @method()
    def GetServerInformation(self) -> "ssss":
        log("probe: GetServerInformation")
        return ["wx-notify", "x98h", "1.0", "1.2"]

    @method()
    def Notify(self, app_name: "s", replaces_id: "u", app_icon: "s",
               summary: "s", body: "s", actions: "as",
               hints: "a{sv}", expire_timeout: "i") -> "u":
        self._id += 1
        now = time.monotonic()
        if now - self.last > MERGE_WINDOW:
            self.count = 0
        self.count += 1
        self.last = now

        text, scroll = panel_text(summary, body, self.count)
        log("app=%r summary=%r body=%r -> %r scroll=%s n=%d"
            % (app_name, summary, body, text, scroll, self.count))

        req = {"op": "show", "text": text, "duration": DURATION,
               "priority": PRIORITY, "bright": BRIGHT, "icons": []}
        if scroll:
            req.update(scroll=True, delay=0.30)
        else:
            # the counter must stay readable: no scrolling, no loops
            req.update(scroll=False, loops=0)
        rep = vfdd(req)
        if rep is None:
            log("vfdd not reachable (%s)" % SOCK)
        elif not rep.get("ok"):
            log("vfdd refused: %s" % rep.get("error"))

        self.NotificationClosed(self._id, 1)
        return self._id

    @method()
    def CloseNotification(self, nid: "u"):
        log("close %d" % nid)
        self.NotificationClosed(nid, 3)

    @signal()
    def NotificationClosed(self, nid, reason) -> "uu":
        return [nid, reason]


async def main():
    bus = await MessageBus(bus_type=BusType.SESSION).connect()
    iface = Notifier()
    bus.export(OBJ_PATH, iface)
    reply = await bus.request_name(BUS_NAME)
    if reply != RequestNameReply.PRIMARY_OWNER:
        log("another notification daemon owns %s (%s) - exiting"
            % (BUS_NAME, reply))
        return 1
    log("owning %s on %s (priority=%d duration=%gs merge=%gs)"
        % (BUS_NAME, os.environ.get("DBUS_SESSION_BUS_ADDRESS", "?"),
           PRIORITY, DURATION, MERGE_WINDOW))
    await bus.wait_for_disconnect()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(asyncio.run(main()))
    except KeyboardInterrupt:
        pass
    except EOFError:
        # the session bus went away (sway/dbus-run-session exited) - normal
        pass
