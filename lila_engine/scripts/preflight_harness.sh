#!/usr/bin/env bash
# scripts/preflight_harness.sh — hard test & asset harness precondition.
#
# Slice C rule: no build, test or gate run may silently skip a missing file.
# This preflight checks, in the repository (or HARNESS_ROOT):
#   - every runtime/src/test_*.zig suite exists and is run by either
#     build_engine.sh --test or its own gate (no orphans, no silent skips)
#   - the render gate suites and script exist
#   - the run_diff fixture sources exist
#   - demo/forge_multirig/multirig.bin exists with the pinned size + sha256
#   - the golden manifest exists and scripts/freeze_goldens.sh --check passes
#
# Env: HARNESS_ROOT=/path/to/check  (default: repo root beside this script)
# Exit: 0 only when every required file is present and valid; non-zero
#       names every missing/corrupt item. Build/test gates call this first.
set -uo pipefail

ROOT="${HARNESS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
cd "$ROOT" || exit 2

fail=0
missing=0
ok()  { echo "  ok   $1"; }
bad() { echo "  FAIL $1"; fail=1; }

require_file() {
    if [ -f "$1" ]; then
        ok "present $1"
    else
        echo "  FAIL missing $1"
        missing=$((missing + 1))
        fail=1
    fi
}

echo "== harness preflight: $ROOT"

# Every suite in the tree (the 32 in build_engine.sh --test plus the 4
# gate-owned suites below) is required by name. A deleted suite cannot be
# hidden by deleting its loop entry.
REQUIRED_SUITES="
test_audio test_audio_mixer test_audio_spatial test_culling test_drawq_arena
test_epilogue test_ffast_ops test_fma_diff test_fmath_trig test_fmathex test_fp_native
test_gen_handles test_hw_intrinsics test_layout test_layout_carve test_line_edge
test_mosaic_analytic test_mosaic_octa_meshlet test_out_arena test_phys3d
test_phys3d_capsules test_physics test_present test_render_gen test_render_v2
test_rotor test_rsqrt test_sat test_sector_math test_shade_v8 test_shadows
test_sim_carve test_sim_dynamic test_softfloat_ops test_spatial_grid test_state
test_strings test_textures test_vm_interp_audio
"
COVERED_SUITES="
test_epilogue:test_mosaic_hdrp.sh
test_fmathex:test_fmathex.sh
test_fp_native:test_fp_native.sh
test_softfloat_ops:test_fp_native.sh
test_hw_intrinsics:test_hw_intrinsics.sh
test_sim_carve:test_sim_carve.sh
test_spatial_grid:test_spatial_grid.sh
"

# 1. required suites + their runner coverage
listed="$(sed -nE 's/^[[:space:]]*for t in (.*); do$/\1/p' scripts/build_engine.sh 2>/dev/null | head -1)"
if [ -z "$listed" ]; then
    bad "could not read the suite list from scripts/build_engine.sh"
fi

for t in $REQUIRED_SUITES; do
    require_file "runtime/src/$t.zig"
    covered=0
    case " $listed " in *" $t "*) covered=1 ;; esac
    if [ "$covered" -eq 0 ]; then
        for m in $COVERED_SUITES; do
            [ "${m%%:*}" = "$t" ] && covered=1
        done
    fi
    if [ "$covered" -eq 0 ]; then
        bad "suite $t.zig exists in the manifest but is not run by build_engine.sh --test or its own gate"
    fi
done
for m in $COVERED_SUITES; do
    gate="${m#*:}"
    require_file "scripts/$gate"
done

# 2. every test_*.zig present must be accounted for (no orphan suites)
req="$(echo $REQUIRED_SUITES)"
orphans=0
for f in runtime/src/test_*.zig; do
    [ -f "$f" ] || continue
    t="$(basename "$f" .zig)"
    accounted=0
    case " $listed " in *" $t "*) accounted=1 ;; esac
    for m in $COVERED_SUITES; do
        [ "${m%%:*}" = "$t" ] && accounted=1
    done
    case " $req " in *" $t "*) ;; *) echo "  FAIL unlisted suite $f (add it to build_engine.sh --test or its own gate)"; fail=1 ;; esac
    if [ "$accounted" -eq 0 ]; then
        echo "  FAIL orphan suite $f is run by no gate"
        fail=1
        orphans=$((orphans + 1))
    fi
done
[ "$orphans" -eq 0 ] && ok "no orphan runtime/src/test_*.zig suites"

# 3. render gate suites + script
for f in runtime/src/test_render_gen.zig runtime/src/test_present.zig runtime/src/test_render_v2.zig runtime/src/test_mosaic_analytic.zig; do
    require_file "$f"
done
require_file scripts/render_gate.sh
require_file scripts/preflight_wgsl_tools.sh

# 4. run_diff fixture sources (two-path lookup mirror: runtime/src/ or demo/)
for f in runtime/src/test_v23_fixture.lila demo/test_f32_fixture.lila demo/test_states_fixture.lila demo/test_v20_fixture.lila; do
    require_file "$f"
done

# 5. forge multirig asset: size + pinned sha256 (same pin as test_forge_fixture.sh)
multirig="demo/forge_multirig/multirig.bin"
if [ -f "$multirig" ]; then
    sz="$(stat -c %s "$multirig" 2>/dev/null || echo 0)"
    got="$(sha256sum "$multirig" | cut -d' ' -f1)"
    want="b1e61fa15895bc3d764cecec6a6f3f8f36c48e700179220a1add124293e4f5ec"
    if [ "$sz" = "1184" ] && [ "$got" = "$want" ]; then
        ok "demo/forge_multirig/multirig.bin 1184 B sha256 $got"
    else
        bad "demo/forge_multirig/multirig.bin size=$sz sha256=$got (want 1184 / $want)"
    fi
else
    bad "missing demo/forge_multirig/multirig.bin"
fi

# 6. golden manifest exists and verifies (zero drift)
if [ -f goldens_v23.14.sha256 ] && [ -f scripts/freeze_goldens.sh ]; then
    if bash scripts/freeze_goldens.sh --check >/tmp/harness_freeze.$$ 2>&1; then
        ok "$(tail -1 /tmp/harness_freeze.$$)"
    else
        bad "golden manifest check failed: $(tail -2 /tmp/harness_freeze.$$ | tr '\n' ' ')"
    fi
    rm -f /tmp/harness_freeze.$$
else
    bad "missing goldens_v23.14.sha256 or scripts/freeze_goldens.sh"
fi

echo
if [ "$fail" -ne 0 ]; then
    echo "HARNESS PREFLIGHT FAILED ($missing missing file(s) + other failures)"
    exit 1
fi
echo "PASS: harness preflight — all required suites, render files, fixtures, multirig.bin and golden manifest present"
