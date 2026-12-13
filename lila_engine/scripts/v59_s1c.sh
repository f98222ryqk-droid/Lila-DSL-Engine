# ---- INJECTED PRELUDE (v59 split; not gate lines) ----
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
if [ -n "${ZIG:-}" ]; then :
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
else ZIG=/home/z/tools/zig-x86_64-linux-0.16.0/zig; fi
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || { echo "web gate: FAIL — build lilac first (cargo build --release)"; exit 1; }
WORK=/tmp/webgate
PASS=0; FAIL=0
GATE_CART=web_probe.libyte
export LILA_NO_THREADS=1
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
# ---- END INJECTED PRELUDE ----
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

