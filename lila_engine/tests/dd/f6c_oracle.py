#!/usr/bin/env python3
"""F6c oracle for direct dd <-> Q32.32 conversions.

Modes:
  native --lib libf3eval.so [--inputs N]
      - Q32.32 -> dd exact bit check over a full sign/range sweep: all raw
        values in [-65536, 65535], +/- offsets around every power of two,
        32-bit-half pattern corners, and N deterministic full-range LCG raw
        values.  Expected canonical (hi, lo) bits come from exact Fraction
        arithmetic (hi = nearest f64, lo = exact residual).
      - dd -> Q32.32 single-step truncation check over raw/quarter-LSB
        combinations, boundaries, and NaN/Inf rejects against exact Fraction
        truncation toward zero.  Also counts cases where truncating hi alone
        would differ from the hi+lo result (the lo term must matter).
  probe --lib libf3eval.so --log FILE
      Checks the 12 corner cases printed by tests/dd/f6c_probe.lila.
  paths --lib libf3eval.so --vm FILE --c-log FILE --ll-log FILE [--inputs N]
      Checks VM, C AOT (interp + aot) and LLVM AOT (interp + aot) output of
      tests/dd/f6c_oracle.lila against exact Fraction-derived dd strings.
"""
import argparse
import ctypes
import math
import struct
import sys
from fractions import Fraction

MASK64 = (1 << 64) - 1
MIN_I64 = -(1 << 63)
MAX_I64 = (1 << 63) - 1
NAN_BITS = 0x7FF8000000000000
POS_INF_BITS = struct.unpack("<Q", struct.pack("<d", math.inf))[0]
NEG_INF_BITS = struct.unpack("<Q", struct.pack("<d", -math.inf))[0]
Q32_MIN = Fraction(MIN_I64, 1 << 32)   # -2^31 inclusive
Q32_LIM = Fraction(1 << 63, 1 << 32)   # +2^31 exclusive
LSB = Fraction(1, 1 << 32)
QTR = Fraction(1, 1 << 34)             # 0.25 raw LSB

CORNERS = [
    0, 1, -1, 4294967295, 4294967296, -4294967296, -4294967297,
    2147483648, -2147483648, 1099511627776,
    MAX_I64, MIN_I64,
]


def bits(x):
    return struct.unpack("<Q", struct.pack("<d", x))[0]


def val(b):
    return struct.unpack("<d", struct.pack("<Q", b))[0]


def crdd_fraction(fr):
    """Exact Fraction -> canonical double-double bits (nearest f64 + exact residual)."""
    if fr == 0:
        return 0, 0
    h = float(fr)
    if h == 0.0:
        return bits(h), bits(float(fr - Fraction(h)))
    rem = fr - Fraction(h)
    l = float(rem)
    # The values in this oracle have <= 65 significant bits, so the residual
    # is exact in binary64; verify that rather than silently rounding.
    assert Fraction(l) == rem, (fr, h, l)
    return bits(h), bits(l)


def expected_q32(fr):
    """(ok, raw) for toQ32: conservative range [-2^31, 2^31), trunc toward zero."""
    if fr < Q32_MIN or fr >= Q32_LIM:
        return 0, 0
    scaled = fr * (1 << 32)
    if scaled >= 0:
        q = scaled.numerator // scaled.denominator
    else:
        q = -((-scaled.numerator) // scaled.denominator)
    assert MIN_I64 <= q <= MAX_I64, (fr, q)
    return 1, q


def load_native(path):
    lib = ctypes.CDLL(path)
    q2d = lib.f3_q32_to_dd
    q2d.argtypes = [ctypes.c_int64, ctypes.POINTER(ctypes.c_uint64), ctypes.POINTER(ctypes.c_uint64)]
    q2d.restype = None
    d2q = lib.f3_dd_to_q32
    d2q.argtypes = [ctypes.c_uint64, ctypes.c_uint64, ctypes.POINTER(ctypes.c_uint32)]
    d2q.restype = ctypes.c_int64
    fst = lib.f3_to_string
    fst.argtypes = [ctypes.c_uint64, ctypes.c_uint64, ctypes.c_char_p, ctypes.c_uint32]
    fst.restype = ctypes.c_uint32

    def call_q2d(raw):
        oh = ctypes.c_uint64(); ol = ctypes.c_uint64()
        q2d(raw, ctypes.byref(oh), ctypes.byref(ol))
        return oh.value, ol.value

    def call_d2q(hi, lo):
        ok = ctypes.c_uint32()
        r = d2q(hi, lo, ctypes.byref(ok))
        return ok.value, r

    def dd_string(hi, lo):
        buf = ctypes.create_string_buffer(160)
        n = fst(hi, lo, buf, 160)
        return "dd " + buf.raw[:n].decode()

    return call_q2d, call_d2q, dd_string


def raw_sweep(nrand):
    vals = list(range(-65536, 65536))
    for b in range(0, 64):
        base = 1 << b
        for d in (-3, -2, -1, 0, 1, 2, 3):
            for s in (1, -1):
                v = s * base + d
                if MIN_I64 <= v <= MAX_I64:
                    vals.append(v)
    his = [0, 1, 2, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x55555555, 0xAAAAAAAA]
    los = [0, 1, 2, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF, 0x55555555, 0xAAAAAAAA]
    for hi in his:
        for lo in los:
            u = (hi << 32) | lo
            if u <= MAX_I64:
                vals.append(u)
            if u != 0:
                v = -(1 << 64) + u  # two's complement as signed
                if MIN_I64 <= v <= MAX_I64:
                    vals.append(v)
    # deterministic full-range LCG
    x = 0x123456789ABCDEF0
    for _ in range(nrand):
        x = (x * 6364136223846793005 + 1442695040888963407) & MASK64
        v = x - (1 << 64) if x >= (1 << 63) else x
        vals.append(v)
    return list(dict.fromkeys(vals))


def mode_native(args):
    call_q2d, call_d2q, _ = load_native(args.lib)
    vals = raw_sweep(args.inputs)
    raw_mism = 0
    noncanon = 0
    first = ""
    for raw in vals:
        want_h, want_l = crdd_fraction(Fraction(raw, 1 << 32))
        got_h, got_l = call_q2d(raw)
        if (got_h, got_l) != (want_h, want_l):
            raw_mism += 1
            if not first:
                first = f" raw={raw} got=({got_h:016x},{got_l:016x}) want=({want_h:016x},{want_l:016x})"
        # canonical check: hi is rounded, residual small, and value exact
        h = val(got_h); l = val(got_l)
        if math.isfinite(h) and (not l == 0.0):
            if abs(l) > 0.5 * math.ulp(abs(h)):
                noncanon += 1
        # inverse on q32_to_dd output must recover raw exactly
        ok, got_raw = call_d2q(got_h, got_l)
        if ok != 1 or got_raw != raw:
            raw_mism += 1
            if not first:
                first = f" roundtrip raw={raw} ok={ok} got={got_raw}"

    # dd -> Q32.32: fractional offsets around full-range raw samples
    step = max(1, len(vals) // max(1, args.inputs // 8))
    sample = vals[::step][:max(1, args.inputs // 8)]
    cases = []
    for q in sample:
        for off in (-3, -2, -1, 1, 2, 3):
            cases.append(Fraction(q, 1 << 32) + Fraction(off, 1) * QTR)
    cases.extend([
        Q32_MIN,
        Q32_MIN - QTR,
        Q32_MIN + QTR,
        Q32_LIM - QTR,
        Q32_LIM,
        Q32_LIM + QTR,
        Fraction(MAX_I64, 1 << 32),
        Fraction(MAX_I64, 1 << 32) + 3 * QTR,
        Fraction(MIN_I64, 1 << 32) + 3 * QTR,
    ])
    d2q_mism = 0
    reject_mism = 0
    lo_matters = 0
    for fr in cases:
        want_ok, want_raw = expected_q32(fr)
        h, l = crdd_fraction(fr)
        got_ok, got_raw = call_d2q(h, l)
        if got_ok != want_ok or (want_ok == 1 and got_raw != want_raw):
            d2q_mism += 1
            if not first:
                first = f" dd_to_q32 fr={fr} ok={got_ok} raw={got_raw} want_ok={want_ok} want_raw={want_raw}"
        if want_ok == 1:
            hv = val(h)
            hs = hv * (1 << 32)
            if math.isfinite(hs) and abs(hs) < float(1 << 63):
                hi_trunc = int(hs)  # Python int() truncates toward zero
                if hi_trunc != want_raw:
                    lo_matters += 1
        else:
            reject_mism += 0
    # NaN / Inf must reject
    bad_special = [(NAN_BITS, 0), (POS_INF_BITS, 0), (NEG_INF_BITS, 0),
                   (bits(1.0), POS_INF_BITS), (NAN_BITS, bits(1.0))]
    for h, l in bad_special:
        ok, _ = call_d2q(h, l)
        if ok != 0:
            reject_mism += 1
    reject_cases = sum(1 for fr in cases if expected_q32(fr)[0] == 0) + len(bad_special)
    total = raw_mism + noncanon + d2q_mism + reject_mism
    print(f"raw_cases={len(vals)} raw_mismatches={raw_mism} noncanonical={noncanon} "
          f"d2q_cases={len(cases)} d2q_mismatches={d2q_mism} reject_cases={reject_cases} "
          f"reject_mismatches={reject_mism} lo_matters_cases={lo_matters} mismatches={total}{first}")
    if lo_matters == 0:
        print("F6C_NATIVE_ORACLE_FAIL: no lo-matters cases found")
        return 1
    ok = total == 0
    print(f"F6C_NATIVE_ORACLE_{'OK' if ok else 'FAIL'}")
    return 0 if ok else 1


def expected_case_lines(dd_string, q):
    q2 = q >> 1
    return [
        dd_string(*crdd_fraction(Fraction(q, 1 << 32))),
        dd_string(*crdd_fraction(Fraction(q))),
        dd_string(*crdd_fraction(Fraction(q2))),
    ]


def expected_loop_sequence(dd_string, n):
    out = []
    for i in range(n):
        t = i
        q = (t * 6364136223846793005 + 1442695040888963407) & MASK64
        q ^= (t * 2862933555777941757) & MASK64
        if q >= (1 << 63):
            q -= 1 << 64
        out.extend(expected_case_lines(dd_string, q))
    out.append(dd_string(*crdd_fraction(Fraction(0))))
    return out


def read_lines(path):
    out = []
    with open(path, errors="replace") as f:
        for line in f:
            s = line.strip()
            if s.startswith("dd "):
                out.append(s)
    return out


def compare(label, got, want):
    mism = 0
    first = ""
    if len(got) != len(want):
        mism += abs(len(got) - len(want))
        first = f" (line count got={len(got)} want={len(want)})"
    for idx in range(min(len(got), len(want))):
        if got[idx] != want[idx]:
            mism += 1
            if not first:
                first = f" (first line {idx}: got={got[idx]!r} want={want[idx]!r})"
    print(f"  {label}: lines={len(got)} want={len(want)} mismatches={mism}{first}")
    return mism


def mode_probe(args):
    _, _, dd_string = load_native(args.lib)
    want = []
    for q in CORNERS:
        want.extend(expected_case_lines(dd_string, q))
    want.append(dd_string(*crdd_fraction(Fraction(0))))
    got = read_lines(args.log)
    mism = compare("probe", got, want)
    print(f"F6C_PROBE_{'OK' if mism == 0 else 'FAIL'} corners={len(CORNERS)} lines={len(got)} mismatches={mism}")
    return 0 if mism == 0 else 1


def mode_paths(args):
    _, _, dd_string = load_native(args.lib)
    want = expected_loop_sequence(dd_string, args.inputs)
    need = len(want)
    total = 0
    total += compare("vm", read_lines(args.vm), want)
    for path, label in ((args.c_log, "c"), (args.ll_log, "llvm")):
        got = read_lines(path)
        total += compare(f"{label}_interp", got[:need], want)
        total += compare(f"{label}_aot", got[need:2 * need], want)
        if len(got) != 2 * need:
            total += abs(len(got) - 2 * need)
            print(f"  {label}_total_lines={len(got)} want={2 * need}")
    ok = total == 0
    print(f"F6C_ORACLE_{'OK' if ok else 'FAIL'} inputs={args.inputs} cases={args.inputs * 3 + 1} "
          f"lines_per_run={need} mismatches={total}")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="mode", required=True)
    nat = sub.add_parser("native")
    nat.add_argument("--lib", required=True)
    nat.add_argument("--inputs", type=int, default=100000)
    pr = sub.add_parser("probe")
    pr.add_argument("--lib", required=True)
    pr.add_argument("--log", required=True)
    pa = sub.add_parser("paths")
    pa.add_argument("--lib", required=True)
    pa.add_argument("--vm", required=True)
    pa.add_argument("--c-log", required=True)
    pa.add_argument("--ll-log", required=True)
    pa.add_argument("--inputs", type=int, default=20000)
    a = ap.parse_args()
    if a.mode == "native":
        return mode_native(a)
    if a.mode == "probe":
        return mode_probe(a)
    return mode_paths(a)


if __name__ == "__main__":
    sys.exit(main())
