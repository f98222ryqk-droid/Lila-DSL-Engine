#!/usr/bin/env bash
# v92 6.19 move_and_slide gate. 10 frames.
# M1 (10,10) vx2 into wall x=30 -> (22,10) flush, y unchanged, grounded 0.
# M2 (10,120) vx2 vy2 into corner -> (22,132) flush both axes, grounded 1.
# M3 (150,10) vy8 onto 4 px floor y=30 -> (150,22), no tunnel, grounded 1.
set -u
cd "$(dirname "$0")/.."
OUT=/tmp/lila_ms; mkdir -p "$OUT"
./compiler/target/release/lilac build demo/move_slide.lila -o "$OUT/ms.libyte" >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/ms.libyte" --frames 10 --probe) >"$OUT/run.txt" 2>&1 || { echo "FAIL: run"; exit 1; }
grep -E '^slide: ' "$OUT/run.txt"
python3 - "$OUT/run.txt" <<'PY'
import re, sys, subprocess
txt = open(sys.argv[1]).read()
rows = re.findall(r"slide: slot=(\d+) pos=\((-?\d+),(-?\d+)\) grounded=(\d)", txt)
exp = {"0": ((5632, 2560), 0), "1": ((5632, 33792), 1), "2": ((38400, 5632), 1)}
ok = True
for slot, x, y, g in rows:
    got = (int(x), int(y))
    e, eg = exp.get(slot, ((0, 0), -1))
    px = (got[0] // 256, got[1] // 256)
    print(f"M{int(slot)+1}: world {got} px {px} grounded={g} expected {e} grounded {eg}")
    ok = ok and got == e and int(g) == eg
# rejection: solid needs a bool
open("/tmp/lila_ms/bad.lila", "w").write('game { title: "BAD" width: 64 height: 64 wrap: false }\nentity C { x: fixed y: fixed vx: fixed vy: fixed }\nfn init() { spawn C { x: 0.0, y: 0.0, vx: 0.0, vy: 0.0, solid: 1 }; }\nfn update() { }\nfn draw() { }\n')
r = subprocess.run(["./compiler/target/release/lilac", "build", "/tmp/lila_ms/bad.lila", "-o", "/tmp/lila_ms/bad.libyte"], capture_output=True, text=True)
msg = (r.stdout + r.stderr).strip().splitlines()[0] if (r.stdout + r.stderr).strip() else ""
print("rejection:", msg)
ok = ok and r.returncode != 0 and "solid needs true or false" in msg
print("PASS: flush walls, corner, no tunnel, grounded" if ok else "FAIL: move_and_slide")
sys.exit(0 if ok else 1)
PY
