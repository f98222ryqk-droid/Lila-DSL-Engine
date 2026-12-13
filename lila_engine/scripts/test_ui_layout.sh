#!/usr/bin/env bash
# v92 6.12 — sized containers, named anchors, progress bar fill.
# vbox (10,10) gap 5, sizes 10x8, 20x12, 6x4 -> y 10, 23, 40.
# hbox (100,10) gap 4, sizes 10, 7, none -> x 100, 114, 125.
# anchor 8 and anchor bottom_right -> both (792,592). Bars width 80 -> 0,40,80.
set -u
cd "$(dirname "$0")/.."
OUT=/tmp/lila_ui; mkdir -p "$OUT"
./compiler/target/release/lilac build demo/ui_layout.lila -o "$OUT/u.libyte" >/dev/null 2>&1 || { echo "FAIL: build"; exit 1; }
(cd "$OUT" && "$OLDPWD/runtime/runner" "$OUT/u.libyte" --frames 1 --probe) >"$OUT/run.txt" 2>&1 || { echo "FAIL: run"; exit 1; }
grep -E '^scene: |^ui: ' "$OUT/run.txt"
python3 - "$OUT/run.txt" <<'PY'
import re, sys, subprocess
txt = open(sys.argv[1]).read()
kids = {s: (int(x), int(y)) for s, x, y in re.findall(r"child type=0 slot=(\d+) local=\([^)]*\) world=\((-?\d+),(-?\d+)\)", txt)}
exp = {"1": (2560, 2560), "2": (2560, 5888), "3": (2560, 10240),
       "5": (2560, 76800), "6": (6656, 76800), "7": (15360, 76800),
       "9": (25600, 2560), "10": (29184, 2560), "11": (32000, 2560)}
ok = True
for s, e in exp.items():
    g = kids.get(s)
    lab = "vbox" if int(s) < 4 else ("hbox mixed" if int(s) < 8 else "hbox")
    print(f"{lab} child slot {s}: world {g} expected {e}")
    ok = ok and g == e
anchors = {s: (int(x), int(y)) for s, k, x, y in re.findall(r"ui: slot=(\d+) kind=(\d+) world=\((-?\d+),(-?\d+)\)", txt)}
a8, an = anchors.get("12"), anchors.get("13")
print(f"anchor 8 = {a8}, anchor bottom_right = {an}, equal = {a8 == an == (202752, 151552)}")
ok = ok and a8 == an == (202752, 151552)
widths = [int(w) for w in re.findall(r"kind=4 bar .* width_px=(-?\d+)", txt)]
counts = [int(n) for n in re.findall(r"kind=4 bar .* filled_px=(-?\d+)", txt)]
print(f"bar filled pixel widths = {widths}, expected [0, 40, 80]")
print(f"bar lit pixel counts = {counts}, expected [0, 400, 800]")
ok = ok and widths == [0, 40, 80] and counts == [0, 400, 800]
open("/tmp/lila_ui/bad.lila", "w").write('game { title: "BAD" width: 64 height: 64 wrap: false }\nentity C { x: fixed y: fixed }\nfn init() { spawn C { x: 0.0, y: 0.0, anchor: 99 }; }\nfn update() { }\nfn draw() { }\n')
r = subprocess.run(["./compiler/target/release/lilac", "build", "/tmp/lila_ui/bad.lila", "-o", "/tmp/lila_ui/bad.libyte"], capture_output=True, text=True)
msg = (r.stdout + r.stderr).strip().splitlines()[0] if (r.stdout + r.stderr).strip() else ""
print(f"rejection: {msg}")
ok = ok and r.returncode != 0 and "anchor must be 0..8 or a name" in msg
print("PASS: vbox/hbox sizes, named anchor, bars, rejection" if ok else "FAIL: UI layout")
sys.exit(0 if ok else 1)
PY
