#!/usr/bin/env python3
"""Slice D2 spatial-audio gate checker.

Usage:
  check_audio_spatial.py facts <out/mix.wav> <no-occlusion.wav>
  check_audio_spatial.py bench <runner.log>

`facts` verifies the 120-frame x 735-sample (88,200 stereo frames) WAV from
demo/audio_spatial.lila and asserts measured facts:
  * valid 44.1 kHz 16-bit stereo WAV, 88,200 frames, pinned SHA-256;
  * per 735-sample block, DFT bin 5 isolates source A (300 Hz, period 147)
    and bin 3 isolates source B (180 Hz, period 245) exactly;
  * left/right balance flips as the camera passes A (frame 32) and B
    (between frames 70 and 71);
  * effective gain (attenuation) matches the stated inverse curve REF=1.0,
    MAX=8.0 world, clamped 0..256 within the printed tolerance, and falls as
    distance grows after each closest approach;
  * source B occluded (factor 64/256 = 0.25) is quieter than the same voice
    in the --audio-no-occlusion run, matching 0.25 within tolerance.
"""
import cmath
import hashlib
import math
import re
import struct
import sys

FRAMES = 88200
BLOCKS = 120
BLOCK = 735
PINNED_NORMAL_SHA = "24f9ab94d72da77d65d45f1e04db4de62ddc8a6b441aaaf9237a43b8f054c7dc"
PINNED_NOOCC_SHA = "7d1df043dde87d83507c5f19ca39e324f74817a74459d67d6a9d905c6852ab61"

REF_RAW = 256
MAX_RAW = 2048
OCC_Q8 = 64


def isqrt(n):
    return math.isqrt(n)


def att_q8(dist):
    if dist <= REF_RAW:
        return 256
    if dist >= MAX_RAW:
        return 0
    num = REF_RAW * (MAX_RAW - dist) * 256
    den = dist * (MAX_RAW - REF_RAW)
    return max(0, min(256, int(num / den)))


def pan_dot_q8(lx, ly, lz, sx, sy, sz, dist):
    if dist <= 0:
        return 0
    dx, dy, dz = sx - lx, sy - ly, sz - lz
    dirx = max(-256, min(256, int(dx * 256 / dist)))
    diry = max(-256, min(256, int(dy * 256 / dist)))
    dirz = max(-256, min(256, int(dz * 256 / dist)))
    dot = dirx * 256  # listener right = (+1, 0, 0) in Q8.8
    return max(-256, min(256, int(dot / 256)))


def pan_factors(pan):
    return 256 - max(pan, 0), 256 + min(pan, 0)


def dist_raw(lx, ly, lz, sx, sy, sz):
    dx, dy, dz = sx - lx, sy - ly, sz - lz
    return isqrt(dx * dx + dy * dy + dz * dz)


def expected_source(frame, sx, sy, sz, occluded):
    lx, ly, lz = -1024 + 20 * frame, 128, 0
    d = dist_raw(lx, ly, lz, sx, sy, sz)
    att = att_q8(d)
    p = pan_dot_q8(lx, ly, lz, sx, sy, sz, d)
    pan = max(-256, min(256, p))
    lf, rf = pan_factors(pan)
    occ = OCC_Q8 if occluded else 256
    gain = max(0, min(256, int(256 * att * occ / 65536)))
    return d, att, p, lf, rf, gain


def make_sample(period):
    arr = []
    for i in range(1470):
        a = i % period
        if period == 147:
            v = -100 + int(a * 200 / 73)
            if a >= 74:
                v = 100 - int((a - 74) * 200 / 73)
        else:
            v = -100 + int(a * 200 / 122)
            if a >= 123:
                v = 100 - int((a - 123) * 200 / 122)
        pcm = (v + 256) & 255
        arr.append(pcm - 256 if pcm >= 128 else pcm)
    return arr


def dft_bin(xs, k):
    n = len(xs)
    s = 0j
    w = -2j * math.pi * k / n
    for i, x in enumerate(xs):
        s += x * cmath.exp(w * i)
    return s


def base_fundamental(period, k):
    s = make_sample(period)
    xs = [(s[i % period] << 8) for i in range(BLOCK)]
    return abs(dft_bin(xs, k)) / (BLOCK / 2)


BASE_A = base_fundamental(147, 5)
BASE_B = base_fundamental(245, 3)


def load_wav(path):
    data = open(path, "rb").read()
    errs = []
    if len(data) < 44 or data[0:4] != b"RIFF" or data[8:16] != b"WAVEfmt ":
        return None, None, None, ["not a RIFF/WAVE file"]
    riff_size = struct.unpack_from("<I", data, 4)[0]
    fmt = struct.unpack_from("<IHHIIHH", data, 16)
    data_len = struct.unpack_from("<I", data, 40)[0]
    if data[36:40] != b"data":
        errs.append("missing data chunk")
    if fmt != (16, 1, 2, 44100, 44100 * 4, 4, 16):
        errs.append(f"bad fmt: {fmt}")
    if riff_size != len(data) - 8 or data_len != len(data) - 44:
        errs.append(f"bad sizes: riff={riff_size} data={data_len} file={len(data)}")
    nf = (len(data) - 44) // 4
    if nf != FRAMES:
        errs.append(f"frame count {nf} != {FRAMES}")
    left, right = [], []
    for i in range(nf):
        a, b = struct.unpack_from("<hh", data, 44 + i * 4)
        left.append(a)
        right.append(b)
    sha = hashlib.sha256(data).hexdigest()
    return left, right, sha, errs


def measure_voice(L, R, frame, k):
    sl = slice(frame * BLOCK, (frame + 1) * BLOCK)
    al = abs(dft_bin(L[sl], k)) / (BLOCK / 2)
    ar = abs(dft_bin(R[sl], k)) / (BLOCK / 2)
    return al, ar


def facts(argv):
    if len(argv) < 4:
        print("usage: check_audio_spatial.py facts <mix.wav> <no-occlusion.wav>", file=sys.stderr)
        return 2
    L, R, sha, errs = load_wav(argv[2])
    L0, R0, sha0, errs0 = load_wav(argv[3])
    errs += errs0
    if L is None or L0 is None:
        for e in errs:
            print(f"FAIL: {e}")
        return 1

    # 1. Pinned bytes (normal and no-occlusion); semantic checks below are
    # run first in the error list so sabotage failures name the broken fact.
    sha_errs = []
    if sha != PINNED_NORMAL_SHA:
        sha_errs.append(f"normal WAV SHA-256 {sha} != pinned {PINNED_NORMAL_SHA}")
    if sha0 != PINNED_NOOCC_SHA:
        sha_errs.append(f"no-occlusion WAV SHA-256 {sha0} != pinned {PINNED_NOOCC_SHA}")

    # 2. Per-block DFT measurements.
    A = []
    B = []
    B0 = []
    for f in range(BLOCKS):
        A.append(measure_voice(L, R, f, 5))
        B.append(measure_voice(L, R, f, 3))
        B0.append(measure_voice(L0, R0, f, 3))

    # Balance sign: positive = right louder. Source A passes at frame 32
    # (listener raw x -384 == source raw x -384). Source B passes between
    # frames 70 and 71 (dx +8 at 70, -12 at 71).
    def balance(lr):
        al, ar = lr
        return (ar - al) / (ar + al + 1e-12)

    bal_a = [balance(x) for x in A]
    bal_b = [balance(x) for x in B]
    bal_b0 = [balance(x) for x in B0]

    a_pre = max(bal_a[10:31])
    a_post = min(bal_a[34:60])
    if not (a_pre > 0.20 and a_post < -0.20):
        errs.append(f"source A balance did not flip across frame 32: pre={a_pre:.3f} post={a_post:.3f}")
    for f in range(BLOCKS):
        # Compare sign only where pan is not near zero.
        lx = -1024 + 20 * f
        dx = -384 - lx
        if abs(dx) >= 40:
            if dx > 0 and bal_a[f] <= 0:
                errs.append(f"A balance wrong at frame {f}: dx={dx}, balance={bal_a[f]:.3f}")
                break
            if dx < 0 and bal_a[f] >= 0:
                errs.append(f"A balance wrong at frame {f}: dx={dx}, balance={bal_a[f]:.3f}")
                break

    b_pre = max(bal_b[55:69])
    b_post = min(bal_b[74:90])
    if not (b_pre > 0.15 and b_post < -0.15):
        errs.append(f"source B balance did not flip across frame 70/71: pre={b_pre:.3f} post={b_post:.3f}")
    for f in range(BLOCKS):
        lx = -1024 + 20 * f
        dx = 384 - lx
        if abs(dx) >= 40:
            if dx > 0 and bal_b[f] <= 0:
                errs.append(f"B balance wrong at frame {f}: dx={dx}, balance={bal_b[f]:.3f}")
                break
            if dx < 0 and bal_b[f] >= 0:
                errs.append(f"B balance wrong at frame {f}: dx={dx}, balance={bal_b[f]:.3f}")
                break
    # Exact crossing window for B.
    if not (bal_b[70] > 0 and bal_b[71] < 0):
        errs.append(f"B crossing expected between 70 and 71: bal[70]={bal_b[70]:.4f} bal[71]={bal_b[71]:.4f}")

    # 3. Attenuation curve: derive effective Q8.8 gain from the dominant
    # channel's DFT amplitude and compare with the stated curve.
    TOL_FRAC = 0.03  # 3% relative tolerance on measured effective gain
    TOL_ABS = 3.0    # or 3 Q8.8 units, whichever is larger
    max_err_a = 0.0
    max_err_b = 0.0
    curve_bad = 0
    gain_a = []
    gain_b = []
    for f in range(1, BLOCKS):  # frame 0 has the 64-sample start ramp
        for which in (0, 1):
            d, att, p, lf, rf, g = expected_source(f, -384 if which == 0 else 384, 128, 128 if which == 0 else 512, which == 1)
            lin, rin = A[f] if which == 0 else B[f]
            base = BASE_A if which == 0 else BASE_B
            if lf >= rf:
                meas = lin * 65536.0 / (base * max(lf, 1))
            else:
                meas = rin * 65536.0 / (base * max(rf, 1))
            err = abs(meas - g)
            tol = max(TOL_ABS, TOL_FRAC * max(g, 1.0))
            if which == 0:
                gain_a.append((f, d, att, meas, g))
                max_err_a = max(max_err_a, err)
                if err > tol:
                    curve_bad += 1
            else:
                gain_b.append((f, d, att, meas, g))
                max_err_b = max(max_err_b, err)
                if err > tol:
                    curve_bad += 1
    if curve_bad:
        errs.append(f"attenuation curve mismatch in {curve_bad} frame/voice samples (tol max(3 Q8, 3%))")

    # Gain falls as distance grows after the closest approach for each source.
    def falls(frames, closest):
        prev_d = None
        prev_g = None
        for f, d, att, meas, g in frames:
            if d < closest:
                continue
            if prev_d is not None and d > prev_d and meas > prev_g + 2.5:
                return f
            if prev_d is None or d >= prev_d:
                prev_d = d
                prev_g = meas
        return None

    # Closest raw distance for A is 128 (dz=128 at frame 32), B is 512 (dz=512).
    if falls(gain_a, 128) is not None:
        errs.append(f"A gain rose with distance at frame {falls(gain_a, 128)}")
    if falls(gain_b, 512) is not None:
        errs.append(f"B gain rose with distance at frame {falls(gain_b, 512)}")

    # 4. Occlusion: normal B gain vs no-occlusion B gain ~= 0.25. For low
    # effective gains the integer gain truncation makes the ratio O(1/g), so
    # the tight 0.25 +/- 0.03 ratio band is asserted where the unoccluded
    # effective gain is >= 64 Q8.8; every frame must still be strictly quieter.
    occ_bad = 0
    occ_lt = 0
    occ_checked = 0
    occ_ratio_min = 999.0
    occ_ratio_max = 0.0
    for f in range(1, BLOCKS):
        _, att, _, lf, rf, g0 = expected_source(f, 384, 128, 512, False)
        bl, br = B[f]
        b0l, b0r = B0[f]
        if lf >= rf:
            m = bl
            m0 = b0l
        else:
            m = br
            m0 = b0r
        if m0 <= 1.0:
            continue
        ratio = m / m0
        if m < m0:
            occ_lt += 1
        else:
            occ_bad += 1
        if g0 >= 64:
            occ_checked += 1
            occ_ratio_min = min(occ_ratio_min, ratio)
            occ_ratio_max = max(occ_ratio_max, ratio)
            if not (0.22 <= ratio <= 0.28):
                occ_bad += 1
    if occ_bad or occ_lt != BLOCKS - 1 or occ_checked < 20:
        errs.append(f"occlusion check failed: normal<unocc {occ_lt}/{BLOCKS - 1}, checked={occ_checked}, bad={occ_bad}")

    # B balance must also match in the no-occlusion run (same pan).
    for f in range(1, BLOCKS):
        if abs(bal_b0[f] - bal_b[f]) > 0.01:
            errs.append(f"no-occlusion pan balance differs at frame {f}: {bal_b0[f]:.4f} vs {bal_b[f]:.4f}")
            break

    print(
        f"AUDIOSPATIALFACTS frames={FRAMES} bytes={44 + FRAMES * 4} sha256={sha} noocc_sha256={sha0} "
        f"A_flip_frame=32 A_bal_pre={a_pre:.3f} A_bal_post={a_post:.3f} "
        f"B_flip=70/71 B_bal_pre={b_pre:.3f} B_bal_post={b_post:.3f} "
        f"curve_tol=max(3Q8,3%) max_err_A={max_err_a:.2f} max_err_B={max_err_b:.2f} curve_bad={curve_bad} "
        f"occ_ratio=[{occ_ratio_min:.4f},{occ_ratio_max:.4f}] occ_checked={occ_checked} occ_normal_lt_unocc={occ_lt}/{BLOCKS - 1} "
        f"base_fund_A={BASE_A:.1f} base_fund_B={BASE_B:.1f}"
    )
    errs += sha_errs
    if errs:
        for e in errs[:12]:
            print(f"FAIL: {e}")
        return 1
    return 0


def bench(argv):
    if len(argv) < 3:
        print("usage: check_audio_spatial.py bench <runner.log>", file=sys.stderr)
        return 2
    txt = open(argv[2], errors="replace").read()
    m = re.search(
        r"AUDIOSPATIALBENCH frames=44100 runs=(\d+) plain_median_ns=(\d+) plain_min_ns=(\d+) plain_max_ns=(\d+) "
        r"pos_median_ns=(\d+) pos_min_ns=(\d+) pos_max_ns=(\d+) capture_bytes=(\d+)",
        txt,
    )
    if not m:
        print("FAIL: no AUDIOSPATIALBENCH line")
        return 1
    runs, pmed, pmin, pmax, omed, omin, omax, cb = map(int, m.groups())
    errs = []
    if runs < 5:
        errs.append(f"bench runs {runs} < 5")
    if cb != FRAMES * 4:
        errs.append(f"capture_bytes {cb} != {FRAMES * 4}")
    if not (pmed > 0 and omed > 0 and pmin <= pmed <= pmax and omin <= omed <= omax):
        errs.append(f"bad bench medians/spreads: plain={pmin}/{pmed}/{pmax} pos={omin}/{omed}/{omax}")
    delta = omed - pmed
    pct = 100.0 * delta / max(pmed, 1)
    print(
        f"AUDIOSPATIALTIMING runs={runs} plain_median_ns={pmed} plain_spread={pmin}..{pmax} "
        f"pos_median_ns={omed} pos_spread={omin}..{omax} delta_ns={delta} delta_pct={pct:.1f} capture_bytes={cb}"
    )
    if errs:
        for e in errs:
            print(f"FAIL: {e}")
        return 1
    return 0


def main():
    if len(sys.argv) < 2:
        print("usage: check_audio_spatial.py facts|bench ...", file=sys.stderr)
        return 2
    if sys.argv[1] == "facts":
        return facts(sys.argv)
    if sys.argv[1] == "bench":
        return bench(sys.argv)
    print(f"unknown mode {sys.argv[1]}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
