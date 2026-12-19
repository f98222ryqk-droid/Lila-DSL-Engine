#!/usr/bin/env bash
# scripts/test_lila_ssa_abi.sh — Slice 1 gate (Sanad part 3):
# LILA-SSA canonical IR, static verifier, generational SimArena handle ABI.
#
# Sections:
#   1. compiler unit tests: lila_ssa (roundtrip, verify, E_SSA_* rejections,
#      lowering the .lila/.ts proof pair to identical SSA + .libyte)
#   2. .lila vs .ts proof pair: SSA binary + JSON, .libyte and AOT hashes are
#      identical; a corrupted .lila copy moves the hashes (anti-vacuous)
#   3. verifier negative gate: every named E_SSA_* code is emitted by
#      `lilac ssa --verify` on a mutated/crafted module; every mutation is
#      asserted to have landed (JSON decoded and differs from its base)
#   4. SimArena generational handle ABI: 10,000 alloc/free cycles (live=0),
#      stale-handle / table / byte bounds, save->step 60->load->step 60
#      rollback parity, plus a sabotaged copy that must fail (anti-vacuous)
#   5. 3-tier bit-exact differential over 360 frames (Zig VM runner,
#      C + LLVM AOT via run_diff.sh, WASM guest via wasm_diff.mjs): state
#      hashes (wyhash/Merkle) match at every sampled frame, 4 KiB Merkle root
#      tree == full, plus WASM cart snapshot rollback parity (save at 0,
#      step 60, load, step 60 == step 60; 61 steps differs).
#
# Usage: scripts/test_lila_ssa_abi.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
LILAC="$ROOT/compiler/target/release/lilac"
RUNNER="$ROOT/runtime/runner"
ZIG="${ZIG:-$HOME/.local/zig/zig}"
OUT="${TMPDIR:-/tmp}/lila_ssa_gate"
rm -rf "$OUT"; mkdir -p "$OUT/neg"
SABOTAGE_TEST="$ROOT/runtime/src/_ssa_handle_sabotage.zig"
cleanup() { rm -f "$SABOTAGE_TEST"; }
trap cleanup EXIT

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

echo "== Slice 1: LILA-SSA canonical IR + verifier + SimArena handle ABI =="
[ -x "$LILAC" ]  || { echo "  FAIL missing lilac at $LILAC (cd compiler && cargo build --release)"; exit 1; }
[ -x "$RUNNER" ] || { echo "  FAIL missing runner at $RUNNER (bash scripts/build_engine.sh mem_mb=2)"; exit 1; }
command -v node >/dev/null 2>&1 || { echo "  FAIL node not installed"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "  FAIL python3 not installed"; exit 1; }

# ---------------------------------------------------------------------------
# 1. compiler unit tests
# ---------------------------------------------------------------------------
echo "-- [1] lila_ssa unit tests"
if ( cd "$ROOT/compiler" && cargo test --release lila_ssa >"$OUT/cargo_test.log" 2>&1 ); then
    n=$(grep -oE 'test result: ok\. [0-9]+ passed' "$OUT/cargo_test.log" | awk '{print $4}' | head -1)
    if grep -q "test result: ok. 14 passed" "$OUT/cargo_test.log"; then
        ok "lila_ssa unit tests: 14/14 passed"
    else
        bad "lila_ssa unit tests ran but expected 14 passed (got: ${n:-none})"
    fi
else
    bad "cargo test --release lila_ssa failed"; tail -8 "$OUT/cargo_test.log"
fi

# ---------------------------------------------------------------------------
# 2. .lila and .ts lowering to identical SSA / .libyte / AOT
# ---------------------------------------------------------------------------
echo "-- [2] .lila vs .ts proof pair (LILA-SSA, .libyte, AOT)"
LILA_SRC=demo/ssa/cart.lila
TS_SRC=demo/ssa/cart.ts
ssa_pair_ok=1
for spec in "lila:$LILA_SRC" "ts:$TS_SRC"; do
    tag="${spec%%:*}"; src="${spec#*:}"
    if ! "$LILAC" ssa "$src" --format bin --out "$OUT/$tag.ssa" >"$OUT/$tag.ssa_bin.log" 2>&1; then
        bad "ssa bin lowering failed for $src"; cat "$OUT/$tag.ssa_bin.log"; ssa_pair_ok=0; continue
    fi
    if ! "$LILAC" ssa "$src" --format json --out "$OUT/$tag.json" >"$OUT/$tag.ssa_json.log" 2>&1; then
        bad "ssa json lowering failed for $src"; cat "$OUT/$tag.ssa_json.log"; ssa_pair_ok=0; continue
    fi
    if ! "$LILAC" ssa --verify "$OUT/$tag.ssa" >"$OUT/$tag.vbin.log" 2>&1; then
        bad "verify(bin) failed for $tag"; cat "$OUT/$tag.vbin.log"; ssa_pair_ok=0
    fi
    if ! "$LILAC" ssa --verify "$OUT/$tag.json" >"$OUT/$tag.vjson.log" 2>&1; then
        bad "verify(json) failed for $tag"; cat "$OUT/$tag.vjson.log"; ssa_pair_ok=0
    fi
    [ -s "$OUT/$tag.ssa" ] || { bad "empty SSA binary for $tag"; ssa_pair_ok=0; }
    [ -s "$OUT/$tag.json" ] || { bad "empty SSA JSON for $tag"; ssa_pair_ok=0; }
done
if [ "$ssa_pair_ok" -eq 1 ]; then
    h_bin_l=$(sha "$OUT/lila.ssa"); h_bin_t=$(sha "$OUT/ts.ssa")
    h_js_l=$(sha "$OUT/lila.json");   h_js_t=$(sha "$OUT/ts.json")
    if [ "$h_bin_l" = "$h_bin_t" ]; then ok "SSA binary identical: $h_bin_l"; else bad "SSA binary differs: lila=$h_bin_l ts=$h_bin_t"; fi
    if [ "$h_js_l" = "$h_js_t" ]; then ok "SSA JSON identical: $h_js_l"; else bad "SSA JSON differs: lila=$h_js_l ts=$h_js_t"; fi
    if grep -q "ssa: verified (version 1, 4 fns, 10 blocks, 50 insts" "$OUT/lila.vbin.log"; then
        ok "verifier counts: 4 fns, 10 blocks, 50 insts"
    else
        bad "unexpected verifier summary"; cat "$OUT/lila.vbin.log"
    fi
fi

# .libyte parity
"$LILAC" build "$LILA_SRC" -o "$OUT/cart_lila.libyte" >"$OUT/build_lila.log" 2>&1 || bad "build .lila failed"
"$LILAC" build "$TS_SRC"  -o "$OUT/cart_ts.libyte"  >"$OUT/build_ts.log" 2>&1  || bad "build .ts failed"
if [ -s "$OUT/cart_lila.libyte" ] && [ -s "$OUT/cart_ts.libyte" ]; then
    h_lib_l=$(sha "$OUT/cart_lila.libyte"); h_lib_t=$(sha "$OUT/cart_ts.libyte")
    if [ "$h_lib_l" = "$h_lib_t" ]; then ok ".libyte identical: $h_lib_l"; else bad ".libyte differs: lila=$h_lib_l ts=$h_lib_t"; fi
    cp "$OUT/cart_lila.libyte" "$OUT/cart.libyte"
else
    bad ".libyte build failed"
fi

# AOT C and LLVM parity
for kind in "aot:c" "aot-llvm:llvm"; do
    cmd="${kind%%:*}"; tag="${kind#*:}"
    rm -rf "$OUT/${tag}_lila" "$OUT/${tag}_ts"; mkdir -p "$OUT/${tag}_lila" "$OUT/${tag}_ts"
    "$LILAC" "$cmd" "$LILA_SRC" -o "$OUT/${tag}_lila" >"$OUT/${tag}_lila.log" 2>&1 || bad "$cmd .lila failed"
    "$LILAC" "$cmd" "$TS_SRC"  -o "$OUT/${tag}_ts"   >"$OUT/${tag}_ts.log" 2>&1   || bad "$cmd .ts failed"
    if [ "$tag" = "c" ]; then files="lila_aot.c lila_aot.h game.libyte"; else files="lila_aot.ll game.libyte"; fi
    for f in $files; do
        if [ -s "$OUT/${tag}_lila/$f" ] && [ -s "$OUT/${tag}_ts/$f" ]; then
            a=$(sha "$OUT/${tag}_lila/$f"); b=$(sha "$OUT/${tag}_ts/$f")
            if [ "$a" = "$b" ]; then ok "$tag $f identical: $a"; else bad "$tag $f differs: lila=$a ts=$b"; fi
        else
            bad "$tag missing $f"
        fi
    done
done

# anti-vacuous: corrupt the .lila copy, assert the sed landed, hashes must move
sed 's/count > f32(10)/count > f32(11)/' "$LILA_SRC" > "$OUT/corrupt.lila"
if grep -q 'count > f32(11)' "$OUT/corrupt.lila" && ! cmp -s "$LILA_SRC" "$OUT/corrupt.lila"; then
    echo "SABOTAGE lila copy: count > f32(10) -> f32(11) (landed)"
    if "$LILAC" ssa "$OUT/corrupt.lila" --format bin --out "$OUT/corrupt.ssa" >"$OUT/corrupt.log" 2>&1 \
       && "$LILAC" build "$OUT/corrupt.lila" -o "$OUT/corrupt.libyte" >>"$OUT/corrupt.log" 2>&1; then
        hs=$(sha "$OUT/corrupt.ssa"); hl=$(sha "$OUT/corrupt.libyte")
        if [ "$hs" != "$h_bin_l" ] && [ "$hl" != "$h_lib_l" ]; then
            ok "corrupted .lila moves SSA hash ($hs) and .libyte hash ($hl) — parity check has teeth"
        else
            bad "corrupted .lila did NOT move SSA/.libyte hashes"
        fi
    else
        bad "corrupted .lila did not lower/build"
    fi
else
    bad "sabotage of the .lila copy did not land"
fi

# ---------------------------------------------------------------------------
# 3. verifier negative gate: all named E_SSA_* diagnostics
# ---------------------------------------------------------------------------
echo "-- [3] verifier negative rejections (E_SSA_*)"
python3 - "$OUT/neg" "$OUT/lila.json" >"$OUT/neg_gen.log" 2>&1 <<'PY'
import copy, hashlib, json, pathlib, sys
out = pathlib.Path(sys.argv[1]); base_path = pathlib.Path(sys.argv[2])
base = json.loads(base_path.read_text())
base_norm = json.dumps(base, separators=(",", ":"))

def m(**over):
    x = copy.deepcopy(base); x.update(over); return x

def I(dst, ty, op, **kw):
    d = {"dst": dst, "ty": ty, "op": op}; d.update(kw); return d

def F(name, ret, params, blocks):
    return {"name": name, "ret": ret, "entry": 0,
            "params": [{"name": n, "ty": t} for n, t in params], "blocks": blocks}

def B(i, insts, term):
    return {"id": i, "insts": insts, "term": term}

def M(funcs, tf_types=None, entity_count=0, drawq_count=0):
    return {"format": "LILA-SSA", "version": 1, "entity_count": entity_count,
            "tf_types": tf_types or [], "drawq_count": drawq_count, "functions": funcs}

cases = []
cases.append(("E_SSA_VERSION", m(version=99), True))
cases.append(("E_SSA_FORMAT", m(format="LILA-SSA-GARBAGE"), True))
cases.append(("E_SSA_BLOCK",
    M([F("f", "void", [], [B(0, [], {"op": "br", "target": 5})])]), False))
cases.append(("E_SSA_DUP_REG",
    M([F("f", "void", [], [B(0, [I(1, "i32", "const", kind="i32", val=1),
                                  I(1, "i32", "const", kind="i32", val=2)], {"op": "ret"})])]), False))
cases.append(("E_SSA_UNDEF",
    M([F("f", "void", [], [B(0, [I(2, "i32", "int_bin", kind="add", lhs=1, rhs=1)], {"op": "ret"})])]), False))
cases.append(("E_SSA_DOMINANCE",
    M([F("f", "void", [], [
        B(0, [I(1, "bool", "const", kind="bool", val=True)],
          {"op": "cond_br", "cond": 1, "then": 1, "else": 2}),
        B(1, [I(2, "i32", "const", kind="i32", val=7)], {"op": "br", "target": 3}),
        B(2, [I(3, "i32", "const", kind="i32", val=9)], {"op": "br", "target": 3}),
        B(3, [I(4, "i32", "int_bin", kind="add", lhs=2, rhs=3)], {"op": "ret"}),
    ])]), False))
cases.append(("E_SSA_TYPE",
    M([F("f", "void", [], [B(0, [I(1, "f32", "const", kind="f32", bits=1065353216),
                                 I(2, "i32", "f32_bin", kind="add", lhs=1, rhs=1)], {"op": "ret"})])]), False))
cases.append(("E_SSA_UNINIT",
    M([F("f", "void", [], [
        B(0, [I(1, "bool", "const", kind="bool", val=True)],
          {"op": "cond_br", "cond": 1, "then": 1, "else": 2}),
        B(1, [I(2, "i32", "const", kind="i32", val=5)], {"op": "br", "target": 3}),
        B(2, [I(3, "i32", "const", kind="i32", val=6)], {"op": "br", "target": 3}),
        B(3, [I(4, "i32", "phi", **{"in": [[1, 2]]})], {"op": "ret"}),
    ])]), False))
cases.append(("E_SSA_CANON_F32",
    M([F("f", "void", [], [B(0, [I(1, "f32", "const", kind="f32", bits=2143289345)], {"op": "ret"})])]), False))
cases.append(("E_SSA_HANDLE_TYPE",
    M([F("f", "void", [("x", "f32")], [B(0, [I(1, "f32", "field_load", tf=0, handle=0)], {"op": "ret"})])],
      tf_types=["f32"], entity_count=1), False))
cases.append(("E_SSA_HANDLE_BOUNDS",
    M([F("f", "void", [], [B(0, [I(1, "handle", "spawn", entity=5)], {"op": "ret"})])],
      entity_count=1), False))
cases.append(("E_SSA_BOUNDS",
    M([F("f", "void", [], [B(0, [I(1, "f32", "global_load", tf=9)], {"op": "ret"})])],
      tf_types=["f32"]), False))
cases.append(("E_SSA_ARENA",
    M([F("f", "void", [], [B(0, [I(1, "handle", "arena_alloc", bytes=65537),
                                  I(2, "f32", "arena_load", handle=1, off=65534)], {"op": "ret"})])]), False))
cases.append(("E_SSA_STACK",
    # JS-lowered functions raised MAX_REGS_PER_FN to 65536; 70000 is out of bounds.
    M([F("f", "void", [], [B(0, [I(70000, "i32", "const", kind="i32", val=1)], {"op": "ret"})])]), False))
cases.append(("E_SSA_PHI",
    M([F("f", "void", [], [B(0, [I(1, "i32", "const", kind="i32", val=1),
                                  I(2, "i32", "phi", **{"in": []})], {"op": "ret"})])]), False))
cases.append(("E_SSA_UNKNOWN_BUILTIN",
    M([F("f", "void", [], [B(0, [I(1, "f32", "builtin", name="totally_made_up", args=[])], {"op": "ret"})])]), False))

seen = set()
lines = []
for code, obj, must_diff in cases:
    txt = json.dumps(obj, separators=(",", ":"))
    if must_diff:
        if txt == base_norm or obj == base:
            sys.exit("SABOTAGE NOT LANDED: %s mutation equals base" % code)
    if not txt or txt == base_norm and not must_diff:
        sys.exit("empty/no-op crafted case %s" % code)
    parsed = json.loads(txt)
    assert parsed == obj, code
    p = out / (code + ".json")
    p.write_text(txt)
    h = hashlib.sha256(txt.encode()).hexdigest()
    lines.append("%s %s" % (code, p))
    seen.add(code)
    print("SABOTAGE %s -> %s sha256=%s" % (code, p.name, h[:16]))
if len(seen) < 16:
    sys.exit("expected 16 distinct E_SSA_* cases, got %d" % len(seen))
(out / "list.txt").write_text("\n".join(lines) + "\n")
print("generated %d named E_SSA_* negative modules" % len(seen))
PY
if [ $? -ne 0 ]; then bad "negative-module generator failed"; tail -5 "$OUT/neg_gen.log"; fi
neg_n=0; neg_bad=0
while read -r code file; do
    [ -n "$code" ] || continue
    neg_n=$((neg_n+1))
    if [ ! -s "$file" ]; then bad "$code negative file missing"; neg_bad=$((neg_bad+1)); continue; fi
    "$LILAC" ssa --verify "$file" >"$OUT/neg/$code.log" 2>&1
    rc=$?
    if [ "$rc" -eq 0 ]; then
        bad "$code: verifier ACCEPTED malformed module"
        neg_bad=$((neg_bad+1))
    elif ! grep -q "$code" "$OUT/neg/$code.log"; then
        bad "$code: verifier rejected but did not name $code"; head -2 "$OUT/neg/$code.log"
        neg_bad=$((neg_bad+1))
    fi
done < "$OUT/neg/list.txt"
if [ "$neg_n" -ge 16 ] && [ "$neg_bad" -eq 0 ]; then
    ok "$neg_n/16 named E_SSA_* negative modules rejected with their code"
else
    bad "negative verifier gate: $neg_n cases, $neg_bad bad"
fi
if [ -s "$OUT/neg_gen.log" ]; then
    echo "  $(grep -c '^SABOTAGE ' "$OUT/neg_gen.log") sabotaged JSON modules (all decoded, all differ from base)"
fi

# binary version + truncation sabotage
cp "$OUT/lila.ssa" "$OUT/badver.ssa"
python3 - "$OUT/badver.ssa" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1]); b = bytearray(p.read_bytes())
assert b[:4] == b"LSSA" and int.from_bytes(b[4:6], "little") == 1
b[4:6] = (2).to_bytes(2, "little")
p.write_bytes(b)
print("SABOTAGE binary version 1 -> 2 (landed)")
PY
if ! cmp -s "$OUT/lila.ssa" "$OUT/badver.ssa"; then
    "$LILAC" ssa --verify "$OUT/badver.ssa" >"$OUT/badver.log" 2>&1
    if [ $? -ne 0 ] && grep -q "E_SSA_VERSION" "$OUT/badver.log"; then
        ok "binary version corruption rejected: E_SSA_VERSION"
    else
        bad "binary version corruption was not rejected with E_SSA_VERSION"
    fi
else
    bad "binary version sabotage did not land"
fi
head -c 16 "$OUT/lila.ssa" > "$OUT/trunc.ssa"
if ! cmp -s "$OUT/lila.ssa" "$OUT/trunc.ssa"; then
    "$LILAC" ssa --verify "$OUT/trunc.ssa" >"$OUT/trunc.log" 2>&1
    if [ $? -ne 0 ] && grep -q "E_SSA_FORMAT" "$OUT/trunc.log"; then
        ok "truncated binary rejected: E_SSA_FORMAT"
    else
        bad "truncated binary was not rejected with E_SSA_FORMAT"
    fi
else
    bad "truncation sabotage did not land"
fi

# ---------------------------------------------------------------------------
# 4. SimArena generational handles: 10,000 cycles + rollback parity
# ---------------------------------------------------------------------------
echo "-- [4] SimArena generational handle ABI (10,000 cycles + rollback)"
( cd "$ROOT/runtime" && "$ZIG" test src/test_sim_dynamic.zig -lc >"$OUT/sim_dynamic.log" 2>&1 )
zig_rc=$?
if [ "$zig_rc" -eq 0 ] && grep -q "All 27 tests passed" "$OUT/sim_dynamic.log"; then
    ok "zig test src/test_sim_dynamic.zig: 27/27 tests passed"
else
    bad "zig test src/test_sim_dynamic.zig failed (rc=$zig_rc)"; grep -E 'error:|FAIL|passed' "$OUT/sim_dynamic.log" | head -8
fi
for pat in 'handle_cycles=10000' 'live=0' 'stale_rejected=1' 'byte_bounds_rejected=1' 'table_full_rejected=1' 'parity=1' 'corrupt_step61_differs=1'; do
    if grep -q "$pat" "$OUT/sim_dynamic.log"; then
        ok "lila_ssa_abi evidence: $pat"
    else
        bad "missing lila_ssa_abi evidence: $pat"
    fi
done
grep -E 'lila_ssa_abi:' "$OUT/sim_dynamic.log" | sed 's/^/  /'

# anti-vacuous: drop handleRestore in a copy of the suite; the rollback parity
# test must fail. Assert the sabotage text landed BEFORE running zig.
if [ -f "$ROOT/runtime/src/test_sim_dynamic.zig" ]; then
    sed 's/sa\.handleRestore(snap);/if (snap.live == 0xFFFF_FFFF) sa.handleRestore(snap); \/\/ SABOTAGE: restore made conditional/' \
        "$ROOT/runtime/src/test_sim_dynamic.zig" > "$SABOTAGE_TEST"
    if grep -q 'SABOTAGE: restore made conditional' "$SABOTAGE_TEST" && ! cmp -s "$ROOT/runtime/src/test_sim_dynamic.zig" "$SABOTAGE_TEST"; then
        ( cd "$ROOT/runtime" && "$ZIG" test src/_ssa_handle_sabotage.zig -lc >"$OUT/sabotage_handle.log" 2>&1 )
        sab_rc=$?
        if [ "$sab_rc" -ne 0 ] && grep -q "handle rollback snapshot parity" "$OUT/sabotage_handle.log" && grep -qE 'FAIL|expected .* found' "$OUT/sabotage_handle.log"; then
            ok "handle rollback sabotage landed and failed the gate (restore removed)"
        else
            bad "handle rollback sabotage did NOT fail the gate (rc=$sab_rc)"
        fi
    else
        bad "handle rollback sabotage did not land"
    fi
    rm -f "$SABOTAGE_TEST"
fi

# ---------------------------------------------------------------------------
# 5. 3-tier differential over 360 frames + WASM snapshot rollback parity
# ---------------------------------------------------------------------------
echo "-- [5] 3-tier differential (360 frames) + 4 KiB Merkle root + rollback"
FRAMES=360; SAMPLE=10
CART="$OUT/cart.libyte"
if [ ! -s "$CART" ]; then
    bad "no fixture cart at $CART"
else
    # Zig VM (runner): final ABI hash + 4 KiB Merkle probe
    ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$FRAMES" --state-hash-abi --probe >"$OUT/runner_probe.log" 2>&1 )
    rrc=$?
    native_end=$(grep -oE 'state hash \(abi\): 0x[0-9A-F]+' "$OUT/runner_probe.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    probe=$(grep -E '^simroot: ' "$OUT/runner_probe.log" | tail -1)
    if [ "$rrc" -eq 0 ] && [ -n "$native_end" ]; then
        ok "Zig VM runner: frame=$FRAMES state hash (abi) = $native_end"
    else
        bad "Zig VM runner failed (rc=$rrc)"; tail -3 "$OUT/runner_probe.log"
    fi
    echo "  PROBE $probe"
    root_tree=$(echo "$probe" | grep -oE 'tree=[0-9A-F]+' | cut -d= -f2)
    root_full=$(echo "$probe" | grep -oE 'full=[0-9A-F]+' | cut -d= -f2)
    root_win=$(echo "$probe" | grep -oE 'windows=[0-9]+' | cut -d= -f2)
    if echo "$probe" | grep -q 'tree_eq_full=true' && [ -n "$root_tree" ] && [ "$root_tree" = "$root_full" ]; then
        ok "4 KiB Merkle root: tree == full == 0x$root_tree over windows=${root_win:-?} at frame $FRAMES"
    else
        bad "4 KiB Merkle root mismatch or missing tree_eq_full=true"
    fi
    if [ "${root_win:-0}" -ge 250 ] 2>/dev/null; then
        ok "Merkle window count ${root_win} >= 250 (>= 300 frames hashed)"
    else
        bad "Merkle window count too small: ${root_win:-none}"
    fi

    # WASM guest
    node scripts/wasm_diff.mjs "$CART" "$FRAMES" "$SAMPLE" >"$OUT/wasm.log" 2>&1
    wrc=$?
    wasm_end=$(grep -oE "^END cart frames=$FRAMES hash=0x[0-9A-F]+" "$OUT/wasm.log" | grep -oE '0x[0-9A-F]+' | tail -1)
    if [ "$wrc" -eq 0 ] && [ -n "$wasm_end" ]; then
        if [ "$wasm_end" = "$native_end" ]; then
            ok "WASM guest end hash = $wasm_end (matches Zig VM)"
        else
            bad "WASM end hash $wasm_end != Zig VM $native_end"
        fi
    else
        bad "WASM guest run failed (rc=$wrc)"; tail -4 "$OUT/wasm.log"
    fi

    # per-frame sample parity: wasm CHAIN vs native --state-hash-abi at k frames
    native_abi_at() {
        ( cd "$OUT" && "$RUNNER" "$CART" --noauto --no-audio --frames "$1" --state-hash-abi 2>&1 \
            | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | tail -1 )
    }
    samples_ok=0; samples_bad=0; sample_bad_msg=""
    for ((k = SAMPLE; k <= FRAMES; k += SAMPLE)); do
        w=$(grep -oE "^CHAIN cart $k 0x[0-9A-F]+" "$OUT/wasm.log" | grep -oE '0x[0-9A-F]+' | tail -1)
        n=$(native_abi_at "$k")
        if [ -n "$w" ] && [ "$w" = "$n" ]; then
            samples_ok=$((samples_ok+1))
        else
            samples_bad=$((samples_bad+1)); sample_bad_msg="frame $k: native=$n wasm=$w"
        fi
    done
    if [ "$samples_ok" -eq $((FRAMES / SAMPLE)) ] && [ "$samples_bad" -eq 0 ]; then
        ok "state-hash chain parity: $samples_ok/$((FRAMES / SAMPLE)) sampled frames (every $SAMPLE up to $FRAMES) native == wasm"
    else
        bad "state-hash chain mismatch: $samples_bad bad ($sample_bad_msg)"
    fi

    # C/LLVM AOT vs Zig interpreter over 360 frames via run_diff.sh
    bash scripts/run_diff.sh "$LILA_SRC" "$FRAMES" >"$OUT/run_diff.log" 2>&1
    drc=$?
    if [ "$drc" -eq 0 ] && grep -qE 'C:OK LLVM:OK' "$OUT/run_diff.log" && grep -qE 'PASS 1  FAIL 0' "$OUT/run_diff.log"; then
        ok "AOT differential: C:OK LLVM:OK over $FRAMES frames (interp == C == LLVM, PASS 1 FAIL 0)"
    else
        bad "run_diff.sh failed (rc=$drc)"; tail -5 "$OUT/run_diff.log"
    fi

    # WASM cart rollback parity: save at 0 -> step 60 -> load -> step 60 == step 60
    cat > "$OUT/rollback.mjs" <<'MJS'
import fs from "node:fs";
const [cartPath] = process.argv.slice(2);
const ROOT = process.cwd();
const WASM = ROOT + "/web/lila.wasm";
const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(cartPath);
let ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
if (ex.lila_init(ptr, blob.length) !== 0) { console.error("init failed"); process.exit(2); }
const need = ex.lila_snapshot_size();
const pages = Math.ceil((need + 65536) / 65536);
const oldBytes = ex.memory.buffer.byteLength;
ex.memory.grow(pages);
const scratch = oldBytes;
const u8 = new Uint8Array(ex.memory.buffer);
const dv = new DataView(ex.memory.buffer);
if (ex.lila_snapshot_save(scratch, need) !== 0) { console.error("save failed"); process.exit(2); }
const snap = u8.slice(scratch, scratch + need);
const hash = () => BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
for (let i = 0; i < 60; i++) ex.lila_frame();
const h60a = hash();
u8.set(snap, scratch);
if (ex.lila_snapshot_load(scratch, need) !== 0) { console.error("load failed"); process.exit(2); }
for (let i = 0; i < 60; i++) ex.lila_frame();
const h60b = hash();
u8.set(snap, scratch);
if (ex.lila_snapshot_load(scratch, need) !== 0) { console.error("reload failed"); process.exit(2); }
for (let i = 0; i < 61; i++) ex.lila_frame();
const h61 = hash();
if (h60a !== h60b) { console.error(`parity FAIL 60a=${h60a} 60b=${h60b}`); process.exit(1); }
if (h61 === h60a) { console.error("anti-vacuous FAIL: 61-step hash equals 60-step hash"); process.exit(1); }
console.log(`lila_ssa_abi: cart_rollback_parity=1 save0_step60=0x${h60a} reload_step60=0x${h60b} step61=0x${h61} step61_differs=1`);
MJS
    if node "$OUT/rollback.mjs" "$CART" >"$OUT/rollback.log" 2>&1; then
        rb=$(cat "$OUT/rollback.log")
        ok "$rb"
    else
        bad "WASM cart rollback parity failed"; tail -3 "$OUT/rollback.log"
    fi
fi

echo "== result: PASS $PASS  FAIL $FAIL =="
[ "$FAIL" -eq 0 ]
