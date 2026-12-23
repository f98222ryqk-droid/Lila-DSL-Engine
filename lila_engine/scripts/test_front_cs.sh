#!/usr/bin/env bash
# scripts/test_front_cs.sh — Slice 15g: the C# front end's acceptance gate.
#
# Proves:
#   - `front`, `front --emit-lila` and `build` succeed on every demo/front/*.cs
#     example and every tests/front_cs/*.cs fixture
#   - each rejected fixture fails with its exact named error and host position
#     (law-1..law-4, E_CS_SYNTAX, E_CS_LUA_MIX); the adapter never panics
#   - every accepted C# cart has a pinned 60-tick state hash equal on Zig,
#     C AOT and LLVM AOT, and equal to its hand-written equivalent .lila cart
#   - the integer-only C#/TypeScript pair cs_byte produces byte-identical
#     .libyte output (the TypeScript float path casts through sector_f32, so
#     float carts are not claimed byte-identical)
#   - C# and Lua cannot be mixed in one cart: Lila.Lua/ident `Lua`/include all
#     fail with named E_CS_LUA_MIX at file:line:column
#   - Wasm: 0 B delta (compile-time adapter, absent from the runtime build tree);
#     isolated runtime/src Wasm build matches the pinned size and sha256
#   - timings: median of 7 runs plus min/max spread (reported, no speedup claim)
#   - three compiler-source sabotage legs, each marker asserted landed, each
#     sabotaged compiler build compiling, each making the gate's pinned checks
#     go red:
#       (a) C# fixed mapped to f32 instead of Q24.8
#       (b) Lila.Rand() lowered to a compile-time host clock literal
#       (c) field-name collision mangling disabled (entities share one global)
#
#   scripts/test_front_cs.sh
#   LILAC=/path/to/lilac CARGO=cargo scripts/test_front_cs.sh

set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
[ -x "$ZIG" ] || ZIG="$(command -v zig || true)"
CARGO="${CARGO:-cargo}"
TMP="$(mktemp -d)"
PASS=0
FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at '$LILAC'"; exit 2; }
[ -x "$ZIG" ] || { echo "FAIL: no zig (set ZIG=/path/to/zig)"; exit 2; }
command -v "$CARGO" >/dev/null 2>&1 || { echo "FAIL: no cargo (set CARGO=/path/to/cargo)"; exit 2; }
cd "$ROOT" || exit 2

PIN_BYTES=1081610
PIN_SHA="2d684f2fa3d18913df9f8555321ed13eee79b94bed0b844415aff31a4034dc20"

# 60-tick state hash pins, one per accepted C# cart. Game.cs lives in
# demo/front/ and its equivalent .lila is tests/front_cs/Game.lila.
PINS="
Game:0x2019271441ADBCF4
cs_arrays:0x30BFDB835868AF00
cs_attrs:0x7A315EEE56860613
cs_byte:0x23369B8BDB620605
cs_class:0x9E35393029920820
cs_collision:0x695B4F2BE4D8FC7D
cs_math:0x36A1A0F0DE824790
cs_plain:0x3E4C27717C197393
cs_pool:0x57B470E94EC79CC1
cs_queue:0x7E420125DF04C418
cs_spawn:0xEF8242FE73C9183C
cs_struct_method:0xEE0B3E69EA6144B1
cs_switch:0x73A434745F2CE942
"
pin_for() {
    local stem="$1" line
    while IFS=: read -r k v; do
        [ -n "$k" ] || continue
        if [ "$k" = "$stem" ]; then printf '%s' "$v"; return 0; fi
    done <<< "$PINS"
    return 1
}

# ---------------------------------------------------------------------------
# 1. every accepted .cs example/fixture: front, front --emit-lila, build
# ---------------------------------------------------------------------------
mkdir -p "$TMP/main"
n_carts=0
for f in demo/front/*.cs tests/front_cs/cs_*.cs; do
    [ -e "$f" ] || continue
    n_carts=$((n_carts + 1))
    stem="$(basename "$f" .cs)"

    out="$("$LILAC" front "$f" 2>&1)"
    rc=$?
    if [ $rc -ne 0 ]; then
        echo "FAIL front $f"
        echo "$out" | sed 's/^/    /'
        FAIL=$((FAIL + 1))
        continue
    fi

    out="$("$LILAC" front "$f" --emit-lila 2>&1)"
    rc=$?
    if [ $rc -ne 0 ]; then
        echo "FAIL front --emit-lila $f"
        echo "$out" | sed 's/^/    /'
        FAIL=$((FAIL + 1))
        continue
    fi
    if [ "$stem" = "cs_collision" ]; then
        if echo "$out" | grep -qF "Enemy__x" &&
           echo "$out" | grep -qF "Player__x" &&
           echo "$out" | grep -qF "Enemy__hp" &&
           echo "$out" | grep -qF "Player__hp"; then
            ok "cs_collision: colliding fields mangled to unique global names in emitted LILA"
        else
            bad "cs_collision: colliding fields did not mangle to Enemy__x / Player__x / Enemy__hp / Player__hp"
            FAIL=$((FAIL + 1))
            continue
        fi
    fi

    out="$("$LILAC" build "$f" -o "$TMP/main/$stem.cs.libyte" 2>&1)"
    rc=$?
    if [ $rc -ne 0 ]; then
        echo "FAIL build $f"
        echo "$out" | sed 's/^/    /'
        FAIL=$((FAIL + 1))
        continue
    fi
    if ! pin_for "$stem" >/dev/null; then
        echo "FAIL $f: no pinned 60-tick hash for accepted cart '$stem'"
        FAIL=$((FAIL + 1))
        continue
    fi
    ok "$f  front + front --emit-lila + build"
done

if [ "$n_carts" -lt 10 ]; then
    bad "expected at least 10 accepted C# carts, found $n_carts"
fi

# ---------------------------------------------------------------------------
# 2. rejection fixtures: exact named error + host position, no panic
# ---------------------------------------------------------------------------
expect_reject() { # file, code, exact-position+message substring
    local f="$1" code="$2" pos="$3" out rc
    out="$("$LILAC" front "$f" 2>&1)"
    rc=$?
    if [ $rc -eq 0 ]; then
        bad "$f: front accepted a rejection fixture"
        return
    fi
    if echo "$out" | grep -qi "panicked"; then
        bad "$f: frontend panicked on malformed/rejected input"
        return
    fi
    if ! echo "$out" | grep -qF "$code"; then
        bad "$f: missing exact error code $code (got: $(echo "$out" | head -1))"
        return
    fi
    if ! echo "$out" | grep -qF "$pos"; then
        bad "$f: missing exact error position/message '$pos' (got: $(echo "$out" | head -2 | tr '\n' ' '))"
        return
    fi
    out="$("$LILAC" build "$f" -o "$TMP/main/$(basename "$f" .cs).reject.libyte" 2>&1)"
    rc=$?
    if [ $rc -eq 0 ]; then
        bad "$f: build accepted a rejection fixture"
        return
    fi
    if echo "$out" | grep -qi "panicked"; then
        bad "$f: build panicked on rejected input"
        return
    fi
    ok "reject $f  ($code at $pos)"
}

expect_reject tests/front_cs/reject_law1.cs \
    "error[law-1/state]:" "reject_law1.cs:3:5"
expect_reject tests/front_cs/reject_law2.cs \
    "error[law-2/numbers]:" "reject_law2.cs:3:5"
expect_reject tests/front_cs/reject_law3.cs \
    "error[law-3/collections]:" "reject_law3.cs:3:19"
expect_reject tests/front_cs/reject_law4.cs \
    "error[law-4/systems]:" "reject_law4.cs:20:9"
expect_reject tests/front_cs/reject_lua_mix.cs \
    "error[E_CS_LUA_MIX]:" \
    "tests/front_cs/reject_lua_mix.cs:5:13: host C# and Lua cannot be mixed in one cart"
expect_reject tests/front_cs/reject_malformed.cs \
    "error[E_CS_SYNTAX]:" \
    'tests/front_cs/reject_malformed.cs:1:52: expected identifier, found Punct("{")'

# Named Lua-mix rejection for the other two C# entry points: top-level
# `include` and a `Lua` identifier. Neither may panic.
mkdir -p "$TMP/rej"
expect_lua_mix() { # name, source, line:col
    local name="$1" src="$2" where="$3" f="$TMP/rej/$1.cs" out rc
    printf '%s\n' "$src" > "$f"
    out="$("$LILAC" front "$f" 2>&1)"
    rc=$?
    if [ $rc -eq 0 ] || echo "$out" | grep -qi "panicked"; then
        bad "$name: expected a clean E_CS_LUA_MIX rejection, got rc=$rc: $(echo "$out" | head -1)"
        return
    fi
    if ! echo "$out" | grep -qF "error[E_CS_LUA_MIX]:" ||
       ! echo "$out" | grep -qF "$name.cs:$where: host C# and Lua cannot be mixed in one cart"; then
        bad "$name: missing exact E_CS_LUA_MIX at $where: $(echo "$out" | head -1)"
        return
    fi
    ok "reject $name  (E_CS_LUA_MIX at $where)"
}
expect_lua_mix lua_include_mix 'include "x.lua"' "1:1"
expect_lua_mix lua_ident_mix \
    'public static class S { public static void Update() { Lua.DoString("x"); } }' "1:55"

# Lexer malformed input gets E_CS_SYNTAX and never panics.
printf 'public static class S { public static void Update() { fixed x = @; } }\n' > "$TMP/rej/lexer_err.cs"
out="$("$LILAC" front "$TMP/rej/lexer_err.cs" 2>&1)"
rc=$?
if [ $rc -ne 0 ] && ! echo "$out" | grep -qi "panicked" &&
   echo "$out" | grep -qF "error[E_CS_SYNTAX]:" &&
   echo "$out" | grep -qF "lexer_err.cs:1:65: unexpected character '@'"; then
    ok "reject lexer_err.cs  (E_CS_SYNTAX at 1:65, no panic)"
else
    bad "lexer_err.cs: expected E_CS_SYNTAX at 1:65 without panic, got rc=$rc: $(echo "$out" | head -1)"
fi

# Hostile truncated malformed inputs: non-zero, no panic.
panic_bad=0
probe=0
for src in 'struct {' 'class C {' 'struct X { fixed x' 'static class G { public static u16 t =' 'public struct O { public void M( ) }' '}}}@@@' 'class A : B {}' 'struct E { public fixed x = [; }'; do
    probe=$((probe + 1))
    printf '%s\n' "$src" > "$TMP/rej/malformed_$probe.cs"
    out="$("$LILAC" front "$TMP/rej/malformed_$probe.cs" 2>&1)"
    rc=$?
    if [ $rc -eq 0 ]; then
        bad "malformed_$probe.cs: adapter accepted malformed input: $src"
        panic_bad=$((panic_bad + 1))
    elif echo "$out" | grep -qi "panicked"; then
        bad "malformed_$probe.cs: adapter panicked on: $src"
        panic_bad=$((panic_bad + 1))
    fi
done
if [ $panic_bad -eq 0 ]; then
    ok "malformed probes ($probe cases): all rejected non-zero with no panic"
fi

# ---------------------------------------------------------------------------
# 3. build runner + AOT objects; verify pins on Zig, C AOT, LLVM AOT, and .lila
# ---------------------------------------------------------------------------
mkdir -p "$TMP/rt" "$TMP/hashrun" "$TMP/aot"
cp -r runtime/src/. "$TMP/rt/"
if ( cd "$TMP/rt" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner.o" ) >"$TMP/build_runner_o.log" 2>&1 &&
   "$ZIG" build-exe "$TMP/runner.o" -O ReleaseSafe -lc -femit-bin="$TMP/runner" >"$TMP/link_runner.log" 2>&1; then
    ok "built native runner"
else
    bad "native runner build failed: $(tail -3 "$TMP/build_runner_o.log")"
fi

hash_of() { # runner libyte [--aot]
    ( cd "$TMP/hashrun" && timeout 60 "$1" "$2" --noauto --no-audio --frames 60 --state-hash ${3:-} 2>&1 ) \
        | grep -oE 'state hash: 0x[0-9A-F]+' | tail -1 | awk '{print $NF}'
}

# hash checks need the runner
if [ -x "$TMP/runner" ]; then
    for f in demo/front/*.cs tests/front_cs/cs_*.cs; do
        [ -e "$f" ] || continue
        stem="$(basename "$f" .cs)"
        pin="$(pin_for "$stem" || true)"
        [ -n "$pin" ] || { bad "$stem: no pin; skipping hash/AOT"; continue; }
        eq="tests/front_cs/$stem.lila"
        if [ ! -f "$eq" ]; then
            bad "$stem: missing equivalent .lila cart $eq"
            continue
        fi
        cs_cart="$TMP/main/$stem.cs.libyte"
        lila_cart="$TMP/aot/$stem.lila.libyte"
        if ! "$LILAC" build "$eq" -o "$lila_cart" >"$TMP/aot/$stem.lila.build.log" 2>&1; then
            bad "$stem: equivalent .lila build failed: $(tail -2 "$TMP/aot/$stem.lila.build.log")"
            continue
        fi
        if [ ! -s "$cs_cart" ]; then
            bad "$stem: C# cart missing (front/build leg failed)"
            continue
        fi

        # C AOT from the C# cart
        cdir="$TMP/aot/c_$stem"
        mkdir -p "$cdir"
        if ( cd "$cdir" && "$LILAC" aot "$ROOT/$f" -o . >build.log 2>&1 &&
             cc -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 &&
             "$ZIG" build-exe "$TMP/runner.o" lila_aot.o -O ReleaseSafe -lc -femit-bin="$cdir/p" >>build.log 2>&1 ); then
            :
        else
            bad "$stem: C AOT generation/link failed: $(tail -3 "$cdir/build.log")"
        fi

        # LLVM AOT from the C# cart
        ldir="$TMP/aot/ll_$stem"
        mkdir -p "$ldir"
        if ( cd "$ldir" && "$LILAC" aot-llvm "$ROOT/$f" -o . >build.log 2>&1 &&
             "$ZIG" cc -c -O2 lila_aot.ll -o lila_aot.o >>build.log 2>&1 &&
             "$ZIG" build-exe "$TMP/runner.o" lila_aot.o -O ReleaseSafe -lc -femit-bin="$ldir/p" >>build.log 2>&1 ); then
            :
        else
            bad "$stem: LLVM AOT generation/link failed: $(tail -3 "$ldir/build.log")"
        fi

        z_cs="$(hash_of "$TMP/runner" "$cs_cart")"
        z_lila="$(hash_of "$TMP/runner" "$lila_cart")"
        c_cs=""; c_lila=""; ll_cs=""; ll_lila=""
        [ -x "$cdir/p" ] && {
            c_cs="$(hash_of "$cdir/p" "$cs_cart" --aot)"
            c_lila="$(hash_of "$cdir/p" "$lila_cart" --aot)"
        }
        [ -x "$ldir/p" ] && {
            ll_cs="$(hash_of "$ldir/p" "$cs_cart" --aot)"
            ll_lila="$(hash_of "$ldir/p" "$lila_cart" --aot)"
        }
        if [ "$z_cs" = "$pin" ] && [ "$z_lila" = "$pin" ] &&
           [ "$c_cs" = "$pin" ] && [ "$c_lila" = "$pin" ] &&
           [ "$ll_cs" = "$pin" ] && [ "$ll_lila" = "$pin" ]; then
            ok "$stem: pinned 60-tick hash $pin matches Zig == C AOT == LLVM AOT == equivalent .lila"
        else
            bad "$stem: hash mismatch (want $pin): zig_cs=$z_cs zig_lila=$z_lila c_cs=$c_cs c_lila=$c_lila llvm_cs=$ll_cs llvm_lila=$ll_lila"
        fi
    done
else
    bad "skipping hash/AOT checks: no native runner"
fi

# ---------------------------------------------------------------------------
# 4. C# vs TypeScript byte-identical .libyte for the integer-only pair
# ---------------------------------------------------------------------------
mkdir -p "$TMP/byte"
if "$LILAC" build tests/front_cs/cs_byte.cs -o "$TMP/byte/cs.libyte" >"$TMP/byte/cs.log" 2>&1 &&
   "$LILAC" build tests/front_cs/cs_byte.ts -o "$TMP/byte/ts.libyte" >"$TMP/byte/ts.log" 2>&1 &&
   cmp -s "$TMP/byte/cs.libyte" "$TMP/byte/ts.libyte"; then
    sz="$(stat -c '%s' "$TMP/byte/cs.libyte" 2>/dev/null || wc -c < "$TMP/byte/cs.libyte")"
    sha="$(sha256sum "$TMP/byte/cs.libyte" | awk '{print $1}')"
    ok "cs_byte.cs == cs_byte.ts byte-identical .libyte ($sz B, sha256 ${sha:0:16}...)"
else
    bad "cs_byte: C# and TypeScript .libyte outputs are not byte-identical: $(cmp "$TMP/byte/cs.libyte" "$TMP/byte/ts.libyte" 2>&1 | head -1)"
fi

# ---------------------------------------------------------------------------
# 5. Wasm: 0 B delta, compile-time adapter absent from runtime tree
# ---------------------------------------------------------------------------
if grep -R -qE "host_parse|HostLang|LilaFrontIr" runtime/src 2>/dev/null; then
    bad "Wasm proof: compiler front-end symbols found in runtime/src"
else
    mkdir -p "$TMP/wasm_rt"
    cp -r runtime/src/. "$TMP/wasm_rt/"
    if ( cd "$TMP/wasm_rt" && "$ZIG" build-exe wasm.zig \
            -target wasm32-freestanding -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall \
            -femit-bin="$TMP/cs_off.wasm" ) >"$TMP/build_wasm.log" 2>&1; then
        sz="$(stat -c '%s' "$TMP/cs_off.wasm" 2>/dev/null || wc -c < "$TMP/cs_off.wasm")"
        sha="$(sha256sum "$TMP/cs_off.wasm" | awk '{print $1}')"
        if [ "$sz" = "$PIN_BYTES" ] && [ "$sha" = "$PIN_SHA" ]; then
            ok "Wasm C# off/on = $PIN_BYTES B sha256 ${sha:0:16}...; 0 B delta, dead-strip proof: compile-time adapter, no host_parse/HostLang/LilaFrontIr in runtime/src"
        else
            bad "Wasm pin mismatch: got ${sz} B sha256 $sha (want $PIN_BYTES B $PIN_SHA)"
        fi
    else
        bad "Wasm build failed: $(tail -3 "$TMP/build_wasm.log")"
    fi
fi

# ---------------------------------------------------------------------------
# 6. timings: median of 7 runs + spread (reported, no speedup claim)
# ---------------------------------------------------------------------------
if [ -x "$TMP/runner" ] && [ -s "$TMP/main/cs_plain.cs.libyte" ]; then
    TIMING_LILAC="$LILAC" TIMING_RUNNER="$TMP/runner" \
    TIMING_CART="$TMP/main/cs_plain.cs.libyte" TIMING_CS="$ROOT/tests/front_cs/cs_plain.cs" \
    TIMING_OUT="$TMP/timing.libyte" python3 - <<'PY'
import os, subprocess, time, statistics
L=os.environ['TIMING_LILAC']; R=os.environ['TIMING_RUNNER']
C=os.environ['TIMING_CS']; cart=os.environ['TIMING_CART']; out=os.environ['TIMING_OUT']
def measure(label, cmd, n=7):
    ts=[]
    for _ in range(n):
        t0=time.perf_counter_ns()
        p=subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        t1=time.perf_counter_ns()
        if p.returncode != 0:
            print(f"TIMING {label}: FAILED rc={p.returncode}"); return
        ts.append((t1-t0)/1e6)
    ts.sort(); med=statistics.median(ts)
    print(f"TIMING {label}: median {med:.3f} ms  min {ts[0]:.3f} ms  max {ts[-1]:.3f} ms  spread {ts[-1]-ts[0]:.3f} ms  (n={n})")
measure("C# front cs_plain", [L,'front',C])
measure("C# build cs_plain", [L,'build',C,'-o',out])
measure("C# native 60-tick run cs_plain", [R,cart,'--noauto','--no-audio','--frames','60','--state-hash'])
PY
fi

# ---------------------------------------------------------------------------
# 7. sabotage legs: patch compiler source, assert marker + build, expect red
# ---------------------------------------------------------------------------
CS_SRC="$ROOT/compiler/src/front/host_parse.rs"
MANGLE_SRC="$ROOT/compiler/src/front/mangle.rs"
cp "$CS_SRC" "$TMP/orig_host_parse.rs"
cp "$MANGLE_SRC" "$TMP/orig_mangle.rs"
cp "$LILAC" "$TMP/orig_lilac"
SRC_DIRTY=0
restore_cs_sources() {
    cp "$TMP/orig_host_parse.rs" "$CS_SRC"
    cp "$TMP/orig_mangle.rs" "$MANGLE_SRC"
}
cleanup_cs_sources() {
    if [ "$SRC_DIRTY" = 1 ]; then
        restore_cs_sources
        cp "$TMP/orig_lilac" "$LILAC"
        chmod +x "$LILAC"
    fi
}
trap cleanup_cs_sources EXIT

sab_build() { # label marker
    local label="$1" marker="$2" log="$TMP/sab_build.log"
    if ! grep -qF "$marker" "$CS_SRC" "$MANGLE_SRC" 2>/dev/null; then
        bad "SABOTAGE $label: marker $marker did not land in compiler source"
        return 1
    fi
    SRC_DIRTY=1
    if ( cd "$ROOT/compiler" && "$CARGO" build --release ) >"$log" 2>&1; then
        ok "SABOTAGE $label: marker $marker landed; sabotaged compiler builds"
        return 0
    else
        bad "SABOTAGE $label: sabotaged compiler build failed: $(tail -3 "$log")"
        return 1
    fi
}

# (a) C# fixed -> f32 instead of Q24.8
cp "$TMP/orig_host_parse.rs" "$CS_SRC"
cp "$TMP/orig_mangle.rs" "$MANGLE_SRC"
python3 - "$CS_SRC" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="""        let (ty, arr) = match spec {
            TypeSpec::Ty(t) => (*t, arr),
            TypeSpec::FixedArray(t, cap) => (*t, Some(*cap)),
            TypeSpec::EntityRef(_) | TypeSpec::Chan { .. } => (FieldTy::U(32), arr),
        };
        let mut f = FieldIr::new(name, ty, sp);"""
new="""        let (ty, arr) = match spec {
            TypeSpec::Ty(t) => (*t, arr),
            TypeSpec::FixedArray(t, cap) => (*t, Some(*cap)),
            TypeSpec::EntityRef(_) | TypeSpec::Chan { .. } => (FieldTy::U(32), arr),
        };
        let ty = match ty { FieldTy::Fixed => FieldTy::F32, other => other }; // SABOTAGE_CS_FIXED_F32_LANDED
        let mut f = FieldIr::new(name, ty, sp);"""
assert old in s, "cs_field_from_type anchor missing"
open(p,'w').write(s.replace(old,new,1))
PY
if sab_build "fixed->f32" "SABOTAGE_CS_FIXED_F32_LANDED"; then
    out="$("$LILAC" front tests/front_cs/cs_plain.cs --emit-lila 2>&1)"
    frc=$?
    if ! echo "$out" | grep -qE "x: f32|F32"; then
        bad "SABOTAGE fixed->f32: emitter/checker did not show f32 conversion: $(echo "$out" | head -1)"
    fi
    out="$("$LILAC" build tests/front_cs/cs_plain.cs -o "$TMP/sab_a.libyte" 2>&1)"
    brc=$?
    if [ $brc -ne 0 ]; then
        ok "SABOTAGE fixed->f32: gate red — C# build fails: $(echo "$out" | grep -m1 'error')"
    elif [ -x "$TMP/runner" ]; then
        h="$(hash_of "$TMP/runner" "$TMP/sab_a.libyte")"
        if [ "$h" != "0x3E4C27717C197393" ]; then
            ok "SABOTAGE fixed->f32: gate red — cs_plain hash $h != pin 0x3E4C27717C197393"
        else
            bad "SABOTAGE fixed->f32: gate stayed green (build ok, hash equals pin)"
        fi
    else
        bad "SABOTAGE fixed->f32: gate could not be checked (no runner)"
    fi
fi

# (b) Lila.Rand() -> compile-time host clock literal
cp "$TMP/orig_host_parse.rs" "$CS_SRC"
cp "$TMP/orig_mangle.rs" "$MANGLE_SRC"
python3 - "$CS_SRC" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="""                let args = if args.is_empty() {
                    vec![FExpr { span: sp, kind: FExprKind::Lit(Lit { text: "65536".into(), kind: LitKind::Int }) }]
                } else {"""
new="""                let args = if args.is_empty() {
                    let host_ms = std::time::SystemTime::now()
                        .duration_since(std::time::UNIX_EPOCH)
                        .map(|d| (d.as_millis() % 65536) as u32)
                        .unwrap_or(0);
                    vec![FExpr { span: sp, kind: FExprKind::Lit(Lit { text: format!("{}", host_ms), kind: LitKind::Int }) }] // SABOTAGE_CS_RAND_CLOCK_LANDED
                } else {"""
assert old in s, "Lila.Rand anchor missing"
open(p,'w').write(s.replace(old,new,1))
PY
if sab_build "Rand->host clock" "SABOTAGE_CS_RAND_CLOCK_LANDED"; then
    out="$("$LILAC" front tests/front_cs/cs_attrs.cs --emit-lila 2>&1)"
    if echo "$out" | grep -q "rand(65536)"; then
        bad "SABOTAGE Rand->host clock: emitted LILA still contains rand(65536)"
    fi
    out="$("$LILAC" build tests/front_cs/cs_attrs.cs -o "$TMP/sab_b.libyte" 2>&1)"
    brc=$?
    if [ $brc -ne 0 ]; then
        ok "SABOTAGE Rand->host clock: gate red — C# build fails: $(echo "$out" | grep -m1 'error')"
    elif [ -x "$TMP/runner" ]; then
        h="$(hash_of "$TMP/runner" "$TMP/sab_b.libyte")"
        if [ "$h" != "0x7A315EEE56860613" ]; then
            ok "SABOTAGE Rand->host clock: gate red — cs_attrs hash $h != pin 0x7A315EEE56860613"
        else
            bad "SABOTAGE Rand->host clock: gate stayed green (build ok, hash equals pin)"
        fi
    else
        bad "SABOTAGE Rand->host clock: gate could not be checked (no runner)"
    fi
fi

# (c) field-name collision mangling disabled (two entities share one global)
cp "$TMP/orig_host_parse.rs" "$CS_SRC"
cp "$TMP/orig_mangle.rs" "$MANGLE_SRC"
python3 - "$MANGLE_SRC" <<'PY'
import sys
p=sys.argv[1]; s=open(p).read()
old="""            if colliding.contains(&f.display) {
                f.mangled = format!("{}__{}", ename, f.display);
            }"""
new="""            if false && colliding.contains(&f.display) { // SABOTAGE_CS_MANGLE_OFF_LANDED
                f.mangled = format!("{}__{}", ename, f.display);
            }"""
assert old in s, "mangle collision anchor missing"
open(p,'w').write(s.replace(old,new,1))
PY
if sab_build "mangle off" "SABOTAGE_CS_MANGLE_OFF_LANDED"; then
    out="$("$LILAC" front tests/front_cs/cs_collision.cs --emit-lila 2>&1)"
    frc=$?
    dupx="$(echo "$out" | grep -c '^  x: fixed')"
    if [ $frc -ne 0 ]; then
        ok "SABOTAGE mangle off: gate red — front --emit-lila fails: $(echo "$out" | head -1)"
    elif echo "$out" | grep -qF "Enemy__x" || echo "$out" | grep -qF "Player__x"; then
        bad "SABOTAGE mangle off: gate stayed green (mangled names still emitted)"
    elif [ "$dupx" -ge 2 ]; then
        outb="$("$LILAC" build tests/front_cs/cs_collision.cs -o "$TMP/sab_c.libyte" 2>&1)"
        brc=$?
        note="build rc=$brc"
        if [ $brc -eq 0 ] && [ -x "$TMP/runner" ]; then
            h="$(hash_of "$TMP/runner" "$TMP/sab_c.libyte")"
            note="build ok, hash $h (LILA scopes entity fields per entity; uniqueness check catches the unmangled shared name)"
        fi
        ok "SABOTAGE mangle off: gate red — emitted LILA has $dupx duplicate 'x: fixed' fields and no Enemy__x/Player__x ($note)"
    else
        bad "SABOTAGE mangle off: gate stayed green (expected duplicate unmangled field names)"
    fi
fi

# restore real compiler source and the real compiler binary
restore_cs_sources
cp "$TMP/orig_lilac" "$LILAC"
chmod +x "$LILAC"
SRC_DIRTY=0
if ! grep -qF "SABOTAGE_CS_" "$CS_SRC" "$MANGLE_SRC"; then
    ok "restored compiler source and real lilac binary"
    out="$("$LILAC" front tests/front_cs/cs_plain.cs --emit-lila 2>&1)"
    if [ $? -eq 0 ]; then
        ok "real lilac restored: cs_plain front --emit-lila succeeds"
    else
        bad "real lilac restore check failed: $(echo "$out" | head -1)"
    fi
else
    bad "compiler source still contains a sabotage marker after restore"
fi

echo
if [ "$FAIL" -ne 0 ]; then
    echo "FAIL: $FAIL check(s) failed ($PASS passed)"
    exit 1
fi
echo "PASS: $PASS checks; $n_carts accepted C# carts; all pins equal on Zig/C AOT/LLVM AOT/.lila; cs_byte byte-identical; 3 sabotage legs red"
