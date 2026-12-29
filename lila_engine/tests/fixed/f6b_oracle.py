#!/usr/bin/env python3
"""F6b oracle for direct i64(Q24.8) and Q32.32 q32_to_i64.

Printed dd lines encode both results per case as an exact 64-bit integer:
    enc = (direct + 2^31) * 2^32 + (qv + 2^31)
direct is checked against a plain arithmetic shift raw >> 8; qv is checked
against the existing pinned q32_to_i64 contract (plain magnitude >> 32 with
the sign restored = truncation toward zero; F5c id 76 uses @divTrunc).
The final printed line is the count of cases where the old i64(int(fx)) path
differs from i64(fx) (expected 0).

Modes:
  probe --log FILE
      Check the 14 corner cases + old-path counter from f6b_probe.lila.
  paths --vm FILE --c-log FILE --ll-log FILE [--inputs N]
      Check VM, C AOT (interp + aot chunks), LLVM AOT (interp + aot chunks)
      against the same expected sequence: corners + N loop cases + counter.
"""
import argparse
import sys
from decimal import Decimal

MASK64 = (1 << 64) - 1
OFF = 1 << 31
BASE = 1 << 32

R24_CORNERS = [
    0, 1, 255, 256, 257, -1, -129, -255, -256, -257,
    8388608, -8388608, 2147483647, -2147483648,
]
QRAW_CORNERS = [
    0, 1, -1, 4294967296, -4294967296, 6442450944, -6442450944,
    4294967297, -4294967297, 9223372036854775807, -9223372036854775808,
    2147483648, -2147483648, 1099511627776,
]


def wrap32(x):
    u = x & 0xFFFFFFFF
    return u - (1 << 32) if u >= (1 << 31) else u


def wrap64_signed(u):
    u &= MASK64
    return u - (1 << 64) if u >= (1 << 63) else u


def q24_direct(raw):
    # Plain arithmetic shift (floor on negatives, sign-extending).
    return raw >> 8


def q32_trunc(raw):
    # Truncation toward zero = sign restored plain magnitude shift.
    return (raw >> 32) if raw >= 0 else -((-raw) >> 32)


def encode(direct, qv):
    assert -(1 << 31) <= direct < (1 << 31), direct
    assert -(1 << 31) <= qv < (1 << 31), qv
    return (direct + OFF) * BASE + (qv + OFF)


def loop_inputs(n):
    for i in range(n):
        raw24 = wrap32(i * 1103515245 + 12345)
        t = i
        q = (t * 6364136223846793005 + 1442695040888963407) & MASK64
        q ^= (t * 2862933555777941757) & MASK64
        qraw = wrap64_signed(q)
        yield raw24, qraw


def expected_values(n):
    vals = []
    for r, q in zip(R24_CORNERS, QRAW_CORNERS):
        vals.append(encode(q24_direct(r), q32_trunc(q)))
    for r, q in loop_inputs(n):
        vals.append(encode(q24_direct(r), q32_trunc(q)))
    return vals


def parse_dd_lines(path):
    out = []
    with open(path, errors="replace") as f:
        for line in f:
            s = line.strip()
            if s.startswith("dd "):
                d = Decimal(s[3:])
                if d != d.to_integral_value():
                    raise ValueError(f"non-integer dd line {s!r} in {path}")
                out.append(int(d))
    return out


def read_dd_raw(path):
    out = []
    with open(path, errors="replace") as f:
        for line in f:
            s = line.strip()
            if s.startswith("dd "):
                out.append(s)
    return out


def compare(label, got, want, ncases):
    mism = 0
    first = ""
    if len(got) < len(want):
        mism += len(want) - len(got)
    elif len(got) > len(want):
        mism += len(got) - len(want)
    for i in range(min(len(got), len(want))):
        if got[i] != want[i]:
            mism += 1
            if not first:
                first = f" (first at line {i}: got={got[i]} want={want[i]})"
    print(f"  {label}: lines={len(got)} want={len(want)} mismatches={mism}{first}")
    return mism


def mode_probe(args):
    n = 0
    want = expected_values(n)
    raw = read_dd_raw(args.log)
    bad = None
    if raw:
        try:
            bad = int(Decimal(raw[-1][3:]))
        except Exception:
            bad = None
    got_vals = []
    for s in raw[:-1]:
        got_vals.append(int(Decimal(s[3:])))
    mism = compare("probe_q24_q32", got_vals, want, n)
    if len(raw) != len(want) + 1:
        mism += abs(len(raw) - (len(want) + 1))
        print(f"  probe_old_bad: lines={len(raw)} want={len(want) + 1}")
    old_bad = bad if bad is not None else 0
    if old_bad != 0:
        mism += 1
    print(f"  probe_old_path_mismatches={old_bad}")
    print(f"F6B_PROBE_{'OK' if mism == 0 else 'FAIL'} corners={len(want)} mismatches={mism}")
    return 0 if mism == 0 else 1


def mode_paths(args):
    n = args.inputs
    want = expected_values(n)
    need = len(want) + 1
    total = 0

    vm = parse_dd_lines(args.vm)
    # VM: N values + old-path counter line.
    old_bad = vm[-1] if len(vm) == need else None
    total += compare("vm", vm[:need - 1], want, n)
    if len(vm) != need or old_bad != 0:
        total += 1
        print(f"  vm_tail: lines={len(vm)} want={need} old_bad={old_bad}")

    def engine(path, label):
        nonlocal total
        vals = parse_dd_lines(path)
        if len(vals) < 2 * need:
            total += 2 * need - len(vals)
        for tag, chunk in ((f"{label}_interp", vals[:need]),
                           (f"{label}_aot", vals[need:2 * need])):
            old_bad_c = chunk[-1] if len(chunk) >= need else None
            total += compare(tag, chunk[:need - 1], want, n)
            if len(chunk) != need or old_bad_c != 0:
                total += 1
                print(f"  {tag}_tail: lines={len(chunk)} want={need} old_bad={old_bad_c}")
        if len(vals) != 2 * need:
            total += abs(len(vals) - 2 * need)
            print(f"  {label}_total_lines={len(vals)} want={2 * need}")

    engine(args.c_log, "c")
    engine(args.ll_log, "llvm")
    ok = total == 0
    print(f"F6B_ORACLE_{'OK' if ok else 'FAIL'} inputs={n} corners={len(R24_CORNERS)} "
          f"cases={len(want)} q24_tested={n} q32_tested={n} lines_per_run={need} "
          f"mismatches={total}")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="mode", required=True)
    p = sub.add_parser("probe")
    p.add_argument("--log", required=True)
    q = sub.add_parser("paths")
    q.add_argument("--vm", required=True)
    q.add_argument("--c-log", required=True)
    q.add_argument("--ll-log", required=True)
    q.add_argument("--inputs", type=int, default=100000)
    a = ap.parse_args()
    if a.mode == "probe":
        return mode_probe(a)
    return mode_paths(a)


if __name__ == "__main__":
    sys.exit(main())
