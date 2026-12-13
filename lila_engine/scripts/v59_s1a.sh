#!/usr/bin/env bash
# verify_web.sh — the v36/v37/v39/v40/v41 web gate (verify.sh leg 8).
#
# v36 legs: the WebGL2 stream renderer vs the CPU raster (A/B/C configs).
# v39: BOTH GL paths walk the per-tri ping-pong dst-read blend (the legacy
# 8-bit sRGB arm joins the v38 gamma arm) — every blend/additive class is
# bit-exact on either tier, and the gate's band is the pure anomaly
# ceiling (the v36 stacked-blend 3 exemption is retired).
# v37 legs (T_f1/T_f4): TEXTURED SPRITES in the browser — the forgepack
# boot flow (ATL1/ATLS parse -> the engine's plane -> the instance feed),
# proven against the DERIVED full-frame replica (the oracle semantics;
# see probe_web_tex_calc.py's header for the tier-geometry reason), with
# the CPU raster and the wgpu host as the two empirical anchors.
# v40 (Add_f1): the textured pass JOINS the walk — the blend is the
# engine's own putPx legacy algebra on the modulated texel (the convex
# /256 form closes the v37 GL /255 band: T legs 262,144/262,144 EXACT),
# and the ADDITIVE textured arm gets its own leg (the T fixture's token
# bit is 0 on every draw): mid-alpha trunc, a=254 saturation, additive
# over a bright dst, AND the OVERLAPPING instance pair (the walk's
# flush-between-overlapping-runs rule — pairwise-disjoint T never
# exercises it). No wgpu anchor for Add (the tier-geometry class makes
# mid-quad host comparisons invalid, and the additive f32-vs-trunc band
# is wider than the discrimination it would buy; the derived replica +
# the CPU flat anchor carry the leg).
# v41 (the knob states over the textured composite): the GAMMA knob
# gets its own textured arm (GL_FS_TEX_G — the modulated texel through
# the engine's linear-light putPx branches on the LUT pair), and the
# DITHER knob feeds the per-pixel Bayer site on BOTH textured arms —
# the full {legacy, gamma} x {convex, additive} x {dither, no-dither}
# matrix is gate-covered:
#   TG_f1/TG_f4 (knobs=16) gamma convex, both motion frames
#   TGD_f1 (knobs=20) gamma+dither convex — the linear-index dither
#   TD_f1 (knobs=4) legacy+dither convex — the +128-slot dither
#   AddG_f1 (16) / AddGD_f1 (20) / AddD_f1 (4) — the additive arm's
#   gamma, gamma+dither, and legacy+dither states
# The knob'd legs are single-reference (the derived replica covers
# in-mask too — the wgpu host pins default knobs, so no GPU anchor for
# them; the CPU flat anchor runs under EVERY knob state instead: the
# runner's --gamma/--dither frames vs the replica outside the spans).
#
# v42 (PGX_f1): the texture-as-geometry path joins the browser — PGX
# sprites (PGXS rows -> PGX1 rect quads, mapped onto the declared bbox
# with the wgpu host's rust_round mapping, transformed host-side with
# the expansion oracle's exact Q24.8 algebra) walk the SAME instance
# machinery as the atlas runs, drawn through the FLAT tri arms. The
# fixture carries BOTH kinds overlapping in draw order (the cross-kind
# composition), a half-scale bbox (the rust_round-vs-Math.round .5
# discrimination), a rotated+scaled instance (the Q24.8 transform
# classes), and an add:true PGX sprite (the batch-token additive arm):
#   PGX_f1/PGXG_f1/PGXGD_f1/PGXD_f1 — knobs 0/16/20/4
# No wgpu anchor (the Add doctrine — the wgpu host REPLACES the rows
# and transforms in f32, the tier-geometry class); the derived replica
# + the CPU flat anchor under every knob state carry the leg.
#
# v43 (T_C_f1/T_F_f1/PGX_C_f1/PGX_F_f1): the DUSK/VIGNETTE post-pass
# composition over the INSTANCE composite — the named queue rung after
# v42. The dusk sky (sky_dusk, bit 1: the baked Q8.8 ramp clear with the
# BAYER_SKY quantization-site dither) and the vignette (bit 3: the
# fb-only post multiply f = 256 - ((r2*90)>>17), out = (v*f)>>8 —
# applied AFTER every draw, over the textured/PGX span bytes too) had
# only FLAT-cart coverage (the C/F legs); the instance carts ran knobs
# 0/4/16/20 — dusk/vig NEVER met an instance span in a gated leg. The
# new legs are the C state (knobs=14: dusk+dither+vig) and the F state
# (knobs=30: the full composition + gamma) over BOTH instance kinds:
#   T_C_f1/T_F_f1 (atlas-textured) + PGX_C_f1/PGX_F_f1 (PGX quads)
# The derived replicas carry the vig post multiply; the CPU flat anchor
# runs under the SAME runner knobs (--sky --dither --vignette [--gamma]).
# No wgpu anchor (the knob'd legs are single-reference — the v41 Add
# doctrine: the wgpu host pins default knobs); determinism x2 new legs
# (T_F_f1 + PGX_F_f1, the full-composition states).
#
# v44 (the PALETTE-ALPHA class — same 6 PGX legs, the cart GREW): the
# alpha payload byte through the whole quads chain, the door the v42
# generator named ("needs an alpha-carrying source — QOI"). alpha.qoi
# (gen_v44_fixture_qoi.py, 16x16 QOI RGBA, PGX decide: 5 flat colors ->
# 10 rect quads — pinned by an explicit forge-report assert below)
# ships THREE never-gated classes on TWO new sprites: #alpha (convex)
# and #addalpha (add:true — the additive arm):
#   mid-alpha palette entries (hull a=140 -> cov 139, stripe a=96 -> 95;
#     v42's coverage was always tint-derived from a=255 palettes)
#   GHOST [R,G,B,0] — rects SHIP, putPx no-ops them; under gamma+dither
#     the ADDITIVE arm is NOT a no-op (L2S[lutIdx(S2L[d]+dth)] — the
#     DST dithers through the LUT round-trip; the PGXGD leg carries it)
#   VOID [0,0,0,0] — try_cover ships ZERO rects (nothing ever covers
#     those pixels — the under-fill stands)
# 4 new draws (8..11): standalone #alpha, the mid-over-mid STACK (tint
# 0x80808080 — hull a=70 over hull a=139 over double-modulated fills),
# the additive payload arm (#addalpha: hull 139 / stripe 95 in the
# trunc additive), and the additive stack (tint 0x80C0FF80). 25 new
# tol-0 probes per config; the same 6 configs re-derive (the knob
# matrix was already complete — no new legs, richer tables).
#
# v45 (the ATLAS-TEXEL-ALPHA class — the same 12 T legs + 4 Add legs, both
# carts GREW): the sibling of v44's payload-alpha rung, through the other
# door. Every atlas texel in every earlier gated cart shipped from a PPM
# (the decoder pins a=255), so the textured pass's coverage was ALWAYS
# tint-derived; alphatex.qoi (gen_v45_fixture_qoi.py, the SECOND QOI asset
# in the tree, 16x16 RGBA, 141 uniques) lands in the ATLAS (pgx::try_cover
# bails at MAX_COLORS, A8 demotes on the white round-trip, Palette(8)
# ships lossless with the alpha byte riding the RGBA32 bank — pinned by
# explicit forge-report asserts below, both packs) and the page carries
# the texel's own alpha byte: hull 140 -> cov 139, stripe 96 -> 95,
# GHOST/VOID 0 -> the putPx no-op (under gamma+dither the ADDITIVE arm is
# NOT a no-op — L2S[lutIdx(S2L[d]+dth)], the v44-strongest class, now
# through the atlas page on AddGD), OPQ 255 -> the 254 control. THREE new
# draws per cart, append-only: the standalone at (400,96) white tint, the
# mid-over-mid STACK at (404,100) (tint 0x80808080 convex / 0x80C0FF80
# additive), and the PURE instance at (204,64) — the 15/16 uv stretch
# parks the standalone's stripe/void rows inside the stack span, so the
# third instance carries every class's single-blend leg. 21 named tol-0
# class probes per T config (39 per leg total), 20 per Add config + the
# every-texel grid over the three new spans (1238 per leg total); the
# STACK forced the T instrument's two-phase composition restructure (the
# Add doctrine — old labels byte-stable through it, proven). The same
# knob matrix re-derives over the grown carts: no new legs, richer
# tables. PROOF-rung character: zero browser bytes (editor.html
# untouched — the FS already modulated tb255.a), zero engine bytes (the
# chain is data-driven end to end); the rung pins the decide, proves the
# placement, and lands the legs.
#
# Proves the WebGL2 stream renderer in the browser editor renders the SAME
# frame the CPU raster produces, through the editor's REAL boot path:
#   1. probe gate     — scripts/probe_web_calc.py's derived expectations
#                       (validated against the native PNGs), asserted on
#                       the live readback: every blend/additive probe
#                       demands tol 0 on BOTH paths (v39 — the legacy
#                       shader replicates the convex +128+dth algebra,
#                       additive round/trunc, exactly); the only tolerance
#                       class left is the f32-vs-Q16.16 gradient
#                       interpolation (tol 1)
#   2. full-frame diff — the GL readback vs the native runner's reference
#                       frame, classified per pixel: the gate fails on ANY
#                       pixel beyond the 2-LSB band (v39: the blend classes
#                       are exact on both paths — the fan diagonals are the
#                       boundary class, the gradient interiors the d1 class)
#   3. cross-tier hash — the page's wasm lila_state_hash at frame N ==
#                       the NATIVE .so's hash (web_hash_probe.c dlopens the
#                       gate-built liblila_all.so — same source, same run)
#   4. determinism    — config A run TWICE in separate chromium processes:
#                       identical state hash + identical pixel readback hash
#                       (that is also the cross-process proof)
#
# The knob configs (the fixture is ONE cart, the ABI toggles the renderer):
#   A  knobs=0        painter + checker clear            (f1 + f4: the dot walks)
#   B  knobs=1        zbuf3d — the far quad depth-rejects (the discriminator)
#   C  knobs=2|4|8    dusk sky + ordered dither + vignette
#   E  knobs=16       gamma_blend alone — the v38 ping-pong dst-read blend
#                     (flat blends bit-exact, tol 0; the gradient class
#                     stays the f32-interpolation band)  (f1 + f4)
#   F  knobs=2|4|8|16 the full composition: dusk + dither + vignette + gamma
#
# BROWSER RESOLUTION (the sandbox-proof part): headless chromium with
# software WebGL2 (SwiftShader). Looks in the playwright cache, then the
# system paths; loud-SKIP when no browser exists (the verify_gpu.sh
# doctrine — a missing dependency is a SKIP, never a silent pass).
#
# Usage: scripts/verify_web.sh          (from the repo root or lila/)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# ---- the browser ----
CHROME=""
for c in "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux64/chrome \
         "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux/chrome \
         /usr/bin/chromium /usr/bin/chromium-browser /usr/bin/google-chrome; do
  if [ -x "$c" ]; then CHROME="$c"; break; fi
done
if [ -z "$CHROME" ]; then
  echo "web gate: SKIP — no chromium found (playwright cache or system)"
  exit 3   # the verify_gpu.sh SKIP convention: loud, never a silent pass
fi

# ---- the toolchain ----
if [ -n "${ZIG:-}" ]; then :
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
else ZIG=/home/z/tools/zig-x86_64-linux-0.16.0/zig; fi
LILAC="$ROOT/compiler/target/release/lilac"
if [ ! -x "$LILAC" ]; then echo "web gate: FAIL — build lilac first (cargo build --release)"; exit 1; fi

WORK=/tmp/webgate
rm -rf "$WORK"; mkdir -p "$WORK"
rm -rf "$ROOT/web/gate"; mkdir -p "$ROOT/web/gate"   # stale references never survive a run
PASS=0; FAIL=0

echo "== web gate: chromium = $(basename "$(dirname "$(dirname "$CHROME")")") =="

# ---- 1. the same-source pair: the wasm module + the native .so ----
echo "== building lila.wasm + liblila_all.so from the same tree =="
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -fno-entry \
    -rdynamic -O ReleaseSmall ) > "$WORK/build.log" 2>&1 || { echo "FAIL: wasm build"; cat "$WORK/build.log"; exit 1; }
cp runtime/wasm.wasm web/lila.wasm
export LILA_NO_THREADS=1
( cd runtime/src && "$ZIG" build-lib aot_all.zig -dynamic -O ReleaseFast -lc \
    --name lila_all -femit-bin="$WORK/liblila_all.so" ) >> "$WORK/build.log" 2>&1 \
  || { echo "FAIL: .so build"; cat "$WORK/build.log"; exit 1; }

# ---- 2. the fixture + the instrument ----
"$LILAC" build demo/web_probe.lila -o "$WORK/web_probe.libyte" > /dev/null 2>&1 \
  || { echo "FAIL: fixture compile"; exit 1; }
cp "$WORK/web_probe.libyte" web/gate/web_probe.libyte
python3 scripts/probe_web_calc.py > web/gate/expectations.json 2>/dev/null \
  || { echo "FAIL: the derivation instrument"; exit 1; }
# v52: the quilt pak + its cart + the derived expectations (the editor's
# pak viewport legs — the file-side pin of the three-way: the instrument
# parses the committed .lilapak in pure Python, the leg re-derives from
# the engine's LIVE views in-page, the GPU readback must match BOTH)
cp demo/forge_quilt/game.lilapak web/gate/webquilt.lilapak
cp demo/forge_quilt/quilt.libyte web/gate/webquilt.libyte
python3 scripts/probe_pak2_calc.py --emit web/gate > /dev/null 2>&1 \
  || { echo "FAIL: the quilt derivation instrument"; exit 1; }
[ -s web/gate/quilt_expectations.json ] || { echo "FAIL: quilt expectations"; exit 1; }
# v59: the crate pak (the multi-mesh file) + its cart + the derived
# expectations (the editor's per-mesh ML/MB legs — the file-side pin of
# the three-way, ONE code path with the native pak3 leg's banked tables)
cp demo/forge_multipak/game.lilapak web/gate/webcrate.lilapak
cp demo/forge_multipak/multipak.libyte web/gate/webcrate.libyte
python3 scripts/probe_pak3_calc.py --emit web/gate > /dev/null 2>&1 \
  || { echo "FAIL: the crate derivation instrument"; exit 1; }
[ -s web/gate/crate_expectations.json ] || { echo "FAIL: crate expectations"; exit 1; }

# ---- 3. the native references (runner PNG -> raw RGBA) ----
GATE_CART=web_probe.libyte   # the fixture cart gen_ref copies (the tex leg overrides)
gen_ref() {  # $1 = out-name, $2 = ENGINE frame F (dumps at loop index F-1 = engine frame F), $3... = runner knobs
  local name=$1 frames=$2; shift 2
  local d="$WORK/$name"
  mkdir -p "$d"
  cp "$WORK/$GATE_CART" "$d/game.libyte"
  ( cd "$d" && "$ROOT/runtime/runner" game.libyte --frames "$frames" "$@" ) > /dev/null 2>&1
  # loop index F-1 is dumped AFTER F engine.frame() calls = engine frame F
  local png="$d/frame_$(printf '%04d' $((frames - 1))).png"
  [ -f "$png" ] || { echo "FAIL: reference $name ($png missing)"; return 1; }
  python3 - "$png" "$ROOT/web/gate/$name.raw" << 'PYEOF'
import sys
sys.path.insert(0, "scripts")   # verify_web.sh runs from the repo root
from pngpeek import decode_png
w, h, fb = decode_png(sys.argv[1])
open(sys.argv[2], "wb").write(bytes(fb))
PYEOF
}
gen_ref A_f1 1 || exit 1
gen_ref A_f4 4 || exit 1
gen_ref B_f1 1 --zbuffer || exit 1
gen_ref C_f1 1 --sky --dither --vignette || exit 1
gen_ref E_f1 1 --gamma || exit 1
gen_ref E_f4 4 --gamma || exit 1
gen_ref F_f1 1 --gamma --sky --dither --vignette || exit 1

