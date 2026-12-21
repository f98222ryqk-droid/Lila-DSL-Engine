#!/usr/bin/env python3
"""Slice 14a audio gate probes: WAV header/peak/non-silence, bus-mute check,
byte-identical sha256, and the anti-vacuous mix-sabotage patch."""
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
    peak = max((abs(x) for x in samples), default=0)
    nonzero = sum(1 for x in samples if x != 0)
    sha = hashlib.sha256(b).hexdigest()
    return {"path": path, "frames": nframes, "peak": peak, "nonzero": nonzero, "sha": sha}


def main():
    if len(sys.argv) < 3:
        raise SystemExit("usage: check_audio_probe.py info|expect|mute|same|silent|patch ...")
    cmd = sys.argv[1]
    if cmd == "info":
        i = parse_wav(sys.argv[2])
        print("frames={frames} rate=48000 channels=2 bits=16 peak={peak} nonzero={nonzero} sha={sha}".format(**i))
        if i["frames"] % 256 != 0:
            raise SystemExit(f"FAIL: frames {i['frames']} not a whole number of 256-frame ticks")
        return 0
    if cmd == "expect":
        path, lo, hi = sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
        i = parse_wav(path)
        if i["frames"] == 0 or i["nonzero"] == 0:
            raise SystemExit(f"FAIL: {path}: silent output (peak={i['peak']} nonzero=0) — a silent mix must fail the gate")
        if not (lo <= i["peak"] <= hi):
            raise SystemExit(f"FAIL: {path}: peak {i['peak']} outside stated window [{lo},{hi}]")
        print(f"peak={i['peak']} nonzero={i['nonzero']} frames={i['frames']} window=[{lo},{hi}]")
        return 0
    if cmd == "silent":
        i = parse_wav(sys.argv[2])
        if i["peak"] != 0 or i["nonzero"] != 0:
            raise SystemExit(f"FAIL: {sys.argv[2]}: expected silence, got peak={i['peak']} nonzero={i['nonzero']}")
        print(f"peak={i['peak']} nonzero={i['nonzero']} (silent)")
        return 0
    if cmd == "mute":
        before, after, expected = parse_wav(sys.argv[2]), parse_wav(sys.argv[3]), int(sys.argv[4])
        if after["peak"] != expected:
            raise SystemExit(f"FAIL: muted bus peak {after['peak']} != predicted {expected} (before={before['peak']})")
        if not (before["peak"] > after["peak"]):
            raise SystemExit(f"FAIL: bus mute did not drop peak (before={before['peak']} after={after['peak']})")
        print(f"before_peak={before['peak']} after_peak={after['peak']} predicted={expected}")
        return 0
    if cmd == "same":
        a, b = parse_wav(sys.argv[2]), parse_wav(sys.argv[3])
        if a["sha"] != b["sha"]:
            raise SystemExit(f"FAIL: WAV sha256 differs: {a['sha']} vs {b['sha']}")
        print(a["sha"])
        return 0
    if cmd == "patch":
        p = sys.argv[2]
        s = open(p).read()
        old = "const mix_enable: bool = true; // AUDIO_MIX_ENABLE"
        new = "const mix_enable: bool = false; // SABOTAGE_AUDIO_MIX_ZERO_LANDED"
        if old not in s:
            raise SystemExit(f"FAIL: sabotage marker line not found in {p}")
        open(p, "w").write(s.replace(old, new, 1))
        return 0
    raise SystemExit(f"unknown command {cmd}")


if __name__ == "__main__":
    sys.exit(main() or 0)
