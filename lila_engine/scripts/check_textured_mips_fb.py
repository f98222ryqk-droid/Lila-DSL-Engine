#!/usr/bin/env python3
"""B2 textured-mesh gate checker (perspective, bilinear, mip chain).

Usage:
  check_textured_mips_fb.py normal <nearest|bilinear|mips> <frame.ppm> <run.log>
  check_textured_mips_fb.py perspective <nearest.ppm> <nearest.log> <sample_map.bin>
  check_textured_mips_fb.py mips <mips.ppm> <mips.log> <atlas.bin> <mip_map.bin>

The perspective reference is computed in f64 from the demo's geometry and the
engine's fixed Q24.8 projection law. The engine's frozen SIN_LUT values for
yaw=0 and pitch=-350 are hardcoded from runtime/src/luts_frozen.zig:
  sinA(0)=0, cosA(0)=255, sinA(-350)=-131, cosA(-350)=219.
The perspective UV formula is evaluated in Python float (f64):
  u = sum(l_i * u_i / w_i) / sum(l_i / w_i)
and the checker asserts that the runner's recorded sampled texel index (from
--tex-sample-map) equals that f64 reference texel index, and differs from the
screen-space linear-UV texel.
"""
import math
import re
import struct
import sys

WIDTH = 320
HEIGHT = 240
DRAWS = 2
TRIS = 4
PIXELS = WIDTH * HEIGHT
TEX_SAMPLES = 15500

PINNED = {
    "nearest": 0x4D95010B06D39825,
    "bilinear": 0xF073635D867B985D,
    "mips": 0x7AE7FA6E519C9DD5,
}

ATLAS_BASE = [0, 1_048_576, 1_310_720, 1_376_256, 1_392_640, 1_396_736, 1_397_760, 1_398_016]
ATLAS_DIM = [128, 64, 32, 16, 8, 4, 2, 1]
ATLAS_BYTES = 1_398_080

# Demo geometry (demo/phys3d_mips.lila): (x, y, z, u, v) in world units.
FLOOR = [
    (-300, -150, 0, 0, 0),
    (300, -150, 0, 2, 0),
    (300, 6000, 0, 2, 16),
    (-300, 6000, 0, 0, 16),
]
WALL = [
    (100, 200, 0, 0, 0),
    (500, 600, 0, 4, 0),
    (500, 600, 350, 4, 3),
    (100, 200, 350, 0, 3),
]
TRI_LIST = ((0, 1, 2), (0, 2, 3))

# Engine camera constants (demo draw(): cam3(0,-500,220, 0,-350), yaw 0).
CAM_X, CAM_Y, CAM_Z = 0, -500 * 256, 220 * 256
MSG = 0  # sinA(0)
MCY = 255  # cosA(0) from the frozen LUT
VSY = 0  # sinA(0)
VCY = 255  # cosA(0)
SPIT = -131  # sinA(-350)
CPIT = 219  # cosA(-350)

# Known 4x4 test tile 8 source: cell i = 0x(v)(v+1)(v+2)FF, v = i*4+1.
MIP_SRC = []
for _i in range(16):
    _v = _i * 4 + 1
    MIP_SRC.append(((_v << 24) | ((_v + 1) << 16) | ((_v + 2) << 8) | 0xFF) & 0xFFFFFFFF)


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
    if mode == "mips":
        if info["mip_max"] < 1 or info["mip_gt0"] == 0:
            raise SystemExit(
                f"FAIL: mips run reports max_level={info['mip_max']} pixels_gt0={info['mip_gt0']}"
            )
    else:
        if info["mip_max"] != 0 or info["mip_gt0"] != 0:
            raise SystemExit(
                f"FAIL: {mode} (level-0 only) reports max_level={info['mip_max']} pixels_gt0={info['mip_gt0']}"
            )
    print(
        f"OK: {mode} checksum 0x{pin:016X}, 2 draws/4 tris/{TEX_SAMPLES} samples, "
        f"mip max={info['mip_max']} gt0={info['mip_gt0']}"
    )


# ---------------- f64 perspective reference --------------------------------

def mul256(a, b):
    return (a * b) >> 8


def divf(a, b):
    if b == 0:
        return 0
    q = (abs(a) << 8) // abs(b)
    return -q if (a < 0) != (b < 0) else q


def proj_engine(v):
    lx, ly, lz = int(round(v[0] * 256)), int(round(v[1] * 256)), int(round(v[2] * 256))
    wx = mul256(lx, MCY) - mul256(ly, MSG)
    wy = mul256(lx, MSG) + mul256(ly, MCY)
    wz = lz
    dx, dy, dz = wx - CAM_X, wy - CAM_Y, wz - CAM_Z
    right = mul256(dx, VCY) - mul256(dy, VSY)
    fwd0 = mul256(dx, VSY) + mul256(dy, VCY)
    fwd = mul256(fwd0, CPIT) + mul256(dz, SPIT)
    up = mul256(dz, CPIT) - mul256(fwd0, SPIT)
    hw = (WIDTH // 2) << 8
    hh = (HEIGHT // 2) << 8
    sx = (hw + divf(mul256(right, hw), fwd)) >> 8
    sy = (hh - divf(mul256(up, hw), fwd)) >> 8
    return (sx, sy, fwd)


def edge(a, b, p):
    return (b[0] - a[0]) * (p[1] - a[1]) - (b[1] - a[1]) * (p[0] - a[0])


def interp_ref(quad, px, py):
    q = [proj_engine(v) for v in quad]
    for i0, i1, i2 in TRI_LIST:
        p0, p1, p2 = q[i0], q[i1], q[i2]
        area = edge(p0, p1, p2)
        if area == 0:
            continue
        l0 = edge(p1, p2, (px, py)) / area
        l1 = edge(p2, p0, (px, py)) / area
        l2 = edge(p0, p1, (px, py)) / area
        if l0 >= -1e-9 and l1 >= -1e-9 and l2 >= -1e-9:
            ls = [l0, l1, l2]
            ids = [i0, i1, i2]
            ws = [q[k][2] / 256.0 for k in ids]
            uvs = [(quad[k][3], quad[k][4]) for k in ids]
            den = sum(l / w for l, w in zip(ls, ws))
            u = sum(l * uv[0] / w for l, uv, w in zip(ls, uvs, ws)) / den
            v = sum(l * uv[1] / w for l, uv, w in zip(ls, uvs, ws)) / den
            ul = sum(l * uv[0] for l, uv in zip(ls, uvs))
            vl = sum(l * uv[1] for l, uv in zip(ls, uvs))
            wdepth = 1.0 / den
            return (u, v, ul, vl, wdepth)
    return None


def checker_colour(tx, ty):
    light = (((tx // 32) + (ty // 32)) & 1) == 0
    return 208 if light else 64


def texel_of(u, v):
    return (int((u - math.floor(u)) * 128), int((v - math.floor(v)) * 128))


def texel_margin(u, v):
    fu = (u * 128.0) % 1.0
    fv = (v * 128.0) % 1.0
    return min(fu, 1.0 - fu, fv, 1.0 - fv)


def check_perspective(ppm_path, log_path, map_path):
    w, h, px = load_ppm(ppm_path)
    if (w, h) != (WIDTH, HEIGHT):
        raise SystemExit("FAIL: perspective frame size")
    info = parse_log(log_path)
    if info["checksum"] != PINNED["nearest"]:
        raise SystemExit(
            f"FAIL: perspective leg is not the pinned nearest frame (0x{info['checksum']:016X})"
        )
    mdata = open(map_path, "rb").read()
    if len(mdata) != PIXELS * 4:
        raise SystemExit(f"FAIL: sample map has {len(mdata)} bytes, expected {PIXELS * 4}")
    sm = struct.unpack(f"<{PIXELS}I", mdata)

    probes = []
    mismatches = []
    for py in range(36, 119):
        for x in range(WIDTH):
            cx, cy = x + 0.5, py + 0.5
            fl = interp_ref(FLOOR, cx, cy)
            if fl is None:
                continue
            wl = interp_ref(WALL, cx, cy)
            if wl is not None and wl[4] < fl[4] - 1e-6:
                continue
            u, v, ul, vl, _ = fl
            tf = texel_of(u, v)
            tl = texel_of(ul, vl)
            if tf == tl or checker_colour(*tf) == checker_colour(*tl):
                continue
            if texel_margin(u, v) < 0.06:
                continue
            # Candidate chosen purely from the f64 geometry/UV reference and
            # the fact that linear UV gives a visibly different checker colour.
            if len(probes) >= 20:
                break
            probes.append((x, py, tf, tl, u, v, ul, vl))
        if len(probes) >= 20:
            break
    if len(probes) < 20:
        raise SystemExit(f"FAIL: only {len(probes)} perspective probe pixels found, need 20")

    for (x, py, tf, tl, u, v, ul, vl) in probes:
        got = sm[py * WIDTH + x]
        gtile = (got >> 16) & 0xFFFF
        gx = (got >> 8) & 0xFF
        gy = got & 0xFF
        col = pixel(px, w, x, py)
        want = checker_colour(*tf)
        if gtile != 0 or (gx, gy) != tf:
            mismatches.append(
                f"({x},{py}): sampled texel tile={gtile} ({gx},{gy}) != f64 reference {tf} "
                f"(linear would be {tl})"
            )
        elif col != (want, want, want):
            mismatches.append(
                f"({x},{py}): framebuffer colour {col} != checker colour {want} at f64 texel {tf}"
            )
    if mismatches:
        raise SystemExit("FAIL: perspective probes: " + "; ".join(mismatches[:5]))
    # Show one probe to make the leg legible.
    p0 = probes[0]
    print(
        f"OK: perspective 20/20 probes match f64 reference texel index "
        f"(e.g. ({p0[0]},{p0[1]}) sampled {p0[2]} = f64, linear {p0[3]} differs)"
    )


# ---------------- mip chain exactness + far level -------------------------

def box_average(prev, dprev):
    d = dprev // 2
    out = []
    for y in range(d):
        for x in range(d):
            vals = []
            for ch in range(4):
                s = sum(prev[(y * 2 + dy) * dprev + (x * 2 + dx)][ch] for dy in (0, 1) for dx in (0, 1))
                vals.append((s + 2) >> 2)
            out.append(vals)
    return out


def read_level(atlas, tile, level):
    off = ATLAS_BASE[level] + tile * ATLAS_DIM[level] * ATLAS_DIM[level] * 4
    d = ATLAS_DIM[level]
    raw = atlas[off:off + d * d * 4]
    if len(raw) != d * d * 4:
        raise SystemExit(f"FAIL: atlas truncated at level {level} tile {tile}")
    return [list(raw[i * 4:i * 4 + 4]) for i in range(d * d)]


def check_mips(ppm_path, log_path, atlas_path, mipmap_path):
    w, h, px = load_ppm(ppm_path)
    if (w, h) != (WIDTH, HEIGHT):
        raise SystemExit("FAIL: mips frame size")
    info = parse_log(log_path)
    if info["checksum"] != PINNED["mips"]:
        raise SystemExit(
            f"FAIL: mips checksum 0x{info['checksum']:016X} != pinned 0x{PINNED['mips']:016X}"
        )
    atlas = open(atlas_path, "rb").read()
    if len(atlas) != ATLAS_BYTES:
        raise SystemExit(f"FAIL: atlas dump is {len(atlas)} bytes, expected {ATLAS_BYTES}")

    src_cols = [[(c >> 24) & 0xFF, (c >> 16) & 0xFF, (c >> 8) & 0xFF, c & 0xFF] for c in MIP_SRC]
    # Level 0 must be the known 4x4 tile nearest-scaled to 128x128.
    l0 = read_level(atlas, 8, 0)
    for y in range(128):
        for x in range(128):
            want = src_cols[(y // 32) * 4 + (x // 32)]
            if l0[y * 128 + x] != want:
                raise SystemExit(f"FAIL: tile 8 level0 wrong at ({x},{y})")
    # Every level must be the exact integer 2x2 box average of the previous.
    expected_src = []
    for y in range(4):
        for x in range(4):
            expected_src.append(list(src_cols[y * 4 + x]))
    l5 = read_level(atlas, 8, 5)
    if l5 != expected_src:
        raise SystemExit("FAIL: tile 8 level 5 does not equal the known 4x4 source tile")
    l6 = read_level(atlas, 8, 6)
    if l6 != box_average(l5, 4):
        raise SystemExit("FAIL: tile 8 level 6 is not the exact 2x2 box average of the 4x4 tile")
    l7 = read_level(atlas, 8, 7)
    if l7 != box_average(l6, 2):
        raise SystemExit("FAIL: tile 8 level 7 is not the exact 2x2 box average of level 6")
    prev = l0
    for level in range(1, 8):
        exp = box_average(prev, ATLAS_DIM[level - 1])
        got = read_level(atlas, 8, level)
        if got != exp:
            raise SystemExit(f"FAIL: tile 8 level {level} is not the exact 2x2 box average")
        prev = got
    print(
        "OK: tile 8 mips exact (2x2 box average (sum+2)>>2, levels 1..7; "
        "L5=4x4 source, L6=exact avg, L7=exact avg)"
    )

    lm = open(mipmap_path, "rb").read()
    if len(lm) != PIXELS:
        raise SystemExit(f"FAIL: mip map has {len(lm)} bytes, expected {PIXELS}")
    far_x, far_y = 160, 35
    far_level = lm[far_y * WIDTH + far_x]
    near_x, near_y = 160, 122
    near_level = lm[near_y * WIDTH + near_x]
    if far_level == 0xFF or far_level == 0:
        raise SystemExit(
            f"FAIL: far pixel ({far_x},{far_y}) uses level {far_level}, expected level above 0"
        )
    if near_level != 0:
        raise SystemExit(f"FAIL: near pixel ({near_x},{near_y}) uses level {near_level}, expected 0")
    if info["mip_max"] < 1 or info["mip_gt0"] == 0:
        raise SystemExit("FAIL: TEXMIP did not report any level above 0")
    print(
        f"OK: far pixel ({far_x},{far_y}) level={far_level} > 0, near pixel "
        f"({near_x},{near_y}) level=0, TEXMIP max={info['mip_max']} gt0={info['mip_gt0']}"
    )


def main():
    a = sys.argv[1:]
    if len(a) == 4 and a[0] == "normal":
        check_normal(a[1], a[2], a[3])
    elif len(a) == 4 and a[0] == "perspective":
        check_perspective(a[1], a[2], a[3])
    elif len(a) == 5 and a[0] == "mips":
        check_mips(a[1], a[2], a[3], a[4])
    else:
        raise SystemExit(
            "usage: check_textured_mips_fb.py normal <mode> <ppm> <log> | "
            "perspective <ppm> <log> <map> | mips <ppm> <log> <atlas.bin> <mipmap.bin>"
        )


if __name__ == "__main__":
    main()
