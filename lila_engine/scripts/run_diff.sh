#!/usr/bin/env bash
# run_diff.sh — v23.5 ABI v2 differential proof runner (the regression gate).
#
# For each corpus cart:
#   C backend:    lilac aot -> gcc -O2 -> link with lila_aot_diff.c + bridge .so
#                 -> run interp-vs-AOT, expect frame-for-frame bit-identity.
#   LLVM backend: lilac aot-llvm -> llvmlite parse+verify+emit .ll
#                 -> zig cc (clang) object -> link the same harness -> same proof.
#
# A cart passes only when pass 1 (pure interpreter) and pass 2 (AOT installed)
# produce the SAME lila_state_hash on EVERY frame. Run after ANY compiler,
# bridge, or runtime change:
#   bash scripts/run_diff.sh --all
#
# Requirements: cargo build --release (compiler/target/release/lilac),
# zig 0.16 on PATH (or $ZIG), gcc. Runtime fixtures are rebuilt from source.
#
# Usage: scripts/run_diff.sh <cart.lila> [frames]   (or --all for the corpus)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Slice C hard rule: listed fixtures/suites must exist before the corpus runs.
bash "$ROOT/scripts/preflight_harness.sh" || exit 2
# The engine sources the bridge is built from. A gate that must prove a
# runtime leg can point this at a PATCHED copy (test_spawn_stack.sh does).
RT="${LILA_RUNTIME_SRC:-$ROOT/runtime/src}"
export LILA_NO_THREADS=1  # C-host .so: zig 0.16 std.Thread.spawn is broken outside a Zig exe
LILAC=$ROOT/compiler/target/release/lilac
# The bridge, its two copies, the export snapshot and the per-cart build dirs
# used to be hardcoded under /tmp. That is shared between sessions on this VM,
# so a second session hits "Permission denied" on files another session owns
# (and a stale liblila_all.so in /tmp can silently win the dynamic load). Root
# every scratch path at $TMPDIR instead: TMPDIR=$HOME/tmp bash run_diff.sh.
BASE=${TMPDIR:-/tmp}
SO=$BASE/liblila_all.so
BRIDGE=$SO
WORK=$BASE/aotdiff
SCRIPTS="$ROOT/scripts"
# NOTE: `a || b && c` evaluates c even when a succeeds (sh precedence), which
# made ZIG capture TWO lines the moment `command -v zig` worked. Resolve
# explicitly instead.
if [ -n "${ZIG:-}" ]; then :;
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
else ZIG=/home/z/tools/zig-x86_64-linux-0.16.0/zig; fi

frames=${2:-600}
# v23.11: corpus default raised 180 -> 600. The SEL_W sp-drift bug class
# (state that accumulates per execution) is INVISIBLE at 180 frames — the
# old default passed while a whole-game AOT build segfaulted at ~500. Long
# runs are the only net that catches leaks; the corpus is the gate that
# must hold them.
pass=0; fail=0; failed_carts=()

cd "$ROOT" || exit 2
mkdir -p $WORK

# Build the combined engine+bridge .so FROM SOURCE every run — its SONAME
# (liblila_all.so) is what the dynamic loader resolves at runtime; a stale
# copy elsewhere in /tmp silently wins otherwise (this exact trap cost an
# hour of "two images" ghosting).
(cd "$RT" && "$ZIG" build-lib aot_all.zig -dynamic -O ReleaseFast -lc \
   --name lila_all -femit-bin=$SO) > /dev/null || { echo "BRIDGE BUILD FAILED"; exit 1; }
cp $SO $BASE/liblila_c.so
cp $SO $BASE/liblila_aot_bridge.so
# snapshot the bridge's export list ONCE per run — the phantom check used to
# re-invoke nm -D per symbol per cart, and a transient short read on the
# freshly-written .so flagged REAL exports as missing (demo19/lila_call_fn
# "phantom" that linked fine 30 seconds later).
nm -D "$SO" 2>/dev/null | awk '$2 == "T" || $2 == "W" {print $3}' | sort -u > "$WORK/bridge_exports.txt"
[ -s "$WORK/bridge_exports.txt" ] || { echo "EXPORT SNAPSHOT FAILED"; exit 1; }

build_and_run_c() {
  local cart=$1
  local name=$(basename "$cart" .lila)
  local out=$WORK/$name.c
  rm -rf "$out"; mkdir -p "$out"
  # v23.5: `lilac aot` writes lila_aot.c AND game.libyte from ONE pipeline —
  # diff against THAT cart so AOT-vs-interpreter share one compilation.
  $LILAC aot "$cart" -o "$out" > /dev/null 2>&1 || { echo "  [C] aot FAILED"; return 1; }
  cart="$out/game.libyte"
  gcc -O2 -I"$out" -I$ROOT/runtime/src -c "$out/lila_aot.c" -o "$out/lila_aot.o" 2>"$out/cc.log" \
    || { echo "  [C] cc FAILED:"; head -5 "$out/cc.log"; return 1; }
  # phantom-symbol check: every undefined lila_* must exist in the bridge
  local missing=$(nm -u "$out/lila_aot.o" | grep "lila_" | awk '{print $2}' | while read s; do
      grep -qx "$s" "$WORK/bridge_exports.txt" || echo "$s"; done)
  if [ -n "$missing" ]; then echo "  [C] PHANTOM SYMBOLS: $missing"; return 1; fi
  gcc -O2 -I"$out" -I$ROOT/runtime/src "$SCRIPTS/lila_aot_diff.c" "$out/lila_aot.o" -L"$BASE" -llila_c -llila_aot_bridge -Wl,-rpath,"$BASE" \
    -o "$out/diffbin" 2>"$out/link.log" || { echo "  [C] link FAILED:"; head -5 "$out/link.log"; return 1; }
  local cart_file=$2
  if [ -n "${LILA_DIFF_WAV_BASE:-}" ]; then
    LILA_DIFF_WAV="${LILA_DIFF_WAV_BASE}.c.wav" "$out/diffbin" "$cart_file" "$frames" > "$out/run.log" 2>&1 || { echo "  [C] RUN FAILED:"; tail -4 "$out/run.log"; return 1; }
  else
    "$out/diffbin" "$cart_file" "$frames" > "$out/run.log" 2>&1 || { echo "  [C] RUN FAILED:"; tail -4 "$out/run.log"; return 1; }
  fi
  grep -q "ALL .* BIT-IDENTICAL" "$out/run.log" || { echo "  [C] HASH MISMATCH:"; tail -4 "$out/run.log"; return 1; }
  return 0
}

build_and_run_llvm() {
  local cart=$1
  local name=$(basename "$cart" .lila)
  local out=$WORK/$name.ll
  rm -rf "$out"; mkdir -p "$out"
  $LILAC aot-llvm "$cart" -o "$out" > /dev/null 2>&1 || { echo "  [LLVM] aot-llvm FAILED"; return 1; }
  cart="$out/game.libyte"
  # zig cc = modern clang (LLVM 20+, opaque pointers REQUIRED — our IR is
  # opaque-only; llvmlite 0.44 is LLVM 15 typed-mode and cannot parse it)
  $ZIG cc -c -O2 "$out/lila_aot.ll" -o "$out/lila_aot.o" 2>"$out/ll.log" \
    || { echo "  [LLVM] ir FAILED:"; tail -5 "$out/ll.log"; return 1; }
  local tn=$(grep -o '@lila_aot_table = global \[[0-9]* x ptr\]' "$out/lila_aot.ll" | grep -o '[0-9]*')
  gcc -O2 -I"$out" -I$ROOT/runtime/src -DLILA_AOT_LLVM -DLILA_AOT_TABLE_N=${tn:-0} \
    "$SCRIPTS/lila_aot_diff.c" "$out/lila_aot.o" -L"$BASE" -llila_c -llila_aot_bridge -Wl,-rpath,"$BASE" \
    -o "$out/diffbin" 2>"$out/link.log" || { echo "  [LLVM] link FAILED:"; head -5 "$out/link.log"; return 1; }
  local cart_file=$2
  if [ -n "${LILA_DIFF_WAV_BASE:-}" ]; then
    LILA_DIFF_WAV="${LILA_DIFF_WAV_BASE}.ll.wav" "$out/diffbin" "$cart_file" "$frames" > "$out/run.log" 2>&1 || { echo "  [LLVM] RUN FAILED:"; tail -4 "$out/run.log"; return 1; }
  else
    "$out/diffbin" "$cart_file" "$frames" > "$out/run.log" 2>&1 || { echo "  [LLVM] RUN FAILED:"; tail -4 "$out/run.log"; return 1; }
  fi
  grep -q "ALL .* BIT-IDENTICAL" "$out/run.log" || { echo "  [LLVM] HASH MISMATCH:"; tail -4 "$out/run.log"; return 1; }
  return 0
}

run_cart() {
  local cart=$1
  local cart_file=$2
  local name=$(basename "$cart" .lila)
  printf '%-22s' "$name"
  local ok=1
  if build_and_run_c "$cart" "$cart_file"; then printf ' C:OK'; else printf ' C:FAIL'; ok=0; fi
  if build_and_run_llvm "$cart" "$cart_file"; then printf ' LLVM:OK\n'; else printf ' LLVM:FAIL\n'; ok=0; fi
  if [ $ok -eq 1 ]; then pass=$((pass+1)); else fail=$((fail+1)); failed_carts+=("$name"); fi
}

if [ "${1:-}" = "--all" ]; then
  declare -a CARTS=(
    demo/diff_core.lila demo/diff_garr.lila demo/micro.lila demo/demo19.lila
    demo/demo17.lila demo/delay.lila demo/mesh_demo.lila demo/diff_f64.lila
    demo/diff_vec4.lila demo/diff_pool.lila demo/diff_v4u.lila
    demo/diff_spat.lila demo/asset_showcase.lila
    demo/test_fassoc_fixture.lila
    demo/voidrunner.lila
    demo/mesh_tex.lila
    demo/mesh_skin.lila
    demo/forge_skin/skin_blend.lila
    demo/forge_clips/clip_walk.lila
    demo/ns_libraries/host.lila
    demo/diff_i64.lila
    demo/diff_tbl.lila
    demo/diff_loc.lila
    demo/forge_morph/morph_blend.lila
    demo/forge_multi/multi_sel.lila
    demo/forge_morphclip/morphclip.lila
    demo/phys3d.lila
    demo/phys3d_bodies.lila
    demo/phys3d_spin.lila
    demo/phys3d_capsules.lila
    demo/phys3d_car.lila
    demo/phys3d_textured.lila
        demo/phys3d_mips.lila demo/phys3d_scene.lila demo/phys3d_hud.lila
    demo/phys3d_hud_text.lila
    demo/phys3d_carhud.lila
    demo/phys3d_softshadow.lila
    demo/phys3d_casters.lila
    demo/audio_mixer.lila
    demo/audio_spatial.lila
  )
  for c in "${CARTS[@]}"; do
    # LOUD miss (v48.1 hygiene): a listed cart absent from the tree used to
    # be a SILENT skip — the pass count just shrank and the gate stayed
    # green (the exact rot this loop exists to prevent, hiding inside its
    # own [ -f ] guard). A listed cart MUST exist; absence is a failure.
    [ -f "$c" ] || { echo "$c LISTED BUT ABSENT (corpus rot — silent-skip class)"; fail=$((fail+1)); continue; }
    n=$(basename "$c" .lila)
    $LILAC build "$c" -o "$WORK/$n.libyte" > /dev/null 2>&1 || { echo "$c BUILD FAILED"; fail=$((fail+1)); continue; }
    run_cart "$c" "$WORK/$n.libyte"
  done
  # bench_cpu is a sed-template (LOOPN literal) — instantiate 100k iters
  sed 's/LOOPN/100000/' demo/bench_cpu.lila > "$WORK/bench_cpu.lila" 2>/dev/null \
    && $LILAC build "$WORK/bench_cpu.lila" -o "$WORK/bench_cpu.libyte" > /dev/null 2>&1 \
    && run_cart "$WORK/bench_cpu.lila" "$WORK/bench_cpu.libyte"
  # the runtime fixtures — REBUILT from source so the cart always matches
  # the current compiler's optimizer output (the committed .libyte can be
  # older than the tree; the AOT view must equal the PACKED view)
  declare -a FIX=(test_v23_fixture test_f32_fixture test_states_fixture test_v20_fixture)
  for f in "${FIX[@]}"; do
    # v48.1 hygiene fix: three of the four fixtures live in demo/, not
    # runtime/src/ (their suite docstrings — test_f32.zig, test_states.zig,
    # test_v20.zig — all name demo/ as the source home). The old
    # single-path lookup plus [ -f ] || continue SILENTLY skipped them
    # since the fixtures were first committed: the fixture arm degenerated
    # to 1-of-4 and the pass count absorbed the rot (20 instead of 23).
    # Two-path lookup + LOUD miss — a listed fixture with no source
    # anywhere is a gate failure, never a skip.
    src=$ROOT/runtime/src/$f.lila
    [ -f "$src" ] || src=$ROOT/demo/$f.lila
    cart=$WORK/$f.libyte
    [ -f "$src" ] || { echo "$f LISTED BUT NO SOURCE (looked in runtime/src/ and demo/ — silent-skip class)"; fail=$((fail+1)); continue; }
    $LILAC build "$src" -o "$cart" --emit-bridges "$WORK" > /dev/null 2>&1 || { echo "$f BUILD FAILED"; fail=$((fail+1)); continue; }
    run_cart "$src" "$cart"
  done
else
  cart=$1
  n=$(basename "$cart" .lila)
  $LILAC build "$cart" -o "$WORK/$n.libyte" > /dev/null 2>&1
  run_cart "$cart" "$WORK/$n.libyte"
fi

echo "----"
echo "PASS $pass  FAIL $fail"
[ $fail -gt 0 ] && printf 'failed: %s\n' "${failed_carts[*]}"
exit $fail
