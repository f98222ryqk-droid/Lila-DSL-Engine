#!/usr/bin/env python3
"""F6 dd oracle: 20,000 mpmath (110-digit) cases for single-rounded fmaDD and
the dd source-parameter/return paths printed by tests/dd/f6_oracle.lila.

Modes:
  native --lib libf3eval.so: compare f3_fma bits against exact mpmath a*b+c
      rounded once to canonical dd.  Every 10th case is a crafted cancellation
      triple c = -round_dd(a*b) so a double-rounded product cannot hide.
  paths  --lib ... --vm-out ... --c-log ... --ll-log ...: compare the VM,
      C AOT and LLVM AOT printed dd lines (VM == C == LLVM) against the exact
      mpmath expected value for each of the five source paths:
      one(a), two(a,b), wrap(a,b), fma_dd(a,b,c), chain(a,b,c).
"""
import argparse
import ctypes
import math
import random
import struct
import sys
import mpmath as mp

mp.mp.dps = 110
NAN_BITS = 0x7FF8000000000000


def bits(x):
    return struct.unpack("<Q", struct.pack("<d", x))[0]


def val(b):
    return struct.unpack("<d", struct.pack("<Q", b))[0]


def crdd_from_mp(x):
    if mp.isnan(x):
        return (NAN_BITS, 0)
    if mp.isinf(x):
        return (bits(float("-inf" if x < 0 else "inf")), 0)
    h = float(x)
    if h == 0.0:
        return (bits(h), 0)
    r = x - mp.mpf(h)
    l = float(r)
    return (bits(h), bits(l))


def mp_of_pair(h, l):
    return mp.mpf(val(h)) + mp.mpf(val(l))


def is_canonical(hbits, lbits):
    h = val(hbits)
    l = val(lbits)
    if math.isnan(h):
        return hbits == NAN_BITS and lbits == 0
    if math.isinf(h):
        return l == 0.0
    if h == 0.0:
        return l == 0.0
    if math.isnan(l) or math.isinf(l):
        return False
    return abs(l) <= 0.5 * math.ulp(abs(h)) + 0.0


def rand_pair(rng, emin, emax):
    e = rng.randint(emin, emax)
    m = rng.getrandbits(52)
    hi = math.ldexp(1.0 + m / float(1 << 52), e)
    if rng.getrandbits(1):
        hi = -hi
    ulp = math.ldexp(1.0, e - 52)
    lo = (rng.random() * 2.0 - 1.0) * 0.5 * ulp
    if math.isinf(lo) or lo == 0.0:
        lo = 0.0
    return bits(hi), bits(lo)


def load_lib(path):
    lib = ctypes.CDLL(path)
    fma = lib.f3_fma
    fma.argtypes = [ctypes.c_uint64] * 6 + [ctypes.POINTER(ctypes.c_uint64)] * 2
    fst = lib.f3_to_string
    fst.argtypes = [ctypes.c_uint64, ctypes.c_uint64, ctypes.c_char_p, ctypes.c_uint32]
    fst.restype = ctypes.c_uint32

    def call_fma(a, b, c):
        oh = ctypes.c_uint64(); ol = ctypes.c_uint64()
        fma(a[0], a[1], b[0], b[1], c[0], c[1], ctypes.byref(oh), ctypes.byref(ol))
        return oh.value, ol.value

    def todstr(pair):
        buf = ctypes.create_string_buffer(128)
        n = fst(pair[0], pair[1], buf, 128)
        return "dd " + buf.raw[:n].decode()

    return call_fma, todstr


def mode_native(args):
    call_fma, _ = load_lib(args.lib)
    rng = random.Random(args.seed)
    n = args.inputs
    mismatch = 0
    noncanon = 0
    crafted = 0
    worst_ulps = 0.0
    first = []
    for i in range(n):
        a = rand_pair(rng, -120, 120)
        b = rand_pair(rng, -120, 120)
        if i % 10 == 0:
            # Crafted cancellation: c = -round_dd(a*b).  Exact a*b + c is the
            # product rounding residual; mul-then-add rounds to zero.
            prod = crdd_from_mp(mp_of_pair(*a) * mp_of_pair(*b))
            c = crdd_from_mp(-mp_of_pair(*prod))
            crafted += 1
        else:
            c = rand_pair(rng, -150, 150)
        got = call_fma(a, b, c)
        ex = mp_of_pair(*a) * mp_of_pair(*b) + mp_of_pair(*c)
        want = crdd_from_mp(ex)
        if got != want:
            mismatch += 1
            if len(first) < 5:
                first.append((i, a, b, c, want, got))
        if not is_canonical(*got):
            noncanon += 1
        if mp.isfinite(ex) and ex != 0:
            e2 = int(mp.floor(mp.log(abs(ex), 2)))
            dd_ulp = mp.power(2, e2 - 105)
            err = abs(mp_of_pair(*got) - ex) / dd_ulp
            if err > worst_ulps:
                worst_ulps = err
    print(f"f6_fma: inputs={n} mismatches={mismatch} noncanonical={noncanon} "
          f"crafted_cancel={crafted} worst_rel_err_dd_ulps={float(worst_ulps):.6f}")
    for x in first:
        idx, a, b, c, want, got = x
        print(f"  first mismatch idx={idx} a=({a[0]:016x},{a[1]:016x}) "
              f"b=({b[0]:016x},{b[1]:016x}) c=({c[0]:016x},{c[1]:016x}) "
              f"want=({want[0]:016x},{want[1]:016x}) got=({got[0]:016x},{got[1]:016x})")
    ok = mismatch == 0 and noncanon == 0
    print(f"F6_FMA_ORACLE_{'OK' if ok else 'FAIL'} inputs={n} mismatches={mismatch} noncanonical={noncanon}")
    return 0 if ok else 1


def expected_paths(todstr, n):
    expected = []
    for i in range(n):
        t = float(i)
        ah = t * 0.000317 - 3.17
        bh = t * 0.000193 + 0.7
        ch = t * 0.000071 - 0.4
        eps = 1.0 / 9007199254740992.0
        al = ah * eps
        bl = bh * eps
        cl = ch * eps
        a = crdd_from_mp(mp.mpf(ah) + mp.mpf(al))
        b = crdd_from_mp(mp.mpf(bh) + mp.mpf(bl))
        c = crdd_from_mp(mp.mpf(ch) + mp.mpf(cl))
        am = mp_of_pair(*a)
        bm = mp_of_pair(*b)
        cm = mp_of_pair(*c)
        one = a
        two = crdd_from_mp(am + bm)
        wrap = crdd_from_mp(am + bm)
        fma = crdd_from_mp(am * bm + cm)
        p = fma
        chain = crdd_from_mp(mp_of_pair(*p) * am + bm)
        for pair in (one, two, wrap, fma, chain):
            expected.append(todstr(pair))
    return expected


def compare_chunk(lines, expected, label):
    n = len(expected)
    per_path = [0, 0, 0, 0, 0]
    total = 0
    if len(lines) < n:
        total += n - len(lines)
    for i, exp in enumerate(expected):
        if i >= len(lines) or lines[i] != exp:
            per_path[i % 5] += 1
            total += 1
    if len(lines) > n:
        total += len(lines) - n
    print(f"  {label}: lines={len(lines)} want={n} mismatches={total} "
          f"one={per_path[0]} two={per_path[1]} wrap={per_path[2]} fma={per_path[3]} chain={per_path[4]}")
    return total, per_path


def mode_paths(args):
    _, todstr = load_lib(args.lib)
    expected = expected_paths(todstr, args.inputs)
    N = len(expected)
    vm_lines = [l.strip() for l in open(args.vm_out, errors="replace") if l.startswith("dd ")]
    c_all = [l.strip() for l in open(args.c_log, errors="replace") if l.startswith("dd ")]
    ll_all = [l.strip() for l in open(args.ll_log, errors="replace") if l.startswith("dd ")]
    vm_bad, vm_pp = compare_chunk(vm_lines, expected, "vm")
    c_total = 0
    c_note = []
    if len(c_all) < 2 * N:
        c_total += 2 * N - len(c_all)
        c_note.append(f"short by {2*N-len(c_all)}")
    for label, chunk in (("c_interp", c_all[:N]), ("c_aot", c_all[N:2 * N])):
        b, pp = compare_chunk(chunk, expected, label)
        c_total += b
    ll_total = 0
    if len(ll_all) < 2 * N:
        ll_total += 2 * N - len(ll_all)
    for label, chunk in (("llvm_interp", ll_all[:N]), ("llvm_aot", ll_all[N:2 * N])):
        b, pp = compare_chunk(chunk, expected, label)
        ll_total += b
    for x in c_note:
        print("  c:", x)
    print(f"source_lines={N} cases={args.inputs} paths=5 vm_mismatches={vm_bad} "
          f"c_aot_mismatches={c_total} llvm_aot_mismatches={ll_total}")
    print(f"vm_line_count={len(vm_lines)} c_line_count={len(c_all)} ll_line_count={len(ll_all)}")
    ok = vm_bad == 0 and c_total == 0 and ll_total == 0
    print(f"F6_PATHS_ORACLE_{'OK' if ok else 'FAIL'} vm={vm_bad} c_aot={c_total} llvm_aot={ll_total}")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", choices=["native", "paths"], required=True)
    ap.add_argument("--lib", required=True)
    ap.add_argument("--inputs", type=int, default=20000)
    ap.add_argument("--seed", type=int, default=20261229)
    ap.add_argument("--vm-out", default="")
    ap.add_argument("--c-log", default="")
    ap.add_argument("--ll-log", default="")
    args = ap.parse_args()
    if args.mode == "native":
        return mode_native(args)
    return mode_paths(args)


if __name__ == "__main__":
    sys.exit(main())
