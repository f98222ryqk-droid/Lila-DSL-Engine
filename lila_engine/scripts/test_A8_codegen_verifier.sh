#!/usr/bin/env bash
# scripts/test_A8_codegen_verifier.sh — Slice A8.
#
# Proves that the model-facing codegen doors use the same verifier and gates as
# hand-written code:
#   1. Bad source probes (wrong types, unbalanced block, host call wrong argument
#      order) get the exact same rc/error as their hand-written twins through
#      `lilac build`, and `lilac ssa <source>` (the AI SSA door that used to skip
#      the checker) now reports the identical diagnostic.
#   2. Good source probes (model LILA, C#-include host call, TS-vs-LILA pair)
#      build, MIR/SSA JSON and VM state hashes match their hand-written twins.
#   3. Direct SSA interchange probes (wrong types, non-canonical f32 NaN,
#      host call swapped args, incomplete phi/unbalanced block, out-of-range
#      binary opcode) are rejected by the shared `lila_ssa::verify` with the
#      pinned E_SSA_* codes.
#   4. A model-style cart that drifts a runtime golden is detected against
#      runtime/state_golden.txt, and freeze_goldens.sh --check stays zero-drift.
#   5. --sabotage: a temp wrapper makes the AI `lilac ssa` path skip the checker
#      for bad_wrong_type.lila; the marker must land and the gate must fail
#      (exit 107).
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
LILAC_SSA="${A8_SSA_LILAC:-$LILAC}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
PY="${PY:-python3}"
SCRIPT="$ROOT/scripts/test_A8_codegen_verifier.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
ok()  { echo "PASS: $*"; PASS=$((PASS + 1)); }
bad() { echo "FAIL: $*"; FAIL=$((FAIL + 1)); }

[ -x "$LILAC" ]      || { echo "FAIL: no lilac at '$LILAC'"; exit 2; }
[ -x "$LILAC_SSA" ]  || { echo "FAIL: no lilac at '$LILAC_SSA'"; exit 2; }
[ -x "$RUNNER" ]     || { echo "FAIL: no runner at '$RUNNER'"; exit 2; }
command -v "$PY" >/dev/null 2>&1 || { echo "FAIL: no python3"; exit 2; }
[ -f "$ROOT/tests/a8/bad_wrong_type.lila" ] || { echo "FAIL: missing tests/a8"; exit 2; }
[ -f "$ROOT/tests/a8/pick.cs" ] || { echo "FAIL: missing tests/a8/pick.cs"; exit 2; }
[ -f "$ROOT/scripts/freeze_goldens.sh" ] || { echo "FAIL: missing freeze_goldens.sh"; exit 2; }

# ---------------------------------------------------------------------------
# --sabotage: make the AI `lilac ssa` door accept one bad probe by skipping the
# checker. The wrapper marker must land; the inner gate must fail and report the
# ssa-vs-build difference. Exit 107 on proof.
# ---------------------------------------------------------------------------
if [ "${1:-}" = "--sabotage" ]; then
    mkdir -p "$TMP/sab"
    WRAP="$TMP/sab/lilac_skip_checker"
    cat > "$WRAP" <<EOF
#!/usr/bin/env bash
if [ "\$1" = "ssa" ] && [[ "\$*" == *bad_wrong_type.lila* ]]; then
    printf 'SABOTAGE_A8_AI_SKIP_CHECKER_LANDED\n' > "$TMP/sab/landed"
    echo "ssa: fake -> verified (sabotage skipped checker)"
    exit 0
fi
exec "$LILAC" "\$@"
EOF
    chmod +x "$WRAP"
    if A8_SSA_LILAC="$WRAP" bash "$SCRIPT" >"$TMP/sab/inner.log" 2>&1; then
        echo "FAIL: inner gate passed although AI ssa path skipped the checker for bad_wrong_type.lila"
        exit 2
    fi
    if [ -f "$TMP/sab/landed" ] && grep -qF 'SABOTAGE_A8_AI_SKIP_CHECKER_LANDED' "$TMP/sab/landed" \
       && grep -qE 'FAIL: bad_wrong_type.*ssa' "$TMP/sab/inner.log"; then
        echo "SABOTAGE_A8_AI_SKIP_CHECKER_LANDED marker landed in wrapper $WRAP"
        echo "SABOTAGE PROVEN: AI ssa path skipped the checker for bad_wrong_type.lila; gate caught the rc/message difference and failed"
        grep '^FAIL:' "$TMP/sab/inner.log" | head -5
        exit 107
    fi
    echo "FAIL: sabotage marker or expected inner-gate difference did not land"
    tail -20 "$TMP/sab/inner.log"
    exit 2
fi

mkdir -p "$TMP/out" "$TMP/run" "$TMP/golden" "$TMP/ssa"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
check_bad_source() { # tag model hand expected_message
    local tag="$1" model="$2" hand="$3" want="$4"
    local mrc hrc src
    "$LILAC" build "$model" -o "$TMP/out/$tag.model.libyte" \
        >"$TMP/out/$tag.model.build.out" 2>"$TMP/out/$tag.model.build.err"; mrc=$?
    "$LILAC" build "$hand" -o "$TMP/out/$tag.hand.libyte" \
        >"$TMP/out/$tag.hand.build.out" 2>"$TMP/out/$tag.hand.build.err"; hrc=$?
    "$LILAC_SSA" ssa "$model" --format json --out "$TMP/out/$tag.model.ssa.json" \
        >"$TMP/out/$tag.model.ssa.out" 2>"$TMP/out/$tag.model.ssa.err"; src=$?

    if [ "$mrc" -eq 1 ] && [ "$hrc" -eq 1 ] \
       && cmp -s "$TMP/out/$tag.model.build.err" "$TMP/out/$tag.hand.build.err" \
       && grep -qF "$want" "$TMP/out/$tag.model.build.err" \
       && ! grep -qi 'panicked' "$TMP/out/$tag.model.build.err"; then
        ok "$tag: model and hand twin rejected identically through lilac build (rc=1; $want)"
    else
        bad "$tag: build rejection mismatch model_rc=$mrc hand_rc=$hrc want='$want'"
        echo "  model: $(head -3 "$TMP/out/$tag.model.build.err" | tr '\n' '|')"
        echo "  hand : $(head -3 "$TMP/out/$tag.hand.build.err" | tr '\n' '|')"
    fi

    if [ "$src" -eq 1 ] && cmp -s "$TMP/out/$tag.model.build.err" "$TMP/out/$tag.model.ssa.err" \
       && ! grep -qi 'panicked' "$TMP/out/$tag.model.ssa.err"; then
        ok "$tag: AI lilac ssa path rejected with the exact build diagnostic (rc=1)"
    else
        bad "$tag: ssa AI path differs from build (build_rc=$mrc ssa_rc=$src)"
        echo "  build: $(head -3 "$TMP/out/$tag.model.build.err" | tr '\n' '|')"
        echo "  ssa  : $(head -3 "$TMP/out/$tag.model.ssa.err" | tr '\n' '|')"
    fi

    local vrc
    "$LILAC" vdg "$model" >"$TMP/out/$tag.model.vdg.out" 2>"$TMP/out/$tag.model.vdg.err"; vrc=$?
    if [ "$vrc" -eq 1 ] && cmp -s "$TMP/out/$tag.model.build.err" "$TMP/out/$tag.model.vdg.err" \
       && ! grep -qi 'panicked' "$TMP/out/$tag.model.vdg.err"; then
        ok "$tag: AI lilac vdg source path rejected with the exact build diagnostic (rc=1)"
    else
        bad "$tag: vdg source path differs from build (build_rc=$mrc vdg_rc=$vrc)"
        echo "  build: $(head -3 "$TMP/out/$tag.model.build.err" | tr '\n' '|')"
        echo "  vdg  : $(head -3 "$TMP/out/$tag.model.vdg.err" | tr '\n' '|')"
    fi
}

vm_hash() { # cart frames prefix -> sets VM_HASH and VM_RC
    local cart="$1" frames="$2" pre="$3"
    ( cd "$TMP/run" && timeout 30 "$RUNNER" "$cart" --noauto --no-audio --frames "$frames" --state-hash \
        >"$pre.stdout" 2>"$pre.stderr" )
    VM_RC=$?
    VM_HASH="$(grep -oE 'state hash: 0x[0-9A-F]+' "$pre.stderr" | tail -1 | awk '{print $NF}')"
}

check_good_pair() { # tag model hand frames
    local tag="$1" model="$2" hand="$3" frames="$4"
    local mrc hrc srcm srch h1 h2
    "$LILAC" build "$model" -o "$TMP/out/$tag.model.libyte" >"$TMP/out/$tag.model.build.out" 2>&1; mrc=$?
    "$LILAC" build "$hand" -o "$TMP/out/$tag.hand.libyte" >"$TMP/out/$tag.hand.build.out" 2>&1; hrc=$?
    if [ "$mrc" -eq 0 ] && [ "$hrc" -eq 0 ] && [ -s "$TMP/out/$tag.model.libyte" ] && [ -s "$TMP/out/$tag.hand.libyte" ]; then
        ok "$tag: model and hand twin both build (rc=0)"
    else
        bad "$tag: build failed model_rc=$mrc hand_rc=$hrc"
        echo "  model: $(tail -2 "$TMP/out/$tag.model.build.out" | tr '\n' '|')"
        echo "  hand : $(tail -2 "$TMP/out/$tag.hand.build.out" | tr '\n' '|')"
        return
    fi
    vm_hash "$TMP/out/$tag.model.libyte" "$frames" "$TMP/out/$tag.model.vm"; h1="$VM_HASH"; local r1=$VM_RC
    vm_hash "$TMP/out/$tag.hand.libyte" "$frames" "$TMP/out/$tag.hand.vm"; h2="$VM_HASH"; local r2=$VM_RC
    if [ "$r1" -eq 0 ] && [ "$r2" -eq 0 ] && [ -n "$h1" ] && [ "$h1" = "$h2" ]; then
        ok "$tag: VM state hash matches hand twin at ${frames} frames ($h1)"
    else
        bad "$tag: VM state hash mismatch model='$h1'(rc=$r1) hand='$h2'(rc=$r2)"
    fi
    "$LILAC_SSA" ssa "$model" --format json --out "$TMP/out/$tag.model.ssa.json" >"$TMP/out/$tag.model.ssa.out" 2>&1; srcm=$?
    "$LILAC_SSA" ssa "$hand" --format json --out "$TMP/out/$tag.hand.ssa.json" >"$TMP/out/$tag.hand.ssa.out" 2>&1; srch=$?
    if [ "$srcm" -eq 0 ] && [ "$srch" -eq 0 ] \
       && cmp -s "$TMP/out/$tag.model.ssa.json" "$TMP/out/$tag.hand.ssa.json"; then
        ok "$tag: model and hand twin emit identical verified SSA JSON"
    else
        bad "$tag: SSA JSON differs (model_rc=$srcm hand_rc=$srch)"
    fi
}

check_ssa_bad() { # tag file expected_line
    local tag="$1" file="$2" want="$3"
    local rc
    "$LILAC_SSA" ssa --verify "$file" >"$TMP/ssa/$tag.out" 2>"$TMP/ssa/$tag.err"; rc=$?
    if [ "$rc" -eq 1 ] && grep -qF "$want" "$TMP/ssa/$tag.err" && ! grep -qi 'panicked' "$TMP/ssa/$tag.err"; then
        ok "$tag: ssa --verify rejected with pinned code/message: $want"
    else
        bad "$tag: expected rc=1 and '$want', got rc=$rc err=$(head -2 "$TMP/ssa/$tag.err" | tr '\n' '|')"
    fi
}

# ---------------------------------------------------------------------------
# 1. Bad source probes: AI doors must match hand-written lilac build exactly.
# ---------------------------------------------------------------------------
check_bad_source "bad_wrong_type" "$ROOT/tests/a8/bad_wrong_type.lila" "$ROOT/tests/a8/hand_wrong_type.lila" \
    "global 'x': cannot assign Bool to Fixed"
check_bad_source "bad_unbalanced" "$ROOT/tests/a8/bad_unbalanced.lila" "$ROOT/tests/a8/hand_unbalanced.lila" \
    "parse error at line 6:1: expected identifier, found Eof"
check_bad_source "bad_host" "$ROOT/tests/a8/bad_host.lila" "$ROOT/tests/a8/hand_host.lila" \
    "arg 'a' of Pick: expected Fixed, got Bool"
check_bad_source "bad_dup_update" "$ROOT/tests/a8/bad_dup_update.lila" "$ROOT/tests/a8/hand_dup_update.lila" \
    "duplicate fn 'update' for the same param type"
check_bad_source "bad_f64_default" "$ROOT/tests/a8/bad_f64_default.lila" "$ROOT/tests/a8/hand_f64_default.lila" \
    "global field 'd': f64 fields default to +0.0"
check_bad_source "bad_spawn_draw" "$ROOT/tests/a8/bad_spawn_draw.lila" "$ROOT/tests/a8/hand_spawn_draw.lila" \
    "spawn is not allowed in draw fns"

# ---------------------------------------------------------------------------
# 2. Good source probes: same build success, SSA JSON, and VM state hash.
# ---------------------------------------------------------------------------
check_good_pair "good_lila" "$ROOT/tests/a8/good_model.lila" "$ROOT/tests/a8/good_hand.lila" 60
check_good_pair "good_host" "$ROOT/tests/a8/good_host.lila" "$ROOT/tests/a8/hand_good_host.lila" 60

# TS front good probe vs hand-written LILA twin (demo/ssa/cart.ts / cart.lila).
TS_SRC="$ROOT/demo/ssa/cart.ts"
LILA_SRC="$ROOT/demo/ssa/cart.lila"
if "$LILAC" build "$TS_SRC" -o "$TMP/out/cart.ts.libyte" >"$TMP/out/cart.ts.build.log" 2>&1 \
   && "$LILAC" build "$LILA_SRC" -o "$TMP/out/cart.lila.libyte" >"$TMP/out/cart.lila.build.log" 2>&1; then
    if cmp -s "$TMP/out/cart.ts.libyte" "$TMP/out/cart.lila.libyte"; then
        ok "good_ts: cart.ts and hand LILA cart.lila build byte-identical .libyte"
    else
        bad "good_ts: cart.ts and cart.lila .libyte differ"
    fi
    vm_hash "$TMP/out/cart.ts.libyte" 60 "$TMP/out/cart.ts.vm"; th="$VM_HASH"; trc=$VM_RC
    vm_hash "$TMP/out/cart.lila.libyte" 60 "$TMP/out/cart.lila.vm"; lh="$VM_HASH"; lrc=$VM_RC
    if [ "$trc" -eq 0 ] && [ "$lrc" -eq 0 ] && [ -n "$th" ] && [ "$th" = "$lh" ]; then
        ok "good_ts: cart.ts VM state hash matches hand LILA twin at 60 frames ($th)"
    else
        bad "good_ts: state hash mismatch ts='$th'(rc=$trc) lila='$lh'(rc=$lrc)"
    fi
    "$LILAC_SSA" ssa "$TS_SRC" --format json --out "$TMP/out/cart.ts.ssa.json" >"$TMP/out/cart.ts.ssa.log" 2>&1; tsrc=$?
    "$LILAC_SSA" ssa "$LILA_SRC" --format json --out "$TMP/out/cart.lila.ssa.json" >"$TMP/out/cart.lila.ssa.log" 2>&1; lsrc=$?
    if [ "$tsrc" -eq 0 ] && [ "$lsrc" -eq 0 ] \
       && cmp -s "$TMP/out/cart.ts.ssa.json" "$TMP/out/cart.lila.ssa.json"; then
        ok "good_ts: cart.ts and hand LILA cart.lila emit identical verified SSA JSON"
    else
        bad "good_ts: SSA JSON differs ts_rc=$tsrc lila_rc=$lsrc"
    fi
else
    bad "good_ts: cart.ts or cart.lila build failed"
fi
if "$LILAC" front "$TS_SRC" --emit-lila >"$TMP/out/cart.ts.front.lila" 2>"$TMP/out/cart.ts.front.err"; then
    if [ -s "$TMP/out/cart.ts.front.lila" ]; then
        ok "good_ts: lilac front cart.ts --emit-lila emits LILA (rc=0)"
    else
        bad "good_ts: lilac front emitted empty output"
    fi
else
    bad "good_ts: lilac front failed: $(tail -2 "$TMP/out/cart.ts.front.err" | tr '\n' '|')"
fi

# ---------------------------------------------------------------------------
# 3. Direct SSA interchange probes: same verifier used by build/lower must
#    reject wrong types, non-canonical f32, host call swapped args, incomplete
#    phi (unbalanced block), and an out-of-range binary opcode tag.
# ---------------------------------------------------------------------------
"$LILAC_SSA" ssa "$ROOT/tests/a8/good_model.lila" --format json --out "$TMP/ssa/good.json" >/dev/null 2>&1
"$LILAC_SSA" ssa "$ROOT/tests/a8/good_f32.lila" --format json --out "$TMP/ssa/good_f32.json" >/dev/null 2>&1
"$LILAC_SSA" ssa "$ROOT/tests/a8/good_host.lila" --format json --out "$TMP/ssa/good_host.json" >/dev/null 2>&1
"$LILAC_SSA" ssa "$ROOT/tests/a8/good_model.lila" --format bin --out "$TMP/ssa/good.ssa" >/dev/null 2>&1
if "$PY" - "$TMP/ssa" <<'PY'
import copy, io, json, pathlib, struct, sys
p = pathlib.Path(sys.argv[1])
g = json.loads((p / "good.json").read_text())

# wrong result type: int_bin produces i32 while operands are q32_32
b = copy.deepcopy(g)
b["functions"][0]["blocks"][0]["insts"][2]["ty"] = "i32"
assert b != g and b["functions"][0]["blocks"][0]["insts"][2]["ty"] == "i32"
(p / "bad_type.json").write_text(json.dumps(b, separators=(",", ":")))

# non-canonical f32 NaN: bits 0x7FC00001 instead of canonF32 0x7FC00000
f = json.loads((p / "good_f32.json").read_text())
found = None
for fi, fn in enumerate(f["functions"]):
    for bi, bl in enumerate(fn["blocks"]):
        for ii, ins in enumerate(bl["insts"]):
            if ins.get("op") == "const" and ins.get("kind") == "f32":
                found = (fi, bi, ii, ins)
                break
        if found: break
    if found: break
assert found is not None, "no f32 const in good_f32 SSA"
fi, bi, ii, ins = found
old_bits = ins["bits"]
ins["bits"] = 2143289345
assert ins["bits"] == 0x7FC00001 and ins["bits"] != old_bits
(p / "bad_f32.json").write_text(json.dumps(f, separators=(",", ":")))

# host call wrong argument order: swap Pick(fixed, bool) args
h = json.loads((p / "good_host.json").read_text())
swapped = False
for fn in h["functions"]:
    for bl in fn["blocks"]:
        for ins in bl["insts"]:
            if ins.get("op") == "call":
                assert len(ins["args"]) == 2 and ins["args"][0] != ins["args"][1]
                ins["args"] = [ins["args"][1], ins["args"][0]]
                swapped = True
                break
        if swapped: break
    if swapped: break
assert swapped, "no host call in good_host SSA"
(p / "bad_host.json").write_text(json.dumps(h, separators=(",", ":")))

# unbalanced/incomplete phi: block b3 has only one incoming for predecessors b1,b2
m = {
    "format": "LILA-SSA", "version": 1, "entity_count": 0,
    "tf_types": [], "drawq_count": 0,
    "functions": [{
        "name": "f", "ret": "void", "entry": 0, "params": [],
        "blocks": [
            {"id": 0, "insts": [{"dst": 0, "ty": "bool", "op": "const", "kind": "bool", "val": True}],
             "term": {"op": "cond_br", "cond": 0, "then": 1, "else": 2}},
            {"id": 1, "insts": [{"dst": 1, "ty": "i32", "op": "const", "kind": "i32", "val": 1}],
             "term": {"op": "br", "target": 3}},
            {"id": 2, "insts": [{"dst": 2, "ty": "i32", "op": "const", "kind": "i32", "val": 2}],
             "term": {"op": "br", "target": 3}},
            {"id": 3, "insts": [{"dst": 3, "ty": "i32", "op": "phi", "in": [[1, 1]]}],
             "term": {"op": "ret"}},
        ],
    }],
}
(p / "bad_phi.json").write_text(json.dumps(m, separators=(",", ":")))

# out-of-range binary opcode tag: patch the first instruction opcode byte to 250
raw = bytearray((p / "good.ssa").read_bytes())
assert raw[:4] == b"LSSA"
rd = io.BytesIO(raw)
rd.read(4); rd.read(2); rd.read(4)                 # magic, version, entity_count
nt = struct.unpack("<I", rd.read(4))[0]; rd.read(nt)  # tf types
rd.read(4)                                         # drawq_count
nf = struct.unpack("<I", rd.read(4))[0]
patched = None
for _ in range(nf):
    ln = struct.unpack("<I", rd.read(4))[0]; rd.read(ln)  # fn name
    rd.read(1); rd.read(4)                                  # ret, entry
    np = struct.unpack("<I", rd.read(4))[0]
    for _ in range(np):
        ln = struct.unpack("<I", rd.read(4))[0]; rd.read(ln); rd.read(1)
    nb = struct.unpack("<I", rd.read(4))[0]
    for _ in range(nb):
        rd.read(4)                                          # block id
        ni = struct.unpack("<I", rd.read(4))[0]
        if ni > 0:
            rd.read(4); rd.read(1)                          # dst, ty
            off = rd.tell()
            old = raw[off]
            assert old <= 23, f"unexpected first opcode tag {old}"
            raw[off] = 250
            patched = (off, old)
            break
    if patched: break
assert patched is not None and raw[patched[0]] == 250, "binary opcode mutation did not land"
(p / "bad_opcode.ssa").write_bytes(raw)
print(f"PY mutations landed: bad_opcode offset={patched[0]} old_tag={patched[1]} new_tag=250")
PY
then
    ok "ssa probes: all JSON/binary mutations landed on valid bases"
else
    bad "ssa probes: mutation script failed"
fi

# Base SSA modules must verify cleanly before mutation.
for base in good.json good_f32.json good_host.json good.ssa; do
    if "$LILAC_SSA" ssa --verify "$TMP/ssa/$base" >"$TMP/ssa/base_$base.out" 2>"$TMP/ssa/base_$base.err"; then
        ok "ssa base $base: verifies cleanly before mutation"
    else
        bad "ssa base $base: failed to verify: $(head -2 "$TMP/ssa/base_$base.err" | tr '\n' '|')"
    fi
done

check_ssa_bad "ssa_bad_type" "$TMP/ssa/bad_type.json" \
    "E_SSA_TYPE: in fn update b0 inst2 int_bin lhs operand %0 has type q32_32, want i32"
check_ssa_bad "ssa_bad_f32_nan" "$TMP/ssa/bad_f32.json" \
    "E_SSA_CANON_F32: in fn update b0 inst0 f32 literal 0x7FC00001 is not the canonF32 image (want 0x7FC00000)"
check_ssa_bad "ssa_bad_host_arg_order" "$TMP/ssa/bad_host.json" \
    "E_SSA_TYPE: in fn update b0 inst2 call to 'Pick' arg 0 (%1) has type bool, want q32_32"
check_ssa_bad "ssa_bad_unbalanced_phi" "$TMP/ssa/bad_phi.json" \
    "E_SSA_UNINIT: in fn f b3 inst0 Phi is missing an incoming value for predecessor b2 (uninitialized read)"
check_ssa_bad "ssa_bad_opcode" "$TMP/ssa/bad_opcode.ssa" \
    "E_SSA_FORMAT: unknown instruction opcode tag 250"

# ---------------------------------------------------------------------------
# 4. Golden-drift probe: a model micro cart with score + 2 builds and runs but
#    drifts the pinned runtime/state_golden.txt hash; zero drift stays enforced.
# ---------------------------------------------------------------------------
GOLD_BEFORE="$(sha256sum "$ROOT/runtime/state_golden.txt" "$ROOT/runtime/snapshot_golden.txt" "$ROOT/goldens_v23.14.sha256" | sort)"
if "$LILAC" build "$ROOT/demo/micro.lila" -o "$TMP/golden/micro.libyte" >"$TMP/golden/micro.build.log" 2>&1 \
   && "$LILAC" build "$ROOT/tests/a8/bad_golden_model.lila" -o "$TMP/golden/micro_bad.libyte" >"$TMP/golden/micro_bad.build.log" 2>&1; then
    ( cd "$TMP/golden" && timeout 30 "$RUNNER" "$TMP/golden/micro.libyte" --frames 10 --record "$TMP/golden/micro.lir" >"$TMP/golden/micro.run.log" 2>&1 ); grc=$?
    ( cd "$TMP/golden" && timeout 30 "$RUNNER" "$TMP/golden/micro_bad.libyte" --frames 10 --record "$TMP/golden/micro_bad.lir" >"$TMP/golden/micro_bad.run.log" 2>&1 ); brc=$?
    read -r gh bh < <("$PY" - "$TMP/golden/micro.lir" "$TMP/golden/micro_bad.lir" <<'PY'
import struct, sys
out = []
for p in sys.argv[1:]:
    b = open(p, "rb").read()
    assert len(b) >= 24
    out.append("%016x" % struct.unpack("<Q", b[16:24])[0])
print(" ".join(out))
PY
)
    want="$(awk '$1 == "micro" && $2 == "0" { print $3; exit }' "$ROOT/runtime/state_golden.txt")"
    if [ "$grc" -eq 0 ] && [ "$brc" -eq 0 ] && [ -n "$want" ] && [ "$gh" = "$want" ]; then
        ok "golden: hand micro.lila matches runtime/state_golden.txt frame 0 ($gh)"
    else
        bad "golden: hand micro mismatch rc=$grc/$brc hash='$gh' want='$want'"
    fi
    if [ "$gh" = "cb74b139259a31d6" ] && [ "$bh" = "9bb2f5639167d3e3" ] && [ "$bh" != "$want" ]; then
        ok "golden: model cart score+2 drifts golden ($bh != $want at frame 0) and is caught by hash compare"
    else
        bad "golden: model drift probe unexpected hand='$gh' bad='$bh' want='$want'"
    fi
else
    bad "golden: micro or bad_golden_model build failed"
fi
if bash "$ROOT/scripts/freeze_goldens.sh" --check >"$TMP/golden/freeze.log" 2>&1; then
    ok "golden: freeze_goldens.sh --check passes after probes (zero drift)"
else
    bad "golden: freeze_goldens.sh --check failed: $(tail -2 "$TMP/golden/freeze.log" | tr '\n' '|')"
fi
GOLD_AFTER="$(sha256sum "$ROOT/runtime/state_golden.txt" "$ROOT/runtime/snapshot_golden.txt" "$ROOT/goldens_v23.14.sha256" | sort)"
if [ "$GOLD_BEFORE" = "$GOLD_AFTER" ]; then
    ok "golden: state/snapshot goldens and manifest unchanged by A8 probes"
else
    bad "golden: golden files changed during A8 probes"
fi

echo "RESULT: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ] || exit 1
echo "PASS: A8 AI-directed codegen verifier gate"
exit 0
