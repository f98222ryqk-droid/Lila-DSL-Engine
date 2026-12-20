#!/usr/bin/env bash
# scripts/test_ui_controls.sh — Slice 2b: editor UI controls gate.
#
# Proves, through the real compiler (lilac) and native runner:
#   - demo/ui_kit.lila + demo/ui_kit.lilainput parse; layout rects for all six
#     controls at 64x48, 80x60 and 96x72 match the vbox/anchor math
#   - scroll container clamps at 0/mid/max with no overshoot for direct
#     scroll_to/scroll_by, wheel and pointer drag; --corrupt-ui-clamp lands
#     its notice first and the clamp check fails (anti-vacuous)
#   - text input: type, backspace, delete, caret moves, shift selection,
#     Enter submit, final string; single-line rejects newline, multiline keeps
#     it; both direct API checkpoints and action-driven demo typing
#   - dropdown open/close/item choice by pointer; slider exact 0/.25/.5/.75/1
#     steps by pointer and Enter increment; tabs click, key and gamepad pages
#   - focus order via named actions: Tab/Shift+Tab/arrows, gamepad d-pad and
#     stick; ring probe matches focus; PPM shows the ring on the focused
#     control only (exactly 74 yellow ring pixels)
#   - rich text: <color=#RRGGBB> and <b> parse; PPM proves orange pixels and
#     bolder glyph coverage; demo PPM is non-blank with >= 12 colour clusters
#   - UI state is OutArena only: changing UI scroll (sabotage) leaves the sim
#     state hash identical; existing state goldens (90/90 + 9/9) and render
#     gate (--strict ALL GREEN) hold
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/run"
PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at $LILAC"; exit 2; }
[ -x "$RUNNER" ] || { echo "FAIL: no runner at $RUNNER"; exit 2; }
[ -f "$ROOT/demo/ui_kit.lila" ] || { echo "FAIL: missing demo/ui_kit.lila"; exit 2; }
[ -f "$ROOT/demo/ui_kit.lilainput" ] || { echo "FAIL: missing demo/ui_kit.lilainput"; exit 2; }

cd "$TMP" || exit 2
# demo variants resolve input_map relative to the .lila file.
cp "$ROOT/demo/ui_kit.lilainput" "$TMP/ui_kit.lilainput"

run_to() { # log cart frames [runner args...]
    local log="$1" cart="$2" frames="$3"
    shift 3
    ( cd "$TMP/run" && rm -f game.wav && "$RUNNER" "$cart" --frames "$frames" "$@" ) >"$log" 2>&1
}
build() { # src out
    "$LILAC" build "$1" -o "$2" >"$TMP/build.log" 2>&1 || {
        echo "FAIL: build $1"; tail -10 "$TMP/build.log"; exit 1; }
}
field() { # log regex -> prints captured value
    python3 - "$1" "$2" <<'PY'
import re, sys
txt = open(sys.argv[1], encoding="utf-8", errors="replace").read()
m = re.search(sys.argv[2], txt, re.M)
print(m.group(1) if m else "MISSING")
PY
}

echo "== [1] files, docs, demo cart and input map"
if [ -s "$ROOT/docs/UI_CONTROLS.md" ] && [ -s "$ROOT/demo/ui_kit.lila" ] && [ -s "$ROOT/demo/ui_kit.lilainput" ]; then
    ok "demo/ui_kit.lila + demo/ui_kit.lilainput + docs/UI_CONTROLS.md exist"
else
    bad "demo cart, input map or docs/UI_CONTROLS.md missing"
fi
"$LILAC" input check "$ROOT/demo/ui_kit.lilainput" >"$TMP/input_check.log" 2>&1
if grep -q 'PASS: .*lilainput v1, 14 action(s), 28 binding(s)' "$TMP/input_check.log"; then
    ok "ui_kit input map parses: $(cat "$TMP/input_check.log")"
else
    bad "ui_kit input map rejected: $(cat "$TMP/input_check.log")"
fi
if grep -q 'dom_ui_focus\|action_just_pressed' "$ROOT/demo/ui_kit.lila" \
    && ! grep -q 'key_pressed\|key_released\|dom_input_key' "$ROOT/demo/ui_kit.lila"; then
    ok "demo navigation goes through named actions only (no raw key polling)"
else
    bad "demo uses raw keys or misses named actions"
fi
DEMO="$TMP/ui_kit.libyte"
build "$ROOT/demo/ui_kit.lila" "$DEMO"
ok "demo builds to $(stat -c '%s' "$DEMO") B"

echo "== [2] layout math at 64x48, 80x60 and 96x72"
for sz in "64 48" "80 60" "96 72"; do
    set -- $sz
    w="$1"; h="$2"
    sed "s/width: 64  height: 48/width: $w  height: $h/" "$ROOT/demo/ui_kit.lila" >"$TMP/v$w.lila"
    build "$TMP/v$w.lila" "$TMP/v$w.libyte"
    run_to "$TMP/layout_$w.log" "$TMP/v$w.libyte" 1 --probe
done
if python3 - "$TMP/layout_64.log" "$TMP/layout_80.log" "$TMP/layout_96.log" <<'PY'
import re, sys
# vbox at (2,2), gap 2:
#   select y=2; scroll y=2+7+2=11; text y=11+9+2=22;
#   rich y=22+7+2=31; tabs y=31+7+2=40
# slider: anchor center => x=W/2, y=H/2, size 20x4
sizes = [(64, 48, sys.argv[1]), (80, 60, sys.argv[2]), (96, 72, sys.argv[3])]
expected_names = ["select", "scroll", "text", "rich", "tabs", "slider"]
base = {
    "select": (2, 2, 28, 7),
    "scroll": (2, 11, 28, 9),
    "text": (2, 22, 28, 7),
    "rich": (2, 31, 28, 7),
    "tabs": (2, 40, 28, 6),
}
all_ok = True
for (W, H, path) in sizes:
    txt = open(path).read()
    rows = {}
    for m in re.finditer(r"^ui: id=(\d+) kind=\d+ name=(\w+) rect=\(([-\d.]+),([-\d.]+),([-\d.]+),([-\d.]+)\)", txt, re.M):
        rows[m.group(2)] = tuple(float(x) for x in m.groups()[2:])
    exp = dict(base)
    exp["slider"] = (W // 2, H // 2, 20, 4)
    for name in expected_names:
        got = rows.get(name)
        want = exp[name]
        good = got is not None and all(abs(g - w) < 0.01 for g, w in zip(got, want))
        print(f"layout {W}x{H} {name:6s} expected={want} actual={got} {'OK' if good else 'BAD'}")
        all_ok = all_ok and good
sys.exit(0 if all_ok else 1)
PY
then
    ok "layout rects match vbox/anchor math at all 3 window sizes"
else
    bad "layout rects differ from expected vbox/anchor math"
fi

echo "== [3] scroll container clamp, wheel and drag"
cat >"$TMP/scroll_api.lila" <<'LILA'
game { title: "SCROLL-API"  width: 64  height: 48  wrap: false  capacity { entities: 16 } }
text { #scroll_txt: "ONE|TWO|THREE|FOUR|FIVE|SIX" }
entity Cell { x: fixed  y: fixed  vx: fixed  vy: fixed }
fn init() {
  let col = spawn Cell { x: 2.0, y: 2.0, vbox: 0 };
  spawn Cell { x: 0.0, y: 0.0, parent: col, size: 28, 9, control: 1, ctl_id: 0 };
  str_clear(0);
  str_set(0, #scroll_txt);
  call dom_ui_set_scroll(0, 48.0, 1);
}
fn update() {
  let f = frame();
  if (f == 0) { call dom_ui_scroll_to(0, -10.0); }
  else if (f == 1) { call dom_ui_scroll_to(0, 19.5); }
  else if (f == 2) { call dom_ui_scroll_to(0, 100.0); }
  else if (f == 3) { call dom_ui_scroll_by(0, 100.0); }
  else if (f == 4) { call dom_ui_scroll_by(0, -100.0); }
  else if (f == 5) { call dom_ui_pointer(10.0, 6.0, 0); call dom_ui_wheel(100.0); }
  else if (f == 6) { call dom_ui_wheel(-100.0); }
  else if (f == 7) { call dom_ui_pointer(10.0, 6.0, 1); }
  else if (f == 8) { call dom_ui_pointer(10.0, 100.0, 1); }
  else if (f == 9) { call dom_ui_pointer(10.0, -100.0, 1); }
  else if (f == 10) { call dom_ui_pointer(10.0, -100.0, 0); }
}
fn draw() { call dom_ui_draw(); }
LILA
build "$TMP/scroll_api.lila" "$TMP/scroll_api.libyte"
cat >"$TMP/scroll_verdict.py" <<'PY'
import re, sys
log, exp_s, label = sys.argv[1], sys.argv[2], sys.argv[3]
txt = open(log).read()
m = re.search(r"^ui: id=0 kind=1 name=scroll rect=\(([-\d.]+),([-\d.]+),([-\d.]+),([-\d.]+)\) scroll=([-\d.]+) max=([-\d.]+) content=([-\d.]+) scrollbar=(\d+)", txt, re.M)
if not m:
    print(f"{label}: MISSING scroll row"); sys.exit(1)
rx,ry,rw,rh,scroll,mx,content,sb = map(float, m.groups())
exp = float(exp_s)
good = abs(scroll - exp) < 1e-4 and abs(rx-2)<.01 and abs(ry-2)<.01 and abs(rw-28)<.01 and abs(rh-9)<.01 and abs(mx-39)<.01 and 0.0 <= scroll <= mx + 1e-4
print(f"{label}: scroll={scroll:.4f} max={mx:.4f} expected={exp:.4f} {'OK' if good else 'BAD'}")
sys.exit(0 if good else 1)
PY
SC_LABELS=(
  "clamp low: scroll_to(-10)->0"
  "mid: scroll_to(19.5)"
  "clamp high: scroll_to(100)->39"
  "overshoot: scroll_by(+100) stays 39"
  "back: scroll_by(-100)->0"
  "wheel(+100)->39"
  "wheel(-100)->0"
  "drag start at y=6"
  "drag down to y=100 clamps to 0"
  "drag up to y=-100 clamps to 39"
  "drag release stays 39"
)
SC_EXP=(0 19.5 39 39 0 39 0 0 0 39 39)
sc_all=1
for i in "${!SC_EXP[@]}"; do
    n=$((i + 1))
    run_to "$TMP/sc_$n.log" "$TMP/scroll_api.libyte" "$n" --probe
    if python3 "$TMP/scroll_verdict.py" "$TMP/sc_$n.log" "${SC_EXP[$i]}" "${SC_LABELS[$i]}"; then :; else sc_all=0; fi
done
if [ "$sc_all" = 1 ]; then
    ok "scroll clamps at 0/mid/39 for direct, wheel and drag moves (no overshoot)"
else
    bad "scroll clamp/wheel/drag mismatch"
fi
run_to "$TMP/sc_sab.log" "$TMP/scroll_api.libyte" 1 --corrupt-ui-clamp --probe
if grep -q '^SABOTAGE ui-clamp landed$' "$TMP/sc_sab.log" \
    && ! python3 "$TMP/scroll_verdict.py" "$TMP/sc_sab.log" 0 "sabotage clamp (must fail)" >"$TMP/sc_sab_check.log"; then
    ok "anti-vacuous: 'SABOTAGE ui-clamp landed' printed first; clamp check fails (scroll=-10 != 0)"
else
    bad "anti-vacuous ui-clamp sabotage did not land or clamp check still passed"
fi

echo "== [4] text input: type, caret, delete, selection, submit, final string"
cat >"$TMP/text_api.lila" <<'LILA'
game { title: "TEXT-API"  width: 64  height: 48  wrap: false  capacity { entities: 16 } }
entity Cell { x: fixed  y: fixed  vx: fixed  vy: fixed }
fn init() {
  let col = spawn Cell { x: 2.0, y: 2.0, vbox: 2 };
  spawn Cell { x: 0.0, y: 0.0, parent: col, size: 28, 7, control: 2, ctl_id: 0 };
  spawn Cell { x: 0.0, y: 0.0, parent: col, size: 28, 8, control: 2, ctl_id: 1 };
  str_clear(0);
  str_clear(1);
  call dom_ui_set_text(0, 0, 0);
  call dom_ui_set_text(1, 1, 1);
}
fn update() {
  let f = frame();
  if (f == 0) {
    call dom_ui_text_char(0, 65);
    call dom_ui_text_char(0, 10);
    call dom_ui_text_char(1, 65);
    call dom_ui_text_char(1, 10);
  } else if (f == 1) {
    call dom_ui_text_char(0, 66);
    call dom_ui_text_char(1, 66);
  } else if (f == 2) {
    call dom_ui_text_char(0, 67);
    call dom_ui_text_char(1, 67);
  } else if (f == 3) {
    call dom_ui_text_key(0, 1);
    call dom_ui_text_key(1, 4);
  } else if (f == 4) {
    call dom_ui_text_key(0, 3);
    call dom_ui_text_key(1, 1);
  } else if (f == 5) {
    call dom_ui_text_key(0, 2);
    call dom_ui_text_key(1, 1);
  } else if (f == 6) {
    call dom_ui_text_key(0, 4);
    call dom_ui_text_char(1, 66);
  } else if (f == 7) {
    call dom_ui_text_key(0, 5);
  } else if (f == 8) {
    call dom_ui_text_key(0, 4);
  } else if (f == 9) {
    call dom_ui_text_char(0, 88);
  } else if (f == 10) {
    call dom_ui_text_shift(0, 1);
  } else if (f == 11) {
    call dom_ui_text_key(0, 3);
  } else if (f == 12) {
    call dom_ui_text_shift(0, 0);
  } else if (f == 13) {
    call dom_ui_text_char(0, 90);
  } else if (f == 14) {
    call dom_ui_text_shift(0, 1);
  } else if (f == 15) {
    call dom_ui_text_key(0, 4);
  } else if (f == 16) {
    call dom_ui_text_key(0, 1);
  } else if (f == 17) {
    call dom_ui_text_key(0, 7);
    call dom_ui_text_key(1, 7);
  }
}
fn draw() { call dom_ui_draw(); }
LILA
build "$TMP/text_api.lila" "$TMP/text_api.libyte"
text_has() { # log substring label
    if python3 -c 'import sys;sys.exit(0 if sys.argv[2] in open(sys.argv[1], encoding="utf-8", errors="replace").read() else 1)' "$1" "$2"; then
        ok "$3"
    else
        bad "$3 -- expected substring not found: $(printf '%q' "$2")"
    fi
}
run_to "$TMP/txt_2.log" "$TMP/text_api.libyte" 2 --probe
text_has "$TMP/txt_2.log" "ui: id=0 kind=2 name=text rect=(2.00,2.00,28.00,7.00) text=AB len=2 caret=2 sel=0 submitted=0 multiline=0" "text API: single-line rejects newline, accepts AB"
text_has "$TMP/txt_2.log" "ui: id=1 kind=2 name=text rect=(2.00,11.00,28.00,8.00) text=A
B len=3 caret=3 sel=0 submitted=0 multiline=1" "text API: multiline accepts embedded newline (A\\nB, len=3)"
run_to "$TMP/txt_6.log" "$TMP/text_api.libyte" 6 --probe
text_has "$TMP/txt_6.log" "ui: id=0 kind=2 name=text rect=(2.00,2.00,28.00,7.00) text=A len=1 caret=1 sel=0 submitted=0 multiline=0" "text API: backspace, caret left, delete leave A caret=1"
run_to "$TMP/txt_14.log" "$TMP/text_api.libyte" 14 --probe
text_has "$TMP/txt_14.log" "ui: id=0 kind=2 name=text rect=(2.00,2.00,28.00,7.00) text=AZ len=2 caret=2 sel=0 submitted=0 multiline=0" "text API: shift selection left then typing Z replaces it"
run_to "$TMP/txt_18.log" "$TMP/text_api.libyte" 18 --probe
text_has "$TMP/txt_18.log" "ui: id=0 kind=2 name=text rect=(2.00,2.00,28.00,7.00) text=A len=1 caret=1 sel=0 submitted=1 multiline=0" "text API: single-line final A, submitted=1 (polled value)"
text_has "$TMP/txt_18.log" "ui: id=1 kind=2 name=text rect=(2.00,11.00,28.00,8.00) text=A
B len=3 caret=3 sel=0 submitted=1 multiline=1" "text API: multiline final A\\nB, submitted=1"

# Action-driven typing through ui_kit.lila (type/backspace/caret/delete/selection/submit).
cat >"$TMP/text_keys.txt" <<'KEYS'
0 Tab down
1 Tab up
2 Tab down
3 Tab up
4 KeyA down
5 KeyA up
6 KeyB down
7 KeyB up
8 KeyC down
9 KeyC up
10 Backspace down
11 Backspace up
12 ArrowLeft down
13 ArrowLeft up
14 KeyD down
15 KeyD up
16 KeyA down
17 KeyA up
18 ShiftLeft down
19 ArrowLeft down
20 ArrowLeft up
21 ShiftLeft up
22 KeyD down
23 KeyD up
24 KeyB down
25 KeyB up
26 Enter down
27 Enter up
KEYS
run_to "$TMP/tk10.log" "$DEMO" 10 --keys "$TMP/text_keys.txt" --probe
text_has "$TMP/tk10.log" "name=text rect=(2.00,22.00,28.00,7.00) text=ABC len=3 caret=3 sel=0 submitted=0 multiline=0" "demo actions: Tab Tab focuses text, KeyA/B/C types ABC"
run_to "$TMP/tk13.log" "$DEMO" 13 --keys "$TMP/text_keys.txt" --probe
text_has "$TMP/tk13.log" "name=text rect=(2.00,22.00,28.00,7.00) text=AB len=2 caret=1 sel=0 submitted=0 multiline=0" "demo actions: Backspace removes C, ArrowLeft moves caret to 1"
run_to "$TMP/tk15.log" "$DEMO" 15 --keys "$TMP/text_keys.txt" --probe
text_has "$TMP/tk15.log" "name=text rect=(2.00,22.00,28.00,7.00) text=A len=1 caret=1 sel=0 submitted=0 multiline=0" "demo actions: KeyD delete at caret removes B"
run_to "$TMP/tk22.log" "$DEMO" 22 --keys "$TMP/text_keys.txt" --probe
text_has "$TMP/tk22.log" "name=text rect=(2.00,22.00,28.00,7.00) text=AA len=2 caret=1 sel=1 submitted=0 multiline=0" "demo actions: Shift+ArrowLeft selects 1 char (sel=1)"
run_to "$TMP/tk29.log" "$DEMO" 29 --keys "$TMP/text_keys.txt" --probe
text_has "$TMP/tk29.log" "name=text rect=(2.00,22.00,28.00,7.00) text=AB len=2 caret=2 sel=0 submitted=1 multiline=0" "demo actions: selection delete, type, Enter submit -> final AB, submitted=1"

echo "== [5] dropdown, slider steps and tabs"
cat >"$TMP/ctl_api.lila" <<'LILA'
game { title: "CTL-API"  width: 64  height: 48  wrap: false  capacity { entities: 16 } }
text { #sel_items: "ALPHA|BETA|GAMMA", #tab_items: "A=RED|B=GREEN|C=BLUE" }
entity Cell { x: fixed  y: fixed  vx: fixed  vy: fixed }
fn init() {
  let col = spawn Cell { x: 2.0, y: 2.0, vbox: 0 };
  spawn Cell { x: 0.0, y: 0.0, parent: col, size: 28, 7, control: 4, ctl_id: 0 };
  let col2 = spawn Cell { x: 2.0, y: 12.0, vbox: 0 };
  spawn Cell { x: 0.0, y: 0.0, parent: col2, size: 28, 6, control: 6, ctl_id: 2 };
  spawn Cell { x: 0.0, y: 0.0, anchor: center, size: 20, 4, control: 5, ctl_id: 1 };
  str_clear(0);
  str_set(0, #sel_items);
  str_clear(1);
  str_set(1, #tab_items);
  call dom_ui_set_select(0, 0, 1);
  call dom_ui_set_slider(1, 0.25, 0.25);
  call dom_ui_set_tabs(2, 1, 0);
}
fn update() {
  let f = frame();
  if (f == 1) { call dom_ui_pointer(10.0, 5.0, 1); }
  else if (f == 2) { call dom_ui_pointer(10.0, 5.0, 0); }
  else if (f == 3) { call dom_ui_pointer(10.0, 26.0, 1); }
  else if (f == 4) { call dom_ui_pointer(10.0, 26.0, 0); }
  else if (f == 5) { call dom_ui_pointer(10.0, 5.0, 1); }
  else if (f == 6) { call dom_ui_pointer(10.0, 5.0, 0); }
  else if (f == 7) { call dom_ui_pointer(10.0, 5.0, 1); }
  else if (f == 8) { call dom_ui_pointer(10.0, 5.0, 0); }
  else if (f == 9) { call dom_ui_pointer(32.0, 26.0, 1); }
  else if (f == 10) { call dom_ui_pointer(32.0, 26.0, 0); }
  else if (f == 11) { call dom_ui_pointer(37.0, 26.0, 1); }
  else if (f == 12) { call dom_ui_pointer(37.0, 26.0, 0); }
  else if (f == 13) { call dom_ui_pointer(42.0, 26.0, 1); }
  else if (f == 14) { call dom_ui_pointer(42.0, 26.0, 0); }
  else if (f == 15) { call dom_ui_pointer(47.0, 26.0, 1); }
  else if (f == 16) { call dom_ui_pointer(47.0, 26.0, 0); }
  else if (f == 17) { call dom_ui_pointer(51.9, 26.0, 1); }
  else if (f == 18) { call dom_ui_pointer(51.9, 26.0, 0); }
  else if (f == 19) { call dom_ui_pointer(26.0, 15.0, 1); }
  else if (f == 20) { call dom_ui_pointer(26.0, 15.0, 0); }
  else if (f == 21) { call dom_ui_pointer(16.0, 15.0, 1); }
  else if (f == 22) { call dom_ui_pointer(16.0, 15.0, 0); }
  else if (f == 23) { call dom_ui_tab_step(2, 1); }
}
fn draw() { call dom_ui_draw(); }
LILA
build "$TMP/ctl_api.lila" "$TMP/ctl_api.libyte"
ctl_has() { # frames substring label
    run_to "$TMP/ctl_$1.log" "$TMP/ctl_api.libyte" "$1" --probe
    if grep -Fq -- "$2" "$TMP/ctl_$1.log"; then ok "$3"; else bad "$3 -- missing '$2'"; fi
}
ctl_has 2 "name=select rect=(2.00,2.00,28.00,7.00) open=1 selected=1" "dropdown: pointer opens on control rect (open=1)"
ctl_has 4 "name=select rect=(2.00,2.00,28.00,7.00) open=0 selected=2" "dropdown: click list row 2 chooses GAMMA and closes (selected=2)"
ctl_has 6 "name=select rect=(2.00,2.00,28.00,7.00) open=1 selected=2" "dropdown: reopens showing GAMMA"
ctl_has 8 "name=select rect=(2.00,2.00,28.00,7.00) open=0 selected=2" "dropdown: click on own rect closes without changing item"
ctl_has 10 "name=slider rect=(32.00,24.00,20.00,4.00) value=0.000000 step=0.250000" "slider: x=rect.x -> step 0/4 = 0.000000"
ctl_has 12 "name=slider rect=(32.00,24.00,20.00,4.00) value=0.250000 step=0.250000" "slider: 1/4 -> value=0.250000"
ctl_has 14 "name=slider rect=(32.00,24.00,20.00,4.00) value=0.500000 step=0.250000" "slider: 2/4 -> value=0.500000"
ctl_has 16 "name=slider rect=(32.00,24.00,20.00,4.00) value=0.750000 step=0.250000" "slider: 3/4 -> value=0.750000"
ctl_has 18 "name=slider rect=(32.00,24.00,20.00,4.00) value=1.000000 step=0.250000" "slider: right edge -> value=1.000000"
ctl_has 20 "name=tabs rect=(2.00,12.00,28.00,6.00) tab=2 pages=3 page=BLUE" "tabs: click third tab shows BLUE page"
ctl_has 22 "name=tabs rect=(2.00,12.00,28.00,6.00) tab=1 pages=3 page=GREEN" "tabs: click second tab shows GREEN page"
ctl_has 25 "name=tabs rect=(2.00,12.00,28.00,6.00) tab=2 pages=3 page=BLUE" "tabs: tab_step(+1) moves GREEN -> BLUE"

printf '0 KeyE down\n1 KeyE up\n' >"$TMP/tabe.txt"
run_to "$TMP/tabe.log" "$DEMO" 2 --keys "$TMP/tabe.txt" --probe
if grep -Fq "name=tabs rect=(2.00,40.00,28.00,6.00) tab=1 pages=3 page=GREEN" "$TMP/tabe.log"; then
    ok "tabs keyboard action ui_tab_next (KeyE) shows GREEN"
else
    bad "tabs keyboard next action failed"
fi
printf '0 KeyQ down\n1 KeyQ up\n' >"$TMP/tabq.txt"
run_to "$TMP/tabq.log" "$DEMO" 2 --keys "$TMP/tabq.txt" --probe
if grep -Fq "name=tabs rect=(2.00,40.00,28.00,6.00) tab=2 pages=3 page=BLUE" "$TMP/tabq.log"; then
    ok "tabs keyboard action ui_tab_prev (KeyQ) wraps RED -> BLUE"
else
    bad "tabs keyboard prev action failed"
fi
cat >"$TMP/slider_acc.txt" <<'KEYS'
0 ShiftLeft down
0 Tab down
1 Tab up
1 ShiftLeft up
2 Enter down
3 Enter up
KEYS
run_to "$TMP/sacc.log" "$DEMO" 4 --keys "$TMP/slider_acc.txt" --probe
if grep -Fq "ui: frame=4 focus=5 ring=5" "$TMP/sacc.log" \
    && grep -Fq "name=slider rect=(32.00,24.00,20.00,4.00) value=0.500000 step=0.250000" "$TMP/sacc.log"; then
    ok "slider: Shift+Tab focuses slider (5), Enter accept adds one step .25 -> .50"
else
    bad "slider accept step failed"
fi

echo "== [6] focus graph via named actions and visible ring"
printf '0 Tab down\n1 Tab up\n2 Tab down\n3 Tab up\n4 Tab down\n5 Tab up\n6 Tab down\n7 Tab up\n8 Tab down\n9 Tab up\n' >"$TMP/tabs5.txt"
TAB_EXP=(1 2 4 5 0)
TAB_LABELS=("select->scroll" "scroll->text (skips rich)" "text->tabs" "tabs->slider" "slider wraps to select")
tab_all=1
for i in 0 1 2 3 4; do
    n=$((i * 2 + 1))
    run_to "$TMP/tab_$n.log" "$DEMO" "$n" --keys "$TMP/tabs5.txt" --probe
    got=$(field "$TMP/tab_$n.log" '^ui: frame=\d+ focus=(-?\d+) ring=(-?\d+)')
    focus=$(field "$TMP/tab_$n.log" '^ui: frame=\d+ focus=(-?\d+) ring=')
    ring=$(field "$TMP/tab_$n.log" '^ui: frame=\d+ focus=-?\d+ ring=(-?\d+)')
    if [ "$focus" = "${TAB_EXP[$i]}" ] && [ "$ring" = "$focus" ]; then
        echo "focus Tab step $((i+1)): focus=$focus ring=$ring expected=${TAB_EXP[$i]} (${TAB_LABELS[$i]}) OK"
    else
        echo "focus Tab step $((i+1)): focus=$focus ring=$ring expected=${TAB_EXP[$i]} BAD"
        tab_all=0
    fi
done
if [ "$tab_all" = 1 ]; then ok "focus order Tab: 0->1->2->4->5->0 with ring==focus"; else bad "focus order Tab mismatch"; fi
printf '0 ShiftLeft down\n0 Tab down\n1 Tab up\n1 ShiftLeft up\n' >"$TMP/shifttab.txt"
run_to "$TMP/st_start.log" "$DEMO" 2 --keys "$TMP/shifttab.txt" --probe
if grep -Fq "ui: frame=2 focus=5 ring=5" "$TMP/st_start.log"; then
    ok "focus order Shift+Tab: select(0) wraps backward to slider(5), ring=5"
else
    bad "Shift+Tab from select did not wrap to 5"
fi
printf '0 Tab down\n1 Tab up\n2 Tab down\n3 Tab up\n4 ShiftLeft down\n4 Tab down\n5 Tab up\n5 ShiftLeft up\n' >"$TMP/shifttab2.txt"
run_to "$TMP/st_mid.log" "$DEMO" 6 --keys "$TMP/shifttab2.txt" --probe
if grep -Fq "ui: frame=6 focus=1 ring=1" "$TMP/st_mid.log"; then
    ok "focus order Shift+Tab: from text(2) backward to scroll(1), ring=1"
else
    bad "Shift+Tab from text did not go to 1"
fi
for pair in "ArrowLeft:5" "ArrowRight:1" "ArrowUp:5" "ArrowDown:1"; do
    key="${pair%%:*}"; want="${pair##*:}"
    printf '0 %s down\n1 %s up\n' "$key" "$key" >"$TMP/arr.txt"
    run_to "$TMP/arr_$key.log" "$DEMO" 2 --keys "$TMP/arr.txt" --probe
    focus=$(field "$TMP/arr_$key.log" '^ui: frame=\d+ focus=(-?\d+) ring=')
    ring=$(field "$TMP/arr_$key.log" '^ui: frame=\d+ focus=-?\d+ ring=(-?\d+)')
    if [ "$focus" = "$want" ] && [ "$ring" = "$focus" ]; then
        echo "focus $key: focus=$focus ring=$ring expected=$want OK"
        ok "arrow action moves focus ($key -> $want)"
    else
        echo "focus $key: focus=$focus ring=$ring expected=$want BAD"
        bad "arrow action $key mismatch"
    fi
done

mkdev() { # button-mask ax0 ax1 -> 23-word line
    python3 -c 'import sys;b=int(sys.argv[1]);ax0=int(sys.argv[2]);ax1=int(sys.argv[3]);w=[0,0,0,b,ax0,ax1,0,0]+[0]*15;print(" ".join(map(str,w)))' "$1" "${2:-0}" "${3:-0}"
}
pad_focus() { # label mask ax0 ax1 want_focus
    mkdev "$2" "${3:-0}" "${4:-0}" >"$TMP/dev.txt"
    run_to "$TMP/pad_$1.log" "$DEMO" 1 --device "$TMP/dev.txt" --probe
    focus=$(field "$TMP/pad_$1.log" '^ui: frame=\d+ focus=(-?\d+) ring=')
    ring=$(field "$TMP/pad_$1.log" '^ui: frame=\d+ focus=-?\d+ ring=(-?\d+)')
    if [ "$focus" = "$5" ] && [ "$ring" = "$focus" ]; then
        echo "gamepad $1: focus=$focus ring=$ring expected=$5 OK"
        ok "gamepad action $1 moves focus to $5 (ring=$ring)"
    else
        echo "gamepad $1: focus=$focus ring=$ring expected=$5 BAD"
        bad "gamepad action $1 mismatch"
    fi
}
pad_focus dpad_right 32768 0 0 1
pad_focus dpad_left 16384 0 0 5
pad_focus dpad_down 8192 0 0 1
pad_focus stick_right 0 256 0 1
pad_focus stick_left 0 -256 0 5
pad_focus stick_down 0 0 256 1
# gamepad a accept opens/closes the focused dropdown; rb/lb switch tabs.
python3 -c 'w=[0]*23;w[3]=1;print(" ".join(map(str,w)))' >"$TMP/down_a.txt"
python3 -c 'w=[0]*23;print(" ".join(map(str,w)))' >"$TMP/zero.txt"
cat "$TMP/down_a.txt" >"$TMP/a_open.txt"
run_to "$TMP/a_open.log" "$DEMO" 1 --device "$TMP/a_open.txt" --probe
if grep -Fq "name=select rect=(2.00,2.00,28.00,7.00) open=1 selected=1" "$TMP/a_open.log"; then
    ok "gamepad a accept action opens focused dropdown"
else
    bad "gamepad a accept did not open dropdown"
fi
cat "$TMP/down_a.txt" "$TMP/zero.txt" "$TMP/down_a.txt" >"$TMP/a_toggle.txt"
run_to "$TMP/a_close.log" "$DEMO" 3 --device "$TMP/a_toggle.txt" --probe
if grep -Fq "name=select rect=(2.00,2.00,28.00,7.00) open=0 selected=1" "$TMP/a_close.log"; then
    ok "gamepad a accept action toggles focused dropdown closed again"
else
    bad "gamepad a accept did not close dropdown"
fi
mkdev 32 >"$TMP/dev_rb.txt"
run_to "$TMP/rb.log" "$DEMO" 1 --device "$TMP/dev_rb.txt" --probe
if grep -Fq "name=tabs rect=(2.00,40.00,28.00,6.00) tab=1 pages=3 page=GREEN" "$TMP/rb.log"; then
    ok "gamepad rb action ui_tab_next shows GREEN"
else
    bad "gamepad rb tab action failed"
fi
mkdev 16 >"$TMP/dev_lb.txt"
run_to "$TMP/lb.log" "$DEMO" 1 --device "$TMP/dev_lb.txt" --probe
if grep -Fq "name=tabs rect=(2.00,40.00,28.00,6.00) tab=2 pages=3 page=BLUE" "$TMP/lb.log"; then
    ok "gamepad lb action ui_tab_prev wraps to BLUE"
else
    bad "gamepad lb tab action failed"
fi

echo "== [7] rendered PPM: non-blank clusters, ring on focused control only, rich tags"
run_to "$TMP/ppm_demo.log" "$DEMO" 2 --ppm "$TMP/demo.ppm" --probe
printf '0 Tab down\n1 Tab up\n2 Tab down\n3 Tab up\n' >"$TMP/ftab.txt"
run_to "$TMP/ppm_text.log" "$DEMO" 4 --keys "$TMP/ftab.txt" --ppm "$TMP/text.ppm" --probe
cat >"$TMP/ppm_check.py" <<'PY'
import sys
from collections import Counter
def read(p):
    raw = open(p, "rb").read()
    toks = []; i = 0
    while len(toks) < 4:
        while raw[i:i+1].isspace(): i += 1
        j = i
        while not raw[j:j+1].isspace(): j += 1
        toks.append(raw[i:j]); i = j
    i += 1
    return int(toks[1]), int(toks[2]), raw[i:]
p1, p2 = sys.argv[1], sys.argv[2]
w, h, pix = read(p1)
assert (w, h) == (64, 48) and len(pix) == 64 * 48 * 3, "bad ppm size"
clusters = set()
bg = pix[0:3]
nonbg = 0
for o in range(0, len(pix), 3):
    r, g, b = pix[o], pix[o+1], pix[o+2]
    clusters.add((r // 32, g // 32, b // 32))
    if (r, g, b) != tuple(bg): nonbg += 1
cluster_n = len(clusters)
def px(p, x, y):
    o = (y * 64 + x) * 3
    return p[o], p[o+1], p[o+2]
def count(p, fn, x0, y0, x1, y1):
    return sum(1 for y in range(y0, y1) for x in range(x0, x1) if fn(*px(p, x, y)))
yellow = lambda r, g, b: r > 240 and g > 200 and b < 10
orange = lambda r, g, b: r > 220 and 110 < g < 170 and b < 20
cyan = lambda r, g, b: r < 80 and g > 200 and b > 220
magenta = lambda r, g, b: r > 190 and g < 110 and b > 190
white = lambda r, g, b: r > 220 and g > 220 and b > 220
sel_y = count(pix, yellow, 0, 0, 31, 11)
scr_y = count(pix, yellow, 0, 10, 31, 21)
rich_o = count(pix, orange, 0, 30, 31, 39)
rich_w = count(pix, white, 0, 30, 31, 39)
scr_c = count(pix, cyan, 0, 10, 31, 21)
sli_m = count(pix, magenta, 31, 23, 53, 29)
all_w = count(pix, white, 0, 0, 64, 48)
print(f"demo PPM 64x48: nonbg={nonbg} clusters32={cluster_n} (floor 12), yellow={count(pix, yellow,0,0,64,48)} orange={count(pix, orange,0,0,64,48)} cyan={scr_c} magenta={sli_m} white={all_w}")
print(f"demo PPM focus select: ring yellow select={sel_y} expected 74, scroll={scr_y} expected 0")
ok1 = nonbg > 500 and cluster_n >= 12 and sel_y == 74 and scr_y == 0 and rich_o >= 20 and rich_w >= 20 and scr_c >= 30 and sli_m >= 4 and all_w >= 80
ok1 = ok1 and count(pix, yellow, 0, 0, 64, 48) == 74
w2, h2, pix2 = read(p2)
sel_y2 = count(pix2, yellow, 0, 0, 31, 11)
txt_y2 = count(pix2, yellow, 0, 21, 31, 30)
tot_y2 = count(pix2, yellow, 0, 0, 64, 48)
print(f"demo PPM focus text: ring yellow text={txt_y2} expected 74, select={sel_y2} expected 0, total={tot_y2}")
ok2 = (w2, h2) == (64, 48) and txt_y2 == 74 and sel_y2 == 0 and tot_y2 == 74
sys.exit(0 if ok1 and ok2 else 1)
PY
if python3 "$TMP/ppm_check.py" "$TMP/demo.ppm" "$TMP/text.ppm"; then
    ok "demo PPM non-blank: >= 12 colour clusters, widgets painted, ring exactly on focused control (74 px)"
else
    bad "demo PPM cluster/ring/widget pixel check failed"
fi
cat >"$TMP/rich_api.lila" <<'LILA'
game { title: "RICH-API"  width: 64  height: 48  wrap: false  capacity { entities: 16 } }
text { #plain: "H", #bold: "<b>H</b>", #colored: "<color=#FF8800>HI</color>" }
entity Cell { x: fixed  y: fixed  vx: fixed  vy: fixed }
fn init() {
  let col = spawn Cell { x: 2.0, y: 2.0, vbox: 2 };
  spawn Cell { x: 0.0, y: 0.0, parent: col, size: 28, 7, control: 3, ctl_id: 0 };
  spawn Cell { x: 0.0, y: 0.0, parent: col, size: 28, 7, control: 3, ctl_id: 1 };
  spawn Cell { x: 0.0, y: 0.0, parent: col, size: 28, 7, control: 3, ctl_id: 2 };
  str_clear(0); str_set(0, #plain);
  str_clear(1); str_set(1, #bold);
  str_clear(2); str_set(2, #colored);
  call dom_ui_set_rich(0, 0);
  call dom_ui_set_rich(1, 1);
  call dom_ui_set_rich(2, 2);
}
fn update() { }
fn draw() { call dom_ui_draw(); }
LILA
build "$TMP/rich_api.lila" "$TMP/rich_api.libyte"
run_to "$TMP/rich.log" "$TMP/rich_api.libyte" 2 --ppm "$TMP/rich.ppm" --probe
cat >"$TMP/rich_check.py" <<'PY'
import sys
raw = open(sys.argv[1], "rb").read()
pix = raw[raw.index(b"255\n") + 4:]
def cnt(fn, y0, y1):
    return sum(1 for y in range(y0, y1) for x in range(2, 30) if fn(*pix[(y*64+x)*3:(y*64+x)*3+3]))
white = lambda r, g, b: r > 200 and g > 200 and b > 200
orange = lambda r, g, b: r > 220 and 110 < g < 170 and b < 20
plain = cnt(white, 2, 9)
bold = cnt(white, 11, 18)
col_o = cnt(orange, 20, 27)
col_w = cnt(white, 20, 27)
print(f"rich PPM: plain H white={plain}, <b>H</b> white={bold} (bold>plain), color=#FF8800 HI orange={col_o} white={col_w}")
sys.exit(0 if bold > plain and col_o >= 20 and col_w == 0 else 1)
PY
if python3 "$TMP/rich_check.py" "$TMP/rich.ppm"; then
    ok "rich text tags: <b> doubles glyph coverage; <color=#FF8800> paints orange only"
else
    bad "rich text bold/color pixel check failed"
fi

echo "== [8] UI state stays out of the hashed sim state"
run_to "$TMP/hash_norm.log" "$TMP/scroll_api.libyte" 1 --probe
run_to "$TMP/hash_sab.log" "$TMP/scroll_api.libyte" 1 --corrupt-ui-clamp --probe
if python3 - "$TMP/hash_norm.log" "$TMP/hash_sab.log" <<'PY'
import re, sys
def h(p):
    t = open(p).read()
    m = re.search(r"^simroot: frame=1 .* full=([0-9A-F]+)", t, re.M)
    return m.group(1) if m else "MISSING"
def sc(p):
    t = open(p).read()
    m = re.search(r"^ui: id=0 .* scroll=([-\d.]+)", t, re.M)
    return m.group(1) if m else "MISSING"
a, b = h(sys.argv[1]), h(sys.argv[2])
sa, sb = sc(sys.argv[1]), sc(sys.argv[2])
print(f"sim hash normal={a} scroll={sa}; sabotage scroll={sb}; hashes_equal={a == b} (expected True, MISSING not allowed)")
sys.exit(0 if a != "MISSING" and a == b and sa == "0.0000" and sb == "-10.0000" else 1)
PY
then
    ok "changing UI scroll (-10 vs 0) leaves simroot full hash identical (UI state is OutArena only)"
else
    bad "UI scroll changed the sim state hash or values were unexpected"
fi

echo "== [9] existing hash goldens and render gate hold"
STATE_OUT="$(bash "$ROOT/scripts/test_state_gate.sh" 2>&1)"; state_rc=$?
if [ "$state_rc" = 0 ] && printf '%s\n' "$STATE_OUT" | grep -q 'PASS: 90 hashes match the golden' \
    && printf '%s\n' "$STATE_OUT" | grep -q 'PASS: 9 snapshot hashes match the golden'; then
    ok "test_state_gate.sh: 90/90 hashes + 9/9 snapshots unchanged"
else
    bad "test_state_gate.sh failed (rc=$state_rc): $(printf '%s' "$STATE_OUT" | tail -3)"
fi
RENDER_OUT="$(bash "$ROOT/scripts/render_gate.sh" --strict 2>&1)"; render_rc=$?
if [ "$render_rc" = 0 ] && printf '%s\n' "$RENDER_OUT" | grep -q 'OPT_RENDER GATE: ALL GREEN'; then
    ok "render_gate.sh --strict: OPT_RENDER GATE: ALL GREEN"
else
    bad "render_gate.sh --strict failed (rc=$render_rc): $(printf '%s' "$RENDER_OUT" | tail -3)"
fi

echo
echo "UI CONTROLS GATE: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
