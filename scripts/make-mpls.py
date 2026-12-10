#!/usr/bin/env python3
"""Writes a minimal Blu-ray MPLS playlist (for tests).

Usage: make-mpls.py out.mpls IN_OFFSET_SECONDS clip:seconds[,clip:seconds...] [marks=clipIndex@sec,...] [langs=pid:type:lang,...]
type is v (H.264 video), a (AC-3 audio) or p (PGS subtitles).
"""
import struct, sys

out, offset, clips = sys.argv[1], float(sys.argv[2]), sys.argv[3]
marks, langs = [], []
for arg in sys.argv[4:]:
    key, _, val = arg.partition("=")
    if key == "marks" and val:
        marks = [(int(c), float(t)) for c, t in (m.split("@") for m in val.split(","))]
    if key == "langs" and val:
        langs = [(int(p, 0), t, l) for p, t, l in (x.split(":") for x in val.split(","))]

def ts(sec):
    return int(round(sec * 45000))

items = [(name, float(sec)) for name, sec in (c.split(":") for c in clips.split(","))]

def stn():
    groups = {"v": [], "a": [], "p": []}
    for pid, kind, lang in langs:
        entry = struct.pack(">BBH6x", 9, 1, pid)  # length 9: type 1 (play item), PID, padding
        if kind == "v":
            attr = struct.pack(">BBB", 2, 0x1B, 0x61)  # H.264, 1080i
        elif kind == "a":
            attr = struct.pack(">BBB3s", 5, 0x81, 0x61, lang.encode())  # AC-3, stereo 48k
        else:
            attr = struct.pack(">BB3sx", 5, 0x90, lang.encode())  # PGS
        groups[kind].append(entry + attr)
    body = struct.pack(">H", 0) + bytes([len(groups["v"]), len(groups["a"]), len(groups["p"]), 0, 0, 0, 0]) + bytes(5)
    for k in "vap":
        body += b"".join(groups[k])
    return struct.pack(">H", len(body)) + body

play_items = b""
for i, (name, sec) in enumerate(items):
    body = name.encode() + b"M2TS" + struct.pack(">HB", 1, 0)  # connection condition 1, not multi-angle
    body += struct.pack(">II", ts(offset), ts(offset + sec)) + bytes(8) + struct.pack(">BBH", 0, 0, 0)
    body += stn() if i == 0 else struct.pack(">H", 14) + bytes(14)
    play_items += struct.pack(">H", len(body)) + body

playlist_body = struct.pack(">HHH", 0, len(items), 0) + play_items
playlist = struct.pack(">I", len(playlist_body)) + playlist_body

mark_body = struct.pack(">H", len(marks))
for clip, sec in marks:
    mark_body += struct.pack(">BBHIHI", 0, 1, clip, ts(offset + sec), 0xFFFF, 0)
mark = struct.pack(">I", len(mark_body)) + mark_body

app_info = struct.pack(">I", 14) + bytes(14)
header_len = 40
list_start = header_len + len(app_info)
mark_start = list_start + len(playlist)
header = b"MPLS0200" + struct.pack(">III", list_start, mark_start, 0) + bytes(20)
assert len(header) == header_len
with open(out, "wb") as f:
    f.write(header + app_info + playlist + mark)
