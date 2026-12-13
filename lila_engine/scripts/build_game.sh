#!/usr/bin/env bash
# build_game.sh — v23.10 WHOLE-GAME AOT: one cart -> ONE native game binary.
#
#   scripts/build_game.sh <game.lila> [-o outdir] [--backend c|llvm]
#                                    [--frames N] [--skip-proof] [--bench]
#                                    [--profile default|big|huge|cinematic]
#                                    [--so] [--render]
#
# v78 --render (OPT_RENDER): synthesize the cart's own renderer FIRST
# (`lilac render`), stage the WHOLE engine into <out>/rt_src/ with
# mosaic.zig REPLACED by the generated module, and link the native binary
# against the STAGED tree — the game runs on its own synthesized renderer
# (the demo cart's documented loop). The differential proof (interp vs
# AOT movies) then runs on that build: both tiers append drawq rows through
# the SAME lila_drawq leaf, so the plane (and the frame) is tier-identical
# by construction. Static path only (--so is the host dlopen path).
#
# Pipeline (default — the static native binary):
#   1. `lilac aot` (or `aot-llvm`) — emits lila_aot.c/.ll + game.libyte from
#      ONE compile pass: the native view and the shipped cartridge are the
#      same bytes by construction (v23.5 ABI v2), and the generated code
#      carries the cart's FNV-1a hash (v23.10 ABI v3) so a runner can refuse
#      to execute it against any other image.
#   2. cc -O2 (C backend) or `zig cc` (LLVM backend) compiles the Tier-0
#      fns to lila_aot.o.
#   3. `zig build-exe runner.zig lila_aot.o` — the generic runner with the
#      game's native fn table STATICALLY LINKED IN. The runner's weak
#      accessors (lila_aot_table_ptr & co) resolve; `--aot` installs the
#      table after the cart loads, guarded by the hash + fn-count checks.
#   4. Differential proof, built in (unless --skip-proof):
#        a. the binary records a movie WITHOUT --aot (pure interpreter)
#        b. the binary records a movie WITH --aot (native Tier-0 fns)
#           -> the two movies (input log + per-frame state-hash chain) must
#              be BYTE-IDENTICAL
#        c. the interpreter-recorded movie REPLAYS with --aot and the hash
#           chain must verify (the netcode/TAS primitive on native code)
#        d. mismatch probe: --aot against a DIFFERENT cart must be REFUSED
#           (exit 2) — the hash guard actually bites
#      A whole-game build only ships green.
#
# v26.5 --so mode — AOT for the DLOPEN host path (Unity/Unreal embedding):
#   emits the .so trio instead of the static binary:
#     liblila_all.so   engine + AOT bridge in ONE shared object (ReleaseSafe,
#                      the bench .so mode — numbers comparable)
#     libgame_aot.so   the cart's compiled fn table: DT_NEEDED liblila_all.so
#                      + RUNPATH $ORIGIN (keep the pair side by side)
#     game.libyte      the cartridge
#   and proves it from the host's chair (aot_so_test.c): dlopen both, guarded
#   install via lila_aot_install_for_cart, interp-vs-AOT hash chains
#   byte-identical, wrong-hash/wrong-len installs refused, hot-swap
#   auto-uninstall. See the v26.5 AOT section in hosting/include/lila.h for
#   the host-side recipe. C backend only (LLVM backend: static path).
#
# Requirements: cargo build --release (lilac), zig 0.16, cc.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME="$ROOT/runtime"
LILAC=$ROOT/compiler/target/release/lilac
if [ -n "${LILAC_BIN:-}" ]; then LILAC="$LILAC_BIN"; fi
if [ -n "${ZIG:-}" ]; then :;
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
else ZIG=/home/z/tools/zig-x86_64-linux-0.16.0/zig; fi

cart=""
out=""
backend=c
frames=300
proof=1
bench=0
profile=default
so_mode=0
render=0
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    --backend) backend=$2; shift 2 ;;
    --frames) frames=$2; shift 2 ;;
    --skip-proof) proof=0; shift ;;
    --bench) bench=1; shift ;;
    --profile) profile=$2; shift 2 ;;
    --so) so_mode=1; shift ;;
    --render) render=1; shift ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) cart=$1; shift ;;
  esac
done
if [ -z "$cart" ] || [ ! -f "$cart" ]; then
  echo "usage: scripts/build_game.sh <game.lila> [-o outdir] [--backend c|llvm] [--frames N] [--skip-proof] [--bench] [--profile default|big|huge|cinematic] [--so] [--render]" >&2
  exit 2
fi
if [ ! -x "$LILAC" ]; then echo "lilac not built: (cd compiler && cargo build --release)" >&2; exit 2; fi

# v26.3 --profile: the engine's comptime limits come from engine_config.zig;
# the P24 stress carts (2048-4096 entities/type) refuse to LOAD on default.
# The profile generators live in ONE place (engine_profiles.sh) shared with
# build_engine.sh; the config lifecycle here is backup -> write -> build ->
# restore, exactly the build_engine.sh contract.
source "$ROOT/scripts/engine_profiles.sh"
load_profile "$profile"
CFG="$ROOT/runtime/src/engine_config.zig"
cp "$CFG" "$CFG.build_game.bak"
trap 'cp "$CFG.build_game.bak" "$CFG"; rm -f "$CFG.build_game.bak"' EXIT
engine_write_config "$profile" "$CFG"

name=$(basename "$cart" .lila)
# resolve the cart (and its dev assets) from the CALLER's cwd before we cd
case "$cart" in
  /*) cart_abs=$cart ;;
  *) cart_abs="$PWD/$cart" ;;
esac
cart=$cart_abs
out=${out:-"build/$name"}
case "$out" in
  /*) : ;;
  *) out="$PWD/$out" ;;
esac
mkdir -p "$out"
cd "$out" || exit 2
abs_out="$PWD"

if [ "$so_mode" -eq 1 ] && [ "$render" -eq 1 ]; then
  echo "--render is the static-binary path (--so is the host dlopen path)" >&2; exit 2
fi

echo "== 1/4 compile + AOT emit ($backend backend) =="
if [ "$so_mode" -eq 1 ]; then
  # ---------------- v26.5: the .so trio (dlopen host path) ----------------
  [ "$backend" = llvm ] && { echo "--so uses the C backend (llvm: build the static binary instead)" >&2; exit 2; }
  "$LILAC" aot "$cart" -o . || exit 1
  [ -f game.libyte ] || { echo "cart emit FAILED"; exit 1; }

  echo "== 2/4 link the .so pair (engine + cart AOT table) =="
  # ReleaseSafe = the bench .so mode, so A/B numbers are comparable.
  # --name lila_all pins the SONAME; run_diff.sh proved this recipe first.
  ( cd "$RUNTIME" && "$ZIG" build-lib src/aot_all.zig -dynamic -O ReleaseSafe -lc \
      --name lila_all -femit-bin="$abs_out/liblila_all.so" ) \
    || { echo "engine .so FAILED"; exit 1; }
  # the cart .so: NEEDED + RUNPATH $ORIGIN — the pair lives side by side
  # (the SONAME family trap; lila.h documents the contract)
  cc -O2 -fPIC -shared -I. -I"$ROOT/runtime/src" lila_aot.c -o libgame_aot.so \
     -L"$abs_out" -llila_all -Wl,-rpath,'$ORIGIN' \
    || { echo "cart .so FAILED"; exit 1; }
  # structural assertions — the linkage invariants the driver also proves
  # behaviorally, but cheap to enforce at build time
  readelf -d liblila_all.so | grep -qi "soname.*liblila_all.so" \
    || { echo "engine .so SONAME is not liblila_all.so"; exit 1; }
  readelf -d libgame_aot.so | grep -q "Shared library: \[liblila_all.so\]" \
    || { echo "cart .so has no NEEDED liblila_all.so"; exit 1; }

  echo "== 3/4 dlopen differential proof =="
  cc -O2 -Wall -Wextra -I"$ROOT/hosting/include" \
     "$ROOT/hosting/examples/c_host/aot_so_test.c" -ldl -o aot_so_test \
    || { echo "driver build FAILED"; exit 1; }
  foreign=""
  for cand in "$ROOT"/demo/demo17.libyte "$ROOT"/demo/demo.libyte \
              "$ROOT"/demo/delay.libyte "$ROOT"/demo/voidrunner.libyte; do
    if [ -f "$cand" ] && ! cmp -s "$cand" game.libyte; then foreign=$cand; break; fi
  done
  if [ -n "$foreign" ]; then
    ./aot_so_test "$abs_out" game.libyte "$frames" "$foreign" || exit 1
  else
    ./aot_so_test "$abs_out" game.libyte "$frames" || exit 1
  fi

  echo "== 4/4 done =="
  echo "engine .so   : $abs_out/liblila_all.so"
  echo "cart AOT .so : $abs_out/libgame_aot.so"
  echo "cartridge    : $abs_out/game.libyte"
  echo "host recipe  : hosting/include/lila.h — the v26.5 AOT section"
  exit 0
fi
if [ "$backend" = llvm ]; then
  "$LILAC" aot-llvm "$cart" -o . || exit 1
  "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o || { echo "ir compile FAILED"; exit 1; }
else
  "$LILAC" aot "$cart" -o . || exit 1
  cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o || { echo "cc FAILED"; exit 1; }
fi
[ -f game.libyte ] || { echo "cart emit FAILED"; exit 1; }

if [ "$render" -eq 1 ]; then
  echo "== 1b/4 synthesize THIS game's renderer (opt::render) =="
  "$LILAC" render "$cart" -o "$out/render" || exit 1
fi

echo "== 2/4 link the native game binary =="
if [ "$render" -eq 1 ]; then
  # stage the WHOLE engine (post profile-write) with mosaic.zig REPLACED by
  # the synthesized module — the binary runs the game's own renderer
  rm -rf "$out/rt_src"; mkdir -p "$out/rt_src"
  cp "$RUNTIME"/src/*.zig "$out/rt_src/"
  cp "$out/render/generated_renderer.zig" "$out/rt_src/mosaic.zig"
  RUNNER="$out/rt_src/runner.zig"
  echo "  staged engine: $out/rt_src (mosaic.zig = the synthesized module)"
else
  RUNNER="$ROOT/runtime/src/runner.zig"
fi
"$ZIG" build-exe "$RUNNER" lila_aot.o -O ReleaseSafe -lc \
  -femit-bin="$name" || { echo "link FAILED"; exit 1; }

echo "== 3/4 differential proof =="
if [ $proof -eq 1 ]; then
  # (a) interpreter movie
  "./$name" game.libyte --frames "$frames" --record movie_interp.lir >/dev/null 2>&1 \
    || { echo "interp run FAILED"; exit 1; }
  # (b) AOT movie — must be byte-identical
  "./$name" game.libyte --frames "$frames" --record movie_aot.lir --aot >/dev/null 2>&1 \
    || { echo "aot run FAILED"; exit 1; }
  cmp -s movie_interp.lir movie_aot.lir \
    || { echo "DIFFERENTIAL FAILED: AOT movie != interpreter movie"; exit 1; }
  echo "  movies byte-identical: $frames frames, hash chain matches"
  # (b2) v78 --render: the DRAWQ PLANE leg. The plane lives OUTSIDE c.mem
  # — the movie's hash chain deliberately does not cover it — so the plane
  # gets its own byte differential: both tiers append through the ONE
  # lila_drawq leaf, and the last frame's rows must compare identical.
  if [ "$render" -eq 1 ]; then
    "./$name" game.libyte --frames "$frames" --dump-drawq plane_interp.dq >/dev/null 2>&1 \
      || { echo "interp plane dump FAILED"; exit 1; }
    "./$name" game.libyte --frames "$frames" --dump-drawq plane_aot.dq --aot >/dev/null 2>&1 \
      || { echo "aot plane dump FAILED"; exit 1; }
    cmp -s plane_interp.dq plane_aot.dq \
      || { echo "DRAWQ PLANE DIFFERENTIAL FAILED: AOT plane != interpreter plane"; exit 1; }
    echo "  drawq plane byte-identical: interpreter vs AOT (the plane leg — c.mem hashes cannot see it)"
  fi
  # (c) interpreter movie replays ON the AOT build
  "./$name" game.libyte --replay movie_interp.lir --aot 2>&1 | grep -q "VERDICT: PASS" \
    || { echo "REPLAY FAILED: interpreter movie diverged on the AOT build"; exit 1; }
  echo "  interpreter-recorded movie replays bit-identically on native code"
  # (d) mismatch probe — the hash guard must REFUSE a foreign cart
  foreign=""
  for cand in "$ROOT"/demo/demo17.libyte "$ROOT"/demo/demo.libyte "$ROOT"/demo/delay.libyte; do
    if [ -f "$cand" ] && ! cmp -s "$cand" game.libyte; then foreign=$cand; break; fi
  done
  if [ -n "$foreign" ]; then
    "./$name" "$foreign" --frames 5 --aot >/dev/null 2>&1
    rc=$?
    if [ $rc -eq 2 ]; then
      echo "  hash guard: foreign cart refused (exit 2) — guard verified"
    else
      echo "HASH GUARD FAILED: foreign cart accepted (rc=$rc)"; exit 1
    fi
  fi
else
  echo "  (skipped: --skip-proof)"
fi

echo "== 4/4 done =="
echo "game binary : $abs_out/$name"
echo "cartridge   : $abs_out/game.libyte"
if [ "$render" -eq 1 ]; then
  echo "renderer    : $abs_out/rt_src/mosaic.zig (SYNTHESIZED — manifest $abs_out/render/render_manifest.json)"
fi
echo "run it      : $abs_out/$name game.libyte --aot --frames 3000"

if [ $bench -eq 1 ]; then
  echo ""
  echo "== bonus: A/B benchmark (min of 7 runs, $frames frames, profile: $profile) =="
  bi=0; best_i=""
  while [ $bi -lt 7 ]; do
    t0=$(date +%s%N)
    "./$name" game.libyte --frames "$frames" >/dev/null 2>&1
    t1=$(date +%s%N); ms=$(( (t1 - t0) / 1000000 ))
    if [ -z "$best_i" ] || [ "$ms" -lt "$best_i" ]; then best_i=$ms; fi
    bi=$((bi + 1))
  done
  bi=0; best_a=""
  while [ $bi -lt 7 ]; do
    t0=$(date +%s%N)
    "./$name" game.libyte --frames "$frames" --aot >/dev/null 2>&1
    t1=$(date +%s%N); ms=$(( (t1 - t0) / 1000000 ))
    if [ -z "$best_a" ] || [ "$ms" -lt "$best_a" ]; then best_a=$ms; fi
    bi=$((bi + 1))
  done
  echo "interpreter : ${best_i}ms"
  echo "whole-game AOT: ${best_a}ms  ($(awk "BEGIN{printf \"%.2f\", $best_i / $best_a}")x)"
fi
