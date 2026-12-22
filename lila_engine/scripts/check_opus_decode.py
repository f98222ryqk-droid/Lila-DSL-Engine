#!/usr/bin/env python3
"""Pure-stdlib PCM comparison for the Slice 14d-2b Opus decode gate.
Usage: check_opus_decode.py <zig.pcm> <ref.pcm> <channels> <frames> <min_corr> <max_rms> <max_abs>
Prints one DECODE line and exits 0 only when every bound passes."""
import math
import struct
import sys

def main():
    if len(sys.argv) != 8:
        print("usage: check_opus_decode.py zig.pcm ref.pcm channels frames min_corr max_rms max_abs")
        return 2
    zig_p, ref_p = sys.argv[1], sys.argv[2]
    ch, frames = int(sys.argv[3]), int(sys.argv[4])
    min_corr = float(sys.argv[5])
    max_rms = float(sys.argv[6])
    max_abs_lim = float(sys.argv[7])
    z = open(zig_p, "rb").read()
    r = open(ref_p, "rb").read()
    nsamp = frames * ch
    if len(r) != nsamp * 2:
        print("FAIL: reference size %d != %d samples" % (len(r), nsamp))
        return 1
    if len(z) != nsamp * 2:
        print("FAIL: decoded size %d != %d samples (%d bytes)" % (len(z) // 2, nsamp, nsamp * 2))
        return 1
    zs = [v[0] for v in struct.iter_unpack("<h", z)]
    rs = [v[0] for v in struct.iter_unpack("<h", r)]
    n = nsamp
    mz = sum(zs) / n
    mr = sum(rs) / n
    cov = 0.0
    vz = 0.0
    vr = 0.0
    max_abs = 0
    se = 0.0
    for a, b in zip(zs, rs):
        da = a - mz
        db = b - mr
        cov += da * db
        vz += da * da
        vr += db * db
        d = abs(a - b)
        if d > max_abs:
            max_abs = d
        se += float(d * d)
    if vz <= 0.0 or vr <= 0.0:
        print("FAIL: zero variance (zig=%g ref=%g)" % (vz, vr))
        return 1
    corr = cov / math.sqrt(vz * vr)
    rms = math.sqrt(se / n)
    print("DECODE frames=%d samples=%d max_abs=%d rms=%.6f corr=%.12f first=%s"
          % (frames, n, max_abs, rms, corr, ",".join(str(v) for v in zs[:4])))
    ok = True
    if not (corr >= min_corr):
        print("FAIL: corr %.12f < %.12f" % (corr, min_corr))
        ok = False
    if not (rms <= max_rms):
        print("FAIL: rms %.6f > %.6f" % (rms, max_rms))
        ok = False
    if not (max_abs <= max_abs_lim):
        print("FAIL: max_abs %d > %.6f" % (max_abs, max_abs_lim))
        ok = False
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
