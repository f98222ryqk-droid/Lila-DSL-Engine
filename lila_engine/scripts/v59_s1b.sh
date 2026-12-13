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

