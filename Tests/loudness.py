"""Prints quiet/loud section level and peak for each recording. Usage: loudness.py FILE.wav..."""
import array, math, sys, wave
for f in sys.argv[1:]:
    raw = open(f, "rb").read(); i = raw.find(b"data"); rate = int.from_bytes(raw[24:28], "little"); ch = int.from_bytes(raw[22:24], "little"); bits = int.from_bytes(raw[34:36], "little"); fmt = int.from_bytes(raw[20:22], "little")
    body = raw[i + 8:]; code, full = ("f", 1.0) if bits == 32 else ("h", 32768.0)
    a = array.array(code); a.frombytes(body[:len(body) // a.itemsize * a.itemsize])
    db = lambda x: 20 * math.log10(max(x, 1e-6))
    def rms(t0, t1): s = a[int(t0 * rate) * ch:int(t1 * rate) * ch]; return db(math.sqrt(sum(v * v for v in s) / max(1, len(s))) / full)
    peak = max(abs(v) for v in a) / full; clipped = sum(abs(v) >= full * 0.9999 for v in a) / len(a)
    print(f"{f.split('/')[-1]:14} quiet {rms(1.5, 3.5):6.1f} dB  loud {rms(5.5, 7.5):6.1f} dB  quiet later {rms(9.5, 11.5):6.1f} dB  peak {db(peak):5.1f} dB  clipped {clipped:.3%}  {len(a) / ch / rate:.0f}s {bits}bit")
