#!/usr/bin/env python3
"""B1 textured-mesh gate checker.

Usage:
  check_textured_fb.py normal <frame.ppm> <run.log>
  check_textured_fb.py flat   <textured.ppm> <flat.ppm> <flat.log>
"""
import re
import sys

PINNED_CHECKSUM = 0xF4223339A90502C7
WIDTH = 320
HEIGHT = 240
DRAWS = 15
TRIS = 40
PIXELS = WIDTH * HEIGHT
TEX_SAMPLES = 32015
GREEN = (0, 255, 136)
GREEN_COUNT = 409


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


def pixel(px, w, x, y):
    o = (y * w + x) * 3
    return (px[o], px[o + 1], px[o + 2])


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
    return {
        "checksum": int(m.group(1), 16),
        "w": int(m.group(2)),
        "h": int(m.group(3)),
        "draws": int(m.group(4)),
        "tris": int(m.group(5)),
        "pixels": int(m.group(6)),
        "tex_samples": int(m.group(7)),
    }


def check_normal(ppm_path, log_path):
    w, h, px = load_ppm(ppm_path)
    if (w, h) != (WIDTH, HEIGHT):
        raise SystemExit(f"FAIL: frame is {w}x{h}, expected {WIDTH}x{HEIGHT}")
    info = parse_log(log_path)
    if info["checksum"] != PINNED_CHECKSUM:
        raise SystemExit(
            f"FAIL: checksum 0x{info['checksum']:016X} != pinned 0x{PINNED_CHECKSUM:016X}"
        )
    if fnv_rgba(px) != PINNED_CHECKSUM:
        raise SystemExit("FAIL: framebuffer FNV-1a does not match the pinned checksum")
    if (info["w"], info["h"], info["pixels"]) != (WIDTH, HEIGHT, PIXELS):
        raise SystemExit("FAIL: TEXFRAME geometry does not match 320x240")
    if info["draws"] != DRAWS or info["tris"] != TRIS:
        raise SystemExit(f"FAIL: draws/tris {info['draws']}/{info['tris']} != {DRAWS}/{TRIS}")
    if info["tex_samples"] != TEX_SAMPLES:
        raise SystemExit(
            f"FAIL: tex_samples {info['tex_samples']} != pinned {TEX_SAMPLES}"
        )

    probes = {
        # default 4x4 two-grey checker on the ground quad (tile 0)
        (0, 0): (16, 16, 24),          # background
        (160, 110): (208, 208, 208),   # checker light
        (160, 130): (64, 64, 64),      # checker dark
        (20, 150): (64, 64, 64),       # checker dark (left)
        (140, 150): (208, 208, 208),   # checker light (left)
        # box face tiles 1, 3, 4, 5 (red, blue, yellow, magenta) from tex_set
        (112, 58): (255, 48, 48),
        (92, 58): (144, 16, 16),
        (96, 56): (48, 48, 255),
        (136, 54): (255, 255, 48),
        (119, 54): (255, 48, 255),
        # A5 car chassis tile 7 (steel checker)
        (143, 165): (204, 221, 255),
        (150, 140): (72, 96, 120),
        # plain untextured mesh inside the scene
        (187, 117): GREEN,
    }
    for (x, y), want in probes.items():
        got = pixel(px, w, x, y)
        if got != want:
            raise SystemExit(f"FAIL: pixel ({x},{y}) is {got}, expected {want}")

    green = [(x, y) for y in range(h) for x in range(w) if pixel(px, w, x, y) == GREEN]
    if len(green) != GREEN_COUNT:
        raise SystemExit(f"FAIL: plain mesh has {len(green)} pixels, expected {GREEN_COUNT}")
    print(
        f"OK: pinned checksum 0x{PINNED_CHECKSUM:016X}, default checker/box/car probes, "
        f"plain mesh {len(green)} px"
    )


def check_flat(tex_ppm, flat_ppm, flat_log):
    tw, th, tpx = load_ppm(tex_ppm)
    fw, fh, fpx = load_ppm(flat_ppm)
    if (tw, th) != (fw, fh):
        raise SystemExit("FAIL: textured and flat frames differ in size")
    info = parse_log(flat_log)
    if info["checksum"] == PINNED_CHECKSUM:
        raise SystemExit("FAIL: --tex-flat produced the textured checksum")
    if info["tex_samples"] != 0:
        raise SystemExit(f"FAIL: --tex-flat still sampled {info['tex_samples']} texels")
    if fnv_rgba(fpx) != info["checksum"]:
        raise SystemExit("FAIL: flat framebuffer hash does not match its TEXFRAME line")
    # The plain untextured mesh must occupy exactly the same pixels in both.
    tgreen = [(x, y) for y in range(th) for x in range(tw) if pixel(tpx, tw, x, y) == GREEN]
    fgreen = [(x, y) for y in range(fh) for x in range(fw) if pixel(fpx, fw, x, y) == GREEN]
    if len(tgreen) != GREEN_COUNT or tgreen != fgreen:
        raise SystemExit(
            f"FAIL: plain untextured mesh pixels differ (textured {len(tgreen)}, flat {len(fgreen)})"
        )
    for x, y in tgreen:
        if pixel(fpx, fw, x, y) != pixel(tpx, tw, x, y):
            raise SystemExit(f"FAIL: plain mesh pixel ({x},{y}) is not identical to flat render")
    # Textured draws must actually have been flattened: ground/box/car probes become white.
    for x, y in [(160, 110), (112, 58), (143, 165)]:
        if pixel(tpx, tw, x, y) == pixel(fpx, fw, x, y):
            raise SystemExit(f"FAIL: flat render did not change textured probe ({x},{y})")
        if pixel(fpx, fw, x, y) != (255, 255, 255):
            raise SystemExit(f"FAIL: flat probe ({x},{y}) is not flat material white")
    print(
        f"OK: flat render checksum 0x{info['checksum']:016X} differs; plain mesh "
        f"{len(tgreen)} px identical to untextured render"
    )


def main():
    if len(sys.argv) >= 4 and sys.argv[1] == "normal":
        check_normal(sys.argv[2], sys.argv[3])
    elif len(sys.argv) >= 5 and sys.argv[1] == "flat":
        check_flat(sys.argv[2], sys.argv[3], sys.argv[4])
    else:
        raise SystemExit(
            "usage: check_textured_fb.py normal <ppm> <log> | flat <tex.ppm> <flat.ppm> <log>"
        )


if __name__ == "__main__":
    main()
