"""Splits film.ts into 4-second live segments. Usage: split_ts.py MEDIA_DIR"""
import os, sys
m = sys.argv[1]; d = open(f"{m}/film.ts", "rb").read(); os.makedirs(f"{m}/hls", exist_ok=True)
P = [d[i:i + 188] for i in range(0, len(d) - 187, 188)]
pid = lambda p: ((p[1] & 31) << 8) | p[2]
pat = next(p for p in P if pid(p) == 0)
o = 4 + (1 + pat[4] if pat[3] & 0x20 else 0)  # skip the adaptation field if there is one
s = pat[o + 1 + pat[o]:]; pmt_pid = ((s[10] & 31) << 8) | s[11]
pmt = next(p for p in P if pid(p) == pmt_pid)
def key(p):  # payload start whose PES holds an H.264 IDR slice or SPS
    if not p[1] & 0x40 or pid(p) in (0, pmt_pid): return False
    return b"\0\0\1\x67" in p or b"\0\0\1\x27" in p
cuts = [i for i, p in enumerate(P) if key(p)][::4]
for n, (a, b) in enumerate(zip(cuts, cuts[1:] + [len(P)])): open(f"{m}/hls/s{n:03}.ts", "wb").write(pat + pmt + b"".join(P[a:b]))
print(len(cuts), "segments")
