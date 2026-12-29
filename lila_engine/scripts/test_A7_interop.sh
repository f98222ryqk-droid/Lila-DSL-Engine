#!/usr/bin/env bash
# scripts/test_A7_interop.sh — Slice A7.
#
# Proves, on one tree:
#   1. mixed host interop: a LILA root includes a C# helper and a Lua helper,
#      LILA calls both and uses their return values, C#-lowered code calls a
#      LILA callback, and the host runner calls the LILA lifecycle. VM and
#      C AOT print the same Lua output line and share the same state hash.
#   2. importer parity: one generated scene set exported as glTF and OBJ;
#      both doors decode bit-identical positions/normals/indices/topology,
#      forge byte-identical FGM1, compile byte-identical carts and reach the
#      same VM/C AOT state hash. Covers explicit normals, missing normals,
#      non-triangulated OBJ faces, duplicated vertices and clean OOB errors.
#   3. --sabotage: a temp copy swaps the CsMix host-call argument order; the
#      marker is asserted landed and the pinned interop output check fires
#      (exit 107).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
[ -x "$ZIG" ] || ZIG="$(command -v zig || true)"
PY="${PY:-python3}"
CC="${CC:-cc}"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
ok() { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

[ -x "$LILAC" ] || { echo "FAIL: no lilac at '$LILAC'"; exit 2; }
[ -x "$ZIG" ] || { echo "FAIL: no zig (set ZIG=/path/to/zig)"; exit 2; }
command -v "$PY" >/dev/null 2>&1 || { echo "FAIL: no python3"; exit 2; }
command -v "$CC" >/dev/null 2>&1 || { echo "FAIL: no C compiler"; exit 2; }
[ -f "$ROOT/tests/a7/interop.lila" ] || { echo "FAIL: missing tests/a7"; exit 2; }
[ -f "$ROOT/scripts/gen_A7_fixtures.py" ] || { echo "FAIL: missing fixture generator"; exit 2; }

# ---- one LUA-enabled runner object links the VM runner and every AOT runner ----
mkdir -p "$TMP/rt" "$TMP/out" "$TMP/run"
cp -r "$ROOT/runtime/src/." "$TMP/rt/"
sed -i 's/pub const LUA: bool = false;/pub const LUA: bool = true;/' "$TMP/rt/engine_config.zig"
if grep -q 'pub const LUA: bool = true;' "$TMP/rt/engine_config.zig"; then
    ok "LUA=true patch landed in runtime copy (mixed Lua print output)"
else
    bad "LUA=true patch did not land"
fi
if ( cd "$TMP/rt" && "$ZIG" build-obj runner.zig -O ReleaseSafe -lc -femit-bin="$TMP/runner.o" ) >"$TMP/build_runner_o.log" 2>&1 \
   && "$ZIG" build-exe "$TMP/runner.o" -O ReleaseSafe -lc -femit-bin="$TMP/runner_on" >"$TMP/link_runner_on.log" 2>&1; then
    ok "built native VM runner (LUA on)"
else
    bad "runner build failed: $(tail -3 "$TMP/build_runner_o.log" "$TMP/link_runner_on.log" | tr '\n' '|')"
    echo "RESULT: PASS=$PASS FAIL=$FAIL"
    exit 1
fi

extract_num_output() { grep -E '^-?[0-9]+(\.[0-9]+)?$' "$1" || true; }
hash_of_err() { grep -oE 'state hash: 0x[0-9A-F]+' "$1" | tail -1 | awk '{print $NF}'; }

# ---------------------------------------------------------------------------
# --sabotage: swap CsMix host-call argument order in a temp copy; the gate's
# pinned output must change and the leg must exit 107 with a proof marker.
# ---------------------------------------------------------------------------
if [ "${1:-}" = "--sabotage" ]; then
    mkdir -p "$TMP/sab"
    cp "$ROOT/tests/a7/interop.lila" "$ROOT/tests/a7/host_part.cs" "$ROOT/tests/a7/lua_part.lua" "$TMP/sab/"
    "$PY" - "$TMP/sab/interop.lila" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
old = "CsMix(2.0, 3.0)"
new = "CsMix(3.0, 2.0)"
assert old in s, "CsMix call anchor missing"
s = s.replace(old, new, 1) + "// SABOTAGE_A7_HOST_CALL_ARG_ORDER_LANDED\n"
open(p, "w").write(s)
PY
    if grep -qF 'SABOTAGE_A7_HOST_CALL_ARG_ORDER_LANDED' "$TMP/sab/interop.lila"; then
        echo "SABOTAGE_A7_HOST_CALL_ARG_ORDER_LANDED marker landed in temp interop.lila before build"
    else
        echo "FAIL: sabotage marker did not land"; exit 2
    fi
    if ! "$LILAC" build "$TMP/sab/interop.lila" -o "$TMP/sab/interop.libyte" >"$TMP/sab/build.log" 2>&1; then
        echo "FAIL: sabotaged interop build failed: $(tail -5 "$TMP/sab/build.log")"; exit 2
    fi
    ( cd "$TMP/run" && timeout 30 "$TMP/runner_on" "$TMP/sab/interop.libyte" --noauto --no-audio --frames 1 --state-hash >"$TMP/sab/out.txt" 2>"$TMP/sab/err.txt" )
    rc=$?
    [ "$rc" -eq 0 ] || { echo "FAIL: sabotaged run exited $rc"; exit 2; }
    extract_num_output "$TMP/sab/err.txt" > "$TMP/sab/out.lines"
    out="$(tr '\n' ' ' < "$TMP/sab/out.lines" | sed 's/ *$//')"
    h="$(hash_of_err "$TMP/sab/err.txt")"
    echo "sabotaged output: '$out' state hash: $h"
    if [ "$out" = "123" ]; then
        echo "FAIL: sabotaged host call still prints pinned 123"; exit 2
    fi
    echo "SABOTAGE PROVEN: host call arg-order swap changed output from pinned 123 to '$out' (state hash $h)"
    exit 107
fi

# ---------------------------------------------------------------------------
# 1. mixed C# + Lua + LILA interop: VM vs C AOT exact output and state hash
# ---------------------------------------------------------------------------
PIN_INTEROP_OUT="123"
PIN_INTEROP_HASH="0x8D55B667949FA8ED"

build_aot_case() { # tag src outdir
    local tag="$1" src="$2" dir="$3"
    mkdir -p "$dir"
    if ( cd "$dir" && "$LILAC" aot "$src" -o . >build.log 2>&1 \
        && "$CC" -O2 -I. -I"$ROOT/runtime/src" -c lila_aot.c -o lila_aot.o >>build.log 2>&1 \
        && "$ZIG" build-exe "$TMP/runner.o" lila_aot.o -O ReleaseSafe -lc -femit-bin="$dir/p" >>build.log 2>&1 ); then
        return 0
    fi
    echo "  AOT build log for $tag:" >&2
    tail -10 "$dir/build.log" >&2
    return 1
}

if "$LILAC" build "$ROOT/tests/a7/interop.lila" -o "$TMP/out/interop.vm.libyte" >"$TMP/out/interop.build.log" 2>&1; then
    ok "interop: VM cart built (LILA root + C# include + Lua include + LilaCallback)"
else
    bad "interop: VM cart build failed: $(tail -3 "$TMP/out/interop.build.log" | tr '\n' '|')"
fi
if build_aot_case "interop" "$ROOT/tests/a7/interop.lila" "$TMP/aot/interop"; then
    ok "interop: C AOT object built and linked"
else
    bad "interop: C AOT build failed"
fi

run_interp() { # runner cart extra prefix
    local runner="$1" cart="$2" extra="$3" pre="$4"
    ( cd "$TMP/run" && timeout 30 "$runner" "$cart" --noauto --no-audio --frames 1 --state-hash $extra >"$pre.stdout" 2>"$pre.stderr" )
    local rc=$?
    extract_num_output "$pre.stderr" > "$pre.out"
    hash_of_err "$pre.stderr" > "$pre.hash"
    return $rc
}

if [ -s "$TMP/out/interop.vm.libyte" ] && [ -x "$TMP/aot/interop/p" ]; then
    run_interp "$TMP/runner_on" "$TMP/out/interop.vm.libyte" "" "$TMP/out/interop.vm"; vrc=$?
    run_interp "$TMP/aot/interop/p" "$TMP/aot/interop/game.libyte" "--aot" "$TMP/out/interop.aot"; arc=$?
    run_interp "$TMP/runner_on" "$TMP/out/interop.vm.libyte" "" "$TMP/out/interop.vm2"; v2rc=$?
    [ "$vrc" -eq 0 ] && ok "interop: VM exited 0" || bad "interop: VM exited $vrc"
    [ "$arc" -eq 0 ] && ok "interop: C AOT exited 0" || bad "interop: C AOT exited $arc"
    [ "$v2rc" -eq 0 ] && ok "interop: VM repeat exited 0" || bad "interop: VM repeat exited $v2rc"
    if [ "$(cat "$TMP/out/interop.vm.out")" = "$PIN_INTEROP_OUT" ]; then
        ok "interop: VM output equals pinned '$PIN_INTEROP_OUT'"
    else
        bad "interop: VM output '$(cat "$TMP/out/interop.vm.out")' != pinned '$PIN_INTEROP_OUT'"
    fi
    if cmp -s "$TMP/out/interop.vm.out" "$TMP/out/interop.aot.out"; then
        ok "interop: VM == C AOT exact output"
    else
        bad "interop: VM vs C AOT output differs"
    fi
    if cmp -s "$TMP/out/interop.vm.out" "$TMP/out/interop.vm2.out" \
       && cmp -s "$TMP/out/interop.vm.hash" "$TMP/out/interop.vm2.hash"; then
        ok "interop: repeat VM run same output and state hash"
    else
        bad "interop: repeat VM run not deterministic"
    fi
    vh="$(cat "$TMP/out/interop.vm.hash")"; ah="$(cat "$TMP/out/interop.aot.hash")"
    if [ -n "$vh" ] && [ "$vh" = "$ah" ] && [ "$vh" = "$PIN_INTEROP_HASH" ]; then
        ok "interop: VM == C AOT state hash $vh (pinned)"
    else
        bad "interop: state hash VM='$vh' C_AOT='$ah' pinned='$PIN_INTEROP_HASH'"
    fi
    if grep -q 'aot: 6/6 fns run as native code' "$TMP/out/interop.aot.stderr"; then
        ok "interop: C AOT ran 6/6 functions as native code"
    else
        bad "interop: C AOT did not run all 6 functions natively"
    fi
else
    bad "interop: skipping runs because build outputs are missing"
fi

# ---------------------------------------------------------------------------
# 2. importer parity: glTF vs OBJ, raw bits + FGM1 + cart bytes + state hash
# ---------------------------------------------------------------------------
rm -rf "$TMP/fix"
if "$PY" "$ROOT/scripts/gen_A7_fixtures.py" "$TMP/fix" >"$TMP/out/gen.log" 2>&1; then
    ok "fixtures: generated shared glTF/OBJ scene set"
else
    bad "fixtures: generator failed: $(tail -3 "$TMP/out/gen.log" | tr '\n' '|')"
fi

check_mesh_parity() { # name expected_verts expected_tris extra_check
    local name="$1" ev="$2" et="$3" extra="${4:-}"
    local obj="$TMP/fix/$name.obj" gltf="$TMP/fix/$name.gltf"
    if "$LILAC" mesh "$obj" --fgm1 "$TMP/out/$name.obj.fgm1" >"$TMP/out/$name.obj.dump" 2>"$TMP/out/$name.obj.err" \
       && "$LILAC" mesh "$gltf" --fgm1 "$TMP/out/$name.gltf.fgm1" >"$TMP/out/$name.gltf.dump" 2>"$TMP/out/$name.gltf.err"; then
        ok "$name: glTF and OBJ decoded and forged"
    else
        bad "$name: importer failed (obj: $(cat "$TMP/out/$name.obj.err") gltf: $(cat "$TMP/out/$name.gltf.err"))"
        return
    fi
    if cmp -s "$TMP/out/$name.obj.dump" "$TMP/out/$name.gltf.dump"; then
        ok "$name: decoded geometry dump bit-identical (positions, normals, indices, n_idx, uv_idx)"
    else
        bad "$name: decoded geometry dump differs between OBJ and glTF"
    fi
    if cmp -s "$TMP/out/$name.obj.fgm1" "$TMP/out/$name.gltf.fgm1"; then
        ok "$name: FGM1 forged bytes identical"
    else
        bad "$name: FGM1 bytes differ"
    fi
    local ov ot gv gt
    ov="$(sed -n 's/^verts: //p' "$TMP/out/$name.obj.dump")"
    ot="$(sed -n 's/^tris: //p' "$TMP/out/$name.obj.dump")"
    gv="$(sed -n 's/^verts: //p' "$TMP/out/$name.gltf.dump")"
    gt="$(sed -n 's/^tris: //p' "$TMP/out/$name.gltf.dump")"
    if [ "$ov" = "$ev" ] && [ "$gv" = "$ev" ] && [ "$ot" = "$et" ] && [ "$gt" = "$et" ]; then
        ok "$name: vertex count $ev and triangle count $et match both doors"
    else
        bad "$name: counts OBJ=${ov}v/${ot}t glTF=${gv}v/${gt}t expected ${ev}v/${et}t"
    fi
    if [ "$extra" = "flat" ]; then
        if grep -q '^normals: ' "$TMP/out/$name.obj.dump" && ! grep -q '^normals: 00000000,00000000,00000000 ' "$TMP/out/$name.obj.dump"; then
            ok "$name: missing normals synthesized (non-zero flat normals present)"
        else
            bad "$name: missing normals were not synthesized"
        fi
    fi
    if [ "$extra" = "weld" ]; then
        if grep -q 'packed_verts=3 ' "$TMP/out/$name.obj.dump" && grep -q 'src_verts=6' "$TMP/out/$name.obj.dump"; then
            ok "$name: weld collapsed 6 duplicated raw verts to 3 packed verts"
        else
            bad "$name: duplicate-vertex weld count differs: $(tail -1 "$TMP/out/$name.obj.dump")"
        fi
    fi
}

check_mesh_parity explicit 4 2 ""
check_mesh_parity missing_normals 4 2 flat
check_mesh_parity quad 4 2 ""
check_mesh_parity dups 6 2 weld

# Downstream cart parity per fixture: OBJ and glTF cart bytes must be equal,
# and VM + C AOT must agree on output and state hash.
mesh_state_hash_parity() { # name ext expected_hash
    local name="$1" ext="$2" want_hash="$3"
    local src="$TMP/fix/$name.$ext.lila" cart="$TMP/out/$name.$ext.libyte" dir="$TMP/aot/mesh_$name.$ext"
    cat > "$src" <<EOF
mesh m from "$name.$ext";
game { title: "A7 MESH" width: 256 height: 256 }
global { ang: ang = 0 }
fn init() {}
fn update() { ang += 13; }
fn draw() { draw3d(m, 2, 128.0, 128.0, 0.0, ang, 0x66CCFFD0); }
EOF
    if ! "$LILAC" build "$src" -o "$cart" >"$TMP/out/$name.$ext.build.log" 2>&1; then
        bad "$name.$ext: downstream cart build failed: $(tail -3 "$TMP/out/$name.$ext.build.log" | tr '\n' '|')"
        return
    fi
    if ! build_aot_case "mesh $name.$ext" "$src" "$dir"; then
        bad "$name.$ext: downstream C AOT build failed"
        return
    fi
    run_interp "$TMP/runner_on" "$cart" "" "$TMP/out/$name.$ext.vm"; local vrc=$?
    run_interp "$dir/p" "$dir/game.libyte" "--aot" "$TMP/out/$name.$ext.aot"; local arc=$?
    [ "$vrc" -eq 0 ] && ok "$name.$ext: downstream VM exited 0" || bad "$name.$ext: downstream VM exited $vrc"
    [ "$arc" -eq 0 ] && ok "$name.$ext: downstream C AOT exited 0" || bad "$name.$ext: downstream C AOT exited $arc"
    local vh ah
    vh="$(cat "$TMP/out/$name.$ext.vm.hash")"; ah="$(cat "$TMP/out/$name.$ext.aot.hash")"
    if [ -n "$vh" ] && [ "$vh" = "$ah" ] && [ "$vh" = "$want_hash" ]; then
        ok "$name.$ext: downstream VM == C AOT state hash $vh (pinned)"
    else
        bad "$name.$ext: downstream hash VM='$vh' AOT='$ah' pinned='$want_hash'"
    fi
}

mesh_hash_pair() { # name expected_hash
    local name="$1" want="$2"
    mesh_state_hash_parity "$name" obj "$want"
    mesh_state_hash_parity "$name" gltf "$want"
    if [ -s "$TMP/out/$name.obj.libyte" ] && cmp -s "$TMP/out/$name.obj.libyte" "$TMP/out/$name.gltf.libyte"; then
        ok "$name: downstream OBJ and glTF .libyte carts byte-identical"
    else
        bad "$name: downstream OBJ and glTF carts differ"
    fi
    local oh gh
    oh="$(cat "$TMP/out/$name.obj.vm.hash" 2>/dev/null || true)"
    gh="$(cat "$TMP/out/$name.gltf.vm.hash" 2>/dev/null || true)"
    if [ -n "$oh" ] && [ "$oh" = "$gh" ]; then
        ok "$name: downstream OBJ == glTF state hash $oh"
    else
        bad "$name: downstream OBJ='$oh' vs glTF='$gh' state hash differs"
    fi
}

mesh_hash_pair explicit 0x3527DB29DF7F0E9A
mesh_hash_pair missing_normals 0xC320FCC013E932EC
mesh_hash_pair quad 0x3527DB29DF7F0E9A
mesh_hash_pair dups 0x97A6559A950499B1

# OOB rejection: both doors must exit 1 cleanly, never panic.
if "$LILAC" mesh "$TMP/fix/oob.obj" >"$TMP/out/oob.obj.out" 2>"$TMP/out/oob.obj.err"; then
    bad "oob.obj: accepted an out-of-bounds face index"
else
    rc=$?
    if [ "$rc" -eq 1 ] && grep -qF 'position index 99 OOB' "$TMP/out/oob.obj.err" && ! grep -qi 'panicked' "$TMP/out/oob.obj.err"; then
        ok "oob.obj: clean rejection with named OOB error (rc=1)"
    else
        bad "oob.obj: wrong rejection rc=$rc err=$(cat "$TMP/out/oob.obj.err")"
    fi
fi
if "$LILAC" mesh "$TMP/fix/oob.gltf" >"$TMP/out/oob.gltf.out" 2>"$TMP/out/oob.gltf.err"; then
    bad "oob.gltf: accepted an out-of-bounds index"
else
    rc=$?
    if [ "$rc" -eq 1 ] && grep -qF 'index 8 out of range (3 vertices in this primitive)' "$TMP/out/oob.gltf.err" && ! grep -qi 'panicked' "$TMP/out/oob.gltf.err"; then
        ok "oob.gltf: clean rejection with named out-of-range error (rc=1)"
    else
        bad "oob.gltf: wrong rejection rc=$rc err=$(cat "$TMP/out/oob.gltf.err")"
    fi
fi

# Same OOB files through a cart declaration (`mesh m from ...`), not only the dump verb.
for f in oob.obj oob.gltf; do
    cat > "$TMP/fix/$f.oobcart.lila" <<EOF
mesh m from "$f";
game { title: "OOB" width: 64 height: 64 }
fn init() {}
fn update() {}
EOF
    if "$LILAC" build "$TMP/fix/$f.oobcart.lila" -o "$TMP/out/$f.oob.libyte" >"$TMP/out/$f.oob.log" 2>&1; then
        bad "$f: cart declaration accepted an OOB mesh"
    else
        rc=$?
        if [ "$rc" -eq 1 ] && ! grep -qi 'panicked' "$TMP/out/$f.oob.log" \
           && grep -qE 'OOB|out of range' "$TMP/out/$f.oob.log"; then
            ok "$f: cart declaration rejects OOB cleanly (rc=1)"
        else
            bad "$f: cart declaration wrong rejection rc=$rc: $(tail -2 "$TMP/out/$f.oob.log" | tr '\n' '|')"
        fi
    fi
done

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "PASS: A7 mixed host interop and glTF/OBJ importer parity gate"
exit 0
