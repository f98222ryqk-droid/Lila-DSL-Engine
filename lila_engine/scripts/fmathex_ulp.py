#!/usr/bin/env python3
"""F2 accuracy evaluator: real worst-case ULP per op against mpmath.

Separate from bit identity (the backend fixture compares bits across VM/C/
LLVM/Wasm). This script calls the F2 kernel evaluation surface (f2_eval in
libfmathex_eval.so) and compares each result with a high-precision mpmath
reference rounded to the target format. It reports the true worst-case ULP
distance |result - exact| / ulp(exact), plus the number of inputs with ULP
> 0.5 and any classification failures (wrong NaN/inf/zero sign).

Exit status is non-zero when an op exceeds --max-ulp (default 1.0) or has a
classification failure, or when --require-half is given and any ULP > 0.5.
"""
import argparse
import ctypes
import math
import random
import struct
import sys

import mpmath as mp

OPS = [
    "sin", "cos", "tan", "asin", "acos", "atan2", "exp", "exp2", "log",
    "log2", "pow", "sinh", "cosh", "tanh", "hypot", "cbrt", "fmod",
]
BINARY = {"atan2", "pow", "hypot", "fmod"}
BASE = {"f32": 15, "f64": 32}
N = 20000

CANON32 = 0x7FC00000
CANON64 = 0x7FF8000000000000


def f64_bits(x):
    return struct.unpack("<Q", struct.pack("<d", x))[0]


def f32_bits(x):
    if math.isnan(x):
        return 0x7FC00000 | (f64_bits(x) & 1)
    try:
        return struct.unpack("<I", struct.pack("<f", x))[0]
    except OverflowError:
        return 0xFF800000 if x < 0 else 0x7F800000


def bits_to_float(bits, width):
    if width == "f64":
        return struct.unpack("<d", struct.pack("<Q", bits))[0]
    return struct.unpack("<f", struct.pack("<I", bits))[0]


def to_bits(x, width):
    return f64_bits(x) if width == "f64" else f32_bits(x)


def inf_bits(width, sign=0):
    return (0x7FF0000000000000 if width == "f64" else 0x7F800000) | (sign << (63 if width == "f64" else 31))


def canon_nan(width):
    return CANON64 if width == "f64" else CANON32


def sign_bit(bits, width):
    return (bits >> (63 if width == "f64" else 31)) & 1


def is_nan_bits(bits, width):
    if width == "f64":
        return (bits & 0x7FF0000000000000) == 0x7FF0000000000000 and (bits & 0xFFFFFFFFFFFFF) != 0
    return (bits & 0x7F800000) == 0x7F800000 and (bits & 0x7FFFFF) != 0


def is_inf_bits(bits, width):
    if width == "f64":
        return (bits & 0x7FFFFFFFFFFFFFFF) == 0x7FF0000000000000
    return (bits & 0x7FFFFFFF) == 0x7F800000


def is_zero_bits(bits, width):
    return (bits & (0x7FFFFFFFFFFFFFFF if width == "f64" else 0x7FFFFFFF)) == 0


def is_int_value(x):
    return math.isfinite(x) and x == math.trunc(x)


def is_odd_int_bits(x, width):
    # x is finite integral float
    n = int(x)
    return n % 2 != 0


# ---- exact IEEE rounding of an mpmath binary value ----------------------

def mpf_to_bits(v, width):
    """Correctly round a finite/non-finite mpmath value to width bits."""
    if mp.isnan(v):
        return canon_nan(width)
    if mp.isinf(v):
        return inf_bits(width, 1 if v < 0 else 0)
    sign, fx = (1, -1) if v < 0 else (0, 1)
    v = abs(v)
    if v == 0:
        return sign << (63 if width == "f64" else 31)
    prec = 53 if width == "f64" else 24
    emax = 1023 if width == "f64" else 127
    emin = -1022 if width == "f64" else -126
    emin_sub = -1074 if width == "f64" else -149
    # mpf internals: v = man * 2^exp, man integer
    _, man, exp, _bc = v._mpf_
    man = int(man)
    exp = int(exp)
    bl = man.bit_length()
    e = exp + bl - 1  # floor(log2(v))
    u_e = max(emin_sub, e - (prec - 1))
    # round man * 2^exp / 2^u_e to nearest integer ties-to-even
    sh = exp - u_e
    if sh >= 0:
        q = man << sh
    else:
        k = -sh
        if k >= bl + 2:
            q = 0
        else:
            q = man >> k
            rem = man & ((1 << k) - 1)
            half = 1 << (k - 1)
            if rem > half or (rem == half and (q & 1)):
                q += 1
    if q == 0:
        return sign << (63 if width == "f64" else 31)
    # value = q * 2^u_e; carry may have bumped bit length
    blq = q.bit_length()
    e_res = u_e + blq - 1
    if e_res > emax:
        return inf_bits(width, sign)
    if e_res < emin:
        # subnormal: exponent field 0, fraction q
        return (sign << (63 if width == "f64" else 31)) | q
    if blq > prec:
        # carry overflow: resplit to prec bits
        sh2 = blq - prec
        q >>= sh2
        u_e += sh2
        e_res = u_e + q.bit_length() - 1
        if e_res > emax:
            return inf_bits(width, sign)
    if blq < prec:
        sh2 = prec - blq
        q <<= sh2
        u_e -= sh2
        e_res = u_e + prec - 1
    frac = q & ((1 << (prec - 1)) - 1)
    ebias = e_res + (1023 if width == "f64" else 127)
    return (sign << (63 if width == "f64" else 31)) | (ebias << (52 if width == "f64" else 23)) | frac


def bits_to_mpf(bits, width):
    sign = sign_bit(bits, width)
    if width == "f64":
        exp = (bits >> 52) & 0x7FF
        frac = bits & 0xFFFFFFFFFFFFF
        if exp == 0:
            man, e = frac, -1074
        else:
            man, e = (1 << 52) | frac, exp - 1023 - 52
    else:
        exp = (bits >> 23) & 0xFF
        frac = bits & 0x7FFFFF
        if exp == 0:
            man, e = frac, -149
        else:
            man, e = (1 << 23) | frac, exp - 127 - 23
    if man == 0:
        return mp.mpf(0)
    v = mp.ldexp(mp.mpf(man), e)
    return -v if sign else v


def spacing_mpf(v, width):
    """Spacing (one ulp) at the exact value v (positive)."""
    prec = 53 if width == "f64" else 24
    emin = -1022 if width == "f64" else -126
    emin_sub = -1074 if width == "f64" else -149
    if v == 0:
        return mp.ldexp(mp.mpf(1), emin_sub)
    e = int(mp.floor(mp.log(v, 2)))
    if e < emin:
        e = emin - 1
    u = max(emin_sub, e - (prec - 1))
    return mp.ldexp(mp.mpf(1), u)


def dps_for(*vals):
    d = 80
    for x in vals:
        if isinstance(x, (int, float)) and math.isfinite(x) and abs(x) > 1:
            d = max(d, 80 + int(math.log10(abs(x))) + 10)
    return d


# ---- input generation ----------------------------------------------------

def fval(x, width):
    """Round a Python float literal into target width bits."""
    return to_bits(x, width)


def rand_finite(rng, width, lo_exp=-20, hi_exp=20, sign_random=True):
    """Random finite target-width value with exponent in [lo_exp, hi_exp]."""
    if width == "f64":
        e = rng.randint(lo_exp + 1023, hi_exp + 1023)
        e = max(1, min(2046, e))
        m = rng.getrandbits(52)
        b = (e << 52) | m
        if sign_random and rng.getrandbits(1):
            b |= 1 << 63
        return b
    e = rng.randint(lo_exp + 127, hi_exp + 127)
    e = max(1, min(254, e))
    m = rng.getrandbits(23)
    b = (e << 23) | m
    if sign_random and rng.getrandbits(1):
        b |= 1 << 31
    return b


def gen_values(op, width, rng):
    """Return exactly N (a_bits, b_bits) pairs for op/width."""
    bits = fval
    pairs = []

    def add(a, b=None):
        pairs.append((a, b if b is not None else 0))

    def addv(x, y=None):
        add(to_bits(float(x), width), to_bits(float(y), width) if y is not None else 0)

    # common edge magnitudes per width
    if width == "f64":
        tiny = 1e-310
        small = 1e-300
        big = 1e300
        maxf = 1.7976931348623157e308
        pi = math.pi
        pi2 = math.pi / 2
    else:
        tiny = 1e-42
        small = 1e-38
        big = 1e38
        maxf = 3.4028234663852886e38
        pi = float(3.1415927)
        pi2 = float(1.5707964)
    nan1 = canon_nan(width) | 1
    nan2 = (1 << (63 if width == "f64" else 31)) | canon_nan(width) | 0x10
    pinf = inf_bits(width, 0)
    ninf = inf_bits(width, 1)
    pzero = 0
    nzero = 1 << (63 if width == "f64" else 31)

    if op in ("sin", "cos", "tan"):
        # zeros, infinities, NaN, special angles, huge values (whole range)
        for x in (0.0, -0.0):
            addv(x)
        for b in (nan1, nan2, pinf, ninf, nzero, pzero):
            add(b)
        for x in (1.0, -1.0, 0.5, -0.5, 2.0, -2.0, pi2, -pi2, pi, -pi,
                  3 * pi / 2, 2 * pi, 1e6, 1e15, 2.0 ** 20, 2.0 ** 40,
                  2.0 ** 100, big, -big, maxf, -maxf, tiny, -tiny, small):
            addv(x)
        for b in (struct.unpack("<Q", struct.pack("<d", 1e16))[0] if width == "f64" else 0,):
            if width == "f64":
                add(b)
        # dense small, medium, large, huge
        while len(pairs) < 9000:
            x = rng.uniform(-100.0, 100.0)
            addv(x)
        while len(pairs) < 14000:
            x = rng.uniform(-1e6, 1e6)
            addv(x)
        while len(pairs) < 19500:
            # exponential 1e15 .. 1e290 (or f32 1e15..1e38)
            hi = 290 if width == "f64" else 38
            x = rng.uniform(-1.0, 1.0) * (10.0 ** rng.uniform(15, hi))
            addv(x)
        while len(pairs) < N:
            add(rand_finite(rng, width, -30, 300))
        return pairs

    if op in ("asin", "acos"):
        for b in (nan1, nan2, pinf, ninf, pzero, nzero, to_bits(1.0, width),
                  to_bits(-1.0, width), to_bits(1.5, width), to_bits(-1.5, width),
                  to_bits(2.0, width), to_bits(-2.0, width), to_bits(tiny, width),
                  to_bits(-tiny, width)):
            add(b)
        while len(pairs) < 7000:
            add(to_bits(rng.uniform(-1.0, 1.0), width))
        while len(pairs) < 13000:
            # dense near +-1 and 0
            u = rng.random()
            if u < 0.4:
                x = rng.uniform(0.999, 1.0) * (1 if rng.getrandbits(1) else -1)
            elif u < 0.8:
                x = rng.uniform(-1e-6, 1e-6)
            else:
                x = rng.uniform(-1.0, 1.0)
            add(to_bits(x, width))
        while len(pairs) < N:
            add(rand_finite(rng, width, -60, -1))
        return pairs

    if op == "atan2":
        ys = [0.0, -0.0, 1.0, -1.0, pinf if False else float("inf"), float("-inf"), tiny, -tiny, big, -big]
        xs = [0.0, -0.0, 1.0, -1.0, float("inf"), float("-inf"), tiny, -tiny, big, -big]
        for y in ys:
            for x in xs:
                if len(pairs) < N:
                    add(to_bits(y, width), to_bits(x, width))
        for b in (nan1, nan2, canon_nan(width)):
            add(b, to_bits(1.0, width))
            add(to_bits(1.0, width), b)
        while len(pairs) < 8000:
            add(to_bits(rng.uniform(-10.0, 10.0), width), to_bits(rng.uniform(-10.0, 10.0), width))
        while len(pairs) < 15000:
            yb = rand_finite(rng, width, -300, 300)
            xb = rand_finite(rng, width, -300, 300)
            add(yb, xb)
        while len(pairs) < N:
            yb = rand_finite(rng, width, -1074 if width == "f64" else -149,
                             -4 if width == "f64" else -4)
            xb = rand_finite(rng, width, -4, 4)
            add(yb, xb)
        return pairs

    if op in ("exp", "exp2"):
        edges = [0.0, -0.0, 1.0, -1.0, 2.0, -2.0, 0.5, -0.5, 10.0, -10.0,
                 88.0, -88.0, 89.0, -104.0, 709.0, -745.0, 710.0, -750.0,
                 1024.0, -1075.0, tiny, -tiny, big, -big]
        for x in edges:
            addv(x)
        for b in (nan1, nan2, pinf, ninf):
            add(b)
        lo, hi = (-750.0, 710.0) if width == "f64" else (-110.0, 100.0)
        while len(pairs) < 8000:
            add(to_bits(rng.uniform(-12.0, 12.0), width))
        while len(pairs) < 16000:
            add(to_bits(rng.uniform(lo, hi), width))
        while len(pairs) < N:
            add(to_bits(rng.uniform(-1e-6, 1e-6), width) if rng.random() < 0.3 else rand_finite(rng, width, -20, 9))
        return pairs

    if op in ("log", "log2"):
        for x in (0.0, -0.0, 1.0, 2.0, 10.0, 0.5, 0.1, 1e-300, 1e300, tiny, small, big,
                  -0.5, -1.0, -2.0, -tiny, -big):
            addv(x)
        for b in (nan1, nan2, pinf, ninf, pzero, nzero):
            add(b)
        while len(pairs) < 7000:
            add(to_bits(rng.uniform(0.001, 1000.0), width))
        while len(pairs) < 13000:
            add(to_bits(1.0 + rng.uniform(-0.01, 0.01), width))
        while len(pairs) < 19000:
            add(rand_finite(rng, width, -300 if width == "f64" else -38, 300 if width == "f64" else 38, sign_random=False))
        while len(pairs) < N:
            add(to_bits(rng.uniform(1e-6, 1e6), width))
        return pairs

    if op == "pow":
        # exact integer / special edges
        special = [
            (1.0, 0.0), (1.0, -0.0), (1.0, float("nan")), (float("nan"), 0.0),
            (-1.0, float("inf")), (-1.0, float("-inf")), (2.0, float("inf")),
            (0.5, float("inf")), (2.0, float("-inf")), (0.5, float("-inf")),
            (0.0, 1.0), (-0.0, 1.0), (-0.0, 2.0), (-0.0, 3.0), (-0.0, -1.0),
            (-0.0, -2.0), (-0.0, -3.0), (0.0, -1.0), (-2.0, 0.5), (-2.0, 1.5),
            (-2.0, 2.0), (-2.0, 3.0), (-2.0, -3.0), (-1.5, 3.0), (-1.5, 2.0),
            (2.0, 1024.0), (2.0, -1075.0), (0.5, 1024.0), (float("inf"), 2.0),
            (float("inf"), -2.0), (float("-inf"), 3.0), (float("-inf"), 2.0),
            (float("-inf"), -3.0), (float("-inf"), -2.0), (float("nan"), 1.0),
            (2.0, float("nan")),
        ]
        for x, y in special:
            add(to_bits(x, width), to_bits(y, width))
        # positive base, moderate exponents
        while len(pairs) < 8000:
            x = rng.uniform(0.01, 100.0)
            y = rng.uniform(-12.0, 12.0)
            add(to_bits(x, width), to_bits(y, width))
        # integer exponents, including negative bases
        while len(pairs) < 14000:
            x = rng.uniform(-5.0, 5.0)
            y = float(rng.randint(-12, 12))
            add(to_bits(x, width), to_bits(y, width))
        # large exponent/overflow/underflow regions
        while len(pairs) < 19000:
            x = rng.uniform(0.1, 10.0)
            y = rng.uniform(-400.0, 400.0) if width == "f64" else rng.uniform(-45.0, 45.0)
            add(to_bits(x, width), to_bits(y, width))
        while len(pairs) < N:
            xb = rand_finite(rng, width, -10, 10, sign_random=False)
            yb = rand_finite(rng, width, -8, 8)
            add(xb, yb)
        return pairs

    if op in ("sinh", "cosh", "tanh"):
        for x in (0.0, -0.0, 1.0, -1.0, 0.5, -0.5, 10.0, -10.0, 100.0, -100.0,
                  710.0, -710.0, 711.0, -711.0, big, -big, tiny, -tiny):
            addv(x)
        for b in (nan1, nan2, pinf, ninf):
            add(b)
        while len(pairs) < 8000:
            add(to_bits(rng.uniform(-10.0, 10.0), width))
        while len(pairs) < 13000:
            add(to_bits(rng.uniform(-1.0, 1.0), width))
        while len(pairs) < 18000:
            add(to_bits(rng.uniform(-100.0, 100.0), width))
        while len(pairs) < N:
            add(to_bits(rng.uniform(-800.0, 800.0) if width == "f64" else rng.uniform(-120.0, 120.0), width))
        return pairs

    if op == "hypot":
        for x, y in [(0.0, 0.0), (-0.0, -0.0), (3.0, 4.0), (5.0, 12.0),
                     (float("inf"), 1.0), (1.0, float("inf")), (float("inf"), float("nan")),
                     (float("nan"), float("inf")), (float("nan"), 1.0), (1.0, float("nan")),
                     (big, big), (tiny, tiny), (maxf, maxf), (1e-200, 1e-200)]:
            add(to_bits(x, width), to_bits(y, width))
        while len(pairs) < 8000:
            add(to_bits(rng.uniform(-10.0, 10.0), width), to_bits(rng.uniform(-10.0, 10.0), width))
        while len(pairs) < 15000:
            add(rand_finite(rng, width, -300 if width == "f64" else -38, 300 if width == "f64" else 38),
                rand_finite(rng, width, -300 if width == "f64" else -38, 300 if width == "f64" else 38))
        while len(pairs) < 19500:
            add(rand_finite(rng, width, -1074 if width == "f64" else -149, -20 if width == "f64" else -20),
                rand_finite(rng, width, -1074 if width == "f64" else -149, -20 if width == "f64" else -20))
        while len(pairs) < N:
            add(rand_finite(rng, width, -5, 200 if width == "f64" else 38),
                rand_finite(rng, width, -5, 200 if width == "f64" else 38))
        return pairs

    if op == "cbrt":
        for x in (0.0, -0.0, 1.0, -1.0, 8.0, -8.0, 27.0, -27.0, 0.001, -0.001,
                  big, -big, maxf, -maxf, tiny, -tiny, small, -small):
            addv(x)
        for b in (nan1, nan2, pinf, ninf, pzero, nzero):
            add(b)
        while len(pairs) < 9000:
            add(to_bits(rng.uniform(-1000.0, 1000.0), width))
        while len(pairs) < 15000:
            add(rand_finite(rng, width, -300 if width == "f64" else -38, 300 if width == "f64" else 38))
        while len(pairs) < N:
            add(rand_finite(rng, width, -1074 if width == "f64" else -149, -1))
        return pairs

    if op == "fmod":
        for x, y in [(0.0, 1.0), (-0.0, 1.0), (5.0, 2.0), (-5.0, 2.0),
                     (5.0, -2.0), (-5.0, -2.0), (1.0, 0.5), (float("inf"), 1.0),
                     (-float("inf"), 1.0), (1.0, 0.0), (1.0, -0.0),
                     (float("nan"), 1.0), (1.0, float("nan")), (big, 3.0),
                     (tiny, 2.0), (maxf, 0.5)]:
            add(to_bits(x, width), to_bits(y, width))
        while len(pairs) < 10000:
            add(to_bits(rng.uniform(-100.0, 100.0), width), to_bits(rng.uniform(-10.0, 10.0), width))
        while len(pairs) < 16000:
            add(rand_finite(rng, width, -20, 20), rand_finite(rng, width, -20, 20))
        while len(pairs) < N:
            add(rand_finite(rng, width, -300 if width == "f64" else -38, 300 if width == "f64" else 38),
                rand_finite(rng, width, -50 if width == "f64" else -15, 50 if width == "f64" else 15))
        return pairs

    raise ValueError(op)


# ---- reference semantics -------------------------------------------------

def ref_value(op, x, y, width):
    """Return ('nan',), ('inf', sign), or ('finite', mpf) for op(x[,y])."""
    mp.mp.dps = dps_for(x, y if y is not None else 0)
    if op == "sin":
        if math.isnan(x) or math.isinf(x):
            return ("nan",)
        if x == 0:
            return ("zero", 0 if math.copysign(1, x) > 0 else 1)
        return ("finite", mp.sin(mp.mpf(x)))
    if op == "cos":
        if math.isnan(x) or math.isinf(x):
            return ("nan",)
        return ("finite", mp.cos(mp.mpf(x)))
    if op == "tan":
        if math.isnan(x) or math.isinf(x):
            return ("nan",)
        if x == 0:
            return ("zero", 0 if math.copysign(1, x) > 0 else 1)
        # guard near poles: higher precision
        mp.mp.dps = max(mp.mp.dps, 120) + (200 if abs(x) > 1e100 else 0)
        return ("finite", mp.tan(mp.mpf(x)))
    if op == "asin":
        if math.isnan(x) or abs(x) > 1:
            return ("nan",)
        if x == 0:
            return ("zero", 0 if math.copysign(1, x) > 0 else 1)
        return ("finite", mp.asin(mp.mpf(x)))
    if op == "acos":
        if math.isnan(x) or abs(x) > 1:
            return ("nan",)
        return ("finite", mp.acos(mp.mpf(x)))
    if op == "atan2":
        if math.isnan(x) or math.isnan(y):
            return ("nan",)
        ys = 1 if math.copysign(1, y) > 0 else -1
        ys_bit = 0 if ys > 0 else 1
        xs = 1 if math.copysign(1, x) > 0 else -1
        if y == 0:
            if x > 0:
                return ("zero", ys_bit)
            if x < 0:
                return ("finite", mp.pi * ys)
            return ("zero", ys_bit) if xs > 0 else ("finite", mp.pi * ys)
        if x == 0:
            if y > 0:
                return ("finite", mp.pi / 2)
            if y < 0:
                return ("finite", -mp.pi / 2)
        if math.isinf(y) and math.isinf(x):
            return ("finite", (mp.pi / 4 if xs > 0 else 3 * mp.pi / 4) * ys)
        if math.isinf(y):
            return ("finite", (mp.pi / 2) * ys)
        if math.isinf(x):
            if xs > 0:
                return ("zero", ys_bit)
            return ("finite", mp.pi * ys)
        return ("finite", mp.atan2(mp.mpf(y), mp.mpf(x)))
    if op in ("exp", "exp2"):
        if math.isnan(x):
            return ("nan",)
        if x == float("inf"):
            return ("inf", 0)
        if x == float("-inf"):
            return ("zero", 0)
        if x == 0:
            return ("finite", mp.mpf(1))
        thr = 710.0 if width == "f64" else 89.0
        if op == "exp":
            if x > 710.0:
                return ("inf", 0)
            if x < -750.0:
                return ("zero", 0)
            return ("finite", mp.exp(mp.mpf(x)))
        if x > 1024.0:
            return ("inf", 0)
        if x < -1075.0:
            return ("zero", 0)
        return ("finite", mp.power(2, mp.mpf(x)))
    if op in ("log", "log2"):
        if math.isnan(x):
            return ("nan",)
        if x == 0:
            return ("inf", 1)
        if x < 0:
            return ("nan",)
        if x == float("inf"):
            return ("inf", 0)
        if op == "log":
            return ("finite", mp.log(mp.mpf(x)))
        return ("finite", mp.log(mp.mpf(x)) / mp.log(2))
    if op == "pow":
        return ref_pow(x, y, width)
    if op == "sinh":
        if math.isnan(x):
            return ("nan",)
        if math.isinf(x):
            return ("inf", 1 if x < 0 else 0)
        if x == 0:
            return ("zero", 0 if math.copysign(1, x) > 0 else 1)
        lim = 720.0 if width == "f64" else 100.0
        if abs(x) > lim:
            return ("inf", 1 if x < 0 else 0)
        return ("finite", mp.sinh(mp.mpf(x)))
    if op == "cosh":
        if math.isnan(x):
            return ("nan",)
        if math.isinf(x):
            return ("inf", 0)
        lim = 720.0 if width == "f64" else 100.0
        if abs(x) > lim:
            return ("inf", 0)
        return ("finite", mp.cosh(mp.mpf(x)))
    if op == "tanh":
        if math.isnan(x):
            return ("nan",)
        if x == float("inf"):
            return ("finite", mp.mpf(1))
        if x == float("-inf"):
            return ("finite", mp.mpf(-1))
        if x == 0:
            return ("zero", 0 if math.copysign(1, x) > 0 else 1)
        return ("finite", mp.tanh(mp.mpf(x)))
    if op == "hypot":
        if math.isnan(x) or math.isnan(y):
            # C / IEEE: hypot(inf, nan) = +inf
            if math.isinf(x) or math.isinf(y):
                return ("inf", 0)
            return ("nan",)
        if math.isinf(x) or math.isinf(y):
            return ("inf", 0)
        if x == 0 and y == 0:
            return ("zero", 0)
        return ("finite", mp.sqrt(mp.mpf(x) ** 2 + mp.mpf(y) ** 2))
    if op == "cbrt":
        if math.isnan(x):
            return ("nan",)
        if math.isinf(x):
            return ("inf", 1 if x < 0 else 0)
        if x == 0:
            return ("zero", 0 if math.copysign(1, x) > 0 else 1)
        mp.mp.dps = max(100, mp.mp.dps)
        s = -1 if x < 0 else 1
        return ("finite", s * mp.root(abs(mp.mpf(x)), 3))
    if op == "fmod":
        if math.isnan(x) or math.isnan(y) or math.isinf(x) or y == 0:
            return ("nan",)
        if math.isinf(y):
            return ("finite", mp.mpf(x))
        if x == 0:
            return ("zero", 0 if math.copysign(1, x) > 0 else 1)
        # exact rational remainder with trunc toward zero
        nx, dx = x.as_integer_ratio()
        ny, dy = y.as_integer_ratio()
        # x/y = nx*dy / (dx*ny)
        num = nx * dy
        den = dx * ny
        q = abs(num) // abs(den)
        if (num < 0) != (den < 0):
            q = -q
        # r = (num - q*den)/den / (dx*dy)??? keep common denom dx*dy:
        # x = nx/dx, y = ny/dy -> common denom d = dx*dy; X=nx*dy; Y=ny*dx
        X = nx * dy
        Y = ny * dx
        r = X - q * Y
        mp.mp.dps = 1200 if width == "f64" else 200
        return ("finite", mp.mpf(r) / mp.mpf(dx * dy))
    raise ValueError(op)


def ref_pow(x, y, width):
    if y == 0:
        return ("finite", mp.mpf(1))
    if x == 1:
        return ("finite", mp.mpf(1))
    if x == -1 and math.isinf(y):
        return ("finite", mp.mpf(1))
    if math.isnan(x) or math.isnan(y):
        return ("nan",)
    if math.isinf(y):
        ax = abs(x)
        pos_inf = y > 0
        if ax > 1:
            return ("inf", 0) if pos_inf else ("zero", 0)
        if ax < 1:
            return ("zero", 0) if pos_inf else ("inf", 0)
        return ("finite", mp.mpf(1))
    if math.isinf(x):
        if x > 0:
            return ("inf", 0) if y > 0 else ("zero", 0)
        odd = is_int_value(y) and is_odd_int_bits(y, width)
        if y > 0:
            return ("inf", 1 if odd else 0)
        return ("zero", 1 if odd else 0)
    if x == 0:
        odd = is_int_value(y) and is_odd_int_bits(y, width)
        if y > 0:
            return ("zero", 1 if (math.copysign(1, x) < 0 and odd) else 0)
        return ("inf", 1 if (math.copysign(1, x) < 0 and odd) else 0)
    if x < 0:
        if not is_int_value(y):
            return ("nan",)
        odd = is_odd_int_bits(y, width)
        sign = 1 if odd else 0
    else:
        sign = 0
    ax = abs(x)
    # pre-classify obvious overflow/underflow to avoid astronomical mpmath
    log2r = y * math.log2(ax) if ax > 0 else 0.0
    if math.isfinite(log2r):
        if log2r > 1100:
            return ("inf", sign)
        if log2r < -1200:
            return ("zero", sign)
    mp.mp.dps = max(120, dps_for(ax, y))
    v = mp.power(mp.mpf(ax), mp.mpf(y))
    if sign:
        v = -v
    return ("finite", v)


def ulp_error(op, width, a_bits, b_bits, res_bits):
    if op == "atan2":
        # eval surface takes (y, x) in source order: a=y, b=x
        y = bits_to_float(a_bits, width)
        x = bits_to_float(b_bits, width)
    else:
        x = bits_to_float(a_bits, width)
        y = bits_to_float(b_bits, width) if op in BINARY else None
    ref = ref_value(op, x, y, width)
    kind = ref[0]
    r_nan = is_nan_bits(res_bits, width)
    r_inf = is_inf_bits(res_bits, width)
    r_zero = is_zero_bits(res_bits, width)
    r_sign = sign_bit(res_bits, width)
    if kind == "nan":
        if r_nan:
            return (0.0, res_bits == canon_nan(width))
        return (float("inf"), False)
    if kind == "inf":
        want = inf_bits(width, ref[1])
        if res_bits == want:
            return (0.0, True)
        return (float("inf"), False)
    if kind == "zero":
        want = ref[1] << (63 if width == "f64" else 31)
        if res_bits == want:
            return (0.0, True)
        # wrong sign zero is a classification failure
        return (0.0 if r_zero else float("inf"), False)
    # finite exact reference
    v = ref[1]
    if v == 0:
        want_bits = mpf_to_bits(v, width)
        if res_bits == want_bits:
            return (0.0, True)
        return (float("inf"), False)
    # overflow / underflow to zero handled via exact rounded bits
    want_bits = mpf_to_bits(v, width)
    if is_inf_bits(want_bits, width):
        if res_bits == want_bits:
            return (0.0, True)
        return (float("inf"), False)
    if is_zero_bits(want_bits, width):
        if res_bits == want_bits:
            return (0.0, True)
        if res_bits == 0 or (width == "f64" and res_bits == (1 << 63)) or (width == "f32" and res_bits == (1 << 31)):
            # both zero but wrong sign
            return (float("inf"), False)
    if r_nan or r_inf:
        return (float("inf"), False)
    rv = bits_to_mpf(res_bits, width)
    av = abs(v)
    ulp = spacing_mpf(av, width)
    diff = abs(rv - v)
    return (float(diff / ulp), True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lib", default="build/f2/libfmathex_eval.so")
    ap.add_argument("--only", default="")
    ap.add_argument("--max-ulp", type=float, default=1.0)
    ap.add_argument("--require-half", action="store_true")
    ap.add_argument("--seed", type=int, default=20261228)
    args = ap.parse_args()
    lib = ctypes.CDLL(args.lib)
    f = lib.f2_eval
    f.argtypes = [ctypes.c_uint32, ctypes.c_uint64, ctypes.c_uint64]
    f.restype = ctypes.c_uint64
    only = [s.strip() for s in args.only.split(",") if s.strip()]
    ops = [o for o in OPS if not only or o in only]
    bad = False
    for width in ("f64", "f32"):
        for op in ops:
            rng = random.Random(args.seed + (1000 if width == "f64" else 2000) + OPS.index(op) * 37)
            pairs = gen_values(op, width, rng)
            assert len(pairs) == N, (op, width, len(pairs))
            max_ulp = 0.0
            over_half = 0
            cls_fail = 0
            worst = None
            for (a, b) in pairs:
                opid = BASE[width] + OPS.index(op)
                res = f(opid, a, b)
                if width == "f32":
                    res &= 0xFFFFFFFF
                u, ok = ulp_error(op, width, a, b, res)
                if not ok:
                    cls_fail += 1
                    if worst is None:
                        worst = (float("inf"), a, b, res)
                if u > 0.5:
                    over_half += 1
                if u > max_ulp or (u == float("inf") and worst is None):
                    max_ulp = u
                    if worst is None or u >= worst[0]:
                        worst = (u, a, b, res)
            status = "ok"
            if cls_fail:
                status = "CLASS_FAIL"
                bad = True
            if max_ulp > args.max_ulp:
                status = "ULP_FAIL"
                bad = True
            if args.require_half and over_half:
                status = "ULP_FAIL(>0.5)"
                bad = True
            print(f"{width} {op:5s} n={len(pairs)} max_ulp={max_ulp:.6f} over_0.5={over_half} cls_fail={cls_fail} {status}")
            if worst is not None and (max_ulp > 0.5 or cls_fail or args.require_half):
                u, a, b, res = worst
                print(f"   worst: a=0x{a:x} b=0x{b:x} res=0x{res:x} ulp={u}")
    if bad:
        print("ULP_CHECK_FAIL")
        return 1
    print("ULP_CHECK_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
