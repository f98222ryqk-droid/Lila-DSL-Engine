#!/usr/bin/env bash
# scripts/test_export.sh — Slice 16 gate: one-command export bundles.
#
#   scripts/test_export.sh                 # full gate + 3 sabotage legs
#   scripts/test_export.sh --checks-only   # export checks without sabotage
#
# Needs the release compiler: cd compiler && cargo build --release
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 2
LILAC="${LILAC:-$ROOT/compiler/target/release/lilac}"
CART="demo/micro.lila"
PIN="0x4FA28A2197DC3F38"
FRAMES=60
OUT="${LILA_EXPORT_OUT:-${TMPDIR:-/tmp}/lila_export_gate}"
MODE="${1:-}"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $*"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $*"; }

[ -x "$LILAC" ] || { echo "  FAIL no lilac at $LILAC (cd compiler && cargo build --release)"; exit 2; }
[ -f "$CART" ] || { echo "  FAIL no cart at $CART"; exit 2; }

# Restore a template if a check dies half-way.
TPL_WEB_README="$ROOT/templates/export/web/README.txt"
TPL_LINUX_README="$ROOT/templates/export/linux/README.txt"
cleanup_template() {
  [ -f "${TPL_BAK:-}" ] && cp "$TPL_BAK" "$TPL_WEB_README" 2>/dev/null || true
  [ -f "${TPL_BAK2:-}" ] && cp "$TPL_BAK2" "$TPL_LINUX_README" 2>/dev/null || true
  rm -f "${TPL_BAK:-}" "${TPL_BAK2:-}" 2>/dev/null || true
}
trap cleanup_template EXIT

dir_sig() {
  ( cd "$1" && find . -type f -printf '%P\n' | LC_ALL=C sort | while IFS= read -r f; do
      printf '%s %s\n' "$(sha256sum "$f" | cut -d' ' -f1)" "$f"
    done )
}

check_manifest() {
  local mf="$1" want_target="$2"
  python3 - "$mf" "$ROOT/$CART" "$want_target" <<'PY'
import hashlib, json, sys
mf, cart, want = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(mf))
want_keys = ["target", "cart_name", "cart_sha256", "engine_version", "git_commit", "build_id", "source_date_epoch"]
if list(d.keys()) != want_keys:
    print("manifest key order is %r, want %r" % (list(d.keys()), want_keys)); sys.exit(1)
sha = hashlib.sha256(open(cart, "rb").read()).hexdigest()
if d["target"] != want: print("target", d["target"], "want", want); sys.exit(1)
if d["cart_name"] != "micro": print("cart_name", d["cart_name"]); sys.exit(1)
if d["cart_sha256"] != sha: print("cart_sha256", d["cart_sha256"], "want", sha); sys.exit(1)
for k in ("engine_version", "git_commit", "build_id"):
    if not isinstance(d[k], str) or not d[k]: print("empty", k); sys.exit(1)
if d["source_date_epoch"] != 0: print("source_date_epoch", d["source_date_epoch"]); sys.exit(1)
s = open(mf).read()
if "\n  \"cart_sha256\"" not in s: print("cart_sha256 line missing"); sys.exit(1)
if "/tmp/" in s or "/workspace/" in s: print("absolute path in manifest"); sys.exit(1)
PY
}

run_checks() {
  rm -rf "$OUT"; mkdir -p "$OUT"

  echo "== [1] export bundles =="
  "$LILAC" export "$CART" --target web -o "$OUT/web1" --title "Micro Test" > "$OUT/web1.log" 2>&1
  local rc=$?
  if [ $rc -eq 0 ]; then ok "export web rc=0"; else bad "export web rc=$rc: $(head -2 "$OUT/web1.log")"; fi
  "$LILAC" export "$CART" --target linux -o "$OUT/linux1" --title "Micro Test" > "$OUT/linux1.log" 2>&1
  rc=$?
  if [ $rc -eq 0 ]; then ok "export linux rc=0"; else bad "export linux rc=$rc: $(head -2 "$OUT/linux1.log")"; fi

  local f
  for f in index.html game.wasm loader.js manifest.json README.txt; do
    if [ -s "$OUT/web1/$f" ]; then ok "web file $f exists and is non-empty"; else bad "web file $f missing or empty"; fi
  done
  for f in run.sh lila-runner game.libyte manifest.json README.txt; do
    if [ -s "$OUT/linux1/$f" ]; then ok "linux file $f exists and is non-empty"; else bad "linux file $f missing or empty"; fi
  done

  echo "== [2] templates fully substituted =="
  for f in "$OUT/web1/index.html" "$OUT/web1/loader.js" "$OUT/web1/manifest.json" "$OUT/web1/README.txt" \
           "$OUT/linux1/run.sh" "$OUT/linux1/manifest.json" "$OUT/linux1/README.txt"; do
    if [ ! -f "$f" ]; then bad "missing output for placeholder scan: $f"; continue; fi
    if grep -q '{{' "$f"; then
      bad "unsubstituted placeholder in ${f#$OUT/}: $(grep -o '{{[^}]*}}' "$f" | head -1)"
    else
      ok "no {{ in ${f#$OUT/}"
    fi
  done

  echo "== [3] manifest =="
  if check_manifest "$OUT/web1/manifest.json" web > "$OUT/mf_web.log" 2>&1; then ok "web manifest keys/order/sha256/epoch"; else bad "web manifest: $(cat "$OUT/mf_web.log" | head -2)"; fi
  if check_manifest "$OUT/linux1/manifest.json" linux > "$OUT/mf_linux.log" 2>&1; then ok "linux manifest keys/order/sha256/epoch"; else bad "linux manifest: $(cat "$OUT/mf_linux.log" | head -2)"; fi

  echo "== [4] reproducible bundles and zips =="
  "$LILAC" export "$CART" --target web -o "$OUT/web2" --title "Micro Test" > "$OUT/web2.log" 2>&1 || bad "second web export failed"
  "$LILAC" export "$CART" --target linux -o "$OUT/linux2" --title "Micro Test" > "$OUT/linux2.log" 2>&1 || bad "second linux export failed"
  if diff -u <(dir_sig "$OUT/web1") <(dir_sig "$OUT/web2") > "$OUT/web_diff.log"; then ok "two clean web exports byte-identical"; else bad "two clean web exports differ"; head -4 "$OUT/web_diff.log" | sed 's/^/       /'; fi
  if diff -u <(dir_sig "$OUT/linux1") <(dir_sig "$OUT/linux2") > "$OUT/linux_diff.log"; then ok "two clean linux exports byte-identical"; else bad "two clean linux exports differ"; head -4 "$OUT/linux_diff.log" | sed 's/^/       /'; fi

  "$LILAC" export "$CART" --target web -o "$OUT/webzip1" --title "Micro Test" --zip > "$OUT/webzip1.log" 2>&1 || bad "first --zip export failed"
  sleep 2.2
  "$LILAC" export "$CART" --target web -o "$OUT/webzip2" --title "Micro Test" --zip > "$OUT/webzip2.log" 2>&1 || bad "second --zip export failed"
  if [ -s "$OUT/webzip1.zip" ] && [ -s "$OUT/webzip2.zip" ] && cmp -s "$OUT/webzip1.zip" "$OUT/webzip2.zip"; then
    ok "two --zip exports byte-identical (sha256 $(sha256sum "$OUT/webzip1.zip" | cut -c1-16))"
  else
    bad "two --zip exports differ"
  fi

  SOURCE_DATE_EPOCH=1700000000 "$LILAC" export "$CART" --target web -o "$OUT/web_epoch" --title "Micro Test" --zip > "$OUT/web_epoch.log" 2>&1 || bad "SOURCE_DATE_EPOCH export failed"
  if [ -f "$OUT/web_epoch/manifest.json" ] && grep -q '"source_date_epoch": 1700000000' "$OUT/web_epoch/manifest.json"; then
    ok "manifest records SOURCE_DATE_EPOCH=1700000000"
  else
    bad "manifest does not record SOURCE_DATE_EPOCH=1700000000"
  fi
  if python3 - "$OUT/web_epoch.zip" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
assert all(i.date_time == (2023, 11, 14, 22, 13, 20) for i in z.infolist()), [i.date_time for i in z.infolist()][:2]
PY
  then ok "zip mtimes fixed from SOURCE_DATE_EPOCH"; else bad "zip mtimes not fixed from SOURCE_DATE_EPOCH"; fi

  echo "== [5] web: bundle Wasm + cart in Node =="
  if python3 - "$OUT/web1/loader.js" "$OUT/web_cart.libyte" <<'PY'
import base64, re, sys
s = open(sys.argv[1]).read()
m = re.search(r'const CART_B64 = "([^"]+)"', s)
assert m, "CART_B64 missing in loader.js"
open(sys.argv[2], "wb").write(base64.b64decode(m.group(1)))
PY
  then
    local wasm_size wasm_sha came_sha
    wasm_size=$(stat -c%s "$OUT/web1/game.wasm")
    wasm_sha=$(sha256sum "$OUT/web1/game.wasm" | cut -d' ' -f1)
    if [ "$wasm_size" = "1081598" ] && [ "$wasm_sha" = "32a23fd8f19301f43baf953bdb5c6f7e8578787360953fd2dea2c15132087dda" ]; then
      ok "web game.wasm is the pinned default engine Wasm (1,081,598 B, dead-feature pin honoured)"
    else
      bad "web game.wasm is not the pinned default Wasm: $wasm_size B $wasm_sha"
    fi
    local wout wrc whash
    wout=$(LILA_WASM="$OUT/web1/game.wasm" node scripts/wasm_diff.mjs "$OUT/web_cart.libyte" "$FRAMES" "$FRAMES" 2>&1); wrc=$?
    whash=$(printf '%s\n' "$wout" | grep -oE "^END web_cart frames=$FRAMES hash=0x[0-9A-F]+" | grep -oE '0x[0-9A-F]+' | head -1)
    if [ $wrc -eq 0 ] && [ "$whash" = "$PIN" ]; then
      ok "web bundle game.wasm + embedded cart: $FRAMES ticks hash $whash equals pin"
    else
      bad "web bundle Wasm run failed: rc=$wrc hash=${whash:-none} want $PIN"
      printf '%s\n' "$wout" | tail -3 | sed 's/^/       /'
    fi
  else
    bad "could not extract embedded cart from web loader.js"
  fi

  echo "== [6] linux: exported run.sh =="
  mkdir -p "$OUT/run"
  local lout lrc lhash nout nrc nhash
  lout=$(cd "$OUT/run" && "$OUT/linux1/run.sh" --noauto --no-audio --frames "$FRAMES" --state-hash-abi 2>&1); lrc=$?
  lhash=$(printf '%s\n' "$lout" | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | head -1)
  if [ $lrc -eq 0 ] && [ "$lhash" = "$PIN" ]; then
    ok "linux exported run.sh: rc=0, $FRAMES ticks hash $lhash equals pin"
  else
    bad "linux run.sh failed: rc=$lrc hash=${lhash:-none} want $PIN"
    printf '%s\n' "$lout" | tail -3 | sed 's/^/       /'
  fi
  nout=$(cd "$OUT/run" && "$ROOT/runtime/runner" "$OUT/web_cart.libyte" --noauto --no-audio --frames "$FRAMES" --state-hash-abi 2>&1); nrc=$?
  nhash=$(printf '%s\n' "$nout" | grep -oE 'state hash \(abi\): 0x[0-9A-F]+' | grep -oE '0x[0-9A-F]+' | head -1)
  if [ $nrc -eq 0 ] && [ "$nhash" = "$PIN" ] && [ "$nhash" = "${whash:-}" ]; then
    ok "native runner on same cart: $nhash equals web and pin"
  else
    bad "native runner differs: rc=$nrc hash=${nhash:-none} web=${whash:-none} pin=$PIN"
  fi

  echo "== [7] named errors =="
  local eout erc
  eout=$("$LILAC" export "$CART" --target windows -o "$OUT/badtarget" 2>&1); erc=$?
  if [ $erc -ne 0 ] && printf '%s' "$eout" | grep -q 'E_EXPORT_UNSUPPORTED_TARGET' && printf '%s' "$eout" | grep -q 'windows'; then
    ok "unknown target -> E_EXPORT_UNSUPPORTED_TARGET (windows)"
  else
    bad "unknown target wrong: rc=$erc out=$eout"
  fi
  eout=$("$LILAC" export "$OUT/no_such_cart.lila" --target web -o "$OUT/nocart" 2>&1); erc=$?
  if [ $erc -ne 0 ] && printf '%s' "$eout" | grep -q 'E_EXPORT_NO_CART' && printf '%s' "$eout" | grep -q 'no_such_cart.lila'; then
    ok "missing cart -> E_EXPORT_NO_CART (file named)"
  else
    bad "missing cart wrong: rc=$erc out=$eout"
  fi

  TPL_BAK="$(mktemp "${TMPDIR:-/tmp}/lila_export_tpl.XXXXXX")"
  cp "$TPL_WEB_README" "$TPL_BAK"
  printf '\n{{BOGUS_EXPORT}}\n' >> "$TPL_WEB_README"
  eout=$("$LILAC" export "$CART" --target web -o "$OUT/badplaceholder" 2>&1); erc=$?
  cp "$TPL_BAK" "$TPL_WEB_README"; rm -f "$TPL_BAK"; TPL_BAK=""
  if [ $erc -ne 0 ] && printf '%s' "$eout" | grep -q 'E_EXPORT_TEMPLATE' && printf '%s' "$eout" | grep -q 'README.txt' && printf '%s' "$eout" | grep -q 'BOGUS_EXPORT'; then
    ok "unknown template placeholder -> E_EXPORT_TEMPLATE (file + placeholder named)"
  else
    bad "bad placeholder wrong: rc=$erc out=$eout"
  fi

  TPL_BAK2="$(mktemp "${TMPDIR:-/tmp}/lila_export_tpl2.XXXXXX")"
  cp "$TPL_LINUX_README" "$TPL_BAK2"; mv "$TPL_LINUX_README" "$TPL_LINUX_README.moved"
  eout=$("$LILAC" export "$CART" --target linux -o "$OUT/notpl" 2>&1); erc=$?
  mv "$TPL_LINUX_README.moved" "$TPL_LINUX_README"; cp "$TPL_BAK2" "$TPL_LINUX_README"; rm -f "$TPL_BAK2"; TPL_BAK2=""
  if [ $erc -ne 0 ] && printf '%s' "$eout" | grep -q 'E_EXPORT_TEMPLATE' && printf '%s' "$eout" | grep -q 'templates/export/linux/README.txt'; then
    ok "missing template file -> E_EXPORT_TEMPLATE (file named)"
  else
    bad "missing template wrong: rc=$erc out=$eout"
  fi

  echo "== [8] bundle sizes =="
  local web_bytes linux_bytes
  web_bytes=$(du -sb "$OUT/web1" | cut -f1)
  linux_bytes=$(du -sb "$OUT/linux1" | cut -f1)
  echo "SIZE web $web_bytes B (game.wasm $(stat -c%s "$OUT/web1/game.wasm") B)"
  echo "SIZE linux $linux_bytes B (lila-runner $(stat -c%s "$OUT/linux1/lila-runner") B, game.libyte $(stat -c%s "$OUT/linux1/game.libyte") B)"
  echo "SIZE zip $(( $(stat -c%s "$OUT/webzip1.zip") )) B (web --zip)"

  echo
  if [ "$FAIL" -eq 0 ]; then
    echo "EXPORT GATE CHECKS: PASS=$PASS FAIL=$FAIL"
    return 0
  else
    echo "EXPORT GATE CHECKS: PASS=$PASS FAIL=$FAIL"
    return 1
  fi
}

if [ "$MODE" = "--checks-only" ]; then
  run_checks
  exit $?
fi

echo "== Slice 16 export gate =="
run_checks
if [ $? -ne 0 ]; then
  echo "FAIL: normal export checks are red; sabotage legs not run"
  exit 1
fi

# ---- sabotage legs ---------------------------------------------------------
BACK="$(mktemp -d "${TMPDIR:-/tmp}/lila_export_backup.XXXXXX")"
cp compiler/src/export.rs "$BACK/export.rs"
cp "$LILAC" "$BACK/lilac"
cp -r templates "$BACK/templates"
restore_backup() {
  cp "$BACK/export.rs" compiler/src/export.rs
  cp "$BACK/lilac" "$LILAC"
  cp -r "$BACK/templates/." templates/
  rm -rf "$BACK"
  cleanup_template
}
trap restore_backup EXIT

leg_fail=0
run_leg() { # name, marker, expected-gate-failure regex, python patch file
  local name="$1" marker="$2" expect="$3" patch="$4"
  cp "$BACK/export.rs" compiler/src/export.rs
  cp "$BACK/lilac" "$LILAC"
  python3 "$patch" compiler/src/export.rs || { bad "sabotage $name: patch failed"; leg_fail=1; return; }
  if ! grep -q "$marker" compiler/src/export.rs; then
    bad "sabotage $name: marker $marker did not land"; leg_fail=1; return
  fi
  ok "sabotage $name: marker $marker landed"
  if ! ( cd compiler && cargo build --release ) > "$BACK/build_$name.log" 2>&1; then
    bad "sabotage $name: sabotaged compiler did not build"; tail -4 "$BACK/build_$name.log" | sed 's/^/       /'; leg_fail=1; return
  fi
  ok "sabotage $name: sabotaged compiler builds"
  local sout rc
  sout="${TMPDIR:-/tmp}/lila_export_sab_$name.log"
  LILA_EXPORT_OUT="${TMPDIR:-/tmp}/lila_export_check_$name" bash "$0" --checks-only > "$sout" 2>&1; rc=$?
  if [ $rc -ne 0 ] && grep -qE "$expect" "$sout"; then
    ok "sabotage $name: gate went red — $(grep -E "$expect" "$sout" | head -1 | sed 's/^ *//')"
  else
    bad "sabotage $name: gate did NOT fail as required (rc=$rc); $(grep -E 'FAIL' "$sout" | head -2 | tr '\n' ' ')"
    leg_fail=1
  fi
  cp "$BACK/export.rs" compiler/src/export.rs
  cp "$BACK/lilac" "$LILAC"
  if grep -q "$marker" compiler/src/export.rs; then bad "sabotage $name: source restore failed"; leg_fail=1; fi
}

cat > "$BACK/patch_title.py" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
a = '                Some(v) => out.push_str(v),'
b = '                Some(v) => { if name != "TITLE" { out.push_str(v); } else { out.push_str("{{"); out.push_str(name); out.push_str("}}"); } } // SABOTAGE_EXPORT_TITLE_SKIP'
assert a in s, "substitution line missing"
s = s.replace(a, b, 1)
c = '''    if let Some(bad) = find_placeholder(&out) {
        return Err(template_error(
            &display,
            &format!("unsubstituted placeholder '{}' left in output", bad),
        ));
    }'''
d = '    // SABOTAGE_EXPORT_TITLE_ALLOW_LEFTOVER'
assert c in s, "leftover guard missing"
s = s.replace(c, d, 1)
open(p, "w").write(s)
PY
cat > "$BACK/patch_zip.py" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
a = '    let (dos_time, dos_date) = zip_dos_time(epoch);'
b = '''    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let (dos_time, dos_date) = zip_dos_time(now); // SABOTAGE_EXPORT_ZIP_WALLCLOCK'''
assert a in s, "zip time line missing"
s = s.replace(a, b, 1)
open(p, "w").write(s)
PY
cat > "$BACK/patch_sha.py" <<'PY'
import sys
p = sys.argv[1]; s = open(p).read()
a = '    map.insert("CART_SHA256", cart_sha.clone());'
b = '    map.insert("CART_SHA256", String::new()); // SABOTAGE_EXPORT_DROP_CART_SHA'
assert a in s, "cart sha line missing"
s = s.replace(a, b, 1)
open(p, "w").write(s)
PY

run_leg title SABOTAGE_EXPORT_TITLE_SKIP 'FAIL unsubstituted placeholder.*index\.html|FAIL .*\{\{TITLE\}\}' "$BACK/patch_title.py"
run_leg zip SABOTAGE_EXPORT_ZIP_WALLCLOCK 'two --zip exports differ' "$BACK/patch_zip.py"
run_leg sha SABOTAGE_EXPORT_DROP_CART_SHA 'cart_sha256' "$BACK/patch_sha.py"

restore_backup
trap - EXIT
if [ $leg_fail -eq 0 ]; then
  POST="$(mktemp -d "${TMPDIR:-/tmp}/lila_export_post.XXXXXX")"
  "$LILAC" export "$CART" --target web -o "$POST/web" >/dev/null 2>&1 \
    && echo "  ok   restored compiler source and real lilac binary (post-sabotage export works)" \
    || { bad "restored compiler post-check failed"; leg_fail=1; }
  rm -rf "$POST"
fi

echo
if [ $leg_fail -eq 0 ]; then
  echo "SLICE 16 EXPORT GATE: ALL GREEN (3 sabotage legs red)"
  exit 0
else
  echo "SLICE 16 EXPORT GATE: FAILED"
  exit 1
fi
