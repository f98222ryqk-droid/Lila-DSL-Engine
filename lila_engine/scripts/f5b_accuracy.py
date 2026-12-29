#!/usr/bin/env python3
"""F5b exactness gate: Q32.32 fixed-point and 64-bit integer kernels.

Compares runtime/src/q32_eval.zig (the q32.zig and core.zig single source)
against an exact Python integer reference over >=20,000 inputs per op.
Every result is compared bit-for-bit (signed i64 for Q32.32, raw u64 for
i64). Exits rc=1 on any mismatch.
"""
import argparse
import ctypes
import math
import random
import sys

MASK64 = (1 << 64) - 1
MAX64 = (1 << 63) - 1
MIN64 = -(1 << 63)

Q32_OPS = [
    (64, "q32_add", "add"),
    (65, "q32_sub", "sub"),
    (66, "q32_mul", "mul"),
    (67, "q32_div", "div"),
    (68, "q32_sqrt", "sqrt"),
    (69, "q32_eq", "cmp"),
    (70, "q32_ne", "cmp"),
    (71, "q32_lt", "cmp"),
    (72, "q32_gt", "cmp"),
    (73, "q32_le", "cmp"),
    (74, "q32_ge", "cmp"),
]
LEGACY_OPS = [
    (0, "fixed_add"),
    (1, "fixed_sub"),
    (2, "fixed_mul"),
    (3, "fixed_div"),
]
I64_OPS = [
    (0, "i64_mul"),
    (1, "i64_div_s"),
    (2, "i64_div_u"),
    (3, "i64_mod_s"),
    (4, "i64_mod_u"),
]

EDGES = [MIN64, MIN64 + 1, -(1 << 32), -1, 0, 1, 2, 1 << 32, MAX64 - 1, MAX64]


def s64(x):
    x &= MASK64
    return x - (1 << 64) if x >= (1 << 63) else x


def sat(v):
    if v > MAX64:
        return MAX64
    if v < MIN64:
        return MIN64
    return v


def trunc_div(num, den):
    q = abs(num) // abs(den)
    return -q if (num < 0) != (den < 0) else q


def ref_q32(op, a, b):
    """Exact reference contracts stated in q32.zig / spec/render_spec.toml."""
    if op == 64:  # add (saturating)
        return sat(a + b)
    if op == 65:  # sub (saturating)
        return sat(a - b)
    if op == 66:  # mul: floor(product / 2^32), saturating
        return sat((a * b) // (1 << 32))
    if op == 67:  # div: trunc((a<<32)/b), b==0 -> 0, saturating
        if b == 0:
            return 0
        return sat(trunc_div(a << 32, b))
    if op == 68:  # sqrt: floor(sqrt(raw<<32)), negative -> 0
        if a <= 0:
            return 0
        return math.isqrt(a << 32)
    if op == 69:
        return int(a == b)
    if op == 70:
        return int(a != b)
    if op == 71:
        return int(a < b)
    if op == 72:
        return int(a > b)
    if op == 73:
        return int(a <= b)
    if op == 74:
        return int(a >= b)
    raise ValueError(op)


def s32(x):
    x &= 0xFFFFFFFF
    return x - (1 << 32) if x >= (1 << 31) else x


def ref_legacy(op, a, b):
    """Legacy Q24.8 reference (wrap add/sub, exact i64 mul/div then trunc)."""
    a, b = s32(a), s32(b)
    if op == 0:
        return s32(a + b)
    if op == 1:
        return s32(a - b)
    if op == 2:
        return s32((a * b) >> 8)
    if op == 3:
        if b == 0:
            return 0
        q = trunc_div(a << 8, b)
        return s32(q)
    raise ValueError(op)


def ref_i64(op, a, b):
    """Exact reference: raw u64 inputs; i64 signed where the op says _s."""
    if op == 0:  # mul wraps mod 2^64
        return (a * b) & MASK64
    if op == 1:  # div_s: /0 -> 0; MIN/-1 -> MIN (wrap); trunc toward zero
        x, y = s64(a), s64(b)
        if y == 0:
            return 0
        if x == MIN64 and y == -1:
            return MIN64 & MASK64
        return trunc_div(x, y) & MASK64
    if op == 2:  # div_u: /0 -> 0
        return 0 if b == 0 else (a // b) & MASK64
    if op == 3:  # mod_s: /0 -> 0; MIN%-1 -> 0; remainder sign of dividend
        x, y = s64(a), s64(b)
        if y == 0:
            return 0
        if y == -1:
            return 0
        q = trunc_div(x, y)
        return (x - q * y) & MASK64
    if op == 4:  # mod_u: /0 -> 0
        return 0 if b == 0 else (a % b) & MASK64
    raise ValueError(op)


def make_legacy_cases(n, seed):
    rng = random.Random(seed)
    edges = [-(1 << 31), -(1 << 31) + 1, -65536, -256, -1, 0, 1, 255, 256, 65535, (1 << 31) - 1]
    cases = [(a, b) for a in edges for b in edges]
    while len(cases) < n:
        mode = rng.getrandbits(2)
        if mode == 0:
            a = rng.randint(-(1 << 31), (1 << 31) - 1)
            b = rng.randint(-(1 << 31), (1 << 31) - 1)
        elif mode == 1:
            a = rng.randint(-(1 << 20), 1 << 20) << 8
            b = rng.randint(-(1 << 20), 1 << 20) << 8
        elif mode == 2:
            a = rng.randint(-(1 << 31), (1 << 31) - 1)
            b = rng.randint(-64, 64)
        else:
            a = rng.randint(-4096, 4096) << 8
            b = rng.randint(-4096, 4096) << 8
        cases.append((a, b))
    return cases[:n]


def make_cases(op, kind, n, seed):
    """Deterministic input cases: boundary corners first, then PRNG mix."""
    rng = random.Random(seed)
    cases = []
    if kind == "q32":
        corners = []
        for a in EDGES:
            for b in EDGES:
                corners.append((a, b))
        # also values whose product/quotient sit near saturation edges
        extra = [
            (MAX64, 1 << 32), (MAX64, -(1 << 32)), (MIN64, 1 << 32),
            (MIN64, -(1 << 32)), (1 << 32, 1 << 32), (-(1 << 32), 1 << 32),
            (3 << 32, 2 << 32), (-(3 << 32), 2 << 32), (1, 1), (-1, 1),
            (1, -1), (-1, -1), (1, 3), (3, 7), (MIN64, 1),
        ]
        if op in (68, 69, 70, 71, 72, 73, 74):
            # unary or compare: still feed pairs; first arg drives sqrt
            for a in EDGES + [1 << 40, 1 << 62, 1 << 61, (1 << 32) + 1]:
                corners.append((a, EDGES[len(corners) % len(EDGES)]))
        cases.extend(extra)
        cases.extend(corners)
        while len(cases) < n:
            mode = rng.getrandbits(2)
            if mode == 0:
                a = rng.getrandbits(64) - (1 << 63)
                b = rng.getrandbits(64) - (1 << 63)
            elif mode == 1:
                # Q32.32-ish small values (+/- 2^31)
                a = s64((rng.randint(-(1 << 31), (1 << 31) - 1) << 32) | rng.getrandbits(32))
                b = s64((rng.randint(-(1 << 31), (1 << 31) - 1) << 32) | rng.getrandbits(32))
            elif mode == 2:
                # near-edge magnitudes around +/-2^62
                a = s64(((rng.randint(-8, 7) << 60) | rng.getrandbits(60)) & MASK64)
                b = s64(((rng.randint(-8, 7) << 60) | rng.getrandbits(60)) & MASK64)
            else:
                a = rng.randint(-(1 << 48), 1 << 48)
                b = rng.randint(-(1 << 48), 1 << 48)
            cases.append((a, b))
        return cases[:n]
    # i64 raw u64 cases
    edges_u = [x & MASK64 for x in EDGES]
    corners = [(a, b) for a in edges_u for b in edges_u]
    cases.extend(corners)
    while len(cases) < n:
        mode = rng.getrandbits(2)
        if mode == 0:
            a = rng.getrandbits(64)
            b = rng.getrandbits(64)
        elif mode == 1:
            a = rng.getrandbits(128) >> 64
            b = rng.getrandbits(128) >> 64
        elif mode == 2:
            a = rng.randint(-(1 << 33), 1 << 33) & MASK64
            b = rng.randint(-(1 << 33), 1 << 33) & MASK64
        else:
            a = rng.randint(-100000, 100000) & MASK64
            b = rng.randint(-100000, 100000) & MASK64
        cases.append((a, b))
    return cases[:n]


def run_native(lib, inputs, seed):
    fq = lib.f5b_q32_eval
    fq.argtypes = [ctypes.c_uint32, ctypes.c_int64, ctypes.c_int64]
    fq.restype = ctypes.c_int64
    fi = lib.f5b_i64_eval
    fi.argtypes = [ctypes.c_uint32, ctypes.c_uint64, ctypes.c_uint64]
    fi.restype = ctypes.c_uint64
    ok = True
    q_total = 0
    i_total = 0
    leg_total = 0
    for oi, (op, name, _) in enumerate(Q32_OPS):
        cases = make_cases(op, "q32", inputs, seed + 1000 + oi * 7919)
        mis = 0
        first = None
        for idx, (a, b) in enumerate(cases):
            want = ref_q32(op, a, b)
            got = fq(op, a, b)
            if got != want:
                mis += 1
                if first is None:
                    first = (idx, a, b, want, got)
        q_total += mis
        ok = ok and mis == 0
        print(f"{name:<10} n={len(cases)} mismatches={mis}" + ("" if first is None else f" first={first}"))
    print(f"Q32_ACCURACY_{'OK' if q_total == 0 else 'FAIL'} ops={len(Q32_OPS)} inputs_per_op={inputs} total={len(Q32_OPS)*inputs} mismatches={q_total}")
    fl = lib.f5b_legacy_eval
    fl.argtypes = [ctypes.c_uint32, ctypes.c_int32, ctypes.c_int32]
    fl.restype = ctypes.c_int32
    for oi, (op, name) in enumerate(LEGACY_OPS):
        cases = make_legacy_cases(inputs, seed + 9000 + oi * 7919)
        mis = 0
        first = None
        for idx, (a, b) in enumerate(cases):
            want = ref_legacy(op, a, b)
            got = fl(op, a, b)
            if got != want:
                mis += 1
                if first is None:
                    first = (idx, a, b, want, got)
        leg_total += mis
        ok = ok and mis == 0
        print(f"{name:<10} n={len(cases)} mismatches={mis}" + ("" if first is None else f" first={first}"))
    print(f"LEGACY_Q24_8_ACCURACY_{'OK' if leg_total == 0 else 'FAIL'} ops={len(LEGACY_OPS)} inputs_per_op={inputs} total={len(LEGACY_OPS)*inputs} mismatches={leg_total}")
    for oi, (op, name) in enumerate(I64_OPS):
        cases = make_cases(op, "i64", inputs, seed + 5000 + oi * 7919)
        mis = 0
        first = None
        for idx, (a, b) in enumerate(cases):
            want = ref_i64(op, a, b)
            got = fi(op, a, b)
            if got != want:
                mis += 1
                if first is None:
                    first = (idx, a, b, want, got)
        i_total += mis
        ok = ok and mis == 0
        print(f"{name:<10} n={len(cases)} mismatches={mis}" + ("" if first is None else f" first={first}"))
    print(f"I64_ACCURACY_{'OK' if i_total == 0 else 'FAIL'} ops={len(I64_OPS)} inputs_per_op={inputs} total={len(I64_OPS)*inputs} mismatches={i_total}")
    print(f"LEGACY_Q24_8: checked {len(LEGACY_OPS)*inputs} inputs ({len(LEGACY_OPS)} ops x {inputs}); legacy source paths also pinned unchanged in the gate")
    print("rounding: q32_mul=floor(product/2^32); q32_div=trunc((a<<32)/b); q32_sqrt=floor(sqrt(raw<<32)); add/sub/div/mul saturate i64 MIN/MAX; div-by-zero=0")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lib", required=True)
    ap.add_argument("--inputs", type=int, default=20000)
    ap.add_argument("--seed", type=int, default=20261229)
    ap.add_argument("--json", default="")
    args = ap.parse_args()
    lib = ctypes.CDLL(args.lib)
    rc = run_native(lib, args.inputs, args.seed)
    if args.json:
        import json
        open(args.json, "w").write(json.dumps({"ok": rc == 0, "inputs": args.inputs, "seed": args.seed}))
    return rc


if __name__ == "__main__":
    sys.exit(main())
