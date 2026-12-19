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
( cd runtime && "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry \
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
# v69 ROT DIAGNOSIS (found the first time a chromium-present sandbox ran
# this gate after v66): v66 retired the CPU rasterizer AND the runner's
# PNG dump + --gamma/--sky/--dither/--vignette fb knobs — but this leg
# still generates its references THROUGH that retired surface, so every
# gen_ref below fails with "frame_0000.png missing" on any machine with
# chromium (machines without chromium SKIPped honestly since v66, which
# is exactly why this rot shipped unnoticed). Proven pre-existing: the
# v69 tree with the float-ordering changes stashed fails identically.
# The FIX PATH (a real project, not a patch): the reference must come
# from a DERIVED full-frame replica — probe_web_calc.py already models
# every pixel primitive (put_px, starfield, checker, sky_q88, vig_factor,
# draw3d_tri projection, the gamma LUT pair) but only as point probes;
# the missing piece is the composition rasterizer (draw-order + span +
# edge + clip, the retired CPU raster's logic). Until that lands, this
# gate is red-by-rot on chromium machines and honest about WHY.
GATE_CART=web_probe.libyte   # the fixture cart gen_ref copies (the tex leg overrides)
gen_ref() {  # $1 = out-name, $2 = ENGINE frame F (dumps at loop index F-1 = engine frame F), $3... = runner knobs
  local name=$1 frames=$2; shift 2
  local d="$WORK/$name"
  mkdir -p "$d"
  cp "$WORK/$GATE_CART" "$d/game.libyte"
  ( cd "$d" && "$ROOT/runtime/runner" game.libyte --frames "$frames" "$@" ) > /dev/null 2>&1
  # loop index F-1 is dumped AFTER F engine.frame() calls = engine frame F
  local png="$d/frame_$(printf '%04d' $((frames - 1))).png"
  [ -f "$png" ] || { echo "FAIL: reference $name ($png missing)"; echo "  ^ THIS IS THE v66 ROT, not a transient: the runner has had no PNG"; echo "    dump or fb knobs since v66 retired the CPU rasterizer — see the ROT"; echo "    DIAGNOSIS comment at the native-references section header above."; return 1; }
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

# ---- 3b. the v37 tex leg: cart + forgepack + the WGPU host reference ----
# The textured fixture's flat CPU reference is WRONG inside the textured
# quads (the CPU raster has no sampler — the flat fill shows), so the
# in-mask reference is the WGPU HOST's live dump: GPU-vs-GPU across two
# independent stacks (SwiftShader GL in the browser vs lavapipe Vulkan).
HOST=hosting/examples/wgpu_host/target/release/lila_wgpu_host
if [ ! -x "$HOST" ] && command -v cargo >/dev/null 2>&1; then
  echo "== building the wgpu host (the textured reference renderer) =="
  ( cd hosting/examples/wgpu_host && cargo build --release ) > /dev/null 2>&1 \
    || { echo "FAIL: wgpu host build"; exit 1; }
fi
[ -x "$HOST" ] || { echo "web gate: FAIL — no wgpu host binary (cargo build in hosting/examples/wgpu_host)"; exit 1; }

"$LILAC" build demo/web_probe_tex.lila -o "$WORK/web_probe_tex.libyte" > /dev/null 2>&1 \
  || { echo "FAIL: tex fixture compile"; exit 1; }
# v45: the forge report is CAPTURED (not discarded) — the alphatex decide
# is a pinned contract: 141 uniques -> palette8 (the >MAX_COLORS noise
# field forces the ATLAS; a forge change that alters the decide fires
# this assert). The atlas page carries the texel alpha byte losslessly.
mkdir -p "$WORK/webtex"
"$LILAC" forge demo/web_probe_tex.lila --assets demo/web_probe_tex.lilaforge -o "$WORK/webtex" > "$WORK/webtex/forge_report.txt" 2>&1 \
  || { echo "FAIL: tex fixture forge"; exit 1; }
N_TEX_ALPHA=$(rg -c 'texture alphatex \(16x16\): 141 uniques -> palette8' "$WORK/webtex/forge_report.txt" \
  || true)
[ "$N_TEX_ALPHA" = "1" ] \
  || { echo "FAIL: the alphatex ATLAS decide (want 1x '141 uniques -> palette8', got '${N_TEX_ALPHA:-0}')"; exit 1; }
cp "$WORK/web_probe_tex.libyte" web/gate/web_probe_tex.libyte
cp "$WORK/webtex/game.forgepack" web/gate/webtex.forgepack
# the derivation instrument EMITS the probe table AND the full-frame
# derived references (the oracle-semantic replica — see the instrument's
# header for why the browser reference is NOT the wgpu raster)
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --emit web/gate > web/gate/tex_expectations.json 2>/dev/null \
  || { echo "FAIL: the tex derivation instrument"; exit 1; }
[ -f web/gate/T_f1.derived.raw ] && [ -f web/gate/T_f4.derived.raw ] \
  && [ -f web/gate/TG_f1.derived.raw ] && [ -f web/gate/TG_f4.derived.raw ] \
  && [ -f web/gate/TGD_f1.derived.raw ] && [ -f web/gate/TD_f1.derived.raw ] \
  && [ -f web/gate/T_C_f1.derived.raw ] && [ -f web/gate/T_F_f1.derived.raw ] \
  || { echo "FAIL: the derived references"; exit 1; }
# v45: the texel-alpha classes must be IN the emitted probe table — every
# one of the 21 named at_/atp_ labels in the knobs=0 config (a star
# collision or a placement-assert failure drops the whole emit; the
# table must be whole)
N_AT_PROBES=$(python3 -c "import json; print(len([p for p in json.load(open('web/gate/tex_expectations.json'))['T_f1'] if p['label'].startswith(('at_', 'atp_'))]))")
[ "$N_AT_PROBES" = "21" ] \
  || { echo "FAIL: the texel-alpha probe table (want 21 at_/atp_ probes in T_f1, got ${N_AT_PROBES:-0})"; exit 1; }

# the CPU (flat) EMPIRICAL anchor: the replica vs the runner's raster
# OUTSIDE the textured spans must be bit-exact (0 beyond 1 LSB) — this
# proves the replica's flat world before the browser ever runs
GATE_CART=web_probe_tex.libyte
gen_ref Tcpu_f1 1 > /dev/null 2>&1 || { echo "FAIL: tex CPU ref f1"; exit 1; }
gen_ref Tcpu_f4 4 > /dev/null 2>&1 || { echo "FAIL: tex CPU ref f4"; exit 1; }
# v41: the flat world under the knob states — the runner's --gamma /
# --dither frames anchor the knob'd replicas BEFORE the browser runs
# (the dump-before-derive doctrine, per knob state)
gen_ref TcpuG_f1 1 --gamma > /dev/null 2>&1 || { echo "FAIL: tex CPU ref G f1"; exit 1; }
gen_ref TcpuG_f4 4 --gamma > /dev/null 2>&1 || { echo "FAIL: tex CPU ref G f4"; exit 1; }
gen_ref TcpuGD_f1 1 --gamma --dither > /dev/null 2>&1 || { echo "FAIL: tex CPU ref GD f1"; exit 1; }
gen_ref TcpuD_f1 1 --dither > /dev/null 2>&1 || { echo "FAIL: tex CPU ref D f1"; exit 1; }
# v43: the dusk/vignette composition states — the refs under the SAME
# runner knobs, dumped BEFORE the browser (the dump-before-derive doctrine)
gen_ref Tcpu_C_f1 1 --sky --dither --vignette > /dev/null 2>&1 || { echo "FAIL: tex CPU ref C"; exit 1; }
gen_ref Tcpu_F_f1 1 --sky --dither --vignette --gamma > /dev/null 2>&1 || { echo "FAIL: tex CPU ref F"; exit 1; }
GATE_CART=web_probe.libyte
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/Tcpu_f1.raw 1 0 > /dev/null \
  || { echo "FAIL: the CPU anchor (f1)"; exit 1; }
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/Tcpu_f4.raw 4 0 > /dev/null \
  || { echo "FAIL: the CPU anchor (f4)"; exit 1; }
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/TcpuG_f1.raw 1 16 > /dev/null \
  || { echo "FAIL: the CPU anchor (gamma f1)"; exit 1; }
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/TcpuG_f4.raw 4 16 > /dev/null \
  || { echo "FAIL: the CPU anchor (gamma f4)"; exit 1; }
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/TcpuGD_f1.raw 1 20 > /dev/null \
  || { echo "FAIL: the CPU anchor (gamma+dither f1)"; exit 1; }
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/TcpuD_f1.raw 1 4 > /dev/null \
  || { echo "FAIL: the CPU anchor (dither f1)"; exit 1; }
# v43: the CPU anchors under the composition knobs (dusk+dither+vig,
# and the full composition +gamma)
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/Tcpu_C_f1.raw 1 14 > /dev/null \
  || { echo "FAIL: the CPU anchor (dusk+vig f1)"; exit 1; }
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-cpu web/gate/Tcpu_F_f1.raw 1 30 > /dev/null \
  || { echo "FAIL: the CPU anchor (full composition f1)"; exit 1; }
echo "  tex leg: CPU anchor ok (replica == the runner's raster outside the textured spans, all knob states)"

# ICD resolution (the verify_gpu.sh recipe): lavapipe from ~/tools, else system
ICD=""
for d in "$HOME/tools/lavapipe/lvp/usr/share/vulkan/icd.d" /usr/share/vulkan/icd.d /usr/local/share/vulkan/icd.d; do
  [ -d "$d" ] || continue
  for j in "$d"/*lvp*.json "$d"/*lavapipe*.json "$d"/*swrast*.json; do
    [ -f "$j" ] && ICD="$j" && break 2
  done
done
[ -n "$ICD" ] || { echo "web gate: FAIL — no Vulkan ICD for the wgpu reference (the verify_gpu.sh recipe)"; exit 1; }
export VK_ICD_FILENAMES="$ICD"
LVP_DIR="$(cd "$(dirname "$ICD")/../../.." && pwd)/lib/x86_64-linux-gnu"
[ -d "$LVP_DIR" ] && export LD_LIBRARY_PATH="$LVP_DIR:${LD_LIBRARY_PATH:-}"

gen_wgpu_ref() {  # $1 = cfg name, $2 = engine frame to dump AT
  # the host renders (frames-1) per determinism pass, then the dump path
  # renders ONE more frame -> engine frame $2; determinism doubles as the
  # textured-cart-under-motion proof on the GPU tier
  "$HOST" --engine runtime/bench_default --cart "$WORK/web_probe_tex.libyte" \
      --atlas "$WORK/webtex/game.forgepack" --determinism --frames $(($2 - 1)) \
      --dump-ppm "$WORK/$1.ppm" > /dev/null 2>&1 \
    || { echo "FAIL: wgpu ref $1"; return 1; }
  python3 - "$WORK/$1.ppm" "$WORK/$1.wgpu.raw" << 'PYEOF'
import sys
b = open(sys.argv[1], "rb").read()
parts = b.split(b"\n", 3)
w, h = map(int, parts[1].split())
px = parts[3]
out = bytearray()
for i in range(w * h):
    out += px[i*3:i*3+3] + b"\xff"
open(sys.argv[2], "wb").write(bytes(out))
PYEOF
}
gen_wgpu_ref T_f1 1 || exit 1
gen_wgpu_ref T_f4 4 || exit 1
# the WGPU EMPIRICAL anchor: the replica vs the host's raster on the
# tier-safe corner (the top-left 3x3 texels of each quad, where the
# oracle's stretched uv and the host's 1:1 uv land in the same texel)
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-tex "$WORK/T_f1.wgpu.raw" 1 > /dev/null \
  || { echo "FAIL: the wgpu anchor (f1)"; exit 1; }
WEBTEX_PACK="$WORK/webtex/game.forgepack" python3 scripts/probe_web_tex_calc.py --validate-tex "$WORK/T_f4.wgpu.raw" 4 > /dev/null \
  || { echo "FAIL: the wgpu anchor (f4)"; exit 1; }
echo "  tex leg: wgpu anchor ok (replica == the host's raster on the tier-safe corner)"
echo "== tex leg: forgepack + derived references live =="

# ---- 3c. the v40 ADDITIVE textured leg (Add_f1) ----
# The T fixture's every token bit is 0, so the shader's additive branch
# and the walk's flush-between-overlapping-runs rule have NO coverage
# without this cart. The additive quadds overlap each other (the batch
# boundary proof); the model is the browser's TRUE composition (fills
# first, then textures — see probe_web_add_calc.py's header).
"$LILAC" build demo/web_probe_add.lila -o "$WORK/web_probe_add.libyte" > /dev/null 2>&1 \
  || { echo "FAIL: add fixture compile"; exit 1; }
mkdir -p "$WORK/add"
# v45: the add pack's forge report CAPTURED too — the #addalpha decide is
# the same pinned contract (141 uniques -> palette8, additive arm)
"$LILAC" forge demo/web_probe_add.lila --assets demo/web_probe_add.lilaforge -o "$WORK/add" > "$WORK/add/forge_report.txt" 2>&1 \
  || { echo "FAIL: add fixture forge"; exit 1; }
N_ADD_ALPHA=$(rg -c 'texture addalpha \(16x16\): 141 uniques -> palette8' "$WORK/add/forge_report.txt" \
  || true)
[ "$N_ADD_ALPHA" = "1" ] \
  || { echo "FAIL: the addalpha ATLAS decide (want 1x '141 uniques -> palette8', got '${N_ADD_ALPHA:-0}')"; exit 1; }
cp "$WORK/web_probe_add.libyte" web/gate/web_probe_add.libyte
cp "$WORK/add/game.forgepack" web/gate/webadd.forgepack
WEBADD_PACK="$WORK/add/game.forgepack" python3 scripts/probe_web_add_calc.py --emit web/gate > web/gate/add_expectations.json 2>/dev/null \
  || { echo "FAIL: the add derivation instrument"; exit 1; }
[ -f web/gate/Add_f1.derived.raw ] && [ -f web/gate/AddG_f1.derived.raw ] \
  && [ -f web/gate/AddGD_f1.derived.raw ] && [ -f web/gate/AddD_f1.derived.raw ] \
  || { echo "FAIL: the add derived reference"; exit 1; }
# v45: the 20 named ada_* additive class probes must be IN the table (the
# every-texel grid rides separately; the named classes are the contract)
N_ADA_PROBES=$(python3 -c "import json; print(len([p for p in json.load(open('web/gate/add_expectations.json'))['Add_f1'] if p['label'].startswith('ada_')]))")
[ "$N_ADA_PROBES" = "20" ] \
  || { echo "FAIL: the additive texel-alpha probe table (want 20 ada_ probes in Add_f1, got ${N_ADA_PROBES:-0})"; exit 1; }
GATE_CART=web_probe_add.libyte
gen_ref Addcpu_f1 1 > /dev/null 2>&1 || { echo "FAIL: add CPU ref"; exit 1; }
gen_ref AddcpuG_f1 1 --gamma > /dev/null 2>&1 || { echo "FAIL: add CPU ref G"; exit 1; }
gen_ref AddcpuGD_f1 1 --gamma --dither > /dev/null 2>&1 || { echo "FAIL: add CPU ref GD"; exit 1; }
gen_ref AddcpuD_f1 1 --dither > /dev/null 2>&1 || { echo "FAIL: add CPU ref D"; exit 1; }
GATE_CART=web_probe.libyte
WEBADD_PACK="$WORK/add/game.forgepack" python3 scripts/probe_web_add_calc.py --validate-cpu web/gate/Addcpu_f1.raw 1 0 > /dev/null \
  || { echo "FAIL: the add CPU anchor"; exit 1; }
WEBADD_PACK="$WORK/add/game.forgepack" python3 scripts/probe_web_add_calc.py --validate-cpu web/gate/AddcpuG_f1.raw 1 16 > /dev/null \
  || { echo "FAIL: the add CPU anchor (gamma)"; exit 1; }
WEBADD_PACK="$WORK/add/game.forgepack" python3 scripts/probe_web_add_calc.py --validate-cpu web/gate/AddcpuGD_f1.raw 1 20 > /dev/null \
  || { echo "FAIL: the add CPU anchor (gamma+dither)"; exit 1; }
WEBADD_PACK="$WORK/add/game.forgepack" python3 scripts/probe_web_add_calc.py --validate-cpu web/gate/AddcpuD_f1.raw 1 4 > /dev/null \
  || { echo "FAIL: the add CPU anchor (dither)"; exit 1; }
echo "  add leg: CPU anchor ok (the additive under-fills + flat world bit-exact vs the runner, all knob states)"

# ---- 3d. the v42 PGX leg (PGX_f1) — the texture-as-geometry path ----
# PGX sprites never install an atlas rect; the browser now builds the
# rect quads from the PGX1 payloads (mapped onto the declared bbox with
# the wgpu host's rust_round mapping), transforms them host-side with
# the expansion oracle's exact Q24.8 algebra, and walks them through
# the FLAT tri arms in the SAME instance walk as the atlas runs (the
# fixture carries BOTH kinds, overlapping, in draw order). The batch
# add bit is the declared poly's first-vert token (addcross: add:true),
# so the additive PGX arm is a standing leg. No wgpu anchor (the Add
# doctrine: the wgpu host REPLACES the rows — no under-fill — and its
# f32 transform is the tier-geometry class; the derived replica + the
# CPU flat anchor carry the leg).
"$LILAC" build demo/web_probe_pgx.lila -o "$WORK/web_probe_pgx.libyte" > /dev/null 2>&1 \
  || { echo "FAIL: pgx fixture compile"; exit 1; }
mkdir -p "$WORK/webpgx"
# v44: the forge report is CAPTURED (not discarded) — the alpha fixture's
# PGX decide is a pinned contract: 5 flat colors -> 10 rect quads, twice
# (#alpha and #addalpha map the same alpha.qoi; a forge change that
# alters the greedy cover or the byte contest fires this assert)
"$LILAC" forge demo/web_probe_pgx.lila --assets demo/web_probe_pgx.lilaforge -o "$WORK/webpgx" > "$WORK/webpgx/forge_report.txt" 2>&1 \
  || { echo "FAIL: pgx fixture forge"; exit 1; }
N_PGX_ALPHA=$(rg -c 'texture (alpha|addalpha) \(16x16\): PGX — 5 flat colors -> 10 rect quads' "$WORK/webpgx/forge_report.txt" \
  || true)
[ "$N_PGX_ALPHA" = "2" ] \
  || { echo "FAIL: the alpha fixture's PGX decide (want 2x '5 flat colors -> 10 rect quads', got '${N_PGX_ALPHA:-0}')"; exit 1; }
cp "$WORK/web_probe_pgx.libyte" web/gate/web_probe_pgx.libyte
cp "$WORK/webpgx/game.forgepack" web/gate/webpgx.forgepack
WEBPGX_PACK="$WORK/webpgx/game.forgepack" python3 scripts/probe_web_pgx_calc.py --emit web/gate > web/gate/pgx_expectations.json 2>/dev/null \
  || { echo "FAIL: the pgx derivation instrument"; exit 1; }
[ -f web/gate/PGX_f1.derived.raw ] && [ -f web/gate/PGXG_f1.derived.raw ] \
  && [ -f web/gate/PGXGD_f1.derived.raw ] && [ -f web/gate/PGXD_f1.derived.raw ] \
  && [ -f web/gate/PGX_C_f1.derived.raw ] && [ -f web/gate/PGX_F_f1.derived.raw ] \
  || { echo "FAIL: the pgx derived references"; exit 1; }
# v44: the alpha classes must be IN the emitted probe table — every one
# of the 25 palette-alpha labels in the knobs=0 config (a star collision
# or a probe_rect walk failure drops a label; the table must be whole)
N_ALPHA_PROBES=$(python3 -c "import json; print(len([p for p in json.load(open('web/gate/pgx_expectations.json'))['PGX_f1'] if p['label'].startswith(('alpha','adda'))]))")
[ "$N_ALPHA_PROBES" = "25" ] \
  || { echo "FAIL: the alpha probe table (want 25 palette-alpha probes in PGX_f1, got ${N_ALPHA_PROBES:-0})"; exit 1; }
GATE_CART=web_probe_pgx.libyte
gen_ref PGXcpu_f1 1 > /dev/null 2>&1 || { echo "FAIL: pgx CPU ref"; exit 1; }
gen_ref PGXcpuG_f1 1 --gamma > /dev/null 2>&1 || { echo "FAIL: pgx CPU ref G"; exit 1; }
gen_ref PGXcpuGD_f1 1 --gamma --dither > /dev/null 2>&1 || { echo "FAIL: pgx CPU ref GD"; exit 1; }
gen_ref PGXcpuD_f1 1 --dither > /dev/null 2>&1 || { echo "FAIL: pgx CPU ref D"; exit 1; }
# v43: the dusk/vignette composition states over the PGX composite
# (refs dumped under the composition knobs, BEFORE the reset below)
gen_ref PGXcpu_C_f1 1 --sky --dither --vignette > /dev/null 2>&1 || { echo "FAIL: pgx CPU ref C"; exit 1; }
gen_ref PGXcpu_F_f1 1 --sky --dither --vignette --gamma > /dev/null 2>&1 || { echo "FAIL: pgx CPU ref F"; exit 1; }
GATE_CART=web_probe.libyte
WEBPGX_PACK="$WORK/webpgx/game.forgepack" python3 scripts/probe_web_pgx_calc.py --validate-cpu web/gate/PGXcpu_f1.raw 1 0 > /dev/null \
  || { echo "FAIL: the pgx CPU anchor"; exit 1; }
WEBPGX_PACK="$WORK/webpgx/game.forgepack" python3 scripts/probe_web_pgx_calc.py --validate-cpu web/gate/PGXcpuG_f1.raw 1 16 > /dev/null \
  || { echo "FAIL: the pgx CPU anchor (gamma)"; exit 1; }
WEBPGX_PACK="$WORK/webpgx/game.forgepack" python3 scripts/probe_web_pgx_calc.py --validate-cpu web/gate/PGXcpuGD_f1.raw 1 20 > /dev/null \
  || { echo "FAIL: the pgx CPU anchor (gamma+dither)"; exit 1; }
WEBPGX_PACK="$WORK/webpgx/game.forgepack" python3 scripts/probe_web_pgx_calc.py --validate-cpu web/gate/PGXcpuD_f1.raw 1 4 > /dev/null \
  || { echo "FAIL: the pgx CPU anchor (dither)"; exit 1; }
# v43: the CPU anchors under the composition knobs
WEBPGX_PACK="$WORK/webpgx/game.forgepack" python3 scripts/probe_web_pgx_calc.py --validate-cpu web/gate/PGXcpu_C_f1.raw 1 14 > /dev/null \
  || { echo "FAIL: the pgx CPU anchor (dusk+vig)"; exit 1; }
WEBPGX_PACK="$WORK/webpgx/game.forgepack" python3 scripts/probe_web_pgx_calc.py --validate-cpu web/gate/PGXcpu_F_f1.raw 1 30 > /dev/null \
  || { echo "FAIL: the pgx CPU anchor (full composition)"; exit 1; }
echo "  pgx leg: CPU anchor ok (replica == the runner's raster outside every instance span, all knob states)"

# ---- 4. the native hashes (cross-tier) ----
cc -O2 -o "$WORK/web_hash_probe" scripts/web_hash_probe.c -ldl || { echo "FAIL: hash probe build"; exit 1; }
NATIVE_A_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=0 | awk '{print $3}')
NATIVE_A_F4=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 4 k=0 | awk '{print $3}')
NATIVE_B_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=1 | awk '{print $3}')
NATIVE_C_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=14 | awk '{print $3}')
NATIVE_E_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=16 | awk '{print $3}')
NATIVE_E_F4=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 4 k=16 | awk '{print $3}')
NATIVE_F_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=30 | awk '{print $3}')
NATIVE_T_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=0 | awk '{print $3}')
NATIVE_T_F4=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 4 k=0 | awk '{print $3}')
NATIVE_ADD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_add.libyte" 1 k=0 | awk '{print $3}')
NATIVE_TG_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=16 | awk '{print $3}')
NATIVE_TG_F4=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 4 k=16 | awk '{print $3}')
NATIVE_TGD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=20 | awk '{print $3}')
NATIVE_TD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=4 | awk '{print $3}')
NATIVE_ADDG_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_add.libyte" 1 k=16 | awk '{print $3}')
NATIVE_ADDGD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_add.libyte" 1 k=20 | awk '{print $3}')
NATIVE_ADDD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_add.libyte" 1 k=4 | awk '{print $3}')
NATIVE_PGX_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=0 | awk '{print $3}')
NATIVE_PGXG_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=16 | awk '{print $3}')
NATIVE_PGXGD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=20 | awk '{print $3}')
NATIVE_PGXD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=4 | awk '{print $3}')
# v43: the dusk/vignette composition states (k=14/30, both carts)
NATIVE_T_C_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=14 | awk '{print $3}')
NATIVE_T_F_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=30 | awk '{print $3}')
NATIVE_PGX_C_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=14 | awk '{print $3}')
NATIVE_PGX_F_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=30 | awk '{print $3}')
[ -n "$NATIVE_A_F1" ] || { echo "FAIL: native hash probe produced nothing"; exit 1; }
[ -n "$NATIVE_T_F1" ] || { echo "FAIL: native hash probe produced nothing (tex)"; exit 1; }
[ -n "$NATIVE_ADD_F1" ] || { echo "FAIL: native hash probe produced nothing (add)"; exit 1; }
[ -n "$NATIVE_TG_F1" ] || { echo "FAIL: native hash probe produced nothing (TG)"; exit 1; }
[ -n "$NATIVE_ADDGD_F1" ] || { echo "FAIL: native hash probe produced nothing (AddGD)"; exit 1; }
[ -n "$NATIVE_PGX_F1" ] || { echo "FAIL: native hash probe produced nothing (PGX)"; exit 1; }
[ -n "$NATIVE_PGXGD_F1" ] || { echo "FAIL: native hash probe produced nothing (PGXGD)"; exit 1; }
[ -n "$NATIVE_T_C_F1" ] || { echo "FAIL: native hash probe produced nothing (T_C)"; exit 1; }
[ -n "$NATIVE_PGX_F_F1" ] || { echo "FAIL: native hash probe produced nothing (PGX_F)"; exit 1; }

# ---- 5. the HTTP server + the gate runs ----
PORT=$((20000 + RANDOM % 20000))
( cd web && python3 -m http.server "$PORT" > /dev/null 2>&1 & echo $! > "$WORK/server.pid" )
# wait until the port actually answers (a cold python start can take a beat)
for i in $(seq 1 40); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then exec 3>&- 3<&-; break; fi
  sleep 0.25
done

run_gate() {  # $1 = cfg, $2 = knobs, $3 = frame, $4 = extra URL params (optional)
  local cfg=$1 knobs=$2 frame=$3 extra=${4:-} out=""
  for attempt in 1 2; do
    out=$(timeout 90 "$CHROME" --headless=new --no-sandbox --disable-gpu \
      --no-proxy-server --enable-unsafe-swiftshader --use-angle=swiftshader \
      --user-data-dir="$WORK/profile-$cfg-$attempt" \
      --virtual-time-budget=20000 --dump-dom \
      "http://127.0.0.1:$PORT/editor.html?gate=$GATE&cfg=$cfg&frame=$frame&knobs=$knobs$extra" \
      2>/dev/null | rg -o 'GATEJSON\{[^"]*"config":"'"$cfg"'".*\}' | head -1 | sed 's/^GATEJSON//')
    # a verdict carrying an error (the frame-race self-check, a failed
    # fetch) is a cold-start casualty too — one retry, then it's real
    if [ -n "$out" ] && ! echo "$out" | rg -q '"error"'; then break; fi
  done
  echo "$out"
}

parse_fail() { echo "$1" | python3 -c "import json,sys; print(json.load(sys.stdin)['fail'])" 2>/dev/null || echo PARSE_FAIL; }
field() { echo "$1" | python3 -c "import json,sys; j=json.load(sys.stdin); print(j.get('$2','?'))" 2>/dev/null; }

declare -A PIXHASH HASHOF
for CFG in A_f1 A_f4 B_f1 C_f1 E_f1 E_f4 F_f1 T_f1 T_f4 TG_f1 TG_f4 TGD_f1 TD_f1 Add_f1 AddG_f1 AddGD_f1 AddD_f1 PGX_f1 PGXG_f1 PGXGD_f1 PGXD_f1 T_C_f1 T_F_f1 PGX_C_f1 PGX_F_f1; do
  case $CFG in
    A_f1) KNOBS=0; FRAME=1; NAT=$NATIVE_A_F1; GATE=web_probe; EXTRA="" ;;
    A_f4) KNOBS=0; FRAME=4; NAT=$NATIVE_A_F4; GATE=web_probe; EXTRA="" ;;
    B_f1) KNOBS=1; FRAME=1; NAT=$NATIVE_B_F1; GATE=web_probe; EXTRA="" ;;
    C_f1) KNOBS=14; FRAME=1; NAT=$NATIVE_C_F1; GATE=web_probe; EXTRA="" ;;
    E_f1) KNOBS=16; FRAME=1; NAT=$NATIVE_E_F1; GATE=web_probe; EXTRA="" ;;
    E_f4) KNOBS=16; FRAME=4; NAT=$NATIVE_E_F4; GATE=web_probe; EXTRA="" ;;
    F_f1) KNOBS=30; FRAME=1; NAT=$NATIVE_F_F1; GATE=web_probe; EXTRA="" ;;
    T_f1) KNOBS=0; FRAME=1; NAT=$NATIVE_T_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=T_f1.derived" ;;
    T_f4) KNOBS=0; FRAME=4; NAT=$NATIVE_T_F4; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=T_f4.derived" ;;
    TG_f1) KNOBS=16; FRAME=1; NAT=$NATIVE_TG_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=TG_f1.derived" ;;
    TG_f4) KNOBS=16; FRAME=4; NAT=$NATIVE_TG_F4; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=TG_f4.derived" ;;
    TGD_f1) KNOBS=20; FRAME=1; NAT=$NATIVE_TGD_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=TGD_f1.derived" ;;
    TD_f1) KNOBS=4; FRAME=1; NAT=$NATIVE_TD_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=TD_f1.derived" ;;
    Add_f1) KNOBS=0; FRAME=1; NAT=$NATIVE_ADD_F1; GATE=web_probe_add; EXTRA="&forge=webadd&minstream=300&exp=add_expectations&ref=Add_f1.derived" ;;
    AddG_f1) KNOBS=16; FRAME=1; NAT=$NATIVE_ADDG_F1; GATE=web_probe_add; EXTRA="&forge=webadd&minstream=300&exp=add_expectations&ref=AddG_f1.derived" ;;
    AddGD_f1) KNOBS=20; FRAME=1; NAT=$NATIVE_ADDGD_F1; GATE=web_probe_add; EXTRA="&forge=webadd&minstream=300&exp=add_expectations&ref=AddGD_f1.derived" ;;
    AddD_f1) KNOBS=4; FRAME=1; NAT=$NATIVE_ADDD_F1; GATE=web_probe_add; EXTRA="&forge=webadd&minstream=300&exp=add_expectations&ref=AddD_f1.derived" ;;
    PGX_f1) KNOBS=0; FRAME=1; NAT=$NATIVE_PGX_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_f1.derived" ;;
    PGXG_f1) KNOBS=16; FRAME=1; NAT=$NATIVE_PGXG_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGXG_f1.derived" ;;
    PGXGD_f1) KNOBS=20; FRAME=1; NAT=$NATIVE_PGXGD_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGXGD_f1.derived" ;;
    PGXD_f1) KNOBS=4; FRAME=1; NAT=$NATIVE_PGXD_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGXD_f1.derived" ;;
    T_C_f1) KNOBS=14; FRAME=1; NAT=$NATIVE_T_C_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=T_C_f1.derived" ;;
    T_F_f1) KNOBS=30; FRAME=1; NAT=$NATIVE_T_F_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=T_F_f1.derived" ;;
    PGX_C_f1) KNOBS=14; FRAME=1; NAT=$NATIVE_PGX_C_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_C_f1.derived" ;;
    PGX_F_f1) KNOBS=30; FRAME=1; NAT=$NATIVE_PGX_F_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_F_f1.derived" ;;
  esac
  J="$(run_gate "$CFG" "$KNOBS" "$FRAME" "$EXTRA")"
  # v48.1 hygiene: ONE leg-level retry for the documented cold-start class.
  # run_gate already retries internally (2 fresh chromium boots), but a
  # pressure window kills BOTH boots — observed twice on the PGX legs in
  # the 19th-wipe restore battery (a different leg each time, always the
  # error-JSON verdict {fail:1, error} with no probes/hash). Retry ONLY
  # the transient class — empty/PARSE_FAIL/error-key (the editor's catch
  # sets J.error on throw; a genuine verdict NEVER carries the key, so
  # rg '"error"' cannot fire on a real probe fail). A REAL probe fail
  # (probes present, fail>0) or a cross-tier hash mismatch NEVER retries:
  # those are the gate's substance, not the browser's cold start.
  RETX=""
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    J2="$(run_gate "$CFG" "$KNOBS" "$FRAME" "$EXTRA")"
    if [ -n "$J2" ] && [ "$J2" != "PARSE_FAIL" ] && ! echo "$J2" | rg -q '"error"'; then
      J="$J2"; RETX=" (retry)"
    fi
  fi
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    echo "  $CFG: FAIL — no verdict after leg retry (cold-start class persisted)"; FAIL=$((FAIL+1)); continue
  fi
  F=$(parse_fail "$J")
  HASH=$(field "$J" hash); PIX=$(field "$J" pixelHash)
  D=$(field "$J" diff)
  PIXHASH[$CFG]=$PIX; HASHOF[$CFG]=$HASH
  OK=ok
  [ "$F" = "0" ] || OK=FAIL
  # the cross-tier hash: the wasm hash (hex) vs the native (decimal)
  NATHEX=$(printf '%x' "$NAT" 2>/dev/null)
  if [ "$HASH" != "$NATHEX" ]; then OK=FAIL; XBIT="x-tier-hash"; else XBIT="x-tier-ok"; fi
  # v48.1: probes count via .get — the old j['probes'] raised KeyError
  # (traceback noise) whenever the transient class slipped through
  NP=$(echo "$J" | python3 -c "import json,sys; j=json.load(sys.stdin); p=j.get('probes'); print(len(p) if p is not None else '?')" 2>/dev/null || echo '?')
  echo "  $CFG: $OK — probes $NP$RETX fail=$F hash=$HASH $XBIT diff=[$D]"
  if [ "$OK" = "ok" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); fi
done

# ---- 5b. the v52 pak viewport legs (the editor's .lilapak consumption) ----
# Five chromium boots against gate/webquilt.lilapak — the editor's pak tab
# pipeline on its own WebGL2 context: QP (textured S=4096 full + the tamper
# refusal + the reload identity), QL2 (the explicit mid level NO budget
# walk can reach — the merge log's errors are not monotone), QS128/260/384
# (the AUTO selection legs: LOD0 with real holes / LOD4 / the full
# fallback). The three-way pin (file JSON / in-page walk / GPU pixels),
# the impossible-color scan, and the pick assert fire IN-PAGE; this loop
# carries the same cold-start retry law as the main loop (the transient
# class only — a REAL probe fail never retries).
GATE=webquilt   # the pak legs boot the quilt cart (run_gate reads $GATE —
                # the main loop's last case must NOT leak through here)
for CFG in QP_f1 QL2_f1 QS128_f1 QS260_f1 QS384_f1; do
  case $CFG in
    QP_f1)   PAKS=4096; PAKLOD=full ;;
    QL2_f1)  PAKS=4096; PAKLOD=2 ;;
    QS128_f1) PAKS=128;  PAKLOD=auto ;;
    QS260_f1) PAKS=260;  PAKLOD=auto ;;
    QS384_f1) PAKS=384;  PAKLOD=auto ;;
  esac
  EXTRA="&pak=webquilt&exp=quilt_expectations&pakS=$PAKS&paklod=$PAKLOD"
  J="$(run_gate "$CFG" 0 1 "$EXTRA")"
  RETX=""
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    J="$(run_gate "$CFG" 0 1 "$EXTRA")"
    RETX=" (retry)"
  fi
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    echo "  $CFG: FAIL — no verdict after leg retry (cold-start class persisted)"; FAIL=$((FAIL+1)); continue
  fi
  F=$(parse_fail "$J"); PIX=$(field "$J" pixelHash)
  PIXHASH[$CFG]=$PIX; HASHOF[$CFG]=$(field "$J" hash)
  SUM=$(echo "$J" | python3 -c "import json,sys
j=json.load(sys.stdin)
p=j.get('probes') or []
pk=j.get('pak') or {}
sc=pk.get('scan') or {}
rl=pk.get('reload') or {}
print('%d/%d art=%d scanbad=%d reload=%s' % (sum(1 for x in p if x['ok']), len(p), sc.get('artPx',-1), sc.get('bad',-1), rl.get('identical','-')))" 2>/dev/null || echo '?')
  OK=ok
  [ "$F" = "0" ] || OK=FAIL
  [ -n "$PIX" ] || OK=FAIL
  echo "  $CFG (pak viewport, $PAKLOD@S=$PAKS): $OK — probes $SUM pix=$PIX$RETX"
  if [ "$OK" = "ok" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); fi
done

# ---- 5c. the v59 multi-mesh pak viewport legs (the editor's per-mesh
# consumption) ----
# Two chromium boots against gate/webcrate.lilapak — the pak tab's mesh
# selector driven by the gate: ML (mesh 0 = Lid, the full four-quadrant
# art) and MB (mesh 1 = Box, texels 1..4, boundaries at px 384) — the two
# renders pixel-DIFFERENT, so a leg that draws the wrong mesh fails every
# probe. The three-way pin (file JSON / in-page walk / GPU pixels), the
# impossible-color scan, the shape pin over BOTH meshes' feeds, and the
# ML leg's tamper refusal + reload identity fire IN-PAGE; the same
# cold-start retry law as the quilt loop.
GATE=webcrate
for CFG in ML_f1 MB_f1; do
  case $CFG in
    ML_f1) PAKMESH=0 ;;
    MB_f1) PAKMESH=1 ;;
  esac
  EXTRA="&pak=webcrate&exp=crate_expectations&pakS=16&paklod=full&pakmesh=$PAKMESH"
  J="$(run_gate "$CFG" 0 1 "$EXTRA")"
  RETX=""
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    J="$(run_gate "$CFG" 0 1 "$EXTRA")"
    RETX=" (retry)"
  fi
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    echo "  $CFG: FAIL — no verdict after leg retry (cold-start class persisted)"; FAIL=$((FAIL+1)); continue
  fi
  F=$(parse_fail "$J"); PIX=$(field "$J" pixelHash)
  PIXHASH[$CFG]=$PIX; HASHOF[$CFG]=$(field "$J" hash)
  SUM=$(echo "$J" | python3 -c "import json,sys
j=json.load(sys.stdin)
p=j.get('probes') or []
pk=j.get('pak') or {}
sc=pk.get('scan') or {}
rl=pk.get('reload') or {}
rf=pk.get('refusal') or {}
print('%d/%d meshes=%d scanbad=%d reload=%s tamper=%s' % (sum(1 for x in p if x['ok']), len(p), pk.get('meshes','?'), sc.get('bad',-1), rl.get('identical','-'), ('ok' if rf.get('rc') == -8 else '-') if rf else '-'))" 2>/dev/null || echo '?')
  OK=ok
  [ "$F" = "0" ] || OK=FAIL
  [ -n "$PIX" ] || OK=FAIL
  echo "  $CFG (pak viewport, mesh $PAKMESH): $OK — probes $SUM pix=$PIX$RETX"
  if [ "$OK" = "ok" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); fi
done

# ---- 6. determinism: A_f1 and T_f1 again, fresh chromium processes ----
# (the documented cold-start flake class gets ONE retry per determinism run)
det_check() {  # $1 = label, $2... = the run_gate args
  local label=$1; shift
  local JH HP HH ok=1
  for attempt in 1 2; do
    JH="$(run_gate "$@")"
    HP=$(field "$JH" pixelHash); HH=$(field "$JH" hash)
    if [ -n "$HP" ] && [ "$HP" = "${PIXHASH[$label]:-}" ] && [ "$HH" = "${HASHOF[$label]:-}" ]; then
      echo "  determinism $label: ok — pixelHash $HP + state hash reproduced in a fresh process$([ $attempt -gt 1 ] && echo ' (retry)')"
      return 0
    fi
  done
  echo "  determinism $label: FAIL — pix '$HP' vs '${PIXHASH[$label]:-}', hash '$HH' vs '${HASHOF[$label]:-}'"
  return 1
}
GATE=web_probe
det_check A_f1 A_f1 0 1 && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v38: the gamma path's determinism — the ping-pong chain must reproduce
# the pixel hash AND the state hash in a fresh chromium process
det_check E_f1 E_f1 16 1 && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
GATE=web_probe_tex
det_check T_f1 T_f1 0 1 "&forge=webtex&minstream=300&exp=tex_expectations&ref=T_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v41: the gamma textured walk's determinism — the LUT-pair arm must
# reproduce the pixel hash AND the state hash in a fresh chromium process
det_check TG_f1 TG_f1 16 1 "&forge=webtex&minstream=300&exp=tex_expectations&ref=TG_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v42: the PGX walk's determinism — the quads' BigInt transform + the
# unified run walk must reproduce BOTH hashes in a fresh chromium process
GATE=web_probe_pgx
det_check PGX_f1 PGX_f1 0 1 "&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v43: the full-composition determinism — dusk+vignette over the textured
# AND PGX composites must reproduce BOTH hashes in a fresh chromium process
GATE=web_probe_tex
det_check T_F_f1 T_F_f1 30 1 "&forge=webtex&minstream=300&exp=tex_expectations&ref=T_F_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
GATE=web_probe_pgx
det_check PGX_F_f1 PGX_F_f1 30 1 "&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_F_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v52: the pak viewport's determinism — the quilt render (fresh walk, fresh
# upload, the reload-identity path) must reproduce the pixel hash AND the
# cart's state hash in a fresh chromium process
GATE=webquilt
det_check QP_f1 QP_f1 0 1 "&pak=webquilt&exp=quilt_expectations&pakS=4096&paklod=full" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v59: the multi-mesh pak viewport's determinism — the Lid render (fresh
# walk, fresh upload, the reload-identity path) must reproduce the pixel
# hash AND the cart's state hash in a fresh chromium process
GATE=webcrate
det_check ML_f1 ML_f1 0 1 "&pak=webcrate&exp=crate_expectations&pakS=16&paklod=full&pakmesh=0" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))

kill "$(cat "$WORK/server.pid")" 2>/dev/null
pkill -f "http.server $PORT" 2>/dev/null

echo "== web gate: $PASS pass, $FAIL fail =="
[ "$FAIL" = "0" ] && echo "WEB VERDICT: PASS" || { echo "WEB VERDICT: FAIL"; exit 1; }
