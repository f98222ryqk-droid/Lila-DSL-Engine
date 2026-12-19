#!/usr/bin/env bash
# LILA engine build system — build-time profiles (the "CMake config.h"
# technique applied to a wasm VM).
#
# Every engine limit is a COMPTIME constant: profiles regenerate
# runtime/src/engine_config.zig, the Zig compiler specializes the whole
# memory map + pool code for that profile, and the result is exactly as
# tight as a hand-fixed build. Zero runtime cost for configurability.
#
# Usage:
#   scripts/build_engine.sh                 # default profile (v1 values)
#   scripts/build_engine.sh big             # 8MB / 2048 ent / 32 types ...
#   scripts/build_engine.sh mem_mb=8 max_ent=4096 max_types=64
#   scripts/build_engine.sh --map [profile|key=value ...]  # derived map only
#   scripts/build_engine.sh --so <dir> [profile] [--so-mode ReleaseFast]
#                                          # bench .so into its own dir (see
#                                          # build_so below — the soname/
#                                          # stale-engine traps live there)
#   scripts/build_engine.sh --test          # run the engine test suites
#   scripts/build_engine.sh --list          # list profiles
#
# Knobs: mem_mb max_types max_ent max_verts max_instr max_sprites max_texts
#        max_anims max_fns max_pool max_tracks max_sfx zbuffer3d(0/1)
#        gamma_blend(0/1) light3d(0/1) fog3d(0/1) sky_dusk(0/1) dither(0/1)
#        vignette(0/1)
#
# After building a non-default profile the committed engine_config.zig is
# RESTORED to defaults (repo hygiene) — the built artifacts keep the profile.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME="$ROOT/runtime"
CFG="$RUNTIME/src/engine_config.zig"
ZIG="${ZIG:-$HOME/.local/zig/zig}"

# Slice C hard rule: no build/test runs with a missing harness file.
bash "$ROOT/scripts/preflight_harness.sh" || exit 2

# ---------------- profiles ----------------
# v26.3: load_profile/apply_override/write_config/KNOBS moved verbatim to
# scripts/engine_profiles.sh (single source of truth — build_game.sh grew
# --profile and needed the same generators). Sourced, not duplicated.
source "$ROOT/scripts/engine_profiles.sh"

list_profiles() {
  echo "profiles:"
  echo "  default  mem=2MB   types=16   ent=512/type    verts=6000   instr=8192   (v1 values)  asset=16MB"
  echo "  big      mem=8MB   types=32   ent=2048/type   verts=12000  instr=12288  sprites=128 texts=64 fns=256 asset=64MB"
  echo "  huge     mem=24MB  types=64   ent=4096/type   verts=24000  instr=16384  sprites=192 texts=96 fns=512 asset=128MB"
  echo "  cinematic default limits + every v16 fidelity knob ON (gamma, light,"
  echo "           fog, sky, dither, vignette) — the showcase profile"
  echo "custom: build_engine.sh mem_mb=4 max_types=32 max_ent=1024 max_verts=9000 ..."
}

write_config() { # $1 = profile name  (generator lives in engine_profiles.sh)
  engine_write_config "$1" "$CFG"
}

build_all() {
  cd "$RUNTIME"
  echo "== building wasm (ReleaseSmall) =="
  "$ZIG" build-exe src/wasm.zig -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry \
      -rdynamic -O ReleaseSmall
  cp wasm.wasm "$ROOT/web/lila.wasm"
  echo "== building native runner (ReleaseSafe) =="
  # -lc: zig 0.16 requires the explicit libc opt-in (engine.zig getenv et al.)
  "$ZIG" build-exe src/runner.zig -O ReleaseSafe -lc
  echo "== map =="
  "$ZIG" run src/map_print.zig
}

# ---------------- bench .so mode (v26.3; v26.5: aot_all) ----------------
# The multi-profile A/B harness (bench_host) needs per-profile engine .so
# builds, and the config lifecycle (write -> build -> restore) belongs to
# THIS script — the ad-hoc dance was how the soname trap bit us. One .so
# per directory, always (build_engine.sh never emits two into one dir).
#
# v26.5: the bench rig links aot_all.zig (engine + AOT bridge in ONE .so,
# SONAME liblila_all.so) — bench_host's --aot mode dlopens a per-cart
# libgame_aot.so and installs its table through the bridge LIVING IN THE
# SAME engine instance the bench binary drives. Interp numbers stay
# comparable: same engine code, ReleaseSafe, only the symbol surface grew.
#
#   scripts/build_engine.sh --so runtime/bench_big big
#   scripts/build_engine.sh --so runtime/bench_huge huge --so-mode ReleaseFast
#
# Default mode ReleaseSafe = the runner's mode, so bench numbers are
# directly comparable to runner wall-clock. (net_rig keeps its own
# ReleaseFast .so recipe for the latency rig.)
SO_DIR=""; SO_MODE="ReleaseSafe"
build_so() {
  cd "$RUNTIME"
  echo "== building liblila_all.so ($SO_MODE) -> $SO_DIR (profile: $PROFILE) =="
  # --name lila_all pins the SONAME (run_diff.sh's proven recipe); one .so
  # per dir, rpaths point ONLY here (the SONAME family traps live in
  # bench_host.c's header and verify.sh gate 6)
  "$ZIG" build-lib src/aot_all.zig -dynamic -O "$SO_MODE" -lc \
      --name lila_all -femit-bin="$SO_DIR/liblila_all.so"
  echo "so: $SO_DIR/liblila_all.so (engine + AOT bridge; ONE .so per dir)"
}

# ---------------- test mode ----------------
# The v14 quality pass: the engine ships test suites — run them in one
# command instead of remembering six zig invocations.
run_tests() {
  cd "$RUNTIME"
  local failed=0
  # v23.7 part 5: test_v231 is BACK in the gate — it had drifted out of
  # this list, and the stale committed fixture hid three real loader/VM
  # desyncs (SPAWN extra-list walk, TRY operand width, TRY unwind target)
  # plus the vec4u8 lane-read leak behind never-executed assertions.
  # v23.9: test_ffast was missing from this gate (it existed but only ran
  # ad hoc) — now it and test_predecode (the fast-path differential) are
  # permanent members. A suite that exists but isn't listed is a suite
  # that will rot; this list is the single source of truth.
  # v66: test_raster left the gate WITH its subject — the CPU rasterizer
  # retired (GPU-only doctrine; the minimum target is integrated
  # graphics). test_v12 STAYS: its raster-determinism leg retired with
  # the raster, its token-encoding leg is the live contract.
  # v67: hostopt joins — its compact token map carries a differential
  # test against the retired 65536-slot histogram (byte-identical
  # batches + scatter), and the C-host batch feed has no movie to pin it.
  # v69: test_fassoc joins — the softfloat-retirement review's adversarial
  # ordering proof (reassociation / FMA-contraction / subnormal / identity-
  # fold traps, engine vs the source-order softfloat oracle). The cart also
  # runs in run_diff.sh so all three backends prove it over 600 frames.
  # v70: test_awf retired WITH its subject (the corridor-frontier march) and
  # test_mosaic_analytic takes the slot — the closed-form analytic layer that replaced
  # it (differential oracle + geometry + determinism + bins gates).
  # v1.0 S2: the historical suite names above (test_v7 ... lila_opt) pointed
  # at files that were removed with their old subjects. The list is restored to
  # the suites that exist now and covers the modules that had no unit suite:
  # physics (test_physics/test_phys3d*), layout carve (test_layout_carve/
  # test_sim_dynamic/test_out_arena), textures (test_textures), strings
  # (test_strings), audio (test_audio/test_audio_mixer/test_audio_spatial) and
  # shadows (test_shadows). wasm inline tests need the retired fixture; the
  # wasm tier is covered by test_wasm_diff.sh instead.
  for t in test_layout test_layout_carve test_out_arena test_sim_dynamic test_physics test_phys3d test_phys3d_capsules test_textures test_strings test_audio test_audio_mixer test_audio_spatial test_shadows hostopt test_mosaic_analytic test_mosaic_octa_meshlet test_culling test_drawq_arena test_ffast_ops test_fma_diff test_fmath_trig test_gen_handles test_line_edge test_present test_render_gen test_render_v2 test_rotor test_rsqrt test_sat test_sector_math test_shade_v8 test_state test_vm_interp_audio; do
    echo "== $t =="
    # -lc: zig 0.16 demands an explicit libc opt-in when a suite's transitive
    # imports touch std.c (v17+ engine suites do); the pure-core suites are
    # unaffected by the extra link.
    "$ZIG" test src/$t.zig -lc || failed=1
  done
  if [[ $failed -ne 0 ]]; then
    echo "TESTS FAILED"; exit 1
  fi
  echo "all engine tests passed"
}

# ---------------- arg parsing ----------------
if [[ "${1:-}" == "--test" ]]; then
  run_tests
  exit 0
fi

# --so <dir> [--so-mode <mode>] [profile | key=value ...] — bench .so build
if [[ "${1:-}" == "--so" ]]; then
  [ $# -ge 2 ] || { echo "--so needs a target directory"; exit 1; }
  SO_DIR="$2"; shift 2
  # absolutize NOW: build_so cds into $RUNTIME before resolving the path,
  # and a worktree/other-cwd invocation would create the dir in the wrong
  # place (the exact trap this session hit)
  SO_DIR="$(mkdir -p "$SO_DIR" && cd "$SO_DIR" && pwd)"
  PROFILE="default"; OVERRIDES=()
  while [[ "${1:-}" == --* ]]; do
    case "$1" in
      --so-mode) [ $# -ge 2 ] || { echo "--so-mode needs a value"; exit 1; }
                 SO_MODE="$2"; shift 2 ;;
      *) echo "unknown --so flag '$1'"; exit 1 ;;
    esac
  done
  for a in "$@"; do
    if [[ "$a" == *=* ]]; then OVERRIDES+=("$a"); else PROFILE="$a"; fi
  done
  [ ${#OVERRIDES[@]} -gt 0 ] && [ "$PROFILE" == "default" ] && PROFILE="custom"
  load_profile "$PROFILE"
  for kv in "${OVERRIDES[@]:-}"; do
    [[ -z "$kv" ]] && continue
    apply_override "$kv"
  done
  cp "$CFG" "$CFG.default.bak"
  trap 'cp "$CFG.default.bak" "$CFG"; rm -f "$CFG.default.bak"' EXIT
  write_config "$PROFILE"
  build_so
  exit 0
fi

PROFILE="default"
OVERRIDES=()
PRINT_MAP_ONLY=0

if [[ $# -eq 0 ]]; then
  PROFILE="default"
elif [[ "$1" == "--list" ]]; then
  list_profiles; exit 0
elif [[ "$1" == "--map" ]]; then
  PRINT_MAP_ONLY=1; shift
  for a in "$@"; do
    if [[ "$a" == *=* ]]; then OVERRIDES+=("$a"); else PROFILE="$a"; fi
  done
  if [[ ${#OVERRIDES[@]} -gt 0 && "$PROFILE" == "default" ]]; then PROFILE="custom"; fi
else
  for a in "$@"; do
    if [[ "$a" == *=* ]]; then
      OVERRIDES+=("$a")
    else
      PROFILE="$a"
    fi
  done
  if [[ ${#OVERRIDES[@]} -gt 0 && "$PROFILE" != "custom" ]]; then
    # explicit profile + overrides = customized variant of that profile
    :
  fi
  if [[ ${#OVERRIDES[@]} -gt 0 && "$PROFILE" == "default" ]]; then PROFILE="custom"; fi
fi

load_profile "$PROFILE"
for kv in "${OVERRIDES[@]:-}"; do
  [[ -z "$kv" ]] && continue
  apply_override "$kv"
done

# backup the committed default config, restore on exit (repo hygiene)
cp "$CFG" "$CFG.default.bak"
trap 'cp "$CFG.default.bak" "$CFG"; rm -f "$CFG.default.bak"' EXIT

write_config "$PROFILE"

if [[ $PRINT_MAP_ONLY -eq 1 ]]; then
  cd "$RUNTIME" && "$ZIG" run src/map_print.zig
else
  build_all
  echo ""
  echo "built profile '$PROFILE' -> web/lila.wasm + runtime/runner"
  echo "(src/engine_config.zig restored to defaults)"
fi
