#!/usr/bin/env bash
# v92 6.20/6.21 move_and_slide gate: walls, corner, no tunnel, slope, steep
# slope, ceiling, three raycasts, gravity (frame by frame) and area signals.
set -u
cd "$(dirname "$0")/.."
OUT="${LILA_GATE_TMP:-/tmp/lila_ms}"; mkdir -p "$OUT"
./compiler/target/release/lilac build demo/move_slide.lila -o "$OUT/ms.libyte" >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/ms.libyte" --frames 10 --probe) >"$OUT/run.txt" 2>&1 || { echo "FAIL: run"; exit 1; }
grep -E '^slide: |^ray: |^area: ' "$OUT/run.txt"
python3 - "$OUT/run.txt" <<'PY'
import re, sys, subprocess, os
txt = open(sys.argv[1]).read()
rows = re.findall(r"slide: slot=(\d+) pos=\((-?\d+),(-?\d+)\) grounded=(\d) vy=(-?\d+)", txt)
exp = {
 "0": ((5632, 2560), 0, 0),    # wall on x, y kept
 "1": ((5632, 33792), 1, 2),   # corner flush both axes
 "2": ((38400, 5632), 1, 8),   # 8 px/frame, 4 px floor, no tunnel
 "3": ((7680, 9216), 1, 0),     # 45-degree slope walker (30,36)
 "4": ((50176, 29696), 0, 0),  # steep slope stops at x=196
 "5": ((66560, 6144), 0, 0),   # ceiling flush y=24, vy zeroed
 "6": ((28160, 13312), 1, 0),  # gravity 2 lands flush at y=52
 "7": ((15360, 15872), 1, 0),  # gravity 8, thin 4 px floor, lands at y=62
}
ok = True
for slot, x, y, g, vy in rows:
    got = (int(x), int(y))
    e, eg, ev = exp.get(slot, ((0, 0), -1, -1))
    print(f"M{int(slot)+1}: {got} px {(got[0]//256, got[1]//256)} grounded={g} vy={vy} expected {e} g={eg} vy={ev}")
    ok = ok and got == e and int(g) == eg and int(vy) == ev
# slope frame by frame (frames 1..5)
slope_exp = [13824, 13312, 12800, 12288, 11776]  # y fixed: 54,52,50,48,46
got_y = []
for k in range(1, 6):
    r = subprocess.run([os.path.abspath("runtime/runner"), "/tmp/lila_ms/ms.libyte", "--frames", str(k), "--probe"], capture_output=True, text=True)
    m = re.search(r"slide: slot=3 pos=\((\d+),(\d+)\) grounded=(\d)", r.stdout + r.stderr)
    if m: got_y.append((int(m.group(1)), int(m.group(2)), int(m.group(3))))
print("slope frames (x,y,grounded):", got_y)
ok = ok and [g[1] for g in got_y] == slope_exp and all(g[2] == 1 for g in got_y)
rays = re.findall(r"ray: slot=(\d+) hit=(-?\d+) dist=(-?\d+)", txt)
ray_exp = {"0": (512, 30), "1": (-1, -1), "2": (512, 30)}
print("rays:", [(s, h, d) for s, h, d in rays])
for s, h, d in rays:
    e = ray_exp.get(s)
    ok = ok and e == (int(h), int(d))
# v92 6.21 gravity frame by frame: g=2 -> y 2,6,12,20,30,42,52 (lands at 52)
fall_exp = [512, 1536, 3072, 5120, 7680, 10752, 13312]
fall_vy = [2, 4, 6, 8, 10, 12, 0]
got_fall = []
for k in range(1, 8):
    r = subprocess.run([os.path.abspath("runtime/runner"), "/tmp/lila_ms/ms.libyte", "--frames", str(k), "--probe"], capture_output=True, text=True)
    m = re.search(r"slide: slot=6 pos=\((\d+),(\d+)\) grounded=(\d) vy=(-?\d+)", r.stdout + r.stderr)
    if m: got_fall.append((int(m.group(2)), int(m.group(3)), int(m.group(4))))
print("gravity frames (y,grounded,vy):", got_fall)
ok = ok and [g[0] for g in got_fall] == fall_exp
ok = ok and [g[2] for g in got_fall] == fall_vy
ok = ok and got_fall[-1][1] == 1
# thin floor: g=8 onto a 4 px floor at y=70 -> 8,24,48 then land at 62
thin_exp = [2048, 6144, 12288, 15872]
got_thin = []
for k in range(1, 5):
    r = subprocess.run([os.path.abspath("runtime/runner"), "/tmp/lila_ms/ms.libyte", "--frames", str(k), "--probe"], capture_output=True, text=True)
    m = re.search(r"slide: slot=7 pos=\((\d+),(\d+)\) grounded=(\d) vy=(-?\d+)", r.stdout + r.stderr)
    if m: got_thin.append((int(m.group(2)), int(m.group(3)), int(m.group(4))))
print("thin-floor frames (y,grounded,vy):", got_thin)
ok = ok and [g[0] for g in got_thin] == thin_exp
ok = ok and got_thin[-1] == (15872, 1, 0)
# area signals: enter once, still inside no repeat, leave once; handle passed
def area_at(frames):
    r = subprocess.run([os.path.abspath("runtime/runner"), "/tmp/lila_ms/ms.libyte", "--frames", str(frames), "--probe"], capture_output=True, text=True)
    return re.search(r"area: slot=(\d+) enter=(\d+) leave=(\d+) last=(-?\d+)", r.stdout + r.stderr)
a1 = area_at(1); a6 = area_at(6); a40 = area_at(40)
print("area k=1:", a1.group(0) if a1 else None)
print("area k=6:", a6.group(0) if a6 else None)
print("area k=40:", a40.group(0) if a40 else None)
ok = ok and a1 and a1.group(2) == "1" and a1.group(3) == "0" and a1.group(4) == "0"
ok = ok and a6 and a6.group(2) == "1" and a6.group(3) == "0"
ok = ok and a40 and a40.group(2) == "1" and a40.group(3) == "1" and a40.group(4) == "0"
print("PASS: walls, corner, tunnel, slope frames, steep stop, ceiling, rays, gravity frames, thin floor, area enter/leave" if ok else "FAIL: move_and_slide")
sys.exit(0 if ok else 1)
PY

# v92 6.22 aliasing gate: gravity + area + slope + bar + label in one cart.
./compiler/target/release/lilac build demo/directives_all.lila -o "$OUT/da.libyte" >/dev/null 2>&1 || { echo "FAIL: directives build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/da.libyte" --frames 30 --probe) >"$OUT/da30.txt" 2>&1 || { echo "FAIL: directives run"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/da.libyte" --frames 10 --probe) >"$OUT/da10.txt" 2>&1 || { echo "FAIL: directives run k10"; exit 1; }
grep -E '^slide: |^area: |^ui: ' "$OUT/da30.txt"
python3 - "$OUT/da30.txt" "$OUT/da10.txt" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
ok = True
# Mover: gravity lands it at y=72 on the y=80 floor
rows = re.findall(r"slide: slot=0 pos=\((\d+),(\d+)\) grounded=(\d) vy=(-?\d+)", txt)
print("directives slides:", rows)
ok = ok and rows[0] == ("2560", "18432", "1", "0")
# bar cell still holds 0.5 (128/256): area did not overwrite bar
m = re.search(r"ui: slot=0 kind=4 bar size=\(8,8\) value=(\d+) width_px=(\d+) filled_px=(\d+)", txt)
print("bar:", m.groups() if m else None)
ok = ok and m and m.group(1) == "128" and m.group(2) == "4" and m.group(3) == "32"
# area still fires once each way: area cells did not get overwritten by gravity
m = re.search(r"area: slot=0 enter=(\d+) leave=(\d+) last=(\d+)", txt)
print("area:", m.groups() if m else None)
ok = ok and m and m.groups() == ("1", "1", "0")
# slope still climbs with gravity + area + bar + label in the same cart
k10 = open(sys.argv[2]).read()
r10 = re.findall(r"slide: slot=0 pos=\((\d+),(\d+)\) grounded=(\d)", k10)
print("walker k10:", r10)
ok = ok and r10[1] == ("30720", "19456", "1")
print("PASS: gravity + area + slope + bar + label share one cart, no cell aliasing" if ok else "FAIL: directive aliasing")
sys.exit(0 if ok else 1)
PY
