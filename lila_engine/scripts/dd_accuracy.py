#!/usr/bin/env python3
"""F3 double-double accuracy gate: compare f3_eval outputs against mpmath
(at 100 decimal digits) on >=20,000 deterministic inputs for each of
dd_add, dd_sub, dd_mul, dd_div, dd_sqrt. The target is exact bit equality
with the correctly-rounded canonical double-double of the exact result
(hi = float(exact), lo = float(exact - hi)). Reports mismatches, worst
relative error in dd ulps, and canonical-form violations. Exits rc=1 on
any mismatch / violation.
"""
import argparse
import ctypes
import math
import random
import struct
import sys
import mpmath as mp

mp.mp.dps = 110
OPS = [(49, "dd_add"), (50, "dd_sub"), (51, "dd_mul"), (52, "dd_div"), (53, "dd_sqrt")]

def bits(x): return struct.unpack("<Q", struct.pack("<d", x))[0]
def val(b): return struct.unpack("<d", struct.pack("<Q", b))[0]
def f64(x): return float(x)

def crdd_from_mp(x):
    """Canonical dd bits of exact mp value x, with signed zero/NaN rules."""
    if mp.isnan(x):
        return (0x7FF8000000000000, 0)
    if mp.isinf(x):
        return (bits(float("-inf" if x < 0 else "inf")), 0)
    h = f64(x)
    if h == 0.0:
        return (bits(h), 0)
    r = x - mp.mpf(h)
    l = f64(r)
    return (bits(h), bits(l))

def mp_of_pair(h, l):
    return mp.mpf(val(h)) + mp.mpf(val(l))

def rand_pair(rng, emin, emax, positive=False):
    e = rng.randint(emin, emax)
    # random 53-bit significand in [1,2)
    m = rng.getrandbits(52)
    hi = math.ldexp(1.0 + m / float(1 << 52), e)
    if not positive and rng.getrandbits(1):
        hi = -hi
    # lo inside +-0.5 ulp(hi)
    ulp = math.ldexp(1.0, e - 52)
    lo = (rng.random() * 2.0 - 1.0) * 0.5 * ulp
    if math.isinf(lo) or lo == 0.0:
        lo = 0.0
    return bits(hi), bits(lo)

def is_canonical(hbits, lbits):
    h = val(hbits); l = val(lbits)
    if math.isnan(h):
        return hbits == 0x7FF8000000000000 and lbits == 0
    if math.isinf(h):
        return l == 0.0
    if h == 0.0:
        return l == 0.0
    if math.isnan(l) or math.isinf(l):
        return False
    ulp = math.ulp(abs(h))
    return abs(l) <= 0.5 * ulp + 0.0

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lib", required=True)
    ap.add_argument("--inputs", type=int, default=20000)
    ap.add_argument("--seed", type=int, default=20261228)
    ap.add_argument("--json", default="")
    args = ap.parse_args()
    lib = ctypes.CDLL(args.lib)
    f = lib.f3_eval
    f.argtypes = [ctypes.c_uint32] + [ctypes.c_uint64] * 4 + [ctypes.POINTER(ctypes.c_uint64)] * 2
    def call(op, a, b):
        oh = ctypes.c_uint64(); ol = ctypes.c_uint64()
        f(op, a[0], a[1], b[0], b[1], ctypes.byref(oh), ctypes.byref(ol))
        return oh.value, ol.value
    n = args.inputs
    total_mismatch = 0
    total_noncanon = 0
    report = {}
    for oi, (op, name) in enumerate(OPS):
        rng = random.Random(args.seed + oi * 7919)
        pairs = []
        for i in range(n):
            if name == "dd_sqrt":
                a = rand_pair(rng, -300, 300, positive=True)
                b = (0, 0)
            elif name == "dd_mul":
                a = rand_pair(rng, -150, 150)
                b = rand_pair(rng, -150, 150)
            elif name == "dd_div":
                a = rand_pair(rng, -200, 200)
                b = rand_pair(rng, -200, 200)
            else:
                a = rand_pair(rng, -200, 200)
                b = rand_pair(rng, -200, 200)
            pairs.append((a, b))
        mis = 0
        noncanon = 0
        worst_ulps = 0.0
        first = []
        for idx, (a, b) in enumerate(pairs):
            got = call(op, a, b)
            x = mp_of_pair(*a)
            y = mp_of_pair(*b)
            if name == "dd_add": ex = x + y
            elif name == "dd_sub": ex = x - y
            elif name == "dd_mul": ex = x * y
            elif name == "dd_div": ex = x / y
            else: ex = mp.sqrt(x)
            want = crdd_from_mp(ex)
            if got != want:
                mis += 1
                if len(first) < 5:
                    first.append((idx, a, b, want, got))
            if not is_canonical(*got):
                noncanon += 1
            # worst relative error in dd ulps (spacing 2^(floor(log2|ex|)-105))
            if mp.isfinite(ex) and ex != 0:
                e2 = int(mp.floor(mp.log(abs(ex), 2)))
                dd_ulp = mp.power(2, e2 - 105)
                err = abs(mp_of_pair(*got) - ex) / dd_ulp
                if err > worst_ulps:
                    worst_ulps = err
        total_mismatch += mis
        total_noncanon += noncanon
        report[name] = (n, mis, worst_ulps, noncanon)
        print(f"{name}: inputs={n} mismatches={mis} worst_rel_err_dd_ulps={float(worst_ulps):.6f} noncanonical={noncanon}")
        for (idx, a, b, want, got) in first:
            print(f"  first mismatch idx={idx} a=({a[0]:016x},{a[1]:016x}) b=({b[0]:016x},{b[1]:016x}) want=({want[0]:016x},{want[1]:016x}) got=({got[0]:016x},{got[1]:016x})")
    # non-canonical inputs and NaN canonicalisation: defined canonical output
    nc_cases = [
        (bits(1.0), bits(1.0)),
        (bits(1.0e16), bits(-1.0)),
        (bits(float("nan")), bits(1.0)),
        (bits(float("inf")), bits(0.0)),
    ]
    nc_bad = 0
    for a in nc_cases:
        for op, _ in OPS[:4]:
            got = call(op, a, (bits(2.0), 0))
            if not is_canonical(*got):
                nc_bad += 1
    print(f"noncanonical_input_cases={len(nc_cases)*4} noncanonical_outputs={nc_bad}")
    ok = (total_mismatch == 0 and total_noncanon == 0 and nc_bad == 0)
    print(f"DD_ACCURACY_{'OK' if ok else 'FAIL'} ops={len(OPS)} inputs_per_op={n} total_mismatches={total_mismatch} noncanonical={total_noncanon} nc_bad={nc_bad}")
    if args.json:
        import json
        open(args.json, "w").write(json.dumps({"ok": ok, "report": report}))
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
