#!/usr/bin/env python3
"""F2a bit-identity fixture for the 34 F2 kernel rows.

The same deterministic input set as fmathex_ulp.py (20,000 inputs per op) is
used. The fixture stores raw result bits, ordered f64 OPS then f32 OPS:
  f64 row: 20,000 little-endian u64 (160,000 B)
  f32 row: 20,000 little-endian u32 ( 80,000 B)

Usage:
  fmathex_bits.py capture --lib LIB --out FILE
  fmathex_bits.py check   --lib LIB --fixture FILE [--enforce]
                           [--fixed asin,acos,atan2,hypot] [--ulp-report]

F2a rule: rows that were <= 0.5 ULP in F2 must keep IDENTICAL bits. The four
f64 rows fixed by F2a (asin, acos, atan2, hypot) are allowed to change; with
--ulp-report the changed values get old/new ULP vs mpmath (slow).
"""
import argparse
import ctypes
import os
import random
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fmathex_ulp as U  # noqa: E402

FIXED = {("f64", "asin"), ("f64", "acos"), ("f64", "atan2"), ("f64", "hypot")}
ROW_ORDER = [(w, op) for w in ("f64", "f32") for op in U.OPS]


def load_eval(lib_path):
    lib = ctypes.CDLL(lib_path)
    f = lib.f2_eval
    f.argtypes = [ctypes.c_uint32, ctypes.c_uint64, ctypes.c_uint64]
    f.restype = ctypes.c_uint64
    return f


def inputs_for(width, op):
    rng = random.Random(20261228 + (1000 if width == "f64" else 2000) + U.OPS.index(op) * 37)
    pairs = U.gen_values(op, width, rng)
    if len(pairs) != U.N:
        raise RuntimeError(f"input count {len(pairs)} for {width} {op}")
    return pairs


def unpack_row(buf, width, off):
    n = U.N
    if width == "f64":
        vals = list(struct.unpack_from(f"<{n}Q", buf, off))
        return vals, off + n * 8
    vals = list(struct.unpack_from(f"<{n}I", buf, off))
    return vals, off + n * 4


def capture(f, out_path):
    chunks = []
    for width, op in ROW_ORDER:
        opid = U.BASE[width] + U.OPS.index(op)
        out = []
        for (a, b) in inputs_for(width, op):
            r = f(opid, a, b)
            out.append(r & 0xFFFFFFFF if width == "f32" else r)
        if width == "f64":
            chunks.append(struct.pack(f"<{U.N}Q", *out))
        else:
            chunks.append(struct.pack(f"<{U.N}I", *out))
        print(f"capture {width} {op:5s} n={U.N}", flush=True)
    with open(out_path, "wb") as fh:
        fh.write(b"".join(chunks))
    return 0


def ulp_values(width, op, pairs, vals):
    """ULP error vs mpmath for a list of result bits (changed rows only)."""
    errs = []
    for (aa, bb), res in zip(pairs, vals):
        try:
            u, _ok = U.ulp_error(op, width, aa, bb, res)
        except Exception:
            u = float("inf")
        errs.append(u)
    return errs


def check(f, fixture_path, enforce, fixed_set, ulp_report):
    buf = open(fixture_path, "rb").read()
    off = 0
    unexpected = []
    changed_total = 0
    print("row                 total  changed  changed_pct")
    for width, op in ROW_ORDER:
        old, off = unpack_row(buf, width, off)
        opid = U.BASE[width] + U.OPS.index(op)
        pairs = inputs_for(width, op)
        new = []
        changed_idx = []
        for i, (a, b) in enumerate(pairs):
            r = f(opid, a, b)
            r = r & 0xFFFFFFFF if width == "f32" else r
            new.append(r)
            if r != old[i]:
                changed_idx.append(i)
        changed = len(changed_idx)
        changed_total += changed
        is_fixed = (width, op) in fixed_set
        tag = ""
        if changed and not is_fixed:
            tag = " UNEXPECTED_CHANGE"
            unexpected.append((width, op, changed))
        if is_fixed and ulp_report and changed_idx:
            old_vals = [old[i] for i in changed_idx]
            new_vals = [new[i] for i in changed_idx]
            changed_pairs = [pairs[i] for i in changed_idx]
            oe = ulp_values(width, op, changed_pairs, old_vals)
            ne = ulp_values(width, op, changed_pairs, new_vals)
            # distance between old and new results, in exact-value ULPs
            ds = []
            for i in changed_idx:
                try:
                    if op == "atan2":
                        rv = U.ref_value(op, U.bits_to_float(pairs[i][1], width),
                                         U.bits_to_float(pairs[i][0], width), width)
                    else:
                        rv = U.ref_value(op, U.bits_to_float(pairs[i][0], width),
                                         U.bits_to_float(pairs[i][1], width), width)
                    if rv[0] == "finite" and rv[1] != 0:
                        u = U.spacing_mpf(abs(rv[1]), width)
                        d = abs(U.bits_to_mpf(new[i], width) - U.bits_to_mpf(old[i], width)) / u
                        ds.append(float(d))
                except Exception:
                    pass
            mx = max(ds) if ds else 0.0
            mn = sum(ds) / len(ds) if ds else 0.0
            print(f"  {width} {op} changed={changed} old_max_ulp={max(oe):.6f} "
                  f"new_max_ulp={max(ne):.6f} max_delta_ulp={mx:.6f} "
                  f"mean_delta_ulp={mn:.6f}")
        print(f"{width} {op:5s}          {U.N:5d}  {changed:7d}  {100.0*changed/U.N:6.2f}%{tag}")
    print(f"rows={len(ROW_ORDER)} total_changed={changed_total}")
    if len(buf) != off:
        print(f"FIXTURE_SIZE_FAIL size={len(buf)} parsed={off}")
        return 1
    if enforce and unexpected:
        print("UNEXPECTED_BIT_CHANGE " + " ".join(f"{w}/{o}:{c}" for w, o, c in unexpected))
        return 1
    print("BITS_CHECK_OK" if not unexpected else "BITS_CHECK_FAIL")
    return 1 if unexpected else 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mode", choices=["capture", "check"])
    ap.add_argument("--lib", required=True)
    ap.add_argument("--out")
    ap.add_argument("--fixture")
    ap.add_argument("--enforce", action="store_true")
    ap.add_argument("--fixed", default="asin,acos,atan2,hypot")
    ap.add_argument("--ulp-report", action="store_true")
    args = ap.parse_args()
    f = load_eval(args.lib)
    if args.mode == "capture":
        if not args.out:
            ap.error("capture needs --out")
        return capture(f, args.out)
    if not args.fixture:
        ap.error("check needs --fixture")
    fixed = {("f64", s.strip()) for s in args.fixed.split(",") if s.strip()}
    return check(f, args.fixture, args.enforce, fixed, args.ulp_report)


if __name__ == "__main__":
    sys.exit(main())
