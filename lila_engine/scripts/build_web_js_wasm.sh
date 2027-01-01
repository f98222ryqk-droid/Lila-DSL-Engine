#!/usr/bin/env bash
# scripts/build_web_js_wasm.sh — build the general browser-JS engine wasm.
#
# The default `web/lila.wasm` profile (2 MB mem, 128 fns, 8192 instrs) is
# pinned by the state/browser gates and is too small for transpiled
# browser-JS carts (`scripts/js_front.mjs` lowers a whole HTML page, so its
# carts carry hundreds of functions and a few hundred thousand
# instructions). This script builds the SAME runtime sources with the larger
# general profile into a separate file, `web/lila_domjs.wasm`, from the
# general entry `runtime/src/wasm_domjs.zig` (standard ABI + the browser-JS
# frame surface). `web/lila.wasm`, `runtime/wasm.wasm` and
# `runtime/src/engine_config.zig` are left byte-identical (the config is
# restored on exit).
#
# Usage: scripts/build_web_js_wasm.sh [--trace] [--glreal] [--fastmath] [--ssa] [out.wasm]
#   --trace     build with the DOMJS_TRACE knob on (web/lila_domjs_trace.wasm);
#               the default build stays without trace code.
#   --glreal    build with the DOMJS_GLREAL knob on (web/lila_domjs_glreal.wasm);
#               adds the env.lila_gl_bridge import for a real WebGL context.
#   --fastmath  E10.4b: compile the runtime fastmath switch and link the E10.4
#               pure-f32 kernels. Default off; the default build has no
#               lila_fastmath_set export and no kernel code.
#   --ssa       build the live SSA page engine: DOMJS_GLREAL profile with
#               ReleaseFast and no linked AOT cart (web/lila_domjs_ssa.wasm).
#               Combine with --fastmath for web/lila_domjs_ssa_fastmath.wasm.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
ZIG="${ZIG:-$(command -v zig || echo "$HOME/.local/zig/zig")}"
TRACE=0
GLREAL=0
FASTMATH=0
SSA=0
CART_LILA=""
while [ $# -gt 0 ]; do
    case "$1" in
        --trace) TRACE=1; shift ;;
        --glreal) GLREAL=1; shift ;;
        --fastmath) FASTMATH=1; shift ;;
        --ssa) GLREAL=1; SSA=1; shift ;;
        --cart-lila) CART_LILA="${2:-}"; shift 2 ;;
        *) break ;;
    esac
done
if [ "${1:-}" != "" ]; then
    OUT="$1"
else
    if [ "$SSA" = "1" ]; then
        if [ "$FASTMATH" = "1" ]; then OUT="$ROOT/web/lila_domjs_ssa_fastmath.wasm"; else OUT="$ROOT/web/lila_domjs_ssa.wasm"; fi
    elif [ "$GLREAL" = "1" ] && [ "$FASTMATH" = "1" ]; then
        OUT="$ROOT/web/lila_domjs_glreal_fastmath.wasm"
    else
        OUT="$ROOT/web/lila_domjs.wasm"
    fi
fi
case "$OUT" in /*) ;; *) OUT="$PWD/$OUT" ;; esac
CFG="$ROOT/runtime/src/engine_config.zig"

[ -x "$ZIG" ] || { echo "error: zig not found (set ZIG=...)" >&2; exit 2; }
[ -f "$ROOT/runtime/src/wasm_domjs.zig" ] || { echo "error: missing wasm_domjs.zig" >&2; exit 2; }

TMP="$(mktemp -d)"
cp "$CFG" "$TMP/engine_config.orig.zig"
restore() { cp "$TMP/engine_config.orig.zig" "$CFG" 2>/dev/null || true; rm -rf "$TMP"; }
trap restore EXIT

(
    # shellcheck source=/dev/null
    source "$ROOT/scripts/engine_profiles.sh"
    load_profile custom
    apply_override mem_mb=8
    apply_override max_fns=512
    apply_override max_instr=400000
    apply_override max_pool=65535
    if [ "$TRACE" = "1" ]; then apply_override domjs_trace=1; fi
    if [ "$GLREAL" = "1" ]; then apply_override domjs_glreal=1; fi
    if [ "$FASTMATH" = "1" ]; then apply_override fastmath=1; fi
    engine_write_config web_js "$CFG"
)

# The compare-host glreal wasm is CPU-bound in the runtime interpreter and is
# built with ReleaseFast (measurement: cart frame compute drops about 2x vs
# ReleaseSmall). The default web/lila_domjs.wasm and the trace build stay on
# ReleaseSmall so their bytes/pins do not change.
OPT_FLAG="-O ReleaseSmall"
if [ "$GLREAL" = "1" ]; then OPT_FLAG="-O ReleaseFast"; fi
if [ "$GLREAL" = "1" ] && [ "$SSA" = "0" ]; then
    # Slice E7: the glreal wasm links the AOT-compiled Turbo Rush cart into the
    # engine module (same memory/table/state bridge). The AOT build manages the
    # engine_config profile itself, so restore ours first.
    restore
    trap - EXIT
    AOT_ARGS=(--out "$OUT")
    if [ "$FASTMATH" = "1" ]; then AOT_ARGS+=(--fastmath); fi
    if [ "$CART_LILA" != "" ]; then AOT_ARGS+=(--cart-lila "$CART_LILA"); fi
    LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}" ZIG="$ZIG" \
        python3 "$ROOT/scripts/wasm_aot_build.py" "${AOT_ARGS[@]}" >&2
    if [ "$FASTMATH" = "1" ]; then
        echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js+glreal+fastmath AOT)"
    elif [ "$TRACE" = "1" ]; then
        echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js+trace+glreal AOT)"
    else
        echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js+glreal AOT: mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 domjs_glreal=1 + AOT cart)"
    fi
    exit 0
fi
# shellcheck disable=SC2086
( cd "$ROOT/runtime" && "$ZIG" build-exe src/wasm_domjs.zig -target wasm32-freestanding \
    -mcpu=generic+simd128 -fno-entry -rdynamic $OPT_FLAG -femit-bin="$OUT" ) >&2

# The config is restored before we report success.
restore
trap - EXIT
if [ "$SSA" = "1" ] && [ "$FASTMATH" = "1" ]; then
    echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js+glreal+fastmath SSA: mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 domjs_glreal=1 fastmath=1)"
elif [ "$SSA" = "1" ]; then
    echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js+glreal SSA: mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 domjs_glreal=1)"
elif [ "$FASTMATH" = "1" ]; then
    echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js+fastmath: mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 fastmath=1)"
elif [ "$TRACE" = "1" ]; then
    echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js+trace: mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 domjs_trace=1)"
elif [ "$GLREAL" = "1" ]; then
    echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js+glreal: mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535 domjs_glreal=1)"
else
    echo "built $OUT ($(stat -c%s "$OUT") B, profile web_js: mem_mb=8 max_fns=512 max_instr=400000 max_pool=65535)"
fi
