#!/usr/bin/env bash
# v92 6.8 — anim gate. One curve keys (0,0)(32,80)(64,0). At t=0 -> 0,
# t=16 -> 52 (Hermite; tangent m0=2.5 rounds to 3 in Q24.8), t=32 -> 80 (keyed value).
set -u
cd "$(dirname "$0")/.."
OUT="${LILA_GATE_TMP:-/tmp/lila_anim}"; mkdir -p "$OUT"
./compiler/target/release/lilac build demo/scene_anim.lila -o "$OUT/a.libyte" >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/a.libyte" --frames 1 --probe) >"$OUT/run.txt" 2>&1 || { echo "FAIL: run"; exit 1; }
grep -E "animdbg|drawprobe" "$OUT/run.txt"
python3 - "$OUT/run.txt" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
d = re.search(r"n=(\d+) dur=(\d+) nseg=(\d+) t0=(\d+) p0=(-?\d+)", txt)
probe = re.search(r"sprite=\((-?\d+),(-?\d+)\) text=\((-?\d+),(-?\d+)\) num=\((-?\d+),(-?\d+)\)", txt)
if not d or not probe:
    print("FAIL: missing debug line"); sys.exit(1)
n, dur, nseg = int(d.group(1)), int(d.group(2)), int(d.group(3))
sx, sy, tx, ty, nx, ny = map(int, probe.groups())
# sprite x = 10.0 + anim(0) = 2560 + 0 ; text y = anim(16) = 50 ; num y = anim(32) = 80
got = {"anim(0)": sx - 2560, "anim(16)": ty, "anim(32)": ny}
exp = {"anim(0)": 0, "anim(16)": 52, "anim(32)": 80}
ok = n == 1 and dur == 64 and nseg >= 2
for k in exp:
    print(f"{k}: got {got[k]} expected {exp[k]}")
    ok = ok and got[k] == exp[k]
print("PASS: anim curve loads and returns keyed values" if ok else "FAIL: anim values wrong")
sys.exit(0 if ok else 1)
PY
# ---- two independent tracks on ONE entity (position rate 1, scale rate 2) --
./compiler/target/release/lilac build demo/scene_tracks.lila -o "$OUT/t.libyte" >/dev/null 2>&1 || { echo "FAIL: tracks build"; exit 1; }
for F in 1 33 65; do
  (cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/t.libyte" --frames $F --probe) >"$OUT/t$F.txt" 2>&1 || { echo "FAIL: tracks run $F"; exit 1; }
  grep '^drawprobe: ' "$OUT/t$F.txt" >"$OUT/t$F.probe" || { echo "FAIL: no probe $F"; exit 1; }
done
python3 - "$OUT" <<'PY'
import re, sys, os
d = sys.argv[1]
# frames 1, 33, 65 -> key index 0, 32, 64. Entity y=10.0 (raw 2560).
# bob:   0, 80, 0   -> sprite y 2560, 2640, 2560
# grow:  0, 256, 0  -> scale    0, 256, 0
exp = {1: (2560, 0), 33: (2640, 256), 65: (2560, 0)}
ok = True
for f, (ey, es) in exp.items():
    txt = open(os.path.join(d, f"t{f}.probe")).read()
    m = re.search(r"sprite=\((-?\d+),(-?\d+)\).*scale=(-?\d+)", txt)
    if not m:
        print(f"FAIL: bad probe frame {f}"); sys.exit(1)
    _, y, s = map(int, m.groups())
    print(f"frame {f}: position={y} scale={s} expected position={ey} scale={es}")
    ok = ok and y == ey and s == es
print("PASS: two tracks independent (position key + scale key both exact at frame 32)" if ok else "FAIL: track values wrong")
sys.exit(0 if ok else 1)
PY
