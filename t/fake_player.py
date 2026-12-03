#!/usr/bin/env python3
"""A silent SlimProto player for tests: it says HELO to LMS and keeps the connection, nothing else (it never plays).
Enough to use player commands (menus, the queue) on a test server.

    py -I t/fake_player.py [--host 127.0.0.1] [--mac 02:00:00:00:00:01] [--seconds 1800]
"""
import argparse
import socket
import struct
import time

ap = argparse.ArgumentParser()
ap.add_argument("--host", default="127.0.0.1")
ap.add_argument("--mac", default="02:00:00:00:00:01")
ap.add_argument("--seconds", type=int, default=1800)
a = ap.parse_args()

mac = bytes(int(x, 16) for x in a.mac.split(":"))
caps = b"Model=squeezelite,ModelName=Fake test player,MaxSampleRate=48000,flc,pcm,mp3"
# device id 12 (squeezeplay), firmware revision 0, mac, uuid, wlan channels, bytes received, language
body = struct.pack(">BB6s16sHQ2s", 12, 0, mac, b"\0" * 16, 0, 0, b"EN") + caps
s = socket.create_connection((a.host, 3483), timeout=10)
s.sendall(b"HELO" + struct.pack(">I", len(body)) + body)
print("connected as", a.mac, flush=True)
s.settimeout(1)
end = time.time() + a.seconds
jiffies = 0
while time.time() < end:
    try:
        data = s.recv(65536)
        if not data:
            print("server closed the connection", flush=True)
            break
    except socket.timeout:
        pass
    # a heartbeat now and then (STAT "STMt"), so the server sees the player alive
    jiffies += 1000
    stat = struct.pack(">4sBBBIIIIHIIIIHIIH", b"STMt", 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, jiffies & 0xFFFFFFFF, 0, 0, 0, 0, 0)
    s.sendall(b"STAT" + struct.pack(">I", len(stat)) + stat)
s.close()
