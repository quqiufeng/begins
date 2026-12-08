#!/usr/bin/env python3
"""boxsock.py <sock> <json> — 往盒子上某个 automation socket 发一行 JSON，打印回包。"""
import json
import socket
import sys

sock_path, payload = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(float(sys.argv[3]) if len(sys.argv) > 3 else 30)
s.connect(sock_path)
s.sendall((payload + "\n").encode())
buf = b""
while True:
    d = s.recv(65536)
    if not d:
        break
    buf += d
    if b"\n" in buf:
        break
print(buf.decode("utf-8", "replace").strip())
