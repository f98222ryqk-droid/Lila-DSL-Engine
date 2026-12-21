#!/usr/bin/env python3
"""Slice 13c particle probes (PPM) + runtime sabotage patch."""
import sys

PROBE = (32, 48)
FAR = (110, 16)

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

def probe(off_path, on_path):
    off, on = load(off_path), load(on_path)
    a, b = off(*PROBE), on(*PROBE)
    errs = []
    if a == b:
        errs.append(f'probe pixel {PROBE} unchanged on vs off: {a}')
    if on(*FAR) != off(*FAR):
        errs.append(f'far pixel {FAR} changed: off {off(*FAR)} on {on(*FAR)}')
    if errs:
        for e in errs:
            print('FAIL:', e)
        return 1
    print(f'PASS: probe pixel {PROBE} changed {a} -> {b}; far pixel {FAR} unchanged {off(*FAR)}')
    return 0

def sab(off_path, on_path, sab_path):
    off, on, s = load(off_path), load(on_path), load(sab_path)
    errs = []
    if on(*PROBE) == off(*PROBE):
        errs.append('normal on vs off probe did not change')
    if s(*PROBE) != off(*PROBE):
        errs.append(f'sabotaged spawn-zero probe {s(*PROBE)} != off {off(*PROBE)}')
    if errs:
        for e in errs:
            print('FAIL:', e)
        return 1
    print(f'PASS: sabotaged spawn-zero pixel {s(*PROBE)} equals knob-off pixel {off(*PROBE)} (changed pixel caught: normal on {on(*PROBE)})')
    return 0

def patch(path):
    src = open(path).read()
    old = 'const spawn_enable: bool = true; // PARTICLE_SPAWN_ENABLE'
    new = 'const spawn_enable: bool = false; // SABOTAGE_PARTICLES_SPAWN_ZERO_LANDED'
    if old not in src:
        print('FAIL: spawn marker missing')
        return 1
    open(path, 'w').write(src.replace(old, new, 1))
    return 0

if __name__ == '__main__':
    mode = sys.argv[1]
    if mode == 'probe':
        raise SystemExit(probe(sys.argv[2], sys.argv[3]))
    if mode == 'sabotage':
        raise SystemExit(sab(sys.argv[2], sys.argv[3], sys.argv[4]))
    if mode == 'patch':
        raise SystemExit(patch(sys.argv[2]))
    raise SystemExit('usage: check_particles_probe.py probe <off> <on> | sabotage <off> <on> <sab> | patch <particles.zig>')
