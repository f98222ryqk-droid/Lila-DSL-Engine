#!/usr/bin/env python3
"""Slice E2 all-caster gate checker.

Pins demo/phys3d_casters.lila (320x240) at frame 30 and measures the facts:

  pin <frame.ppm> <run.log>
      P6 PPM shape, RGB-payload FNV-1a pin, abi state-hash pin.
  facts <full.ppm> <nohud.ppm> <nolabel.ppm>
      Wall shadow span > the old 4-unit limit (53.3 px at wall depth 12);
      mesh shadow span within 20% of the mesh's 8-unit width (106.7 px);
      world-label shadow pixel count > 0; screen-space HUD changed pixels
      are all inside the HUD glyph box (zero shadow pixels elsewhere).
  bench <run.log>
      Parses CASTERSBENCH (>=5 runs, medians + min/max spread, changed px).
  wasm <native.ppm> <wasm.txt> <native.log>
      Compares the wasm present-tail frame FNV/state against the native PPM
      and state-hash-abi line.
"""
import re
import sys

WIDTH, HEIGHT = 320, 240
WALL_ROW_MIN, WALL_ROW_MAX = 170, 210
MESH_ROW_MIN, MESH_ROW_MAX = 170, 210
WALL_OLD_LIMIT_PX = 4.0 * 160.0 / 12.0      # 53.333 px at depth 12
MESH_EXPECTED_PX = 8.0 * 160.0 / 12.0       # 106.667 px at depth 12
MESH_TOL = 0.20

PINNED_FNV = 0x2DB1E38320ACDDA6
# ABI v3 (F4/F5c) widened stack cells to u64, so the state hash moved from
# the old 0x75F53783A37913A3 pin. The new value is identical on the VM, the
# C AOT, the LLVM AOT and the Wasm present-tail run.
PINNED_STATE = 0x4030EAC043C6F570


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
    if maxv != 255 or len(px) != w * h * 3 or (w, h) != (WIDTH, HEIGHT):
        raise SystemExit(f"FAIL: {path}: bad PPM dimensions/payload")
    return px


def fnv_rgb(px):
    h = 0xCBF29CE484222325
    for b in px:
        h ^= b
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def lum(px, x, y):
    o = (y * WIDTH + x) * 3
    return (px[o] + px[o + 1] + px[o + 2]) / 3.0


def parse_log(path):
    txt = open(path, "r", errors="replace").read()
    m = re.search(r"state hash \(abi\): 0x([0-9A-Fa-f]+)", txt)
    return int(m.group(1), 16) if m else None, txt


def check_pin(ppm_path, log_path):
    px = load_ppm(ppm_path)
    got = fnv_rgb(px)
    if got != PINNED_FNV:
        raise SystemExit(f"FAIL: frame pin FNV 0x{got:016X} != 0x{PINNED_FNV:016X}")
    st, _ = parse_log(log_path)
    if st is None or st != PINNED_STATE:
        raise SystemExit(f"FAIL: state pin 0x{st if st is not None else 0:016X} != 0x{PINNED_STATE:016X}")
    print(f"PASS pin frame 30 FNV=0x{got:016X} state=0x{st:016X}")


def dark_span(px, x0, x1, y0, y1):
    best = 0
    best_row = -1
    for y in range(y0, y1):
        xs = [x for x in range(x0, x1) if lum(px, x, y) < 90.0]
        if xs:
            span = max(xs) - min(xs) + 1
            if span > best:
                best = span
                best_row = y
    return best, best_row


def check_facts(full_path, nohud_path, nolabel_path):
    full = load_ppm(full_path)
    nohud = load_ppm(nohud_path)
    nolabel = load_ppm(nolabel_path)

    wall_span, wall_row = dark_span(full, 80, 170, WALL_ROW_MIN, WALL_ROW_MAX)
    if wall_span <= WALL_OLD_LIMIT_PX:
        raise SystemExit(
            f"FAIL: wall shadow span {wall_span} px <= old 4-unit limit {WALL_OLD_LIMIT_PX:.1f} px"
        )

    mesh_span, mesh_row = dark_span(full, 115, 230, 175, 190)
    lo = MESH_EXPECTED_PX * (1.0 - MESH_TOL)
    hi = MESH_EXPECTED_PX * (1.0 + MESH_TOL)
    if not (lo <= mesh_span <= hi):
        raise SystemExit(
            f"FAIL: mesh shadow span {mesh_span} px outside {lo:.1f}..{hi:.1f} px (expected 8 units = {MESH_EXPECTED_PX:.1f} px)"
        )

    text_px = 0
    for y in range(150, 200):
        for x in range(200, 260):
            if lum(full, x, y) + 20.0 < lum(nolabel, x, y):
                text_px += 1
    if text_px <= 0:
        raise SystemExit("FAIL: world-label shadow pixel count is 0")

    hud_changed = 0
    hud_outside = 0
    for y in range(HEIGHT):
        for x in range(WIDTH):
            o = (y * WIDTH + x) * 3
            if abs(full[o] - nohud[o]) + abs(full[o + 1] - nohud[o + 1]) + abs(full[o + 2] - nohud[o + 2]) > 30:
                hud_changed += 1
                if not (0 <= x < 40 and 0 <= y < 30):
                    hud_outside += 1
    if hud_changed == 0:
        raise SystemExit("FAIL: HUD removal changed no pixels (pin is not measuring the HUD)")
    if hud_outside != 0:
        raise SystemExit(f"FAIL: screen-space HUD changed {hud_outside} pixels outside its glyph box (shadow?)")

    print(
        f"PASS facts wall_span={wall_span}px row={wall_row} (> old 4-unit {WALL_OLD_LIMIT_PX:.1f}px); "
        f"mesh_span={mesh_span}px row={mesh_row} (expected {MESH_EXPECTED_PX:.1f}px +/-{int(MESH_TOL*100)}%); "
        f"text_shadow_px={text_px}; hud_changed={hud_changed} hud_outside=0"
    )


def check_bench(log_path):
    txt = open(log_path, "r", errors="replace").read()
    m = re.search(
        r"CASTERSBENCH runs=(\d+) off_median_ns=(\d+) off_min_ns=(\d+) off_max_ns=(\d+) "
        r"on_median_ns=(\d+) on_min_ns=(\d+) on_max_ns=(\d+) changed_pixels=(\d+) total_pixels=(\d+) "
        r"tile_skips=(\d+) bbox_skips=(\d+) tap_reuse=(\d+)",
        txt,
    )
    if not m:
        raise SystemExit("FAIL: CASTERSBENCH line missing")
    runs, om, omin, omax, nm, nmin, nmax, changed, total, tile_skips, bbox_skips, tap_reuse = map(int, m.groups())
    if runs < 5:
        raise SystemExit(f"FAIL: CASTERSBENCH runs={runs} < 5")
    if not (omin <= om <= omax and nmin <= nm <= nmax):
        raise SystemExit("FAIL: CASTERSBENCH median outside min/max spread")
    if om <= 0 or nm <= 0:
        raise SystemExit("FAIL: CASTERSBENCH non-positive median")
    if changed <= 0 or total != WIDTH * HEIGHT:
        raise SystemExit(f"FAIL: CASTERSBENCH changed={changed} total={total}")
    if tile_skips <= 0:
        raise SystemExit("FAIL: CASTERSBENCH tile_skips=0 (per-tile caster mask did not fire)")
    if tap_reuse <= 0:
        raise SystemExit("FAIL: CASTERSBENCH tap_reuse=0 (blocker tap reuse did not fire)")
    print(
        f"PASS bench runs={runs} off_median_ns={om} ({omin}..{omax}) "
        f"on_median_ns={nm} ({nmin}..{nmax}) changed_pixels={changed}/{total} "
        f"tile_skips={tile_skips} bbox_skips={bbox_skips} tap_reuse={tap_reuse}"
    )


def check_wasm(native_ppm, wasm_txt, native_log):
    px = load_ppm(native_ppm)
    fnv = fnv_rgb(px)
    st, _ = parse_log(native_log)
    txt = open(wasm_txt, "r", errors="replace").read()
    m = re.search(r"CASTERSWASM fnv=0x([0-9A-Fa-f]+).*state=0x([0-9A-Fa-f]+)", txt)
    if not m:
        raise SystemExit(f"FAIL: wasm output missing CASTERSWASM: {txt!r}")
    wfnv = int(m.group(1), 16)
    wst = int(m.group(2), 16)
    if wfnv != fnv:
        raise SystemExit(f"FAIL: wasm FNV 0x{wfnv:016X} != native 0x{fnv:016X}")
    if st is None or wst != st:
        raise SystemExit(f"FAIL: wasm state 0x{wst:016X} != native 0x{st:016X}")
    print(f"PASS wasm FNV=0x{wfnv:016X} state=0x{wst:016X} matches native")


def main():
    if len(sys.argv) < 2:
        raise SystemExit(__doc__)
    cmd = sys.argv[1]
    if cmd == "pin" and len(sys.argv) == 4:
        check_pin(sys.argv[2], sys.argv[3])
    elif cmd == "facts" and len(sys.argv) == 5:
        check_facts(sys.argv[2], sys.argv[3], sys.argv[4])
    elif cmd == "bench" and len(sys.argv) == 3:
        check_bench(sys.argv[2])
    elif cmd == "wasm" and len(sys.argv) == 5:
        check_wasm(sys.argv[2], sys.argv[3], sys.argv[4])
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
