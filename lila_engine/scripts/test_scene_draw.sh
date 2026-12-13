#!/usr/bin/env bash
# v92 6.7 — draw offset gate. Child (local 8,0) of a root moving at 0.5:
# frame 33 root world = (80.5,32) -> child world = (88.5,32) = raw (22656,8192).
# Sprite at (88.5,32), text at (88.5,30), number at (88.5,33), all raw cells.
set -u
cd "$(dirname "$0")/.."
OUT="${LILA_GATE_TMP:-/tmp/lila_scene_draw}"; mkdir -p "$OUT"
./compiler/target/release/lilac build demo/scene_draw.lila -o "$OUT/d.libyte" >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/d.libyte" --frames 33 --probe) >"$OUT/run.txt" 2>&1 || { echo "FAIL: run"; exit 1; }
LINE=$(grep '^drawprobe: ' "$OUT/run.txt") || { echo "FAIL: no probe"; exit 1; }
echo "$LINE"
python3 - "$LINE" <<'PY'
import re, sys
m = re.search(r"sprite=\((-?\d+),(-?\d+)\) text=\((-?\d+),(-?\d+)\) num=\((-?\d+),(-?\d+)\)", sys.argv[1])
if not m:
    print("FAIL: bad probe line"); sys.exit(1)
sx, sy, tx, ty, nx, ny = map(int, m.groups())
exp = {"sprite": (22656, 8192), "text": (22656, 7680), "num": (22656, 8448)}
got = {"sprite": (sx, sy), "text": (tx, ty), "num": (nx, ny)}
ok = True
for k in exp:
    print(f"{k}: got {got[k]} expected {exp[k]}")
    ok = ok and got[k] == exp[k]
print("PASS: all three draw kinds use the child's world position" if ok else "FAIL: draw position mismatch")
sys.exit(0 if ok else 1)
PY
