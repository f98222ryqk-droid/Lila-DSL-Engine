#!/usr/bin/env python3
"""Slice 13b tilemap pixel probes (PPM). Modes: probe, off, sabotage."""
import sys

def load(path):
    b = open(path, 'rb').read()
    parts = b.split(b'\n', 3)
    if len(parts) < 4 or parts[0] != b'P6':
        raise SystemExit('bad PPM ' + path)
    w, h = map(int, parts[1].split())
    px = parts[3]
    def get(x, y):
        o = (y * w + x) * 3
        return tuple(px[o:o + 3])
    return get

WHITE = (255, 255, 255)
SUCCESS = (255, 0, 255)  # 0x00FF00FF through the PPM overlay
FAILURE = (0, 0, 255)    # 0xFF0000FF through the PPM overlay

def probe(path):
    get = load(path)
    errs = []
    def want(p, c, label):
        got = get(*p)
        if got != c:
            errs.append(f'{label} at {p}: got {got}, want {c}')
    # Big corner sprite: mask 4 at cell (2,2) => sprite 10 (radius 11).
    want((31, 40), WHITE, 'mask4 corner outer bbox (sprite id 10)')
    want((40, 40), WHITE, 'mask4 corner centre')
    # Small mask1 cell: sprite 2 (radius 3). Same relative offset -9 is outside.
    want((37, 56), WHITE, 'mask1 cell outer bbox (sprite id 2)')
    want((40, 56), WHITE, 'mask1 cell centre')
    if get(31, 56) == WHITE:
        errs.append('mask1 cell at -9 px should be outside sprite id 2')
    # Two isolated A cells share mask 0 => same sprite id 1 (radius 2): same footprint.
    for cx, cy, label in [(24, 8, 'isolated A #1'), (88, 88, 'isolated A #2')]:
        want((cx, cy), WHITE, label + ' centre')
        want((cx + 1, cy), WHITE, label + ' inside edge')
        if get(cx + 2, cy) == WHITE:
            errs.append(label + ' outside edge at +2 px should not be white')
    if (get(24, 8) == WHITE) != (get(88, 88) == WHITE):
        errs.append('two cells sharing mask 0 differ')
    # Solid query markers: solid cell blocks (1), free cell does not (0).
    want((116, 12), SUCCESS, 'solid cell marker (tile_solid_at(72,72)==1)')
    want((116, 30), SUCCESS, 'free cell marker (tile_solid_at(8,8)==0)')
    if errs:
        for e in errs:
            print('FAIL:', e)
        return 1
    print('PASS: corner mask changes sprite id; mask0 stable on two cells; solid blocks, free does not')
    return 0

def off(path):
    get = load(path)
    errs = []
    if get(37, 56) == WHITE or get(31, 40) == WHITE:
        errs.append('knob off still drew tile sprites')
    if get(116, 12) != FAILURE:
        errs.append(f'knob off solid query marker: got {get(116,12)}, want {FAILURE} (tile_solid_at 0)')
    if get(116, 30) != SUCCESS:
        errs.append(f'knob off free query marker: got {get(116,30)}, want {SUCCESS}')
    if errs:
        for e in errs:
            print('FAIL:', e)
        return 1
    print('PASS: knob off: no tile sprites; both solid and free queries report 0')
    return 0

def sabotage(normal, sab):
    a, b = load(normal), load(sab)
    errs = []
    # Forced mask 0 changes cell (2,2) sprite 10 -> 1 and cell (2,3) sprite 2 -> 1.
    if a(31, 40) != WHITE:
        errs.append('normal mask4 outer bbox is not white')
    if b(31, 40) == WHITE:
        errs.append('sabotaged mask4 cell still shows sprite 10 bbox (sprite id did not change)')
    if a(37, 56) != WHITE:
        errs.append('normal mask1 outer bbox is not white')
    if b(37, 56) == WHITE:
        errs.append('sabotaged mask1 cell still shows sprite 2 bbox (sprite id did not change)')
    if errs:
        for e in errs:
            print('FAIL:', e)
        return 1
    print('PASS: sabotage changed sprite ids at both corner cells (changed pixels caught)')
    return 0

if __name__ == '__main__':
    mode = sys.argv[1]
    if mode == 'probe':
        raise SystemExit(probe(sys.argv[2]))
    if mode == 'off':
        raise SystemExit(off(sys.argv[2]))
    if mode == 'sabotage':
        raise SystemExit(sabotage(sys.argv[2], sys.argv[3]))
    raise SystemExit('usage: check_tilemap_probe.py probe|off|sabotage ...')
