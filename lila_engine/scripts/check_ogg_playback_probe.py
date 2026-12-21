#!/usr/bin/env python3
"""Slice 14c-3 Ogg playback gate probes: WAV header/peak/sha checks, SRAM
return-code checks, and the three anti-vacuous source patches."""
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
    return {
        "path": path, "frames": nframes, "peak": peak, "nonzero": nonzero,
        "sha": hashlib.sha256(b).hexdigest(),
    }


def main():
    if len(sys.argv) < 3:
        raise SystemExit("usage: check_ogg_playback_probe.py info|signal|same|sha|sram_i32|patch_bus|patch_fx|patch_sink ...")
    cmd = sys.argv[1]
    if cmd == "info":
        i = parse_wav(sys.argv[2])
        print("frames={frames} rate=48000 channels=2 bits=16 peak={peak} nonzero={nonzero} sha={sha}".format(**i))
        if i["frames"] % 256 != 0:
            raise SystemExit(f"FAIL: frames {i['frames']} not a whole number of 256-frame ticks")
        return 0
    if cmd == "signal":
        i = parse_wav(sys.argv[2])
        if i["peak"] == 0 or i["nonzero"] == 0:
            raise SystemExit(f"FAIL: {sys.argv[2]}: silent output (peak=0 nonzero=0)")
        print(f"peak={i['peak']} nonzero={i['nonzero']} frames={i['frames']} sha={i['sha']}")
        return 0
    if cmd == "same":
        a, b = parse_wav(sys.argv[2]), parse_wav(sys.argv[3])
        if a["sha"] != b["sha"] or a["frames"] != b["frames"]:
            raise SystemExit(f"FAIL: WAV sha256 differs: {a['sha']} ({a['frames']}f) vs {b['sha']} ({b['frames']}f)")
        print(a["sha"])
        return 0
    if cmd == "sha":
        i = parse_wav(sys.argv[2])
        if i["sha"] != sys.argv[3]:
            raise SystemExit(f"FAIL: {sys.argv[2]}: sha256 {i['sha']} != expected {sys.argv[3]}")
        print(i["sha"])
        return 0
    if cmd == "sram_i32":
        b = open(sys.argv[2], "rb").read()
        idx = int(sys.argv[3])
        want = int(sys.argv[4])
        if len(b) < (idx + 1) * 4:
            raise SystemExit(f"FAIL: SRAM dump too short ({len(b)} B) for slot {idx}")
        got = struct.unpack_from("<i", b, idx * 4)[0]
        if got != want:
            raise SystemExit(f"FAIL: SRAM slot {idx} = {got}, want {want}")
        print(f"slot{idx}={got}")
        return 0
    if cmd in ("patch_bus", "patch_fx", "patch_sink"):
        p = sys.argv[2]
        s = open(p).read()
        if cmd == "patch_bus":
            old = "const bg1: i64 = h.bus_gain[1];"
            new = "const bg1: i64 = 256; // SABOTAGE_BUS_GAIN_LANDED"
        elif cmd == "patch_fx":
            old = "if (sl.kind == 1) {"
            new = "if (sl.kind == 99) { // SABOTAGE_FX_STAGE_LANDED"
        else:
            old = "std.mem.writeInt(i16, ab[ak * 4 ..][0..2], al[ak], .little);"
            new = "std.mem.writeInt(i16, ab[ak * 4 ..][0..2], @byteSwap(al[ak]), .little); // SABOTAGE_SINK_SWAP_LANDED"
        if old not in s:
            raise SystemExit(f"FAIL: sabotage marker line not found in {p}")
        open(p, "w").write(s.replace(old, new, 1))
        return 0
    raise SystemExit(f"unknown command {cmd}")


if __name__ == "__main__":
    sys.exit(main() or 0)
