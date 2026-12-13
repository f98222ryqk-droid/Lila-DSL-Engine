#!/usr/bin/env bash
# v92 6.11 — declarative UI first slice.
# vbox at (10,10) gap 20: three children at (10,10) (10,30) (10,50).
# Anchor 8 = bottom-right, margin 8, on 800x600 -> (792,592). Raw = px*256.
set -u
cd "$(dirname "$0")/.."
OUT=/tmp/lila_ui; mkdir -p "$OUT"
./compiler/target/release/lilac build demo/ui_layout.lila -o "$OUT/u.libyte" >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/u.libyte" --frames 1 --probe) >"$OUT/run.txt" 2>&1 || { echo "FAIL: run"; exit 1; }
grep -E '^scene: |^ui: ' "$OUT/run.txt"
python3 - "$OUT/run.txt" <<'PY'
import re, sys
txt = open(sys.argv[1]).read()
kids = re.findall(r"child type=0 slot=(\d+) local=\([^)]*\) world=\((-?\d+),(-?\d+)\)", txt)
ui = re.findall(r"ui: slot=(\d+) kind=(\d+) world=\((-?\d+),(-?\d+)\)", txt)
exp_kids = {"1": (2560, 2560), "2": (2560, 7680), "3": (2560, 12800)}
exp_anchor = (202752, 151552)
ok = True
for slot, x, y in kids:
    g = (int(x), int(y))
    e = exp_kids.get(slot)
    print(f"vbox child slot {slot}: world {g} expected {e}")
    ok = ok and e is not None and g == e
anchors = [ (int(x), int(y)) for s,k,x,y in ui if k == "3" ]
print(f"anchored entity: world {anchors[0] if anchors else None} expected {exp_anchor}")
ok = ok and anchors == [exp_anchor]
# rejection: anchor 99 must fail with the plain message
bad = open("/tmp/lila_ui/bad.lila", "w")
bad.write('game { title: "BAD" width: 64 height: 64 wrap: false }\nentity C { x: fixed y: fixed }\nfn init() { spawn C { x: 0.0, y: 0.0, anchor: 99 }; }\nfn update() { }\nfn draw() { }\n')
bad.close()
import subprocess
r = subprocess.run(["./compiler/target/release/lilac", "build", "/tmp/lila_ui/bad.lila", "-o", "/tmp/lila_ui/bad.libyte"], capture_output=True, text=True)
msg = (r.stdout + r.stderr).strip().splitlines()[0] if (r.stdout + r.stderr).strip() else ""
print(f"rejection: {msg}")
ok = ok and r.returncode != 0 and "anchor must be a number 0..8" in msg
print("PASS: vbox, anchor, and rejection" if ok else "FAIL: UI layout")
sys.exit(0 if ok else 1)
PY
