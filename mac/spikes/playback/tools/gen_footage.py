"""Synthetic 4-channel footage for the playback spike (no recorder, no real video).

One channel per process: 1080p frames are drawn with numpy (a moving box, a 7-segment readout of the frame's
LABEL time and a 34-bit barcode of the same label in milliseconds), piped to ffmpeg, encoded as Annex-B H.265 or
H.264 the way the DVR sends it (no B-frames, in-band parameter sets on every keyframe, AUD before every access
unit, fixed keyframe interval of 20-50 s, no scene-cut keyframes), then cut into access units with a JSON index
(offset, length, key, label). The label function is the single source of truth: the burnt-in digits, the barcode,
the index and the fake server's float64 labels all come from it, so a decoded pixel can be checked against the
label it was delivered under.

    <venv>/bin/python3 gen_footage.py OUTDIR [--seconds 360] [--codec hevc] [--jitter 0] [ch1 ch2 ...]

--codec forces one codec on every channel (the HW-vs-SW bench needs four H.265 streams); --jitter sets the +- label
scatter in ms (default 10; 0 = a jitter-free control where "within one frame interval" is checkable against 1/fps).
"""
import json
import os
import random
import subprocess
import sys
from pathlib import Path

import numpy as np

T0 = 1_792_000_000.0          # label epoch (same value tools/test_masterclock.mjs uses)
W, H = 1920, 1080
CHANNELS = {
    #        codec  fps  start offset  keyframe interval s  chroma tint (u, v)
    "ch1": dict(codec="hevc", fps=15, start=0.0, gop=20, tint=(110, 150)),
    "ch2": dict(codec="hevc", fps=15, start=7.3, gop=50, tint=(150, 110)),
    "ch3": dict(codec="h264", fps=15, start=2.1, gop=30, tint=(100, 120)),
    "ch4": dict(codec="hevc", fps=12, start=12.9, gop=25, tint=(130, 170)),
}
JITTER_S = float(os.environ.get("GEN_JITTER_MS", "10")) / 1000   # +- label scatter per frame (RTP timestamps jitter by tens of ms on the DVR)
FORCE_CODEC = os.environ.get("GEN_CODEC")


def labels(name, seconds):
    c = CHANNELS[name]
    rng = random.Random(f"jitter-{name}")
    n = int(seconds * c["fps"])
    return [T0 + c["start"] + i / c["fps"] + (rng.random() * 2 - 1) * JITTER_S for i in range(n)]


SEG = {  # 7-segment: a b c d e f g
    "0": "abcdef", "1": "bc", "2": "abdeg", "3": "abcdg", "4": "bcfg", "5": "acdfg", "6": "acdefg", "7": "abc",
    "8": "abcdefg", "9": "abcdfg", "-": "g", " ": "",
}


def draw_digit(y, ch, x0, y0, w=70, h=130, t=14):
    segs = SEG[ch]
    boxes = {"a": (0, 0, w, t), "b": (w - t, 0, t, h // 2), "c": (w - t, h // 2, t, h // 2), "d": (0, h - t, w, t),
             "e": (0, h // 2, t, h // 2), "f": (0, 0, t, h // 2), "g": (0, h // 2 - t // 2, w, t)}
    for s in segs:
        bx, by, bw, bh = boxes[s]
        y[y0 + by:y0 + by + bh, x0 + bx:x0 + bx + bw] = 235


def make_bg(name):
    c = CHANNELS[name]
    rng = np.random.default_rng(sum(map(ord, name)))
    yy, xx = np.mgrid[0:H, 0:W]
    y = (60 + 50 * np.sin(xx / 170.0 + yy / 230.0) + rng.integers(0, 14, (H, W))).astype(np.uint8)
    u = np.full((H // 2, W // 2), c["tint"][0], np.uint8)
    v = np.full((H // 2, W // 2), c["tint"][1], np.uint8)
    return y, u, v


def render(name, i, label, bg):
    y0, u, v = bg
    y = y0.copy()
    # moving box (motion for the encoder)
    bx = int((i * 11) % (W - 220))
    y[300:420, bx:bx + 200] = 200
    # readout panel: label seconds since T0 as SSS.mmm, plus frame number
    y[40:210, 40:1000] = 20
    txt = f"{label - T0:07.3f}".replace(".", "")
    x = 70
    for k, ch in enumerate(txt):
        draw_digit(y, ch, x, 60)
        x += 95
        if k == 2:
            y[170:184, x - 20:x - 6] = 235  # decimal point
            x += 10
    cx = 70
    for ch in f"{i:05d}":
        draw_digit(y, ch, cx, 480, w=40, h=76, t=9)
        cx += 56
    # barcode: 2 bits channel id + 32 bits ms since T0, MSB first, 50 px blocks on a white strip
    ms = int(round((label - T0) * 1000))
    bits = [(int(name[2:]) - 1 >> 1) & 1, (int(name[2:]) - 1) & 1] + [(ms >> (31 - b)) & 1 for b in range(32)]
    y[960:1080, 0:1920] = 235
    for k, b in enumerate(bits):
        if b:
            continue  # 1 = white (strip colour), 0 = black block
        y[980:1060, 20 + k * 54:20 + k * 54 + 50] = 16
    return y, u, v


def main():
    out = Path(sys.argv[1])
    args = sys.argv[2:]
    seconds = 360
    if "--seconds" in args:
        k = args.index("--seconds")
        seconds = int(args[k + 1])
        del args[k:k + 2]
    for flag, env in (("--codec", "GEN_CODEC"), ("--jitter", "GEN_JITTER_MS")):
        if flag in args:
            k = args.index(flag)
            os.environ[env] = args[k + 1]
            del args[k:k + 2]
    names = args or list(CHANNELS)
    out.mkdir(parents=True, exist_ok=True)
    procs = []
    for name in names:
        procs.append(subprocess.Popen([sys.executable, __file__, "--one", str(out), name, str(seconds)]))
    for p in procs:
        p.wait()
    sys.exit(max(p.returncode for p in procs))


def one(out, name, seconds):
    c = dict(CHANNELS[name])
    if FORCE_CODEC:
        c["codec"] = FORCE_CODEC
    lab = labels(name, seconds)
    gop = c["gop"] * c["fps"]
    common = ["-f", "rawvideo", "-pix_fmt", "yuv420p", "-s", f"{W}x{H}", "-r", str(c["fps"]), "-i", "-",
              "-vf", "noise=alls=7:allf=t", "-an"]
    if c["codec"] == "hevc":
        enc = ["-c:v", "libx265", "-preset", "veryfast", "-b:v", "4M", "-maxrate", "6M", "-bufsize", "8M", "-x265-params",
               f"keyint={gop}:min-keyint={gop}:scenecut=0:bframes=0:aud=1:repeat-headers=1:open-gop=0:log-level=error",
               "-f", "hevc"]
    else:
        enc = ["-c:v", "libx264", "-preset", "veryfast", "-b:v", "4M", "-maxrate", "6M", "-bufsize", "8M", "-x264-params",
               f"keyint={gop}:min-keyint={gop}:scenecut=0:bframes=0:aud=1:repeat-pps=1", "-f", "h264"]
    raw = Path(out) / f"{name}.annexb"
    ff = subprocess.Popen(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *common, *enc, str(raw)], stdin=subprocess.PIPE)
    bg = make_bg(name)
    for i, t in enumerate(lab):
        y, u, v = render(name, i, t, bg)
        ff.stdin.write(y.tobytes() + u.tobytes() + v.tobytes())
    ff.stdin.close()
    if ff.wait():
        sys.exit(1)
    index = split_aus(raw.read_bytes(), c["codec"], lab)
    (Path(out) / f"{name}.json").write_text(json.dumps({"channel": name, **c, "tint": None, "frames": index}))
    print(name, c["codec"], len(index), "access units,", sum(1 for f in index if f[2]), "keyframes")


def split_aus(data, codec, lab):
    """[(offset, length, key, label)] per access unit (split on AUD NALs, flagged by IDR NALs)."""
    aud = 9 if codec == "h264" else 35
    starts, i, n = [], 0, len(data)
    nals = []  # (offset of start code, nal type)
    while True:
        j = data.find(b"\x00\x00\x01", i)
        if j < 0 or j + 3 >= n:
            break
        t = (data[j + 3] & 0x1F) if codec == "h264" else ((data[j + 3] >> 1) & 0x3F)
        off = j - 1 if j > 0 and data[j - 1] == 0 else j
        nals.append((off, t))
        i = j + 3
    aus = []
    for k, (off, t) in enumerate(nals):
        if t == aud:
            aus.append([off, 0, False])
        if aus:
            if (codec == "h264" and t == 5) or (codec == "hevc" and t in (19, 20)):
                aus[-1][2] = True
    for k in range(len(aus)):
        aus[k][1] = (aus[k + 1][0] if k + 1 < len(aus) else n) - aus[k][0]
    assert len(aus) == len(lab), (len(aus), len(lab))
    return [[a[0], a[1], a[2], lab[k]] for k, a in enumerate(aus)]


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--one":
        one(sys.argv[2], sys.argv[3], int(sys.argv[4]))
    else:
        main()
