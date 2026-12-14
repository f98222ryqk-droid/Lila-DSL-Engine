#!/usr/bin/env bash
# scripts/test_auto_render.sh — the v90 AUTO RENDER gate. NO zig, NO runtime:
# it exercises only the compiler's own output, so it runs anywhere the
# release binary builds.
#
# 1. `lilac build demo/auto_render.lila` — a cart with drawq rows and no
#    render block. Checks the cartridge (v18 wire version) and that the
#    notice and the glow warning each print EXACTLY ONCE (the single
#    announcement site: checker::announce_auto_render).
# 2. `lilac render demo/auto_render.lila` — checks the three artifacts land
#    (generated_renderer.zig, generated_renderer.wgsl, render_manifest.json)
#    and that the manifest describes the inferred glow slot.
# 3. Two controls: an authored render block prints neither message, and a
#    cart with no drawq rows keeps the generic path and prints neither.
# 4. THE FLOOD LEG (v93): demo/render_demo_flood.lila — 109 rows a frame —
#    must REACH the drawq stage (a nonzero row count in the DQPL dump, no
#    latch) and DRAW a non-empty frame (the PPM carries more than one
#    colour). Corruption: the same cart with its orbs ring declared below
#    its own scene (64 for 100 orbs) must stop the rows at the drawq write
#    and FAIL BY NAME (exit 4, the latch line, the stage's own counts).
#    This leg needs zig (it builds the runtime runner); the rest do not.
#
#   scripts/test_auto_render.sh
#   LILAC=/path/to/lilac scripts/test_auto_render.sh
#
# Needs the compiler built once:  cd compiler && cargo build --release

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"

if [ ! -x "$LILAC" ]; then
    echo "error: no lilac at '$LILAC'" >&2
    echo "       build it first: cd compiler && cargo build --release" >&2
    exit 2
fi

cd "$ROOT" || exit 2

checks=0
fail=0
ok()  { checks=$((checks + 1)); echo "ok   $1"; }
bad() { checks=$((checks + 1)); fail=$((fail + 1)); echo "FAIL $1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CART="$ROOT/demo/auto_render.lila"

# ---- 1. build: the cartridge, the notice, the glow warning -----------------
out="$("$LILAC" build "$CART" 2>&1)"
if [ $? -ne 0 ]; then
    bad "build demo/auto_render.lila"
    echo "$out" | sed 's/^/    /'
else
    ok "build demo/auto_render.lila"
fi

if [ -s demo/auto_render.libyte ] && [ "$(wc -c <demo/auto_render.libyte)" -gt 64 ]; then
    ok "the cartridge is a real image (> 64 B)"
else
    bad "the cartridge is missing or a stub"
    ls -l demo/auto_render.libyte 2>/dev/null | sed 's/^/    /'
fi

v="$(od -An -tu1 -j4 -N1 demo/auto_render.libyte 2>/dev/null | tr -d ' ')"
if [ "$v" = "18" ]; then
    ok "wire version is v18 (the drawq trailer version)"
else
    bad "wire version is '$v', expected 18"
fi

n="$(echo "$out" | grep -c "auto render: no render block declared")"
if [ "$n" = "1" ]; then
    ok "the auto-render notice prints exactly once"
else
    bad "the auto-render notice printed $n time(s), expected 1"
    echo "$out" | sed 's/^/    /'
fi

n="$(echo "$out" | grep -c "^warning: no render block")"
if [ "$n" = "1" ]; then
    ok "the glow warning prints exactly once"
else
    bad "the glow warning printed $n time(s), expected 1"
    echo "$out" | sed 's/^/    /'
fi

if echo "$out" | grep -q "glow kind for slot(s) orbs"; then
    ok "the glow warning names the slot"
else
    bad "the glow warning does not name the slot orbs"
    echo "$out" | sed 's/^/    /'
fi

if echo "$out" | grep -q "prim sphere orbs"; then
    ok "the glow warning names the fix"
else
    bad "the glow warning does not show the authored line to write"
    echo "$out" | sed 's/^/    /'
fi

# ---- 2. render: the artifacts, and the same single announcement ------------
OUT="$TMP/render"
out="$("$LILAC" render "$CART" -o "$OUT" 2>&1)"
if [ $? -ne 0 ]; then
    bad "render demo/auto_render.lila"
    echo "$out" | sed 's/^/    /'
else
    ok "render demo/auto_render.lila"
fi

for a in generated_renderer.zig generated_renderer.wgsl render_manifest.json; do
    if [ -s "$OUT/$a" ]; then
        ok "artifact $a"
    else
        bad "artifact $a is missing or empty"
    fi
done

if grep -q "fn " "$OUT/generated_renderer.zig" 2>/dev/null \
    && grep -q "fn " "$OUT/generated_renderer.wgsl" 2>/dev/null; then
    ok "the renderer and its kernel carry functions"
else
    bad "generated_renderer.zig / .wgsl carry no functions"
fi

M="$OUT/render_manifest.json"
if grep -q '"render": "auto"' "$M" 2>/dev/null; then
    ok "the manifest names render #auto"
else
    bad "the manifest does not name render #auto"
fi

if grep -q '"kind": "glow"' "$M" 2>/dev/null && grep -q '"slot": "orbs"' "$M" 2>/dev/null; then
    ok "the manifest declares the inferred glow slot orbs"
else
    bad "the manifest does not declare the inferred glow slot"
    head -20 "$M" 2>/dev/null | sed 's/^/    /'
fi

if grep -q '"capacity": 65535' "$M" 2>/dev/null; then
    ok "the slot capacity is 65535 (the u16 wire cap; the OutArena is the real row ceiling)"
else
    bad "the slot capacity is not 65535"
fi

n="$(echo "$out" | grep -c "auto render: no render block declared")"
if [ "$n" = "1" ]; then
    ok "render announces the inference exactly once"
else
    bad "render announced the inference $n time(s), expected 1"
    echo "$out" | sed 's/^/    /'
fi

n="$(echo "$out" | grep -c "^warning: no render block")"
if [ "$n" = "1" ]; then
    ok "render warns about the glow fallback exactly once"
else
    bad "render warned $n time(s), expected 1"
    echo "$out" | sed 's/^/    /'
fi

# ---- 3. controls: no inference, no message --------------------------------
cat >"$TMP/authored.lila" <<'EOF'
game { title: "AUTH"  width: 96  height: 64  wrap: false }
render #scene { prim glow orbs (64); }
fn draw() { drawq(#orbs, 48, 32, 0, 12, 0, 0x66CCFF00); }
EOF
out="$("$LILAC" build "$TMP/authored.lila" 2>&1)"
if [ $? -eq 0 ] && ! echo "$out" | grep -q "auto render"; then
    ok "an authored render block prints no notice"
else
    bad "an authored render block printed a notice (or did not build)"
    echo "$out" | sed 's/^/    /'
fi

cat >"$TMP/generic.lila" <<'EOF'
game { title: "TWO"  width: 96  height: 64  wrap: false }
text { #hud: "X" }
fn draw() { draw_text(#hud, 8, 8, 0xFFFFFFFF); }
EOF
out="$("$LILAC" build "$TMP/generic.lila" 2>&1)"
if [ $? -eq 0 ] && ! echo "$out" | grep -q "auto render"; then
    ok "a cart with no drawq rows prints no notice"
else
    bad "a cart with no drawq rows printed a notice (or did not build)"
    echo "$out" | sed 's/^/    /'
fi

# ---- 4. the FLOOD demo reaches the drawq stage and draws a frame ----------
echo
if [ -n "${ZIG:-}" ]; then :;
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)";
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig";
else ZIG=zig; fi
FLOOD="$TMP/flood"
mkdir -p "$FLOOD"
if ( cd "$ROOT/runtime" && "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc -femit-bin="$FLOOD/runner" ) >"$FLOOD/build.log" 2>&1; then
    ok "the runtime runner builds (the flood leg's engine)"
else
    bad "the runtime runner does not build — the flood leg cannot run"
    tail -3 "$FLOOD/build.log" | sed 's/^/    /'
fi

if "$LILAC" build "$ROOT/demo/render_demo_flood.lila" -o "$FLOOD/flood.libyte" >"$FLOOD/cc.log" 2>&1; then
    ok "build demo/render_demo_flood.lila"
else
    bad "build demo/render_demo_flood.lila"
    tail -3 "$FLOOD/cc.log" | sed 's/^/    /'
fi

( cd "$FLOOD" && ./runner flood.libyte --frames 30 --noauto --dump-drawq flood.dq --ppm flood.ppm ) >"$FLOOD/run.log" 2>&1
frc=$?
if [ "$frc" -eq 0 ]; then
    ok "render_demo_flood runs clean (exit 0, no latch)"
else
    bad "render_demo_flood exited $frc (expected 0 — the demo must not latch)"
    grep -E "OVERFLOW|drawq plane" "$FLOOD/run.log" | sed 's/^/    /'
fi
if grep -q "overflow slot -1" "$FLOOD/run.log"; then
    ok "the drawq plane reports no overflow"
else
    bad "the drawq plane latched an overflow"
    grep -E "OVERFLOW|drawq plane" "$FLOOD/run.log" | sed 's/^/    /'
fi

ROWS="$(python3 - "$FLOOD/flood.dq" <<'PY'
import struct, sys
b = open(sys.argv[1], "rb").read()
magic, ver, nslots, total = struct.unpack_from("<4sIII", b, 0)
ovf = struct.unpack_from("<i", b, 16)[0]
assert magic == b"DQPL", magic
assert ovf == -1, ovf
assert ver in (1, 2), ver
slot_sum = 0
off = 20 if ver == 1 else 28
for _ in range(nslots):
    cnt = struct.unpack_from("<I", b, off + 1)[0]
    slot_sum += cnt
    off += 5 + (24 + (1 if ver == 2 else 0)) * cnt
assert slot_sum == total, (slot_sum, total)
print(total)
PY
)" || { bad "the flood drawq dump is unreadable"; ROWS=0; }
if [ "${ROWS:-0}" -gt 0 ]; then
    ok "the drawq stage carries $ROWS rows a frame (nonzero)"
else
    bad "the drawq stage carries ${ROWS:-0} rows (want > 0)"
fi

COLS="$(python3 - "$FLOOD/flood.ppm" <<'PY'
import sys
b = open(sys.argv[1], "rb").read()
assert b[:2] == b"P6", b[:2]
head = b.split(b"\n", 3)
px = head[3]
print(len(set(px[i:i + 3] for i in range(0, len(px), 3))))
PY
)" || { bad "the flood frame is unreadable"; COLS=0; }
if [ "${COLS:-0}" -gt 1 ]; then
    ok "the frame is non-empty ($COLS distinct colours)"
else
    bad "the frame is empty (${COLS:-0} distinct colours)"
fi

# ---- 4b. corruption: a ring smaller than the scene stops the rows --------
sed 's/prim sphere   orbs   (192)/prim sphere   orbs   (64)/' "$ROOT/demo/render_demo_flood.lila" >"$FLOOD/small.lila"
if grep -q "prim sphere   orbs   (64)" "$FLOOD/small.lila"; then
    ok "the corrupt copy declares a 64-row orb ring (the leg is not vacuous)"
else
    bad "the corrupt copy did not change — the corruption leg would be vacuous"
fi
if "$LILAC" build "$FLOOD/small.lila" -o "$FLOOD/small.libyte" >"$FLOOD/small_cc.log" 2>&1; then
    :
else
    bad "build the corrupt cart"
    tail -3 "$FLOOD/small_cc.log" | sed 's/^/    /'
fi
( cd "$FLOOD" && ./runner small.libyte --frames 30 --noauto --dump-drawq small.dq ) >"$FLOOD/small.log" 2>&1
src=$?
if [ "$src" -eq 4 ]; then
    ok "the corrupt cart fails the run (exit 4)"
else
    bad "the corrupt cart exited $src (expected 4 — the overflow latch)"
fi
if grep -q "OVERFLOW latched (slot 0" "$FLOOD/small.log"; then
    ok "the corrupt cart latches BY NAME at slot 0"
else
    bad "the corrupt cart did not latch at slot 0"
    grep -E "OVERFLOW|drawq plane" "$FLOOD/small.log" | sed 's/^/    /'
fi
if grep -q "rows submitted 109, accepted 73, rejected 36" "$FLOOD/small.log"; then
    ok "the corrupt cart loses 36 of 109 rows at the drawq write (the numbers the fix removes)"
else
    bad "the corrupt cart's submitted/accepted/rejected counts are not 109/73/36"
    grep "rows submitted" "$FLOOD/small.log" | sed 's/^/    /'
fi
if [ ! -s "$FLOOD/small.dq" ]; then
    ok "no dump is written for a latched frame (the render path stopped)"
else
    bad "a latched frame still wrote a drawq dump"
fi

# the demo's cartridge is a build product, not a fixture
rm -f demo/auto_render.libyte

echo
if [ "$fail" -ne 0 ]; then
    echo "FAIL: $fail of $checks checks did not pass"
    exit 1
fi
echo "PASS: $checks checks — build, render, artifacts, the single announcement and both controls; the flood demo reaches the drawq stage and draws a frame, and the undersized-ring corruption is caught by name"
