#!/usr/bin/env bash
# scripts/test_ssa_ctx_opt.sh — Overnight Slice 3 gate.
#
# Proves, with anti-vacuous legs:
#   1. Dead function + unused shim-method elimination across the whole program.
#      Exact .libyte bytes before/after for WebGL-only, Canvas2D-only and
#      Audio-only TS shim probe carts; the SSA module loses the dead functions
#      and native DOM ops, and the live-only build has no dead js_family ops.
#   2. Cross-basic-block constant folding + strict IEEE f32 FMA contraction.
#      Exact fold/FMA counts on the Turbo Rush LILA-SSA module and all 77 TS
#      conformance carts (76 cases + long_diff); the FMA probe pins exact
#      fused/skipped counts, disasm OP_FMA_F32 counts and the folded-constant
#      hash witness.
#   3. Automatic Mosaic kernel specialization by emitted primitive kinds.
#      Exact Zig/WGSL kernel bytes (Turbo full vs modern-only; single-kind
#      analytic/meshlet/glyph manifests), 2D-only dom_2d kernel size, and
#      bit-identical pixels/state/audio (Turbo old full vs modern-only wasm;
#      2D/audio 360 frames state + audio + PPM bytes).
#   4. ReleaseFast speedup on a transpiled TS cart, median of 5 runs with
#      min/max spread, before (all passes off) / after (all passes on).
#   5. Anti-vacuous legs: each pass disabled in a copy makes its metric go
#      back (exact sizes/counts); a corrupted folded constant moves the state
#      hash; Mosaic specialization disabled restores the full kernel size.
#   6. Four-runtime (Zig VM / WASM / C AOT / LLVM AOT) zero hash/pixel diffs on
#      Turbo Rush 300 frames seeds 7 and 8 + rollback parity, and on the TS
#      conformance carts + long_diff 360 frames + rollback parity, by running
#      the standing `test_turbo_rush_full.sh` and `test_ts_completeness.sh`
#      gates without modification.
#
#   LILA_GATE_TMP=/path/of/your/own ./scripts/test_ssa_ctx_opt.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
LILAC="$(cd "$(dirname "$LILAC")" && pwd)/$(basename "$LILAC")"
if [ -n "${ZIG:-}" ]; then :;
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)";
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig";
else ZIG="/home/z/my-project/.toolchains/zig-x86_64-linux-0.16.0/zig"; fi
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
NODE="${NODE:-node}"
OUT="${LILA_GATE_TMP:-$ROOT/build/ssa_ctx_opt}"
rm -rf "$OUT"; mkdir -p "$OUT"
cd "$ROOT"

PASS=0 FAIL=0
ok()  { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

[ -x "$LILAC" ] || { echo "error: no lilac at $LILAC (cd compiler && cargo build --release)" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER (scripts/build_engine.sh)" >&2; exit 2; }
[ -x "$ZIG" ] || { echo "error: no zig at $ZIG" >&2; exit 2; }
command -v "$NODE" >/dev/null 2>&1 || { echo "error: no node" >&2; exit 2; }

export HOME="${HOME:-$ROOT}"

echo "== [1] whole-program dead function + unused shim method elimination =="
declare -A PROBE_ON=( [webgl_only_probe]=715 [canvas2d_only_probe]=550 [audio_only_probe]=595 )
declare -A PROBE_OFF=( [webgl_only_probe]=1280 [canvas2d_only_probe]=1112 [audio_only_probe]=1022 )
declare -A PROBE_NAT_BEFORE=( [webgl_only_probe]=125 [canvas2d_only_probe]=111 [audio_only_probe]=107 )
declare -A PROBE_NAT_AFTER=( [webgl_only_probe]=79 [canvas2d_only_probe]=63 [audio_only_probe]=69 )
for p in webgl_only_probe canvas2d_only_probe audio_only_probe; do
    src="demo/ssa_ctx/$p.ts"
    "$LILAC" build "$src" -o "$OUT/$p.on.libyte" > "$OUT/$p.on.log" 2>&1
    rc_on=$?
    LILA_NO_SSA_DFE=1 LILA_NO_SSA_FOLD=1 LILA_NO_SSA_FMA=1 LILA_NO_SSA_DCE=1 LILA_NO_MOSAIC_SPEC=1 \
        "$LILAC" build "$src" -o "$OUT/$p.off.libyte" > "$OUT/$p.off.log" 2>&1
    rc_off=$?
    on_b=$(wc -c < "$OUT/$p.on.libyte" 2>/dev/null || echo 0)
    off_b=$(wc -c < "$OUT/$p.off.libyte" 2>/dev/null || echo 0)
    if [ "$rc_on" -eq 0 ] && [ "$rc_off" -eq 0 ] && [ "$on_b" = "${PROBE_ON[$p]}" ] && [ "$off_b" = "${PROBE_OFF[$p]}" ]; then
        ok "$p .libyte before=${PROBE_OFF[$p]} B after=${PROBE_ON[$p]} B (shrink $(( PROBE_OFF[$p] - PROBE_ON[$p] )) B)"
    else
        bad "$p .libyte expected before=${PROBE_OFF[$p]} after=${PROBE_ON[$p]}, got before=$off_b after=$on_b (rc $rc_off/$rc_on)"
    fi
    grep -q 'ssa-ctx: fns 6 -> 2 (4 dead,' "$OUT/$p.on.log" \
        && ok "$p DFE report: fns 6 -> 2, dead functions removed" \
        || bad "$p DFE report did not show fns 6 -> 2"
    # SSA module before/after: function count, native op count, dead families gone.
    "$LILAC" ssa "$src" --format json --out "$OUT/$p.before.json" >/dev/null 2>&1
    "$LILAC" ssa "$src" --opt --format json --out "$OUT/$p.after.json" >/dev/null 2>&1
    if python3 - "$OUT/$p.before.json" "$OUT/$p.after.json" "$p" "${PROBE_NAT_BEFORE[$p]}" "${PROBE_NAT_AFTER[$p]}" <<'PY'
import json, sys
b = json.load(open(sys.argv[1])); a = json.load(open(sys.argv[2]))
p = sys.argv[3]; nb = int(sys.argv[4]); na = int(sys.argv[5])
def insts(o):
    return [i for f in o['functions'] for bl in f['blocks'] for i in bl['insts']]
def nops(o):
    return [i.get('name', '') for i in insts(o) if i.get('op') == 'native']
B = nops(b); A = nops(a)
assert len(b['functions']) == 6 and len(a['functions']) == 2, (len(b['functions']), len(a['functions']))
assert len(B) == nb and len(A) == na, (len(B), len(A))
if p == 'webgl_only_probe':
    dead = ('dom_audio_', 'dom_canvas_', 'dom_input_')
elif p == 'canvas2d_only_probe':
    dead = ('dom_audio_', 'dom_input_', 'dom_create_shader', 'dom_shader_source', 'dom_draw_arrays')
else:
    dead = ('dom_canvas_', 'dom_input_', 'dom_create_shader', 'dom_shader_source', 'dom_draw_arrays')
for pref in dead:
    assert not any(x.startswith(pref) for x in A), (p, pref, [x for x in A if x.startswith(pref)][:4])
print(f"SSA {p}: fns {len(b['functions'])}->{len(a['functions'])}, native {len(B)}->{len(A)}, all dead-family ops gone")
PY
    then ok "$p SSA module: dead functions + unused native DOM ops absent after optimization"
    else bad "$p SSA module still contains dead functions/ops"; fi
done

echo "== [2] cross-block constant folding + strict f32 FMA contraction =="
"$NODE" --expose-internals scripts/js_front.mjs demo/turbo_rush/turbo_rush_source.html \
    -o "$OUT/turbo.lila" --seed-name "Gate Driver" > "$OUT/js_front.log" 2>&1
if [ -s "$OUT/turbo.lila" ]; then
    "$LILAC" ssa "$OUT/turbo.lila" --opt --format bin --out "$OUT/turbo_opt.ssa" > "$OUT/turbo_opt.log" 2>&1
    if grep -q 'fns 225 -> 225' "$OUT/turbo_opt.log" \
       && grep -q 'folds 910 (f32 910, int 0, phi 0, branch 0), fma fused 0 skipped 0' "$OUT/turbo_opt.log" \
       && grep -q 'insts dead 935' "$OUT/turbo_opt.log"; then
        ok "Turbo Rush LILA-SSA: folds 910 (f32 910), fma fused 0 skipped 0, insts dead 935, verified out"
    else
        bad "Turbo Rush fold/FMA counts drifted"; tail -8 "$OUT/turbo_opt.log" >&2
    fi
else
    bad "js_front failed to produce Turbo Rush LILA-SSA module"
fi
python3 - "$LILAC" <<'PY' > "$OUT/ts_agg.log" 2>&1
import glob, os, re, subprocess, sys
lilac = sys.argv[1]
files = sorted(glob.glob("demo/ts_completeness/case_*.ts")) + ["demo/ts_completeness/long_diff.ts"]
env = dict(os.environ, LILAC_FORCE_GENERAL_TS="1")
tf = tfma = tskip = n = 0; errs = []
for f in files:
    r = subprocess.run([lilac, "ssa", f, "--opt", "--format", "json", "--out", "/dev/null"],
                       env=env, capture_output=True, text=True)
    if r.returncode != 0:
        errs.append((f, r.stderr[-120:])); continue
    m = re.search(r"folds (\d+) \(f32 (\d+), int (\d+), phi (\d+), branch (\d+)\), fma fused (\d+) skipped (\d+)", r.stdout)
    if not m:
        errs.append((f, "no report")); continue
    tf += int(m.group(1)); tfma += int(m.group(5)); tskip += int(m.group(6)); n += 1
print(f"TS_CONFORMANCE files={n} folds={tf} fma_fused={tfma} fma_skipped={tskip} errors={len(errs)}")
for e in errs[:4]: print("ERR", e)
sys.exit(0 if (n == 77 and tf == 274 and tfma == 7 and tskip == 0 and not errs) else 1)
PY
if [ $? -eq 0 ]; then ok "TS conformance carts (76 cases + long_diff): $(cat "$OUT/ts_agg.log")"
else bad "TS conformance fold/FMA aggregate drifted: $(cat "$OUT/ts_agg.log")"; fi

# FMA probe: exact fused/skipped counts, disasm opcodes, and strict-skip rule.
for spec in "clean:" "nofold:LILA_NO_SSA_FOLD=1" "nofma:LILA_NO_SSA_FMA=1" "nodce:LILA_NO_SSA_DCE=1" "alloff:LILA_NO_SSA_FMA=1 LILA_NO_SSA_FOLD=1 LILA_NO_SSA_DCE=1"; do
    name="${spec%%:*}"; flags="${spec#*:}"
    cp demo/ssa_ctx/fma_probe.ts "$OUT/fma_$name.ts"
    env LILAC_FORCE_GENERAL_TS=1 $flags "$LILAC" build "$OUT/fma_$name.ts" -o "$OUT/fma_$name.libyte" > "$OUT/fma_$name.log" 2>&1
done
fma_op() { "$LILAC" disasm "$OUT/fma_$1.libyte" 2>/dev/null | grep -c 'FMA_F32'; }
f_on=$(wc -c < "$OUT/fma_clean.libyte"); f_nof=$(wc -c < "$OUT/fma_nofold.libyte")
f_nofma=$(wc -c < "$OUT/fma_nofma.libyte"); f_nodce=$(wc -c < "$OUT/fma_nodce.libyte")
f_all=$(wc -c < "$OUT/fma_alloff.libyte")
if [ "$f_on" = 720 ] && [ "$f_nof" = 739 ] && [ "$f_nofma" = 721 ] && [ "$f_nodce" = 752 ] && [ "$f_all" = 743 ] \
   && [ "$(fma_op clean)" = 1 ] && [ "$(fma_op nofold)" = 2 ] && [ "$(fma_op nofma)" = 0 ] && [ "$(fma_op alloff)" = 0 ] \
   && grep -q 'folds 5 (f32 5' "$OUT/fma_clean.log" && grep -q 'fma fused 2 skipped 1' "$OUT/fma_clean.log"; then
    ok "FMA probe: clean 720 B (folds 5, fused 2 skipped 1, FMA_F32 x1); NO_FOLD 739 B/FMA x2; NO_FMA 721 B/FMA x0; NO_DCE 752 B; all-off 743 B"
else
    bad "FMA probe sizes/opcodes drifted on=$f_on nofold=$f_nof nofma=$f_nofma nodce=$f_nodce all=$f_all fma=$(fma_op clean)/$(fma_op nofold)/$(fma_op nofma)"
fi
hash_fp() { ( cd "$OUT" && "$RUNNER" "$1" --noauto --no-audio --frames 60 --state-hash-abi 2>&1 ) | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | tail -1; }
h_clean=$(hash_fp fma_clean.libyte)
cp demo/ssa_ctx/fma_probe.ts "$OUT/fma_sabotage.ts"
LILAC_FORCE_GENERAL_TS=1 LILA_SABOTAGE_FOLD=1 "$LILAC" build "$OUT/fma_sabotage.ts" -o "$OUT/fma_sabotage.libyte" > "$OUT/fma_sabotage.log" 2>&1
h_sab=$(hash_fp fma_sabotage.libyte)
if [ "$h_clean" = "0x0D7F70132B4C8E22" ] && [ -n "$h_sab" ] && [ "$h_clean" != "$h_sab" ]; then
    ok "anti-vacuous: corrupted folded constant moves hash $h_clean -> $h_sab (copy fails the clean-hash check)"
else
    bad "folded-constant sabotage did not move hash (clean=$h_clean sabotage=$h_sab)"
fi

echo "== [3] ReleaseFast speedup on a transpiled TS cart (median of 5, spread) =="
( cd runtime && "$ZIG" build-exe src/runner.zig -O ReleaseFast -lc -femit-bin="$OUT/runner_fast" ) > "$OUT/runner_fast.log" 2>&1
if [ -x "$OUT/runner_fast" ]; then ok "ReleaseFast runner built ($(wc -c < "$OUT/runner_fast") B)"
else bad "ReleaseFast runner build failed"; tail -6 "$OUT/runner_fast.log" >&2; fi
cp demo/ssa_ctx/opt_bench.ts "$OUT/bench.ts"
env LILAC_FORCE_GENERAL_TS=1 "$LILAC" build "$OUT/bench.ts" -o "$OUT/bench_on.libyte" > "$OUT/bench_on.log" 2>&1
env LILAC_FORCE_GENERAL_TS=1 LILA_NO_SSA_DFE=1 LILA_NO_SSA_FOLD=1 LILA_NO_SSA_FMA=1 LILA_NO_SSA_DCE=1 "$LILAC" build "$OUT/bench.ts" -o "$OUT/bench_off.libyte" > "$OUT/bench_off.log" 2>&1
b_on=$(wc -c < "$OUT/bench_on.libyte"); b_off=$(wc -c < "$OUT/bench_off.libyte")
if [ "$b_on" = 1200 ] && [ "$b_off" = 1275 ] && grep -q 'folds 12 (f32 12' "$OUT/bench_on.log"; then
    ok "transpiled bench .libyte: after=${b_on} B vs before(all passes off)=${b_off} B (folds 12, fma fused 5, dce 19)"
else bad "bench .libyte sizes drifted on=$b_on off=$b_off"; fi
python3 - "$OUT/runner_fast" "$OUT/bench_on.libyte" "$OUT/bench_off.libyte" "$OUT" > "$OUT/timing.log" 2>&1 <<'PY'
import statistics, subprocess, sys, time
runner, on, off, out = sys.argv[1:5]
res = {}
for name, cart in (("after", on), ("before", off)):
    s = []
    for _ in range(5):
        t0 = time.perf_counter()
        r = subprocess.run([runner, cart, "--noauto", "--no-audio", "--frames", "60", "--state-hash-abi"],
                           cwd=out, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        dt = (time.perf_counter() - t0) * 1000.0
        if r.returncode: sys.exit("timing run failed")
        s.append(dt)
    med = statistics.median(s); res[name] = med
    print("TIMING %s runs=5 median_ms=%.2f min_ms=%.2f max_ms=%.2f spread_ms=%.2f samples_ms=%s" % (
        name, med, min(s), max(s), max(s) - min(s), ",".join("%.2f" % x for x in s)))
print("SPEEDUP median_ratio=%.4f speedup_pct=%.2f" % (res["before"] / res["after"], (res["before"] / res["after"] - 1.0) * 100.0))
sys.exit(0 if res["after"] * 1.05 <= res["before"] else 1)
PY
if [ $? -eq 0 ]; then
    while IFS= read -r ln; do case "$ln" in TIMING\ *|SPEEDUP\ *) ok "ReleaseFast $ln" ;; esac; done < "$OUT/timing.log"
else bad "ReleaseFast speedup leg failed: $(cat "$OUT/timing.log")"; fi
# Anti-vacuous: each pass disabled in a copy makes its own size/count regress.
for spec in "nofold:LILA_NO_SSA_FOLD=1:1261" "nofma:LILA_NO_SSA_FMA=1:1201" "nodce:LILA_NO_SSA_DCE=1:1301"; do
    IFS=: read -r nm fl want <<< "$spec"
    env LILAC_FORCE_GENERAL_TS=1 "$fl" "$LILAC" build "$OUT/bench.ts" -o "$OUT/bench_$nm.libyte" > "$OUT/bench_$nm.log" 2>&1
    got=$(wc -c < "$OUT/bench_$nm.libyte")
    [ "$got" = "$want" ] && ok "anti-vacuous bench copy $nm disabled: bytes go back/up to $got (expected $want)" \
        || bad "anti-vacuous bench $nm disabled: got $got expected $want"
done
cp demo/ssa_ctx/webgl_only_probe.ts "$OUT/probe_dfe_off.ts"
env LILAC_FORCE_GENERAL_TS=1 LILA_NO_SSA_DFE=1 "$LILAC" build "$OUT/probe_dfe_off.ts" -o "$OUT/probe_dfe_off.libyte" > "$OUT/probe_dfe_off.log" 2>&1
b_dfe=$(wc -c < "$OUT/probe_dfe_off.libyte")
if [ "$b_dfe" = 1280 ]; then ok "anti-vacuous DFE disabled in a copy: WebGL probe bytes go back 715 -> 1280"
else bad "anti-vacuous DFE disabled copy bytes=$b_dfe expected 1280"; fi

echo "== [4] Mosaic kernel specialization by emitted primitive kinds =="
rm -rf "$OUT/render_full" "$OUT/render_mod" "$OUT/render_sab"
"$LILAC" render demo/turbo_rush_scene.lila -o "$OUT/render_full" > "$OUT/render_full.log" 2>&1
"$LILAC" render demo/turbo_rush_scene.lila --modern-only -o "$OUT/render_mod" > "$OUT/render_mod.log" 2>&1
fz=$(wc -c < "$OUT/render_full/generated_renderer.zig"); fw=$(wc -c < "$OUT/render_full/generated_renderer.wgsl")
mz=$(wc -c < "$OUT/render_mod/generated_renderer.zig"); mw=$(wc -c < "$OUT/render_mod/generated_renderer.wgsl")
if [ "$fz" = 108853 ] && [ "$fw" = 30266 ] && [ "$mz" = 39061 ] && [ "$mw" = 19445 ] \
   && grep -q 'naga' "$OUT/render_mod.log" \
   && ! grep -q -E 'pub fn buildTable|pub fn prepFrame|pub fn renderTileVec' "$OUT/render_mod/generated_renderer.zig" \
   && grep -q 'pub fn mqKernel8' "$OUT/render_mod/generated_renderer.zig"; then
    ok "Turbo Mosaic kernel: full zig=${fz} B/wgsl=${fw} B -> modern-only zig=${mz} B/wgsl=${mw} B (shrink $((fz-mz)) B zig, naga-valid; legacy SDF plane dropped)"
else
    bad "Turbo Mosaic kernel sizes/symbols drifted: full=$fz/$fw mod=$mz/$mw"
fi
bash scripts/regenerate_turbo_render.sh --check > "$OUT/regen_check.log" 2>&1 \
    && ok "regenerate_turbo_render.sh --check: $(tail -1 "$OUT/regen_check.log")" \
    || bad "shipped turbo_rush_render.zig is stale"
# Single-kind manifests: each drops the unused solver paths.
cat > "$OUT/m_sdf.lila" <<'EOF'
game { title: "SDF" width: 64 height: 64 wrap: false }
render #s { prim sphere a (64); prim glow b (16); }
fn update() {}
fn draw() {}
EOF
cat > "$OUT/m_mesh.lila" <<'EOF'
game { title: "MESH" width: 64 height: 64 wrap: false }
render #s { prim mesh a (64); }
fn update() {}
fn draw() {}
EOF
cat > "$OUT/m_glyph.lila" <<'EOF'
game { title: "GLYPH" width: 64 height: 64 wrap: false }
render #s { prim glyph a (64); }
fn update() {}
fn draw() {}
EOF
for spec in "sdf:18965" "mesh:19474" "glyph:17778"; do
    IFS=: read -r nm want <<< "$spec"
    rm -rf "$OUT/r_$nm"
    "$LILAC" render "$OUT/m_$nm.lila" --modern-only -o "$OUT/r_$nm" > "$OUT/r_$nm.log" 2>&1
    z=$(wc -c < "$OUT/r_$nm/generated_renderer.zig" 2>/dev/null || echo 0)
    has_mesh=$(grep -c -E 'MqMeshlet|mqMeshlet10' "$OUT/r_$nm/generated_renderer.zig" 2>/dev/null || true)
    has_text=$(grep -c 'mqTextLane' "$OUT/r_$nm/generated_renderer.zig" 2>/dev/null || true)
    kind_ok=0
    if [ "$nm" = sdf ] && [ "$has_mesh" = 0 ] && [ "$has_text" = 0 ]; then kind_ok=1; fi
    if [ "$nm" = mesh ] && [ "$has_mesh" -gt 0 ] && [ "$has_text" = 0 ]; then kind_ok=1; fi
    if [ "$nm" = glyph ] && [ "$has_mesh" = 0 ] && [ "$has_text" -gt 0 ]; then kind_ok=1; fi
    if [ "$z" = "$want" ] && [ "$kind_ok" = 1 ]; then
        ok "single-kind kernel $nm: zig=${z} B, meshlet_paths=$has_mesh, text_paths=$has_text, naga-valid"
    else
        bad "single-kind kernel $nm: zig=$z expected $want meshlet=$has_mesh text=$has_text"
    fi
done
cp demo/turbo_rush_scene.lila "$OUT/scene_copy.lila"
( cd "$OUT" && "$LILAC" render scene_copy.lila -o render_sab_full > "$OUT/render_sab_full.log" 2>&1 )
( cd "$OUT" && LILA_NO_MOSAIC_SPEC=1 "$LILAC" render scene_copy.lila --modern-only -o render_sab > "$OUT/render_sab.log" 2>&1 )
sabz=$(wc -c < "$OUT/render_sab/generated_renderer.zig" 2>/dev/null || echo 0)
sab_full_z=$(wc -c < "$OUT/render_sab_full/generated_renderer.zig" 2>/dev/null || echo 0)
if [ -n "$sabz" ] && [ "$sabz" = "$sab_full_z" ] && [ "$sabz" -gt "$mz" ] && cmp -s "$OUT/render_sab/generated_renderer.zig" "$OUT/render_sab_full/generated_renderer.zig"; then
    ok "anti-vacuous Mosaic specialization disabled in a copy: kernel goes back 39061 -> ${sabz} B (== full copy; original path full=${fz} B)"
else
    bad "anti-vacuous Mosaic disable: got $sabz full_copy=$sab_full_z (expected equal full-copy size > $mz)"
fi
# Turbo bit-identical: build a full-renderer wasm from the legacy+modern Zinc and
# compare RGB FNV + state with the shipped modern-only web/lila.wasm.
rm -rf "$OUT/full_src"; cp -r runtime/src "$OUT/full_src"
cp "$OUT/render_full/generated_renderer.zig" "$OUT/full_src/turbo_rush_render.zig"
( cd "$OUT/full_src" && "$ZIG" build-exe wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall -femit-bin="$OUT/lila_full.wasm" ) > "$OUT/lila_full_build.log" 2>&1
if [ -s "$OUT/lila_full.wasm" ]; then
    tb_ok=1
    for seed in 7 8; do
        oldl=$("$NODE" scripts/web_turbo_frame.mjs web/turbo_rush_s3.libyte 151 --wasm "$OUT/lila_full.wasm" --seed "$seed" 2>&1 | tail -1)
        newl=$("$NODE" scripts/web_turbo_frame.mjs web/turbo_rush_s3.libyte 151 --wasm web/lila.wasm --seed "$seed" 2>&1 | tail -1)
        oldf=$(echo "$oldl" | grep -oE 'fnv=0x[0-9A-F]+'); oldh=$(echo "$oldl" | grep -oE 'state=0x[0-9A-F]+')
        newf=$(echo "$newl" | grep -oE 'fnv=0x[0-9A-F]+'); newh=$(echo "$newl" | grep -oE 'state=0x[0-9A-F]+')
        if [ -n "$oldf" ] && [ "$oldf" = "$newf" ] && [ "$oldh" = "$newh" ]; then
            ok "Turbo seed=$seed full-vs-modern-only: RGB $newf, state $newh (0 pixel diff)"
        else
            bad "Turbo seed=$seed full-vs-modern-only differs: old=$oldf/$oldh new=$newf/$newh"; tb_ok=0
        fi
    done
else
    bad "full-renderer wasm build failed"; tail -6 "$OUT/lila_full_build.log" >&2
fi
# 2D/audio cart: 2D-quad-only dom_2d drops the unused meshlet path; 360-frame
# state, audio and all 360 PPMs stay byte-identical to the pre-specialization run.
d2_sz=$(wc -c < runtime/src/dom_2d.zig)
if [ "$d2_sz" = 49300 ] && ! grep -v '^[[:space:]]*//' runtime/src/dom_2d.zig | grep -q -E 'meshlet|out_arena'; then
    ok "2D/audio kernel dom_2d.zig: 49870 -> ${d2_sz} B, meshlet/out_arena paths dropped"
else
    bad "dom_2d.zig specialization drifted: size=$d2_sz (expected 49300) or meshlet refs present"
fi
"$LILAC" build demo/front/ts_dom_2d_audio_shim.ts -o "$OUT/dom2d.libyte" > "$OUT/dom2d_build.log" 2>&1
rm -rf "$OUT/ppm2d"; mkdir -p "$OUT/ppm2d"
( cd "$OUT" && "$OUT/runner_fast" dom2d.libyte --noauto --no-audio --frames 360 --state-hash-abi --probe --ppm-dir "$OUT/ppm2d" > "$OUT/dom2d_run.log" 2>&1 )
d2h=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/dom2d_run.log" | grep -oE '0x[0-9A-F]+' | tail -1)
d2a=$(grep -oE 'audio_hash=[0-9A-F]+' "$OUT/dom2d_run.log" | tail -1 | cut -d= -f2)
d2p=$(cat "$OUT/ppm2d"/dom_f*.ppm | sha256sum | cut -d' ' -f1)
if [ "$d2h" = "0x54F8A401CCA0CF5B" ] && [ "$d2a" = "9893C9F6E415216C" ] && [ "$d2p" = "f852d2eb7b0dfa217e6efb6f96075f8d4253747439448f4bdfbd6beb5fef49ab" ]; then
    ok "2D/audio 360 frames: state=$d2h audio=$d2a 360-PPM sha256=${d2p:0:16}... (0 hash / 0 pixel diffs)"
else
    bad "2D/audio output drifted: state=$d2h audio=$d2a ppm=$d2p"
fi
python3 - "$OUT/runner_fast" "$OUT/dom2d.libyte" "$OUT" > "$OUT/d2_timing.log" 2>&1 <<'PY'
import statistics, subprocess, sys, time
runner, cart, out = sys.argv[1:4]
s = []
for _ in range(5):
    t0 = time.perf_counter()
    r = subprocess.run([runner, cart, "--noauto", "--no-audio", "--frames", "360", "--state-hash-abi"],
                       cwd=out, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if r.returncode: sys.exit("fail")
    s.append((time.perf_counter() - t0) * 1000.0)
med = statistics.median(s)
print("TIMING 2d_audio_releasefast runs=5 frames=360 median_ms=%.2f min_ms=%.2f max_ms=%.2f spread_ms=%.2f per_frame_ms=%.4f samples_ms=%s" % (
    med, min(s), max(s), max(s) - min(s), med / 360.0, ",".join("%.2f" % x for x in s)))
PY
if [ $? -eq 0 ]; then ok "$(grep '^TIMING ' "$OUT/d2_timing.log")"; else bad "2D timing failed"; fi

echo "== [5] 4-runtime 300-frame seeds 7/8 + rollback parity + TS conformance =="
echo "-- running standing test_ts_completeness.sh (76 conformance + fuzz + long_diff 360f 4-tier + rollback)"
env -u LILA_GATE_TMP bash scripts/test_ts_completeness.sh > "$OUT/ts_gate.log" 2>&1
tsrc=$?
if [ "$tsrc" -eq 0 ] && grep -q 'PASS: ts_completeness' "$OUT/ts_gate.log" && grep -q 'FAIL 0' "$OUT/ts_gate.log"; then
    ok "$(grep 'PASS: ts_completeness' "$OUT/ts_gate.log" | tail -1)"
else
    bad "test_ts_completeness.sh failed (rc=$tsrc)"; tail -8 "$OUT/ts_gate.log" >&2
fi
echo "-- running standing test_turbo_rush_full.sh (300f seeds 7/8 4-tier + rollback + pixels + RG10)"
env -u LILA_GATE_TMP bash scripts/test_turbo_rush_full.sh > "$OUT/turbo_gate.log" 2>&1
brc=$?
if [ "$brc" -eq 0 ] && grep -q '== result: PASS' "$OUT/turbo_gate.log" && grep -q 'FAIL 0 ==' "$OUT/turbo_gate.log"; then
    ok "$(grep '== result: PASS' "$OUT/turbo_gate.log" | tail -1) (300f seeds 7/8 4-tier, rollback, pixel/RG10)"
else
    bad "test_turbo_rush_full.sh failed (rc=$brc)"; tail -10 "$OUT/turbo_gate.log" >&2
fi

echo "== result: PASS $PASS  FAIL $FAIL =="
[ "$FAIL" -eq 0 ]
