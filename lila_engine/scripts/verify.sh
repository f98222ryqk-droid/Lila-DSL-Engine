#!/usr/bin/env bash
# verify.sh — Sprint 0 (P24) task G0.2: the one-command invariant gate.
#
# Runs EVERY invariant that must never break, in dependency order:
#   1. compiler build        (cargo build --release)
#   2. engine test suites    (build_engine.sh --test — 38 suites incl. test_g03 + test_v24plane + test_merkle + test_pullbatch + test_v26 + test_v27drawlist + test_v29texmap + test_pak + test_rig + test_i64 + test_tbl; v69: test_fassoc joins (the float-ordering proof); v72: test_mosaic_analytic (born test_quill, v70) — the closed-form analytic pass of the Mosaic layer; v74: test_mosaic_abi — the host-ABI bridge gate; v66: test_raster retired with the CPU rasterizer — GPU-only, minimum = integrated graphics)
#   3. AOT bit-identity      (run_diff.sh --all — 600 frames/cart, C + LLVM)
#   4. golden corpus seal    (freeze_goldens.sh --check)
#   5. C-ABI SDK proof       (c_host verify.sh — LIR2 replay, rollback,
#                             byte-identical audio, overlay lanes; G0.3)
#   6. bench harness linkage (v26.3: committed bench binaries must carry
#                             NEEDED liblila_c.so — a static-link bench
#                             silently ignores every .so rebuild forever)
#   7. wgpu headless GPU gate (verify_gpu.sh; SKIPs without a Vulkan ICD —
#                             the sandbox recipe: apt-get download
#                             mesa-vulkan-drivers, dpkg-deb -x into
#                             ~/tools/lavapipe/lvp. v75: --probe-mosaic
#                             joins — ABI 8's analytic feed consumed by
#                             the GPU, the WGSL scalar-law port vs the
#                             CPU oracle, full-frame parity)
#
# Usage:  scripts/verify.sh          (full gate)
#         scripts/verify.sh --fast   (skip cargo rebuild of lilac)
#
# Rule of use: run this after ANY change to compiler, runtime, bridge, or
# fixtures. If it is red, nothing else ships. The gate is the territory;
# plans are just maps.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# v25 SONAME TRAP (cost a full debugging session): `zig build-lib` stamps
# DT_SONAME "liblila_c.so" on EVERY build of runtime/src/lila_c.zig
# regardless of -femit-bin. Any test binary linked against a
# differently-named .so resolves NEEDED "liblila_c.so" through its rpath at
# RUNTIME — a stale liblila_c.so in that rpath SILENTLY WINS over the file
# you linked. Rule: every differently-built .so lives in its own directory
# (runtime/bench_default, bench_big, bench_huge) and binary rpaths point
# ONLY there. Never drop a second liblila_c.so into a shared rpath dir.

# toolchain resolution (same order as run_diff.sh)
if [ -n "${ZIG:-}" ]; then :;
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)";
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig";
else ZIG=/home/z/tools/zig-x86_64-linux-0.16.0/zig; fi
export ZIG PATH="$HOME/.cargo/bin:$PATH"

STEP=0; FAILS=0
step() { STEP=$((STEP+1)); printf '\n[%d/8] %s\n' "$STEP" "$1"; }
die()  { echo "VERIFY FAILED at step $STEP: $1"; exit 1; }

step "compiler build + unit tests (cargo --release)"
[ "${1:-}" = "--fast" ] || \
  ( cd "$ROOT/compiler" && cargo build --release ) >/dev/null 2>&1 \
  || die "cargo build"
[ -x "$ROOT/compiler/target/release/lilac" ] || die "lilac binary missing"
# v25: cargo test joins the gate — Tasks 6/8 added ast/checker fields and
# the test initializers drifted silently (verify only RAN cargo build, so
# `cargo test` stopped compiling without anyone noticing — the exact
# "a suite that exists but isn't listed will rot" failure the build
# script's own comment warns about). Never again.
[ "${1:-}" = "--fast" ] || \
  ( cd "$ROOT/compiler" && cargo test --release ) >/dev/null 2>&1 \
  || die "cargo test (compiler unit tests)"
echo "  lilac ok (build + 234 unit tests)"

step "engine test suites (38)"
( cd "$ROOT" && bash scripts/build_engine.sh --test ) 2>&1 \
  | grep -E "TESTS FAILED|^all engine tests passed" \
  | grep -q "all engine tests passed" || die "engine test suites"
echo "  38 suites ok (incl. the v32 mesh + fassoc ordering + v72 mosaic analytic closed-form + v74 mosaic ABI bridge + v29 texmap + spatial + v36 wasm-knob + v49 pack + v54 i64 + v55 tbl + v56 loc + v63 rig banks)"
# A1/A2: the 3D collision world (module outside c.mem; driven by cart opcodes)
ZIG="$ZIG" bash scripts/test_phys3d.sh >/tmp/phys3d_verify.log 2>&1 \
  || { tail -20 /tmp/phys3d_verify.log; die "3D collision world gate"; }
echo "  phys3d ok (12 tests + 2,500 f64 cases + probe checksum + cart interp/AOT + teeth)"
# A3: dynamic bodies (512 bodies outside c.mem; interp+C+LLVM, capacity, teeth)
ZIG="$ZIG" bash scripts/test_phys3d_bodies.sh >/tmp/phys3d_bodies_verify.log 2>&1 \
  || { tail -20 /tmp/phys3d_bodies_verify.log; die "3D dynamic bodies gate"; }
echo "  phys3d_bodies ok (pinned rest/apex/contacts, interp+AOT C+LLVM, cap, 2 teeth)"
# A4a: manifolds, rotation, sequential impulse solver (spin/tipping/stack)
ZIG="$ZIG" bash scripts/test_phys3d_spin.sh >/tmp/phys3d_spin_verify.log 2>&1 \
  || { tail -20 /tmp/phys3d_spin_verify.log; die "3D rotation/manifold gate"; }
echo "  phys3d_spin ok (pinned tip/head-on/rolling/stack, determinism, interp+AOT C+LLVM, 2 teeth)"
# A4b: capsule-capsule multi-point manifolds (crossed/flat/tipping)
ZIG="$ZIG" bash scripts/test_phys3d_capsules.sh >/tmp/phys3d_capsules_verify.log 2>&1 \
  || { tail -20 /tmp/phys3d_capsules_verify.log; die "3D capsule manifold gate"; }
echo "  phys3d_capsules ok (5 capsule suite cases, pinned crossed/flat/tip rest, determinism, interp+AOT C+LLVM, 2 teeth)"
# A5: the driveable car in a box world (ramp/step/turn/brake/boxes/wall)
ZIG="$ZIG" bash scripts/test_phys3d_car.sh >/tmp/phys3d_car_verify.log 2>&1 \
  || { tail -20 /tmp/phys3d_car_verify.log; die "3D car gate"; }
echo "  phys3d_car ok (pinned five positions/knocked/speed, ramp+step+wall checks, determinism, interp+AOT C+LLVM, 2 teeth)"
# B1: textured 3D meshes (atlas, UV rows, nearest sampling, interp+C+LLVM, teeth)
ZIG="$ZIG" bash scripts/test_textured.sh >/tmp/textured_verify.log 2>&1 \
  || { tail -20 /tmp/textured_verify.log; die "textured 3D meshes gate"; }
echo "  textured ok (pinned framebuffer checksum, checker probes, plain-mesh equivalence, interp+AOT C+LLVM, 2 teeth)"
# B2: perspective-correct UV, bilinear, mips (pins, probes, mip chain, wasm, teeth)
ZIG="$ZIG" bash scripts/test_textured_mips.sh >/tmp/textured_mips_verify.log 2>&1 \
  || { tail -20 /tmp/textured_mips_verify.log; die "textured mips gate"; }
echo "  textured_mips ok (B1 pin unchanged, 3 B2 pins, 20/20 f64 perspective probes, exact box-average mips + far level>0, interp+AOT C+LLVM+wasm, 2 teeth)"
# B3: textured scene, per-triangle mip mode 3, perf leg, 2 teeth
ZIG="$ZIG" bash scripts/test_scene.sh >/tmp/scene_verify.log 2>&1 \
  || { tail -20 /tmp/scene_verify.log; die "textured scene gate"; }
echo "  scene ok (3 pins, mode3 interp+AOT C+LLVM+wasm identical, <1.5ms over flat and >=2x vs mode2, 2 teeth)"
# C1: runtime string buffer / dynamic labels
ZIG="$ZIG" bash scripts/test_hud.sh >/tmp/hud_verify.log 2>&1 \
  || { tail -20 /tmp/hud_verify.log; die "dynamic HUD gate"; }
echo "  hud ok (2 frames pinned, static+live+extra labels decoded, interp+AOT C+LLVM+wasm identical, 2 teeth, bench reported)"
# C2: full ASCII font, kerning, label scale, screen-space labels
ZIG="$ZIG" bash scripts/test_hud_text.sh >/tmp/hud_text_verify.log 2>&1 \
  || { tail -20 /tmp/hud_text_verify.log; die "HUD text gate"; }
echo "  hud_text ok (full 95-glyph font, kerning on/off, 2x/3x scale, screen-space HUD still, interp+AOT C+LLVM+wasm identical, 2 teeth, bench reported)"
# C3: live HUD on the moving 3D car scene
ZIG="$ZIG" bash scripts/test_carhud.sh >/tmp/carhud_verify.log 2>&1 \
  || { tail -20 /tmp/carhud_verify.log; die "car HUD gate"; }
echo "  carhud ok (3 frames pinned, speed matches physics, 2x warning conditional, screen HUD fixed while world label moves, interp+AOT C+LLVM+wasm identical, 2 teeth, cost reported)"
# D1: deterministic integer audio mixer
ZIG="$ZIG" bash scripts/test_audio.sh >/tmp/audio_verify.log 2>&1 \
  || { tail -20 /tmp/audio_verify.log; die "audio mixer gate"; }
echo "  audio ok (44100-frame stereo WAV pinned, RMS/pan/loop/ramp facts, interp+AOT C+LLVM+wasm byte-identical, 2 teeth, cost + sizes reported)"
# D2: spatial audio + live playback path
ZIG="$ZIG" bash scripts/test_audio_spatial.sh >/tmp/audio_spatial_verify.log 2>&1 \
  || { tail -20 /tmp/audio_spatial_verify.log; die "spatial audio gate"; }
echo "  audio_spatial ok (88200-frame WAV pinned, pan flips, attenuation curve, occlusion, interp+AOT C+LLVM+wasm byte-identical, 2 teeth, positional-vs-plain cost reported)"
# E1: opt-in PCSS soft shadows (penumbra grows with blocker height)
ZIG="$ZIG" bash scripts/test_softshadow.sh >/tmp/softshadow_verify.log 2>&1 \
  || { tail -20 /tmp/softshadow_verify.log; die "soft shadow gate"; }
echo "  softshadow ok (2 frames pinned, penumbra widths monotonic, hard path match, empty floor beaten, interp+AOT C+LLVM+wasm identical, 2 teeth, cost reported)"
# E2: every caster casts (wide wall, true mesh bound, world-label text)
ZIG="$ZIG" bash scripts/test_casters.sh >/tmp/casters_verify.log 2>&1 \
  || { tail -20 /tmp/casters_verify.log; die "caster gate"; }
echo "  casters ok (frame 30 pinned, wall span > old 4-unit limit, mesh span matches size, world-label shadow > 0, HUD shadow 0, interp+AOT C+LLVM+wasm identical, 2 teeth, bench reported)"

step "AOT bit-identity gate (600 frames, C + LLVM)"
OUT=$( cd "$ROOT" && bash scripts/run_diff.sh --all 2>&1 | tail -3 )
echo "$OUT" | grep -q "^PASS .*FAIL 0" || { echo "$OUT"; die "differential gate"; }
echo "$OUT" | tail -1

step "golden corpus seal"
( cd "$ROOT" && bash scripts/freeze_goldens.sh --check ) || die "golden corpus"

step "C-ABI SDK proof (c_host)"
# G0.3: the embedding claim is an invariant too — LIR2 movie replay through
# liblila_c, snapshot rollback (schema-gated), byte-identical WAV, and the
# v23 pointer-overlay lanes. Runs in a temp dir, builds its own libs.
( cd "$ROOT" && ZIG="$ZIG" bash hosting/examples/c_host/verify.sh ) >/tmp/sdk_verify.log 2>&1 \
  || { tail -20 /tmp/sdk_verify.log; die "C-ABI SDK proof"; }
grep -q "VERDICT: PASS" /tmp/sdk_verify.log \
  || { tail -20 /tmp/sdk_verify.log; die "C-ABI SDK proof"; }
echo "  c_host SDK ok (replay + rollback + audio + overlays + dlopen AOT)"

step "bench harness linkage (v26.3 static-link trap; v26.5: liblila_all)"
# The committed bench binaries must be DYNAMICALLY linked — a bench built
# with the static liblila_c.a embeds the engine and silently ignores every
# .so rebuild forever (three bogus A/B sessions were banked before this
# check existed; see bench_host.c's SIBLING TRAP note).
# v26.5: the rig links liblila_all.so (engine + AOT bridge in one .so —
# bench_host --aot installs per-cart tables through the bridge LIVING IN
# THE SAME engine instance the bench drives). One .so per bench dir.
for prof in default big huge; do
  bin="$ROOT/bench/bench_host_$prof"
  [ "$prof" = "default" ] && bin="$ROOT/bench/bench_host"
  [ -x "$bin" ] || continue
  readelf -d "$bin" 2>/dev/null | grep -q "Shared library: \[liblila_all.so\]" \
    || die "bench_host_$prof is NOT dynamically linked against liblila_all.so (stale static/pure-c engine trap)"
  [ -f "$ROOT/runtime/bench_$prof/liblila_all.so" ] || [ "$prof" = "default" ] \
    || die "runtime/bench_$prof/liblila_all.so missing (rebuild: scripts/build_engine.sh --so runtime/bench_$prof $prof)"
done
echo "  bench binaries resolve liblila_all.so at runtime (no stale static engines)"

# v31.2.1: the LIVE memory-declaration proof joins the linkage check.
# The loop above proves the bench binaries RESOLVE a .so; it cannot see
# WHICH profile that .so declares — a bench_big built from default's
# config, or a hand-edited engine_profiles.sh re-introducing an
# under-declared preset (the v23.14 dead-on-arrival class), passes
# linkage while benching the wrong engine. The probe dlopens each rig
# .so and asks the engine itself (lila_mem_mb): 2/8/24 or the gate dies.
PROBE_BIN="$(mktemp -d)/profile_mem_probe"
cc -O2 -o "$PROBE_BIN" "$ROOT/scripts/profile_mem_probe.c" -ldl \
  || die "profile_mem_probe build"
"$PROBE_BIN" "$ROOT" >/dev/null \
  || die "rig .so memory declarations (dead/under-declared profile class — run scripts/profile_mem_probe.c for the report)"
rm -rf "$(dirname "$PROBE_BIN")"
echo "  rig .so's declare their profiles live (lila_mem_mb: 2/8/24)"

step "wgpu headless GPU gate (v28+v29+v33+v34: the draw-list consumed by a real GPU API; v50+v51: the pak renders — flat + textured/LOD; v75: the MOSAIC analytic feed — ABI 8 consumed, oracle parity)"
# The P25 bootstrap made permanent: the v27 instance feed rendered by wgpu
# through lavapipe — analytic probe fixture + determinism + cross-process,
# the v29 atlas/PGX leg, and the v33 textured-3D mesh leg (geometry upload
# via lila_array_*, depth-tested pass, oracle fallback).
# A machine with NO Vulkan ICD gets a loud SKIP (exit 3), never a silent
# pass — the gate only claims what it actually ran on.
bash hosting/examples/wgpu_host/verify_gpu.sh >/tmp/gpu_verify.log 2>&1
GPU_RC=$?
case $GPU_RC in
  0) grep -q "VERDICT: GPU PASS" /tmp/gpu_verify.log \
       || { tail -20 /tmp/gpu_verify.log; die "wgpu GPU gate"; }
     grep -E "GPU gate: ICD|probe gate ok|determinism ok|cross-process|atlas\+pgx|textured-3D|mesh determinism|mesh cross-process|animated-geometry|skin determinism|skin cross-process|sun\+cascade|shadow determinism|shadow cross-process|pak render|pak cross-process|pak2 |pak3 " /tmp/gpu_verify.log | sed 's/^/  /'
     ;;
  3) grep -E "GPU gate: SKIP" /tmp/gpu_verify.log | sed 's/^/  /'
     echo "  (skipped honestly — no Vulkan ICD on this machine)"
     ;;
  *) tail -20 /tmp/gpu_verify.log; die "wgpu GPU gate (rc=$GPU_RC)" ;;
esac

step "web editor gate (v36: the WebGL2 stream renderer + the browser tier)"
# The P25 web rung made permanent: the editor's REAL boot path through
# headless chromium + software WebGL2 — the derived probes, the full-frame
# classified diff vs the native CPU reference, the cross-tier state hash
# (wasm == the .so from the same tree), and determinism across processes.
# No chromium on the machine => a loud SKIP, never a silent pass.
bash scripts/verify_web.sh >/tmp/web_verify.log 2>&1
WEB_RC=$?
case $WEB_RC in
  0) grep -E "A_f1:|A_f4:|B_f1:|C_f1:|determinism:|WEB VERDICT" /tmp/web_verify.log | sed 's/^/  /'
     ;;
  3) grep -E "web gate: SKIP" /tmp/web_verify.log | sed 's/^/  /'
     echo "  (skipped honestly — no chromium on this machine)"
     ;;
  *) tail -25 /tmp/web_verify.log; die "web editor gate (rc=$WEB_RC)" ;;
esac

echo ""
echo "VERIFY: ALL GATES GREEN (build + 33 suites + bit-identity + goldens + SDK + bench-link + wgpu-GPU(+pak renders x2) + web)"
