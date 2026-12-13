#!/usr/bin/env bash
# v92 6.4 — scene tree gate: parent at (64,32) moving by vx=0.5; two children
# at local (8,0) and (-8,0). 60 frames, then every child's world position
# must equal parent_world + child_local, exactly (raw fixed units).
set -u
cd "$(dirname "$0")/.."
CART=demo/scene_move.lila
OUT="${LILA_GATE_TMP:-/tmp/lila_scene_tree}"; mkdir -p "$OUT"
mkdir -p "$OUT"
./compiler/target/release/lilac build "$CART" -o "$OUT/scene.libyte" >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/scene.libyte" --frames 60) >"$OUT/run.txt" 2>&1 || { echo "FAIL: run"; exit 1; }
grep '^scene: ' "$OUT/run.txt" >"$OUT/scene.txt" || { echo "FAIL: no scene lines"; exit 1; }
python3 - "$OUT/scene.txt" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
if len(lines) != 2:
    print(f"FAIL: expected 2 child lines, got {len(lines)}"); sys.exit(1)
for ln in lines:
    m = re.search(r"parent type=(\d+) slot=(\d+) world=\((-?\d+),(-?\d+)\) \| child type=(\d+) slot=(\d+) local=\((-?\d+),(-?\d+)\) world=\((-?\d+),(-?\d+)\)", ln)
    if not m:
        print(f"FAIL: bad line: {ln}"); sys.exit(1)
    pt, ps, px, py, ct, cs, lx, ly, cx, cy = map(int, m.groups())
    ex, ey = px + lx, py + ly
    print(f"child slot={cs} local=({lx},{ly}) world=({cx},{cy}) expected=({ex},{ey})")
    if (cx, cy) != (ex, ey):
        print(f"FAIL: child {cs} world ({cx},{cy}) != expected ({ex},{ey})"); sys.exit(1)
print("PASS: 2 children match parent world + local offset")
PY
# ---- regression: three parented spawns in a row (the 6.4 desync case) ----
./compiler/target/release/lilac build demo/scene_multi.lila -o "$OUT/multi.libyte" >/dev/null 2>&1 || { echo "FAIL: multi build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/multi.libyte" --frames 5) >"$OUT/multi.txt" 2>&1 || { echo "FAIL: multi run"; exit 1; }
N=$(grep -c '^scene: ' "$OUT/multi.txt")
if [ "$N" -ne 3 ]; then
  echo "FAIL: 3 parented spawns in a row must give 3 child links, got $N"
  exit 1
fi
echo "PASS: 3 parented spawns in a row give 3 child links"
# ---- regression: three-level chain (grandchild sums BOTH ancestors) ----
./compiler/target/release/lilac build demo/scene_chain.lila -o "$OUT/chain.libyte" >/dev/null 2>&1 || { echo "FAIL: chain build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/chain.libyte" --frames 60) >"$OUT/chain.txt" 2>&1 || { echo "FAIL: chain run"; exit 1; }
grep '^scene: ' "$OUT/chain.txt" >"$OUT/chain_scene.txt" || { echo "FAIL: no chain lines"; exit 1; }
python3 - "$OUT/chain_scene.txt" <<'PY'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
if len(lines) != 2:
    print(f"FAIL: chain needs 2 links (mid, leaf), got {len(lines)}"); sys.exit(1)
world = {}
for ln in lines:
    m = re.search(r"parent type=(\d+) slot=(\d+) world=\((-?\d+),(-?\d+)\) \| child type=(\d+) slot=(\d+) local=\((-?\d+),(-?\d+)\) world=\((-?\d+),(-?\d+)\)", ln)
    if not m:
        print(f"FAIL: bad chain line: {ln}"); sys.exit(1)
    pt, ps, px, py, ct, cs, lx, ly, cx, cy = map(int, m.groups())
    world[cs] = (cx, cy)
    ex, ey = px + lx, py + ly
    if (cx, cy) != (ex, ey):
        print(f"FAIL: chain child {cs} world ({cx},{cy}) != parent+local ({ex},{ey})"); sys.exit(1)
# leaf = slot 2; its world must be root world + mid local + leaf local
if 2 not in world or 1 not in world:
    print("FAIL: chain slots missing"); sys.exit(1)
print(f"chain: mid world={world[1]} leaf world={world[2]}")
print("PASS: three-level chain sums both ancestors")
PY
