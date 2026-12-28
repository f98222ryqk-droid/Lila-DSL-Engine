#!/usr/bin/env python3
"""F2 Wasm bit-identity check (separate from VM/C/LLVM fixture).

Generates >=20,000 deterministic inputs per op per width (including edges),
computes expected bits with the native fmath64 build (f2_eval in the shared
lib), runs the same f2_eval in the Wasm build under node for the same input
records, and compares every bit. Prints wasm_mismatches=... and exits non-zero
on any difference or short input count.
"""
import argparse
import ctypes
import os
import random
import struct
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fmathex_ulp as U  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lib", required=True)
    ap.add_argument("--wasm", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--seed", type=int, default=20261228)
    ap.add_argument("--inputs", type=int, default=U.N)
    args = ap.parse_args()
    lib = ctypes.CDLL(args.lib)
    f = lib.f2_eval
    f.argtypes = [ctypes.c_uint32, ctypes.c_uint64, ctypes.c_uint64]
    f.restype = ctypes.c_uint64
    os.makedirs(args.work, exist_ok=True)
    vec_path = os.path.join(args.work, "fmathex_wasm_vec.bin")
    want_path = os.path.join(args.work, "fmathex_wasm_want.bin")
    out_path = os.path.join(args.work, "fmathex_wasm_out.bin")
    n = args.inputs
    want = []
    total = 0
    with open(vec_path, "wb") as fv:
        for width in ("f64", "f32"):
            for oi, op in enumerate(U.OPS):
                rng = random.Random(args.seed + (1000 if width == "f64" else 2000) + oi * 37)
                pairs = U.gen_values(op, width, rng)
                if len(pairs) != n:
                    print(f"ULP_INPUT_COUNT_FAIL {width} {op} n={len(pairs)} want={n}")
                    return 1
                opid = U.BASE[width] + oi
                for (a, b) in pairs:
                    r = f(opid, a, b)
                    if width == "f32":
                        r &= 0xFFFFFFFF
                    fv.write(struct.pack("<IQQ", opid, a, b))
                    want.append(r)
                total += len(pairs)
    with open(want_path, "wb") as fw:
        for r in want:
            fw.write(struct.pack("<Q", r))
    mjs = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fmathex_wasm_check.mjs")
    res = subprocess.run(["node", mjs, args.wasm, vec_path, out_path],
                         capture_output=True, text=True)
    if res.returncode != 0:
        print("WASM_RUN_FAIL", res.stdout, res.stderr)
        return 1
    out_bytes = open(out_path, "rb").read()
    if len(out_bytes) != len(want) * 8:
        print(f"WASM_OUTPUT_SIZE_FAIL got={len(out_bytes)} want={len(want)*8}")
        return 1
    mism = 0
    first = []
    for i, w in enumerate(want):
        g = struct.unpack_from("<Q", out_bytes, i * 8)[0]
        if g != w:
            mism += 1
            if len(first) < 5:
                first.append((i, w, g))
    print(f"wasm_ops_checked={len(U.OPS)*2} wasm_inputs_per_op={n} wasm_total={total} wasm_mismatches={mism}")
    for (i, w, g) in first:
        print(f"  mismatch idx={i} want=0x{w:x} got=0x{g:x}")
    if mism:
        print("WASM_CHECK_FAIL")
        return 1
    print("WASM_CHECK_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
