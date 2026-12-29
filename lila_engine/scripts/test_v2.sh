#!/usr/bin/env bash
# scripts/test_v2.sh — Slice V2 gate: repaired gates + unified parallel runner.
#
# Proves, in one run:
#   1. test_casters pin: the VM runner's frame-30 ABI state hash equals the
#      PINNED_STATE in scripts/check_casters.py (ABI v3 pin, not the stale one).
#   2. v62_negtest.sh runs green in this checkout (FIRE 3 / GATES+GREEN 15).
#   3. test_lsp.sh is timeout- and race-hardened (syntax + flock + timeout +
#      select-based reads + signal-restoring trap).
#   4. preflight_wgsl_tools.sh passes when the package is present and fails
#      loudly (non-zero, named message) when it cannot be installed.
#   5. run_gates.sh: parallel execution, per-gate timings, machine-readable
#      JSON summary, failure and timeout statuses, non-zero exit on failure.
#
# Usage: scripts/test_v2.sh
#        scripts/test_v2.sh --sabotage   (deliberate fault, must exit non-zero)
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
RUNNER="${RUNNER:-$ROOT/runtime/runner}"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/lila_v2_gate.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
PASS=0; FAIL=0
ok()  { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

[ -x "$LILAC" ] || { echo "test_v2: missing lilac at $LILAC" >&2; exit 2; }
[ -x "$RUNNER" ] || { echo "test_v2: missing runner at $RUNNER" >&2; exit 2; }
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1

pin_check() {
    local out="$TMP/pin"
    rm -rf "$out"; mkdir -p "$out"
    "$LILAC" build "$ROOT/demo/phys3d_casters.lila" -o "$out/casters.libyte" > "$out/build.log" 2>&1 || return 2
    ( cd "$out" && "$RUNNER" casters.libyte --noauto --no-audio --frames 30 --state-hash-abi ) > "$out/run.log" 2>&1 || return 2
    local got want
    got="$(grep -oE 'state hash \(abi\): 0x[0-9A-Fa-f]+' "$out/run.log" | head -1 | sed 's/.*0x//' | tr 'a-f' 'A-F')"
    # Read the pin straight from the source text (no stale __pycache__).
    want="$(python3 - "$ROOT/scripts/check_casters.py" <<'PY'
import re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m = re.search(r'^PINNED_STATE\s*=\s*(0x[0-9A-Fa-f]+)', src, re.M)
print("%016X" % int(m.group(1), 16) if m else "")
PY
)"
    echo "  caster state hash got=0x${got:-none} pinned=0x${want:-none}"
    [ -n "$got" ] && [ "$got" = "$want" ]
}

if [ "$SABOTAGE" -eq 1 ]; then
    # Deliberate 1-line fault: restore the stale pre-ABI-v3 caster pin.
    cp "$ROOT/scripts/check_casters.py" "$TMP/check_casters.py.orig"
    sed -i 's/^PINNED_STATE = 0x4030EAC043C6F570$/PINNED_STATE = 0x75F53783A37913A3/' "$ROOT/scripts/check_casters.py"
    if grep -q '^PINNED_STATE = 0x75F53783A37913A3$' "$ROOT/scripts/check_casters.py"; then
        echo "SABOTAGE caster_pin landed (PINNED_STATE reverted to stale 0x75F53783A37913A3)"
    else
        cp "$TMP/check_casters.py.orig" "$ROOT/scripts/check_casters.py"
        echo "SABOTAGE caster_pin did NOT land"
        exit 2
    fi
    if pin_check > "$TMP/sab.log" 2>&1; then
        cp "$TMP/check_casters.py.orig" "$ROOT/scripts/check_casters.py"
        echo "SABOTAGE caster_pin survived (pin check stayed green)"
        exit 1
    fi
    cat "$TMP/sab.log"
    cp "$TMP/check_casters.py.orig" "$ROOT/scripts/check_casters.py"
    echo "SABOTAGE caster_pin landed and the gate went RED"
    exit 1
fi

echo "== 1. caster ABI v3 pin =="
if pin_check; then ok "check_casters PINNED_STATE == live runner state hash"; else bad "caster state pin mismatch"; fi

echo "== 2. v62_negtest.sh =="
if timeout 150 bash "$ROOT/scripts/v62_negtest.sh" > "$TMP/v62.log" 2>&1; then
    if grep -q "v62_negtest: FIRE 3 / GATES+GREEN 15 — ALL GREEN" "$TMP/v62.log"; then
        ok "v62_negtest.sh ALL GREEN (FIRE 3 / GATES+GREEN 15)"
    else
        bad "v62_negtest.sh exited 0 without the expected green summary"; tail -3 "$TMP/v62.log"
    fi
else
    bad "v62_negtest.sh failed"; tail -5 "$TMP/v62.log"
fi

echo "== 3. test_lsp.sh timeout/race hardening =="
if bash -n "$ROOT/scripts/test_lsp.sh"; then ok "test_lsp.sh parses"; else bad "test_lsp.sh syntax error"; fi
for pat in 'flock' 'timeout 420 cargo build' 'timeout 90 python3' 'select.select' "trap 'cleanup; exit 130' INT TERM HUP"; do
    if grep -qF -- "$pat" "$ROOT/scripts/test_lsp.sh"; then ok "test_lsp.sh has: $pat"; else bad "test_lsp.sh missing: $pat"; fi
done

echo "== 4. wgsl_tools preflight =="
if timeout 240 bash "$ROOT/scripts/preflight_wgsl_tools.sh" > "$TMP/wgsl_ok.log" 2>&1; then
    ok "preflight_wgsl_tools.sh green ($(tail -1 "$TMP/wgsl_ok.log"))"
else
    bad "preflight_wgsl_tools.sh failed"; tail -3 "$TMP/wgsl_ok.log"
fi
rm -rf "$TMP/wgsl_bad"; mkdir -p "$TMP/wgsl_bad/node_modules/webgpu"
# An empty package directory is present but cannot be loaded by node; the
# preflight must not run npm and must fail loudly with its named message.
if LILA_WGSL_TOOLS_DIR="$TMP/wgsl_bad" \
    timeout 30 bash "$ROOT/scripts/preflight_wgsl_tools.sh" > "$TMP/wgsl_bad.log" 2>&1; then
    bad "preflight_wgsl_tools.sh stayed green with no loadable package (loud-failure leg)"
else
    if grep -q '^wgsl_tools preflight:' "$TMP/wgsl_bad.log"; then
        ok "preflight_wgsl_tools.sh fails loudly when the package cannot load"
    else
        bad "preflight_wgsl_tools.sh failed without a named message"
    fi
fi

echo "== 5. run_gates.sh parallel runner =="
GD="$TMP/gates"; GO="$TMP/out"
mkdir -p "$GD"
cat > "$GD/pass_a.sh" <<'EOF'
#!/usr/bin/env bash
sleep 0.6
echo "pass_a ok"
EOF
cat > "$GD/pass_b.sh" <<'EOF'
#!/usr/bin/env bash
sleep 0.6
echo "pass_b ok"
EOF
cat > "$GD/fail_x.sh" <<'EOF'
#!/usr/bin/env bash
echo "fail_x deliberately failing"
exit 1
EOF
cat > "$GD/slow_x.sh" <<'EOF'
#!/usr/bin/env bash
sleep 5
exit 0
EOF
chmod +x "$GD"/*.sh
t0="$(date +%s%3N)"
bash "$ROOT/scripts/run_gates.sh" --dir "$GD" --jobs 2 --timeout 10 --out "$GO/par" \
    --filter '^pass_' > "$TMP/par.log" 2>&1
rc=$?
t1="$(date +%s%3N)"
wall=$((t1 - t0))
if [ "$rc" -eq 0 ]; then ok "runner exits 0 when every gate passes"; else bad "runner exit $rc on passing gates"; cat "$TMP/par.log"; fi
if [ "$wall" -lt 1150 ]; then ok "two 0.6s gates ran in parallel (wall ${wall}ms < 1150ms)"; else bad "runner did not run in parallel (wall ${wall}ms)"; fi
python3 - "$GO/par/summary.json" <<'PY' && ok "runner JSON: 2 passed, timings > 0" || bad "runner JSON (pass run) wrong"
import json, sys
d = json.load(open(sys.argv[1]))
assert d["total"] == 2 and d["passed"] == 2 and d["failed"] == 0 and d["timeout"] == 0, d
assert all(g["status"] == "PASS" and g["duration_ms"] >= 400 for g in d["gates"]), d["gates"]
PY

bash "$ROOT/scripts/run_gates.sh" --dir "$GD" --jobs 2 --timeout 1 --out "$GO/mix" \
    > "$TMP/mix.log" 2>&1
rc=$?
if [ "$rc" -ne 0 ]; then ok "runner exits non-zero when a gate fails (rc=$rc)"; else bad "runner exited 0 with failing gates"; fi
python3 - "$GO/mix/summary.json" <<'PY' && ok "runner JSON: FAIL + TIMEOUT recorded with rc and log paths" || bad "runner JSON (mixed run) wrong"
import json, os, sys
d = json.load(open(sys.argv[1]))
by = {g["name"]: g for g in d["gates"]}
assert d["total"] == 4 and d["passed"] == 2 and d["failed"] == 1 and d["timeout"] == 1, d
assert by["fail_x.sh"]["status"] == "FAIL" and by["fail_x.sh"]["rc"] == 1
assert by["slow_x.sh"]["status"] == "TIMEOUT"
assert all(os.path.isfile(g["log"]) for g in d["gates"])
assert all(g["duration_ms"] >= 0 for g in d["gates"])
PY

echo
echo "V2_GATE PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
