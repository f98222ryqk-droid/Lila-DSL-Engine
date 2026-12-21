#!/usr/bin/env python3
"""Slice 14b audio-FX gate probes: WAV peak/tail checks, error-code SRAM
check, sha256 equality and the three anti-vacuous source patches."""
import hashlib
import struct
import sys


def parse_wav(path):
    b = open(path, "rb").read()
    if len(b) < 44 or b[:4] != b"RIFF" or b[8:16] != b"WAVEfmt ":
        raise SystemExit(f"FAIL: {path}: not a RIFF/WAVE file")
    fmt = struct.unpack("<HHIIHH", b[20:36])
    tag, ch, rate, byte_rate, align, bits = fmt
    data_len = struct.unpack("<I", b[40:44])[0]
    if tag != 1 or ch != 2 or rate != 48000 or bits != 16:
        raise SystemExit(f"FAIL: {path}: header tag={tag} ch={ch} rate={rate} bits={bits} (want PCM stereo 48000 16-bit)")
    if len(b) != 44 + data_len or data_len % 4 != 0:
        raise SystemExit(f"FAIL: {path}: data size {data_len} disagrees with file size {len(b)}")
    nframes = data_len // 4
    samples = struct.unpack("<%dh" % (nframes * 2), b[44:])
    left = samples[0::2]
    right = samples[1::2]
    peak = max((abs(x) for x in samples), default=0)
    nonzero = sum(1 for x in samples if x != 0)
    return {
        "path": path, "frames": nframes, "peak": peak, "nonzero": nonzero,
        "left": left, "right": right, "sha": hashlib.sha256(b).hexdigest(),
    }


def tail_peak(i, start):
    if start < 0 or start >= i["frames"]:
        raise SystemExit(f"FAIL: tail start {start} outside 0..{i['frames']}")
    tail = i["left"][start:] + i["right"][start:]
    return max((abs(x) for x in tail), default=0)


def expect_nonzero(path):
    i = parse_wav(path)
    if i["peak"] == 0 or i["nonzero"] == 0:
        raise SystemExit(f"FAIL: {path}: silent output (peak=0 nonzero=0)")
    print(f"peak={i['peak']} nonzero={i['nonzero']} frames={i['frames']} sha={i['sha']}")
    return 0


def expect_silent(path):
    i = parse_wav(path)
    if i["peak"] != 0 or i["nonzero"] != 0:
        raise SystemExit(f"FAIL: {path}: expected silence, got peak={i['peak']} nonzero={i['nonzero']}")
    print(f"peak={i['peak']} nonzero={i['nonzero']} (silent)")
    return 0


def main():
    if len(sys.argv) < 3:
        raise SystemExit("usage: check_audio_fx_probe.py info|signal|silent|same|lp_zero|tail|delay_zero|clip_bypass|errors|patch_lp|patch_delay|patch_clip ...")
    cmd = sys.argv[1]
    if cmd == "info":
        i = parse_wav(sys.argv[2])
        print("frames={frames} rate=48000 channels=2 bits=16 peak={peak} nonzero={nonzero} sha={sha}".format(**i))
        if i["frames"] % 256 != 0:
            raise SystemExit(f"FAIL: frames {i['frames']} not a whole number of 256-frame ticks")
        return 0
    if cmd == "signal":
        return expect_nonzero(sys.argv[2])
    if cmd == "silent":
        return expect_silent(sys.argv[2])
    if cmd == "same":
        a, b = parse_wav(sys.argv[2]), parse_wav(sys.argv[3])
        if a["sha"] != b["sha"]:
            raise SystemExit(f"FAIL: WAV sha256 differs: {a['sha']} vs {b['sha']}")
        print(a["sha"])
        return 0
    if cmd == "sha":
        i = parse_wav(sys.argv[2])
        want = sys.argv[3]
        if i["sha"] != want:
            raise SystemExit(f"FAIL: {sys.argv[2]}: sha256 {i['sha']} != expected {want}")
        print(i["sha"])
        return 0
    if cmd == "softclip_peak":
        i = parse_wav(sys.argv[2])
        if i["peak"] != 28671:
            raise SystemExit(f"FAIL: {sys.argv[2]}: soft-clipped peak {i['peak']} != expected 28671")
        print(f"peak={i['peak']} (soft-clip law)")
        return 0
    if cmd == "lp_zero":
        base, sab = parse_wav(sys.argv[2]), parse_wav(sys.argv[3])
        if base["peak"] <= 0 or base["nonzero"] == 0:
            raise SystemExit(f"FAIL: low-pass baseline is silent (peak={base['peak']})")
        if sab["peak"] != 0 or sab["nonzero"] != 0:
            raise SystemExit(f"FAIL: low-pass coeff zero did not silence the filtered bus (old_peak={base['peak']} new_peak={sab['peak']})")
        if base["sha"] == sab["sha"]:
            raise SystemExit("FAIL: low-pass sabotage WAV is identical to baseline")
        print(f"old_peak={base['peak']} new_peak={sab['peak']} (filtered bus silent)")
        return 0
    if cmd == "tail":
        i = parse_wav(sys.argv[2])
        start = int(sys.argv[3])
        p = tail_peak(i, start)
        if p == 0:
            raise SystemExit(f"FAIL: {sys.argv[2]}: tail from frame {start} is silent")
        print(f"tail_start={start} tail_peak={p}")
        return 0
    if cmd == "delay_zero":
        base, sab = parse_wav(sys.argv[2]), parse_wav(sys.argv[3])
        start = int(sys.argv[4])
        bp, sp = tail_peak(base, start), tail_peak(sab, start)
        if bp == 0:
            raise SystemExit(f"FAIL: delay baseline echo tail from frame {start} is silent")
        if sp != 0:
            raise SystemExit(f"FAIL: delay feedback zero still has an echo tail (old_tail_peak={bp} new_tail_peak={sp})")
        if base["sha"] == sab["sha"]:
            raise SystemExit("FAIL: delay sabotage WAV is identical to baseline")
        print(f"old_tail_peak={bp} new_tail_peak={sp} (echo tail gone)")
        return 0
    if cmd == "clip_bypass":
        base, sab = parse_wav(sys.argv[2]), parse_wav(sys.argv[3])
        if base["peak"] != 28671:
            raise SystemExit(f"FAIL: soft-clipped hot bus peak {base['peak']} != expected 28671 (40<<8 maps to 28671)")
        if sab["peak"] != 32768:
            raise SystemExit(f"FAIL: bypassed hot bus peak {sab['peak']} != hard Q1.15 clamp magnitude 32768")
        if base["sha"] == sab["sha"]:
            raise SystemExit("FAIL: soft-clip bypass WAV is identical to soft-clipped baseline")
        print(f"old_peak={base['peak']} new_peak={sab['peak']} (hot bus clipped differently)")
        return 0
    if cmd == "errors":
        b = open(sys.argv[2], "rb").read()
        if len(b) < 64:
            raise SystemExit(f"FAIL: SRAM dump too short ({len(b)} B)")
        got = list(struct.unpack("<16i", b[:64]))
        want = [-1, -2, -3, -3, -4, -3, -3, -3, 0, 0, 0, 0, -5, -1, 0, 0]
        if got != want:
            raise SystemExit(f"FAIL: FX error codes {got} != expected {want}")
        print(f"codes={got}")
        return 0
    if cmd in ("patch_lp", "patch_delay", "patch_clip"):
        p = sys.argv[2]
        s = open(p).read()
        if cmd == "patch_lp":
            old = "const lp_coeff: i64 = @as(i64, sl.p0); // AUDIO_FX_LP_COEFF"
            new = "const lp_coeff: i64 = @as(i64, sl.p0) * 0; // SABOTAGE_AUDIO_FX_LP_ZERO_LANDED"
        elif cmd == "patch_delay":
            old = "const dl_fb: i64 = @as(i64, sl.p1); // AUDIO_FX_DELAY_FB"
            new = "const dl_fb: i64 = @as(i64, sl.p1) * 0; // SABOTAGE_AUDIO_FX_DELAY_FB_ZERO_LANDED"
        else:
            old = "const soft_enable: bool = true; // AUDIO_FX_SOFTCLIP_ENABLE"
            new = "const soft_enable: bool = false; // SABOTAGE_AUDIO_FX_SOFTCLIP_BYPASS_LANDED"
        if old not in s:
            raise SystemExit(f"FAIL: sabotage marker line not found in {p}")
        open(p, "w").write(s.replace(old, new, 1))
        return 0
    raise SystemExit(f"unknown command {cmd}")


if __name__ == "__main__":
    sys.exit(main() or 0)
