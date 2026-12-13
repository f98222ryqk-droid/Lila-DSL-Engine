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

# the demo's cartridge is a build product, not a fixture
rm -f demo/auto_render.libyte

echo
if [ "$fail" -ne 0 ]; then
    echo "FAIL: $fail of $checks checks did not pass"
    exit 1
fi
echo "PASS: $checks checks — build, render, artifacts, the single announcement and both controls"
