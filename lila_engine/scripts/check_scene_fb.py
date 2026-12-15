#!/usr/bin/env python3
"""B3 textured-scene gate checker.

Usage:
  check_scene_fb.py normal <nearest|bilinear|mode3> <frame.ppm> <run.log>
  check_scene_fb.py perf <flat_ns> <mode3_ns> <mode2_ns>

`normal` pins the three demo/phys3d_scene.lila framebuffers (nearest at
frame 15, bilinear at frame 30, mode 3 at frame 60), verifies the log's
TEXFRAME checksum against the PPM's FNV-1a and checks geometry/sample stats.
`perf` enforces the B3 perf leg without loosening: mode 3 must be under
1.5 ms over flat and at least 2x faster than mode 2 on the same scene.
"""
import re
import sys

WIDTH = 320
HEIGHT = 240
DRAWS = 9
TRIS = 120
PIXELS = WIDTH * HEIGHT
TEX_SAMPLES = 32628

PINNED = {
    "nearest": 0xD301317AA0053E97,
    "bilinear": 0x024D2F5B35827F8A,
    "mode3": 0x4EA5221FC61275D5,
}

PERF_LIMIT_NS = 1_500_000
PERF_FACTOR = 2


def load_ppm(path):
    data = open(path, "rb").read()
    parts = data.split(b"\n", 3)
    if len(parts) != 4 or parts[0] != b"P6":
        raise SystemExit(f"FAIL: {path}: not a binary PPM")
    try:
        w, h = map(int, parts[1].split())
        maxv = int(parts[2])
    except Exception:
        raise SystemExit(f"FAIL: {path}: bad PPM header")
    px = parts[3]
    if maxv != 255 or len(px) != w * h * 3:
        raise SystemExit(f"FAIL: {path}: bad PPM dimensions/payload")
    return w, h, px


def fnv_rgba(px):
    h = 0xCBF29CE484222325
    for i in range(0, len(px), 3):
        for b in (px[i], px[i + 1], px[i + 2], 255):
            h ^= b
            h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def parse_log(path):
    txt = open(path, "r", errors="replace").read()
    m = re.search(
        r"TEXFRAME checksum=0x([0-9A-Fa-f]+) w=(\d+) h=(\d+) draws=(\d+) tris=(\d+) pixels=(\d+) tex_samples=(\d+)",
        txt,
    )
    if not m:
        raise SystemExit(f"FAIL: {path}: no TEXFRAME line")
    mm = re.search(r"TEXMIP max_level=(\d+) pixels_gt0=(\d+)", txt)
    if not mm:
        raise SystemExit(f"FAIL: {path}: no TEXMIP line")
    return {
        "checksum": int(m.group(1), 16),
        "w": int(m.group(2)),
        "h": int(m.group(3)),
        "draws": int(m.group(4)),
        "tris": int(m.group(5)),
        "pixels": int(m.group(6)),
        "tex_samples": int(m.group(7)),
        "mip_max": int(mm.group(1)),
        "mip_gt0": int(mm.group(2)),
    }


def check_normal(mode, ppm_path, log_path):
    if mode not in PINNED:
        raise SystemExit(f"FAIL: unknown mode {mode}")
    w, h, px = load_ppm(ppm_path)
    if (w, h) != (WIDTH, HEIGHT):
        raise SystemExit(f"FAIL: frame is {w}x{h}, expected {WIDTH}x{HEIGHT}")
    info = parse_log(log_path)
    pin = PINNED[mode]
    if info["checksum"] != pin:
        raise SystemExit(
            f"FAIL: {mode} checksum 0x{info['checksum']:016X} != pinned 0x{pin:016X}"
        )
    if fnv_rgba(px) != pin:
        raise SystemExit(f"FAIL: {mode} framebuffer FNV-1a does not match its TEXFRAME line")
    if (info["w"], info["h"], info["pixels"]) != (WIDTH, HEIGHT, PIXELS):
        raise SystemExit("FAIL: TEXFRAME geometry does not match 320x240")
    if info["draws"] != DRAWS or info["tris"] != TRIS:
        raise SystemExit(f"FAIL: draws/tris {info['draws']}/{info['tris']} != {DRAWS}/{TRIS}")
    if info["tex_samples"] != TEX_SAMPLES:
        raise SystemExit(f"FAIL: tex_samples {info['tex_samples']} != pinned {TEX_SAMPLES}")
    if mode == "mode3":
        if info["mip_max"] < 1 or info["mip_gt0"] == 0:
            raise SystemExit(
                f"FAIL: mode3 run reports max_level={info['mip_max']} pixels_gt0={info['mip_gt0']}"
            )
    else:
        if info["mip_max"] != 0 or info["mip_gt0"] != 0:
            raise SystemExit(
                f"FAIL: {mode} (level-0 only) reports max_level={info['mip_max']} pixels_gt0={info['mip_gt0']}"
            )
    print(
        f"OK: {mode} checksum 0x{pin:016X}, 9 draws/120 tris/{TEX_SAMPLES} samples, "
        f"mip max={info['mip_max']} gt0={info['mip_gt0']}"
    )


def check_perf(flat_ns, mode3_ns, mode2_ns):
    delta = mode3_ns - flat_ns
    if delta >= PERF_LIMIT_NS:
        raise SystemExit(
            f"FAIL: mode3 median {mode3_ns} ns is {delta} ns over flat {flat_ns} ns "
            f"(limit < {PERF_LIMIT_NS} ns)"
        )
    if mode3_ns * PERF_FACTOR > mode2_ns:
        raise SystemExit(
            f"FAIL: mode3 median {mode3_ns} ns is not {PERF_FACTOR}x faster than "
            f"mode2 median {mode2_ns} ns (need mode2 >= {mode3_ns * PERF_FACTOR} ns)"
        )
    ratio = mode2_ns / mode3_ns if mode3_ns else 0.0
    print(
        f"OK: perf mode3-flat={delta} ns (< {PERF_LIMIT_NS}), "
        f"mode2/mode3={ratio:.2f}x (>= {PERF_FACTOR}x; "
        f"mode3={mode3_ns}, mode2={mode2_ns}, flat={flat_ns})"
    )


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    cmd = sys.argv[1]
    if cmd == "normal" and len(sys.argv) == 5:
        check_normal(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == "perf" and len(sys.argv) == 5:
        check_perf(int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]))
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
