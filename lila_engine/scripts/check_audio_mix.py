#!/usr/bin/env python3
"""Slice D1 audio-mixer gate checker.

Usage: check_audio_mix.py facts <out/mix.wav> [log]

Verifies the WAV is a real 44.1 kHz/16-bit/stereo one-second mix and asserts
measured facts (all thresholds are printed with the measurement):
  * header + frame count + pinned SHA-256
  * non-silent: whole-file RMS >= RMS_FLOOR (2000)
  * hard-panned bursts: L-R residual RMS >= PAN_FLOOR (2000) in the left
    burst window (frames 2..7) and R-L residual >= PAN_FLOOR in the right
    burst window (frames 12..17); loop-only gaps have L == R exactly
  * looping voice: RMS at the loop wrap (WAV frame 7350) >= LOOP_FLOOR (2000)
    and the loop-only gap (frames 8..11) repeats exactly every 210 frames
    across that wrap (0 mismatches)
  * start ramp: sample 0 is zero on both channels, the first step is small
    (<= 512) while the steady loop RMS >= RAMP_STEADY_FLOOR (2000)
"""
import hashlib
import math
import struct
import sys

PINNED_SHA = "1989406712026fd48492fa855f19df647e0f13fe7c32709acc17aace08bea3d0"
FRAMES = 44100
RMS_FLOOR = 2000.0
PAN_FLOOR = 2000.0
LOOP_FLOOR = 2000.0
RAMP_STEADY_FLOOR = 2000.0
RAMP_FIRST_MAX = 1
RAMP_STEP_MAX = 512
SAFE_FLOOR = 32


def rms(xs):
    return math.sqrt(sum(x * x for x in xs) / max(len(xs), 1))


def bench_mode(argv):
    if len(argv) < 4:
        print("usage: check_audio_mix.py bench <audiobench.log> <timing1.log> ...", file=sys.stderr)
        return 2
    import re
    txt = open(argv[2], errors="replace").read()
    m = re.search(
        r"AUDIOBENCH frames=44100 runs=5 median_ns=(\d+) min_ns=(\d+) max_ns=(\d+) "
        r"sample_bytes=(\d+) voice_bytes=(\d+) state_bytes=(\d+) capture_bytes=(\d+)",
        txt,
    )
    if not m:
        print("FAIL: no AUDIOBENCH line")
        return 1
    med, lo, hi, sb, vb, stb, cb = map(int, m.groups())
    times = []
    for p in argv[3:]:
        t = open(p, errors="replace").read()
        mm = re.search(r"turbo total frames=60 ms=([0-9.]+)", t)
        if not mm:
            print(f"FAIL: {p}: no 'turbo total frames=60' timings line")
            return 1
        times.append(float(mm.group(1)))
    if len(times) < 5:
        print(f"FAIL: need at least 5 timing runs, got {len(times)}")
        return 1
    st = sorted(times)
    dmed = st[len(st) // 2]
    errs = []
    if med <= 0 or hi < lo:
        errs.append(f"bad pure-mix timing median={med} min={lo} max={hi}")
    if dmed <= 0:
        errs.append(f"bad 60-frame timing {dmed}")
    if sb < 65536 or vb <= 0 or stb <= 0 or cb != 44100 * 4:
        errs.append(f"bad sizes sample={sb} voice={vb} state={stb} capture={cb}")
    print(
        f"AUDIOTIMING pure_mix_median_ns={med} pure_mix_spread_ns={lo}..{hi} "
        f"demo60_runs={len(times)} demo60_median_ms={dmed:.3f} demo60_spread_ms={st[0]:.3f}..{st[-1]:.3f} "
        f"sample_bytes={sb} mixer_voice_bytes={vb} mixer_state_bytes={stb} capture_bytes={cb}"
    )
    for e in errs:
        print(f"FAIL: {e}")
    return 1 if errs else 0


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "bench":
        return bench_mode(sys.argv)
    if mode != "facts" or len(sys.argv) < 3:
        print("usage: check_audio_mix.py facts <out/mix.wav> [log]", file=sys.stderr)
        return 2
    path = sys.argv[2]
    data = open(path, "rb").read()
    errs = []
    facts = {}
    if len(data) < 44 or data[0:4] != b"RIFF" or data[8:16] != b"WAVEfmt ":
        print("FAIL: not a RIFF/WAVE file")
        return 1
    riff_size = struct.unpack_from("<I", data, 4)[0]
    fmt_size, fmt, ch, rate, byterate, align, bits = struct.unpack_from("<IHHIIHH", data, 16)
    data_len = struct.unpack_from("<I", data, 40)[0]
    if data[36:40] != b"data":
        errs.append("missing data chunk")
    if (fmt_size, fmt, ch, rate, byterate, align, bits) != (16, 1, 2, 44100, 44100 * 4, 4, 16):
        errs.append(f"bad fmt: {fmt_size, fmt, ch, rate, byterate, align, bits}")
    if riff_size != len(data) - 8 or data_len != len(data) - 44:
        errs.append(f"bad sizes: riff={riff_size} data={data_len} file={len(data)}")
    nf = (len(data) - 44) // 4
    if nf != FRAMES:
        errs.append(f"frame count {nf} != {FRAMES}")
    sha = hashlib.sha256(data).hexdigest()
    facts["sha256"] = sha
    facts["frames"] = nf
    left = []
    right = []
    for i in range(nf):
        a, b = struct.unpack_from("<hh", data, 44 + i * 4)
        left.append(a)
        right.append(b)

    if nf >= FRAMES:
        rl = rms(left)
        rr = rms(right)
        facts["rms_l"] = rl
        facts["rms_r"] = rr
        if not (rl >= RMS_FLOOR and rr >= RMS_FLOOR):
            errs.append(f"non-silent check failed: rms_l={rl:.2f} rms_r={rr:.2f} < {RMS_FLOOR}")

        # Burst windows: left starts at frame 2 (WAV 1470), right at frame 12
        # (WAV 8820); each is 4096 output frames. The centered loop is equal
        # on both channels, so the channel residual isolates each panned voice.
        lres = rms([left[i] - right[i] for i in range(1470, 1470 + 4096)])
        rres = rms([right[i] - left[i] for i in range(8820, 8820 + 4096)])
        facts["left_pan_residual_rms"] = lres
        facts["right_pan_residual_rms"] = rres
        if lres < PAN_FLOOR:
            errs.append(f"left hard-pan burst residual {lres:.2f} < {PAN_FLOOR}")
        if rres < PAN_FLOOR:
            errs.append(f"right hard-pan burst residual {rres:.2f} < {PAN_FLOOR}")
        # loop-only gap frames 8..11 (WAV 5880..8085) must be centered equal
        gap_bad = sum(1 for i in range(5880, 8085) if left[i] != right[i])
        facts["loop_gap_channel_bad"] = gap_bad
        if gap_bad != 0:
            errs.append(f"centered loop gap channels differ at {gap_bad} frames")

        # Loop wrap at WAV 7350 (frame 10): window around it must stay audible.
        wrap_rms = rms(left[7350 - 128:7350 + 128])
        facts["loop_wrap_rms"] = wrap_rms
        if wrap_rms < LOOP_FLOOR:
            errs.append(f"looped voice fell toward silence at loop point: {wrap_rms:.2f} < {LOOP_FLOOR}")
        # Exact 210-frame periodicity across the wrap in the clean gap.
        period_bad = 0
        for i in range(6090, 8085):
            if left[i] != left[i - 210] or right[i] != right[i - 210]:
                period_bad += 1
        facts["loop_period_bad"] = period_bad
        if period_bad != 0:
            errs.append(f"loop wrap is not exactly periodic across WAV frame 7350: {period_bad} mismatches")

        # Ramp: sample 0 is silent, first step is bounded, steady loop is loud.
        first_l, first_r = left[0], right[0]
        step_l = abs(left[1] - left[0])
        step_r = abs(right[1] - right[0])
        steady = rms(left[5880:8085])
        facts["ramp_first_l"] = first_l
        facts["ramp_first_r"] = first_r
        facts["ramp_step_l"] = step_l
        facts["ramp_step_r"] = step_r
        facts["ramp_steady_rms"] = steady
        if abs(first_l) > RAMP_FIRST_MAX or abs(first_r) > RAMP_FIRST_MAX:
            errs.append(f"ramp first-sample step: first frame {first_l},{first_r} not silent")
        if step_l > RAMP_STEP_MAX or step_r > RAMP_STEP_MAX:
            errs.append(f"ramp first step too large: {step_l},{step_r} > {RAMP_STEP_MAX}")
        if steady < RAMP_STEADY_FLOOR:
            errs.append(f"steady loop too quiet to prove ramp: {steady:.2f} < {RAMP_STEADY_FLOOR}")

    if sha != PINNED_SHA:
        errs.append(f"WAV SHA-256 {sha} != pinned {PINNED_SHA}")

    print(
        "AUDIOFACTS frames={frames} sha256={sha256} rms_l={rms_l:.2f} rms_r={rms_r:.2f} "
        "left_pan_rms={left_pan_residual_rms:.2f} right_pan_rms={right_pan_residual_rms:.2f} "
        "loop_wrap_rms={loop_wrap_rms:.2f} loop_period_bad={loop_period_bad} "
        "ramp_first={ramp_first_l},{ramp_first_r} ramp_step={ramp_step_l},{ramp_step_r} "
        "ramp_steady_rms={ramp_steady_rms:.2f}".format(**facts)
    )
    if errs:
        for e in errs:
            print(f"FAIL: {e}")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
