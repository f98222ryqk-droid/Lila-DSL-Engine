#!/usr/bin/env bash
# v92 6.20 move_and_slide gate: walls, corner, no tunnel, slope, steep
# slope, ceiling, and three raycasts.
set -u
cd "$(dirname "$0")/.."
OUT=/tmp/lila_ms; mkdir -p "$OUT"
./compiler/target/release/lilac build demo/move_slide.lila -o "$OUT/ms.libyte" >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/ms.libyte" --frames 10 --probe) >"$OUT/run.txt" 2>&1 || { echo "FAIL: run"; exit 1; }
grep -E '^slide: |^ray: ' "$OUT/run.txt"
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
# rejection: solid needs a bool
open("/tmp/lila_ms/bad.lila", "w").write('game { title: "BAD" width: 64 height: 64 wrap: false }\nentity C { x: fixed y: fixed vx: fixed vy: fixed }\nfn init() { spawn C { x: 0.0, y: 0.0, vx: 0.0, vy: 0.0, solid: 1 }; }\nfn update() { }\nfn draw() { }\n')
r = subprocess.run(["./compiler/target/release/lilac", "build", "/tmp/lila_ms/bad.lila", "-o", "/tmp/lila_ms/bad.libyte"], capture_output=True, text=True)
msg = (r.stdout + r.stderr).strip().splitlines()[0] if (r.stdout + r.stderr).strip() else ""
print("rejection:", msg)
ok = ok and r.returncode != 0 and "solid needs true or false" in msg
print("PASS: walls, corner, tunnel, slope frames, steep stop, ceiling, rays" if ok else "FAIL: move_and_slide")
sys.exit(0 if ok else 1)
PY
