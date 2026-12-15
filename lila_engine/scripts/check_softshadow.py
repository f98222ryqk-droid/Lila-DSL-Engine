#!/usr/bin/env python3
"""Slice E1 soft-shadow gate checker.

Pins demo/phys3d_softshadow.lila (320x240) at frames 60 (hard, radius 0) and
120 (PCSS, light_radius 0.10 rad) and asserts the measured facts:

  pin <60|120> <frame.ppm> <run.log>
      P6 PPM shape, RGB FNV-1a pin, and the abi state-hash pin.
  facts <hard.ppm> <soft.ppm> <empty_hard.ppm> <empty_soft.ppm>
      Penumbra transition width on the stated scanline (row 176): left edge
      transition between 10% and 85% of the local shadow depth (linear
      interpolation between pixel centres) for the low / mid / high boxes.
      Hard widths must be <= 1.5 px; soft widths must increase strictly
      low < mid < high. The soft frame must differ from the hard frame by
      more than the same-scene empty control (ground only, no casters).
  bench <run.log>
      Parses SOFTSHADOWBENCH (>=5 interleaved runs, median + min/max spread),
      checks spread ordering, pixel counts, and that all three F1
      optimisations actually fired (tile_skips, bbox_skips, tap_reuse > 0).
      F1 makes soft shadows cheap enough that the soft median can be equal to
      or below the hard median, so no positive-delta assertion is made. A
      sabotage run that disables one trick prints SABOTAGE ... landed and
      fails here on its zeroed counter.
  wasm <native.ppm> <wasm.txt> <native.log>
      Compares the wasm present-tail frame FNV/state against the native PPM
      and state-hash-abi line.
"""
import re
import sys

WIDTH, HEIGHT = 320, 240
SCANLINE = 176
# x ranges on row 176 for the low / mid / high box shadows (lit reference is
# the 8 pixels immediately to the left of each range).
REGIONS = [("low", 94, 120), ("mid", 146, 176), ("high", 200, 230)]

PINNED_FB = {
    60: 0x63C61823219785D0,
    120: 0x5152D4428408E7B3,
}
PINNED_STATE = {
    60: 0xFA7E7C2885BE1431,
    120: 0xB565DFFAF1F36B29,
}
PINNED_CHANGED = 1136          # any RGB byte differs (hard frame 60 vs soft 120)
PINNED_CHANGED_GT2 = 472       # shadow pixels differing by > 2 LSB
EMPTY_CHANGED = 0              # empty-scene (no casters) hard-vs-soft floor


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
    if (w, h) != (WIDTH, HEIGHT):
        raise SystemExit(f"FAIL: {path}: {w}x{h}, expected {WIDTH}x{HEIGHT}")
    return px


def fnv_rgb(px):
    h = 0xCBF29CE484222325
    for b in px:
        h ^= b
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def changed_pixels(a, b):
    total = 0
    gt2 = 0
    for i in range(0, len(a), 3):
        d = max(abs(a[i] - b[i]), abs(a[i + 1] - b[i + 1]), abs(a[i + 2] - b[i + 2]))
        if d:
            total += 1
            if d > 2:
                gt2 += 1
    return total, gt2


def lum(px, x, y):
    o = (y * WIDTH + x) * 3
    return (px[o] + px[o + 1] + px[o + 2]) / 3.0


def transition_width(px, a, b, y=SCANLINE):
    vals = [lum(px, x, y) for x in range(a, b)]
    lit = sum(lum(px, x, y) for x in range(a - 8, a)) / 8.0
    core = min(vals)
    depth = lit - core
    if depth < 20.0:
        raise SystemExit(f"FAIL: row {y} x {a}..{b}: shadow absent/weak (lit={lit:.1f} core={core:.1f})")
    t_lit = lit - 0.10 * depth
    t_dark = lit - 0.85 * depth

    def cross(th):
        for i in range(len(vals) - 1):
            if vals[i] >= th and vals[i + 1] < th:
                return a + i + (vals[i] - th) / (vals[i] - vals[i + 1])
        return None

    xl, xd = cross(t_lit), cross(t_dark)
    if xl is None or xd is None:
        raise SystemExit(f"FAIL: row {y} x {a}..{b}: no lit->dark transition crossing")
    return xd - xl, lit, core


def parse_log(path):
    txt = open(path, "r", errors="replace").read()
    m = re.search(r"state hash \(abi\): 0x([0-9A-Fa-f]+)", txt)
    return int(m.group(1), 16) if m else None, txt


def check_pin(frame, ppm_path, log_path):
    if frame not in PINNED_FB:
        raise SystemExit(f"FAIL: unknown pinned frame {frame}")
    px = load_ppm(ppm_path)
    got = fnv_rgb(px)
    want = PINNED_FB[frame]
    if got != want:
        raise SystemExit(f"FAIL: frame {frame} PPM FNV 0x{got:016X} != pinned 0x{want:016X}")
    st, _ = parse_log(log_path)
    if st is None:
        raise SystemExit(f"FAIL: {log_path}: no state hash (abi)")
    if st != PINNED_STATE[frame]:
        raise SystemExit(
            f"FAIL: frame {frame} state 0x{st:016X} != pinned 0x{PINNED_STATE[frame]:016X}"
        )
    print(f"OK: frame {frame} fnv=0x{got:016X} state=0x{st:016X}")


def check_facts(hard_path, soft_path, empty_hard_path, empty_soft_path):
    hard = load_ppm(hard_path)
    soft = load_ppm(soft_path)
    eh = load_ppm(empty_hard_path)
    es = load_ppm(empty_soft_path)

    floor, _ = changed_pixels(eh, es)
    if floor != EMPTY_CHANGED:
        raise SystemExit(f"FAIL: empty-scene noise floor {floor} != pinned {EMPTY_CHANGED}")
    if eh != es:
        raise SystemExit("FAIL: empty-scene hard and soft frames are not byte-identical")

    hw = {}
    sw = {}
    for name, a, b in REGIONS:
        hw[name], _, _ = transition_width(hard, a, b)
        sw[name], _, _ = transition_width(soft, a, b)
    for name, *_ in REGIONS:
        if hw[name] > 1.5:
            raise SystemExit(f"FAIL: hard shadow {name} transition width {hw[name]:.2f}px > 1.5px")
    if not (sw["low"] < sw["mid"] < sw["high"]):
        raise SystemExit(
            f"FAIL: soft penumbra widths on row {SCANLINE} are not monotonic: "
            f"low={sw['low']:.2f} mid={sw['mid']:.2f} high={sw['high']:.2f}"
        )
    if not (sw["low"] > hw["low"] and sw["mid"] > hw["mid"] and sw["high"] > hw["high"]):
        raise SystemExit(
            f"FAIL: soft width does not exceed hard width on every blocker "
            f"soft={sw} hard={hw}"
        )
    print(
        f"OK: scanline row {SCANLINE} left transition width (10%..85% depth): "
        f"hard low={hw['low']:.2f} mid={hw['mid']:.2f} high={hw['high']:.2f} px; "
        f"soft low={sw['low']:.2f} < mid={sw['mid']:.2f} < high={sw['high']:.2f} px"
    )

    ch, gt2 = changed_pixels(hard, soft)
    if ch != PINNED_CHANGED or gt2 != PINNED_CHANGED_GT2:
        raise SystemExit(
            f"FAIL: changed pixels total={ch} (>2LSB={gt2}), pinned "
            f"{PINNED_CHANGED} (>2LSB={PINNED_CHANGED_GT2})"
        )
    if ch <= floor:
        raise SystemExit(f"FAIL: soft-vs-hard changed {ch} <= empty-scene noise floor {floor}")
    print(
        f"OK: hard-vs-soft changed {ch}/{WIDTH*HEIGHT} pixels "
        f"({gt2} > 2 LSB, {ch-gt2} at 1 LSB bin-tail) > "
        f"empty-scene noise floor {floor} pixels (empty hard == empty soft)"
    )


def check_bench(log_path):
    txt = open(log_path, "r", errors="replace").read()
    m = re.search(
        r"SOFTSHADOWBENCH runs=(\d+) hard_median_ns=(\d+) hard_min_ns=(\d+) "
        r"hard_max_ns=(\d+) soft_median_ns=(\d+) soft_min_ns=(\d+) "
        r"soft_max_ns=(\d+) changed_pixels=(\d+) total_pixels=(\d+) radius_raw=(\d+) "
        r"tile_skips=(\d+) bbox_skips=(\d+) tap_reuse=(\d+)",
        txt,
    )
    if not m:
        raise SystemExit(f"FAIL: {log_path}: missing SOFTSHADOWBENCH line")
    runs = int(m.group(1))
    hm, hlo, hhi = int(m.group(2)), int(m.group(3)), int(m.group(4))
    sm, slo, shi = int(m.group(5)), int(m.group(6)), int(m.group(7))
    changed, total, rad = int(m.group(8)), int(m.group(9)), int(m.group(10))
    tile_skips, bbox_skips, tap_reuse = int(m.group(11)), int(m.group(12)), int(m.group(13))
    if runs < 5:
        raise SystemExit(f"FAIL: bench runs={runs}, need >=5")
    for tag, med, lo, hi in (("hard", hm, hlo, hhi), ("soft", sm, slo, shi)):
        if med <= 0 or not (0 < lo <= med <= hi):
            raise SystemExit(f"FAIL: invalid {tag} bench spread {lo}..{med}..{hi}ns")
    if rad != 26:
        raise SystemExit(f"FAIL: bench radius_raw={rad}, expected 26 (0.10 rad Q24.8)")
    if total != WIDTH * HEIGHT:
        raise SystemExit(f"FAIL: bench total_pixels={total}, expected {WIDTH*HEIGHT}")
    if changed != PINNED_CHANGED_GT2:
        raise SystemExit(f"FAIL: bench changed_pixels={changed}, expected {PINNED_CHANGED_GT2}")
    if tile_skips <= 0:
        raise SystemExit("FAIL: bench tile_skips=0 (per-tile caster mask did not fire)")
    if bbox_skips <= 0:
        raise SystemExit("FAIL: bench bbox_skips=0 (screen bbox cull did not fire)")
    if tap_reuse <= 0:
        raise SystemExit("FAIL: bench tap_reuse=0 (blocker tap reuse did not fire)")
    delta = sm - hm
    print(
        f"OK: bench {runs} interleaved runs: hard median={hm}ns spread={hlo}..{hhi}ns; "
        f"soft median={sm}ns spread={slo}..{shi}ns; delta={delta:+d}ns "
        f"({100.0*delta/hm:+.1f}%); shadow changed_pixels={changed}; "
        f"tile_skips={tile_skips} bbox_skips={bbox_skips} tap_reuse={tap_reuse}"
    )


def check_wasm(native_ppm, wasm_txt, native_log):
    px = load_ppm(native_ppm)
    native_fnv = fnv_rgb(px)
    st, _ = parse_log(native_log)
    txt = open(wasm_txt, "r", errors="replace").read()
    m = re.search(
        r"SOFTWASM fnv=0x([0-9A-Fa-f]+) w=(\d+) h=(\d+) bytes=(\d+) state=0x([0-9A-Fa-f]+) frames=(\d+)",
        txt,
    )
    if not m:
        raise SystemExit(f"FAIL: {wasm_txt}: no SOFTWASM line")
    wf, ww, wh, wb, ws = int(m.group(1), 16), int(m.group(2)), int(m.group(3)), int(m.group(4)), int(m.group(5), 16)
    if (ww, wh) != (WIDTH, HEIGHT) or wb != WIDTH * HEIGHT * 4:
        raise SystemExit(f"FAIL: wasm frame shape {ww}x{wh} bytes={wb}")
    if wf != native_fnv:
        raise SystemExit(
            f"FAIL: wasm FNV 0x{wf:016X} != native PPM FNV 0x{native_fnv:016X}"
        )
    if st is None or ws != st:
        raise SystemExit(
            f"FAIL: wasm state 0x{ws:016X} != native state "
            f"{'none' if st is None else f'0x{st:016X}'}"
        )
    print(f"OK: wasm frame fnv=0x{wf:016X} state=0x{ws:016X} == native")


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    if mode == "pin":
        check_pin(int(sys.argv[2]), sys.argv[3], sys.argv[4])
    elif mode == "facts":
        check_facts(*sys.argv[2:6])
    elif mode == "bench":
        check_bench(sys.argv[2])
    elif mode == "wasm":
        check_wasm(*sys.argv[2:5])
    else:
        raise SystemExit(f"FAIL: unknown mode {mode}")


if __name__ == "__main__":
    main()
