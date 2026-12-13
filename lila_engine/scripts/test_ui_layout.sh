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
# v92 6.16: the PPM writer rasterizes the sprite draw list; bars + children must show.
night = "/tmp/lila_ui/night.ppm"
subprocess.run(["./compiler/target/release/lilac", "build", "demo/night_scene5.lila", "-o", "/tmp/lila_ui/night.libyte"], check=True, capture_output=True)
subprocess.run(["runtime/runner", "/tmp/lila_ui/night.libyte", "--frames", "61", "--ppm", night], check=True, capture_output=True)
raw = open(night, "rb").read()
toks = []; i = 0
while len(toks) < 4:
    while raw[i:i+1].isspace(): i += 1
    j = i
    while not raw[j:j+1].isspace(): j += 1
    toks.append(raw[i:j]); i = j
i += 1
pw, ph = int(toks[1]), int(toks[2]); pix = raw[i:]
def nonbg(x0, y0, x1, y1, thr=8):
    n = 0
    for y in range(y0, y1):
        for x in range(x0, x1):
            o = (y * pw + x) * 3
            if pix[o] > thr or pix[o+1] > thr or pix[o+2] > thr: n += 1
    return n
def diffbox(cx, cy, rad=8):
    n = 0
    for y in range(cy-rad, cy+rad):
        for x in range(cx-rad, cx+rad):
            o = (y*pw+x)*3; u = ((y-rad-2)*pw+x)*3
            if abs(pix[o]-pix[u]) > 10 or abs(pix[o+1]-pix[u+1]) > 10 or abs(pix[o+2]-pix[u+2]) > 10: n += 1
    return n
bar_px = nonbg(24, 200, 64, 210)
c1 = diffbox(162, 60); c2 = diffbox(284, 90)
print(f"PPM bar rect lit px = {bar_px} (expect 400)")
print(f"PPM child1 marker px = {c1}, child2 marker px = {c2} (expect > 0 each)")
anchor_px = sum(1 for y in range(224, 240) for x in range(304, 320)
                if pix[(y*pw+x)*3] > 200 and pix[(y*pw+x)*3+1] > 220 and pix[(y*pw+x)*3+2] > 230)
label_px = sum(1 for y in range(70, 100) for x in range(35, 120)
               if pix[(y*pw+x)*3] > 220 and pix[(y*pw+x)*3+1] > 220 and pix[(y*pw+x)*3+2] > 220)
print(f"PPM anchor marker px = {anchor_px}, glyph px for LEVEL 50% = {label_px}")
ok = ok and bar_px == 400 and c1 > 0 and c2 > 0 and anchor_px > 0 and label_px > 100
# empty and space labels must draw nothing in their label box
for t in ("", "   "):
    open("/tmp/lila_ui/lb.lila", "w").write(
        'game { title: "LB" width: 64 height: 32 wrap: false }\n'
        'entity C { x: fixed y: fixed vx: fixed vy: fixed }\n'
        f'text {{ #T: "{t}" }}\n'
        'fn init() { spawn C { x: 4.0, y: 4.0, vx: 0.0, vy: 0.0, size: 30, 8, label: #T }; }\n'
        'fn update() { }\nfn draw() { drawq(#orb, 2, 2, 0, 2, 0, 0x11223320); }\n')
    subprocess.run(["./compiler/target/release/lilac", "build", "/tmp/lila_ui/lb.lila", "-o", "/tmp/lila_ui/lb.libyte"], check=True, capture_output=True)
    subprocess.run(["runtime/runner", "/tmp/lila_ui/lb.libyte", "--frames", "2", "--ppm", "/tmp/lila_ui/lb.ppm"], check=True, capture_output=True)
    r2 = open("/tmp/lila_ui/lb.ppm", "rb").read()
    tk = []; j = 0
    while len(tk) < 4:
        while r2[j:j+1].isspace(): j += 1
        e = j
        while not r2[e:e+1].isspace(): e += 1
        tk.append(r2[j:e]); j = e
    j += 1
    lw, lh = int(tk[1]), int(tk[2]); lp = r2[j:]
    n = sum(1 for y in range(4, 14) for x in range(4, 40)
            if lp[(y*lw+x)*3] > 200 and lp[(y*lw+x)*3+1] > 200 and lp[(y*lw+x)*3+2] > 200)
    print(f"label {t!r}: {n} glyph px (expect 0)")
    ok = ok and n == 0
print("PASS: vbox/hbox sizes, named anchor, bars, rejection, PPM bar+children" if ok else "FAIL: UI layout")
sys.exit(0 if ok else 1)
PY
