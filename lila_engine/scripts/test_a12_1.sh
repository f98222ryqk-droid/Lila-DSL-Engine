#!/usr/bin/env bash
# scripts/test_a12_1.sh — Slice A12.1 gate: construct inventory + new JavaScript
# parse stage coverage for the untouched Turbo Rush page script.
#
# Normal mode exits 0 only when:
#   - the source HTML pin is unchanged,
#   - the committed construct inventory matches the regenerated Acorn table,
#   - `lilac js-parse` accepts the whole extracted script with skipped=0,
#   - every top-level function/statement count and every Acorn node-type count
#     equals the reference inventory (no skipped or dropped node),
#   - unsupported constructs are loud named rejections.
#
# --sabotage sets LILA_A12_SABOTAGE=1 so the parser drops the last top-level
# statement, proves the marker landed, and exits non-zero naming the failed
# coverage check.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
SABOTAGE=0
[ "${1:-}" = "--sabotage" ] && SABOTAGE=1
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cd "$ROOT" || exit 2

if [ ! -x "$LILAC" ]; then
  echo "error: no lilac at '$LILAC' (build: cd compiler && cargo build --release)" >&2
  exit 2
fi

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); echo "PASS: $*"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

# ---- [1] source pin and committed inventory --------------------------------
SRC_SHA="$(sha256sum demo/turbo_rush/turbo_rush_source.html | awk '{print $1}')"
if [ "$SRC_SHA" = "b331a246c15f4bc316c4de04b0b63d3eb7fca8d5605aa6e6761b804be659b396" ]; then
  pass "source HTML pin $SRC_SHA"
else
  fail "source HTML pin changed: $SRC_SHA"
fi

node --expose-internals scripts/js_construct_inventory.mjs \
  --extract "$TMP/script.js" --json "$TMP/inventory.json" \
  --check docs/TURBO_RUSH_JS_CONSTRUCTS.md > "$TMP/inv.log" 2>&1
if [ $? -eq 0 ]; then
  pass "construct inventory matches docs/TURBO_RUSH_JS_CONSTRUCTS.md"
else
  fail "construct inventory drifted from committed reference"
  sed 's/^/    /' "$TMP/inv.log"
fi

# ---- [2] parse report ------------------------------------------------------
if [ "$SABOTAGE" -eq 1 ]; then
  LILA_A12_SABOTAGE=1 "$LILAC" js-parse "$TMP/script.js" > "$TMP/parse.out" 2> "$TMP/parse.err"
else
  "$LILAC" js-parse "$TMP/script.js" > "$TMP/parse.out" 2> "$TMP/parse.err"
fi
PARSE_RC=$?
[ -s "$TMP/parse.err" ] && sed 's/^/    stderr: /' "$TMP/parse.err"

node - "$TMP/parse.out" "$TMP/inventory.json" "$PARSE_RC" > "$TMP/cmp.log" 2>&1 <<'NODE'
const fs = require('node:fs');
const [outPath, invPath, rcRaw] = process.argv.slice(2);
const rc = Number(rcRaw);
const out = fs.readFileSync(outPath, 'utf8').split('\n');
const inv = JSON.parse(fs.readFileSync(invPath, 'utf8'));
const field = (name) => {
  const line = out.find((l) => l.startsWith(name + ': '));
  return line ? line.slice(name.length + 2).trim() : null;
};
const rustKinds = {};
for (const l of out) {
  const m = /^kind (\S+) (\d+)$/.exec(l);
  if (m) rustKinds[m[1]] = Number(m[2]);
}
let pass = 0, fail = 0;
const passf = (m) => { pass++; console.log('PASS: ' + m); };
const failf = (m) => { fail++; console.log('FAIL: ' + m); };
if (rc === 0) passf('lilac js-parse exit code 0'); else failf(`lilac js-parse exit code ${rc}`);
if ((field('js-parse') || '').includes(': OK')) passf('parse status OK'); else failf('parse status OK missing');
const topItems = Number(field('top-items'));
const topFns = Number(field('top-functions'));
const topStmts = Number(field('top-statements'));
const skipped = Number(field('skipped'));
const regexN = Number(field('regex-literals'));
if (topItems === inv.topLevel.items) passf(`top-level items ${topItems}/${inv.topLevel.items}`);
else failf(`top-level items ${topItems} != ${inv.topLevel.items}`);
if (topFns === inv.topLevel.functions) passf(`top-level functions ${topFns}/${inv.topLevel.functions}`);
else failf(`top-level functions ${topFns} != ${inv.topLevel.functions}`);
if (topStmts === inv.topLevel.statements) passf(`top-level statements ${topStmts}/${inv.topLevel.statements}`);
else failf(`top-level statements ${topStmts} != ${inv.topLevel.statements}`);
if (skipped === 0) passf('skipped node count 0'); else failf(`skipped node count ${skipped} != 0`);
if (regexN === inv.constructs.regexLiterals) passf(`regex literal count ${regexN}/${inv.constructs.regexLiterals}`);
else failf(`regex literal count ${regexN} != ${inv.constructs.regexLiterals}`);
// Every Acorn node type must have the exact same count in the Rust parse tree,
// and the Rust tree must not contain a node type Acorn did not count.
const keys = [...new Set([...Object.keys(inv.nodeTypes), ...Object.keys(rustKinds)])].sort();
let bad = 0;
for (const k of keys) {
  const a = inv.nodeTypes[k] || 0;
  const r = rustKinds[k] || 0;
  if (a !== r) { bad++; failf(`node type ${k} ${r} != ${a}`); }
}
if (bad === 0) passf(`all ${keys.length} Acorn node types match (${Object.values(rustKinds).reduce((a, b) => a + b, 0)} nodes)`);
// Key statement/expression totals as explicit named checks.
for (const k of ['FunctionDeclaration', 'FunctionExpression', 'ArrowFunctionExpression', 'ExpressionStatement', 'CallExpression', 'BinaryExpression', 'MemberExpression', 'AssignmentExpression']) {
  const a = inv.nodeTypes[k] || 0;
  const r = rustKinds[k] || 0;
  if (a === r) passf(`${k} ${r}/${a}`); else failf(`${k} ${r} != ${a}`);
}
console.log(`checks: PASS=${pass} FAIL=${fail}`);
process.exit(fail === 0 ? 0 : 1);
NODE
CMP_RC=$?
cat "$TMP/cmp.log"

if [ "$SABOTAGE" -eq 1 ]; then
  if grep -q '^A12_SABOTAGE_LANDED: dropped last top-level statement' "$TMP/parse.out" \
     && [ "$CMP_RC" -ne 0 ] \
     && grep -q '^FAIL: top-level statements 195 != 196' "$TMP/cmp.log"; then
    echo "SABOTAGE OK: gate went red (rc=$CMP_RC) and named: top-level statements 195 != 196"
    exit 1
  fi
  echo "FAIL: sabotage leg did not prove the red path (cmp rc=$CMP_RC)"
  exit 2
fi

CP="$(grep -c '^PASS: ' "$TMP/cmp.log" || true)"
CF="$(grep -c '^FAIL: ' "$TMP/cmp.log" || true)"
PASS=$((PASS + CP))
FAIL=$((FAIL + CF))

# ---- [3] loud named rejection for an unsupported construct -----------------
printf 'class Probe {}\n' > "$TMP/class.js"
OUT="$("$LILAC" js-parse "$TMP/class.js" 2>&1)"
if [ $? -ne 0 ] && echo "$OUT" | grep -q 'E_JS_CLASS'; then
  pass "unsupported construct rejected loudly with E_JS_CLASS"
else
  fail "unsupported construct did not return named E_JS_CLASS rejection"
fi

printf 'const x = a?.b;\n' > "$TMP/opt.js"
OUT="$("$LILAC" js-parse "$TMP/opt.js" 2>&1)"
if [ $? -ne 0 ] && echo "$OUT" | grep -q 'E_JS_OPTIONAL_CHAIN'; then
  pass "optional chaining rejected loudly with E_JS_OPTIONAL_CHAIN"
else
  fail "optional chaining did not return named E_JS_OPTIONAL_CHAIN rejection"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "A12.1 GATE: PASS=$PASS FAIL=0"
  exit 0
fi
echo "A12.1 GATE: PASS=$PASS FAIL=$FAIL"
exit 1
