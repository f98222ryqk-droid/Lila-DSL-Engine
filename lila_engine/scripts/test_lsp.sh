#!/usr/bin/env bash
# Slice 15d gate: real `lilac lsp --stdio` transcript client, VS Code extension
# static checks, and three sabotaged-binary legs required to go red.
#
#   PASS/FAIL summary at the end. Exit 0 only when every check passes.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LILAC="$ROOT/compiler/target/release/lilac"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/lsp_gate.XXXXXX")"
PASS=0
FAIL=0

# The sabotage legs patch compiler/src/lsp.rs in place. Serialize this gate
# and always restore the source, even on a signal, so a timeout or a second
# parallel run can never leave the tree patched or compile a half-patched
# source.
mkdir -p "$ROOT/compiler/target"
LOCK="$ROOT/compiler/target/.lila_lsp_gate.lock"
if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK" || true
  if ! flock -w 900 9; then
    echo "LSP_GATE FAIL=1 (another test_lsp.sh holds $LOCK)"
    exit 1
  fi
fi

ok() { PASS=$((PASS + 1)); echo "PASS: $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $*"; }

cleanup() {
  if [ -f "$TMP/lsp.rs.orig" ]; then
    cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs" 2>/dev/null || true
    rm -f "$TMP/lsp.rs.orig"
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM HUP

export PATH="$HOME/.cargo/bin:$PATH"
export TMPDIR="${TMPDIR:-/tmp}"

# ---------------------------------------------------------------------------
# 1. Build the real compiler binary.
# ---------------------------------------------------------------------------
if timeout 420 cargo build --release --manifest-path "$ROOT/compiler/Cargo.toml" >"$TMP/build_real.log" 2>&1; then
  ok "cargo build --release (real lilac)"
else
  bad "cargo build --release failed: $(tail -5 "$TMP/build_real.log")"
  echo "LSP_GATE PASS=$PASS FAIL=$FAIL"
  exit 1
fi
if [ ! -x "$LILAC" ]; then
  bad "missing $LILAC"
  echo "LSP_GATE PASS=$PASS FAIL=$FAIL"
  exit 1
fi

# ---------------------------------------------------------------------------
# 2. Python stdlib stdio client (saved to TMP, run against any binary).
# ---------------------------------------------------------------------------
cat >"$TMP/lsp_client.py" <<'PY'
import json
import select
import subprocess
import sys

IO_TIMEOUT = 20.0


def wait_readable(stream):
    r, _, _ = select.select([stream], [], [], IO_TIMEOUT)
    if not r:
        raise TimeoutError("LSP server sent no data within %.0fs" % IO_TIMEOUT)

LILAC = sys.argv[1]


def ok(name):
    print("ok: " + name)


class Client:
    def __init__(self):
        self.p = subprocess.Popen(
            [LILAC, "lsp", "--stdio"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            bufsize=0,
        )

    def send_raw(self, data):
        self.p.stdin.write(data)
        self.p.stdin.flush()

    def send(self, obj):
        body = json.dumps(obj, separators=(",", ":")).encode("utf-8")
        self.send_raw(
            b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n\r\n" + body
        )

    def recv(self):
        hdr = b""
        while not hdr.endswith(b"\r\n\r\n"):
            wait_readable(self.p.stdout)
            c = self.p.stdout.read(1)
            if not c:
                raise RuntimeError("EOF before response header")
            hdr += c
        n = None
        for line in hdr.decode("ascii").split("\r\n"):
            if ":" in line:
                k, v = line.split(":", 1)
                if k.strip().lower() == "content-length":
                    n = int(v.strip())
        if n is None:
            raise RuntimeError("response header has no Content-Length")
        data = b""
        while len(data) < n:
            wait_readable(self.p.stdout)
            chunk = self.p.stdout.read(n - len(data))
            if not chunk:
                raise RuntimeError("EOF inside response body")
            data += chunk
        return json.loads(data.decode("utf-8"))


def expect_diag(msg, uri, code=None, line=None, ch=None, empty=None):
    assert msg.get("method") == "textDocument/publishDiagnostics", repr(msg)
    p = msg.get("params")
    assert p and p.get("uri") == uri, repr(msg)
    diags = p.get("diagnostics")
    assert isinstance(diags, list), repr(msg)
    if empty is True:
        assert diags == [], repr(msg)
        return
    if empty is False:
        assert len(diags) > 0, repr(msg)
    if code is None:
        return
    assert len(diags) == 1, repr(msg)
    d = diags[0]
    assert d.get("code") == code, repr(d)
    assert code in d.get("message", ""), repr(d)
    assert d.get("source") == "lila", repr(d)
    assert d.get("severity") == 1, repr(d)
    r = d.get("range")
    assert r, repr(d)
    if line is not None:
        assert r["start"]["line"] == line, repr(d)
    if ch is not None:
        assert r["start"]["character"] == ch, repr(d)


GOOD = (
    "counter = 0\n"
    "function add(a, b)\n"
    "  return a + b\n"
    "end\n"
    "function init()\n"
    "  counter = add(1, 2)\n"
    "end\n"
)
BAD = "function init()\n  x = @\nend\n"
BREAK = "function init()\n  y = @\nend\n"
URI_GOOD = "file:///workspace/good.lua"
URI_BAD = "file:///workspace/bad.lua"
URI_TXT = "file:///workspace/notes.txt"
LILA_GOOD = (
    'game { title: "t" width: 64 height: 64 }\n'
    "global {\n"
    "  score: fixed\n"
    "}\n"
    "fn helper(x: fixed) {\n"
    "  score = x;\n"
    "}\n"
    "fn init() {\n"
    "  call helper(2.0);\n"
    "}\n"
)
URI_LILA = "file:///workspace/good.lila"

c = Client()

# --- protocol faults: named errors, server keeps reading --------------------
c.send_raw(b"Content-Length: nope\r\n\r\n")
m = c.recv()
assert m.get("error") and "E_LSP_BAD_FRAME" in m["error"]["message"], repr(m)
ok("bad frame -> E_LSP_BAD_FRAME and server stays alive")

c.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
m = c.recv()
assert m.get("id") == 1 and "result" in m, repr(m)
caps = m["result"]["capabilities"]
assert caps.get("textDocumentSync") == 1, repr(m)
assert caps.get("documentSymbolProvider") is True, repr(m)
assert caps.get("definitionProvider") is True, repr(m)
ok("initialize: textDocumentSync Full, documentSymbolProvider, definitionProvider")

c.send_raw(b"Content-Length: 4\r\n\r\n{bad")
m = c.recv()
assert m.get("error") and "E_LSP_BAD_JSON" in m["error"]["message"], repr(m)
ok("bad JSON -> E_LSP_BAD_JSON")

c.send({"jsonrpc": "2.0", "method": "initialized", "params": {}})

c.send({"jsonrpc": "2.0", "id": 2, "method": "nope/method", "params": {}})
m = c.recv()
assert m.get("id") == 2 and m.get("error") and "E_LSP_UNKNOWN_METHOD" in m["error"]["message"], repr(m)
ok("unknown method -> E_LSP_UNKNOWN_METHOD")

c.send({"jsonrpc": "2.0", "id": 3, "method": "textDocument/documentSymbol", "params": {}})
m = c.recv()
assert m.get("id") == 3 and m.get("error") and "E_LSP_BAD_REQUEST" in m["error"]["message"], repr(m)
ok("bad request -> E_LSP_BAD_REQUEST")

# --- Lua diagnostics: open good, open bad, change to fix, change to break ---
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_GOOD, "languageId": "lua", "version": 1, "text": GOOD}}})
m = c.recv()
expect_diag(m, URI_GOOD, empty=True)
ok("didOpen good .lua -> publishDiagnostics with empty list")

c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_BAD, "languageId": "lua", "version": 1, "text": BAD}}})
m = c.recv()
expect_diag(m, URI_BAD, code="E_LUA_LEX", line=1, ch=6, empty=False)
ok("didOpen bad .lua -> E_LUA_LEX at exact line/column")

c.send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": URI_BAD, "version": 2}, "contentChanges": [{"text": GOOD}]}})
m = c.recv()
expect_diag(m, URI_BAD, empty=True)
ok("didChange fix -> empty diagnostics")

c.send({"jsonrpc": "2.0", "method": "textDocument/didChange", "params": {"textDocument": {"uri": URI_BAD, "version": 3}, "contentChanges": [{"text": BREAK}]}})
m = c.recv()
expect_diag(m, URI_BAD, code="E_LUA_LEX", line=1, ch=6, empty=False)
ok("didChange break -> non-empty E_LUA_LEX at exact line/column")

# --- documentSymbol: names + exact ranges ----------------------------------
c.send({"jsonrpc": "2.0", "id": 10, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": URI_GOOD}}})
m = c.recv()
assert m.get("id") == 10 and isinstance(m.get("result"), list), repr(m)
syms = m["result"]
names = [s["name"] for s in syms]
assert names == ["counter", "add", "init"], repr(names)
by = {s["name"]: s for s in syms}
assert by["counter"]["range"] == {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 11}}, repr(by["counter"])
assert by["counter"]["selectionRange"] == {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 7}}, repr(by["counter"])
assert by["add"]["range"] == {"start": {"line": 1, "character": 0}, "end": {"line": 3, "character": 3}}, repr(by["add"])
assert by["add"]["selectionRange"] == {"start": {"line": 1, "character": 9}, "end": {"line": 1, "character": 12}}, repr(by["add"])
assert by["init"]["range"] == {"start": {"line": 4, "character": 0}, "end": {"line": 6, "character": 3}}, repr(by["init"])
assert by["init"]["selectionRange"] == {"start": {"line": 4, "character": 9}, "end": {"line": 4, "character": 13}}, repr(by["init"])
ok("documentSymbol -> top-level functions and global assignment with exact ranges")

# --- definition: function call and global reference ------------------------
c.send({"jsonrpc": "2.0", "id": 11, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_GOOD}, "position": {"line": 5, "character": 13}}})
m = c.recv()
assert m.get("id") == 11, repr(m)
res = m.get("result")
assert res and res.get("uri") == URI_GOOD, repr(m)
assert res["range"] == {"start": {"line": 1, "character": 0}, "end": {"line": 3, "character": 3}}, repr(res)
ok("definition on call -> matching function declaration range")

c.send({"jsonrpc": "2.0", "id": 12, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_GOOD}, "position": {"line": 5, "character": 3}}})
m = c.recv()
assert m.get("id") == 12, repr(m)
res = m.get("result")
assert res and res.get("uri") == URI_GOOD, repr(m)
assert res["range"] == {"start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 11}}, repr(res)
ok("definition on name reference -> matching global declaration range")

# --- .lila path: real LILA lexer/parser diagnostics + symbols/definition ----
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_LILA, "languageId": "lila", "version": 1, "text": LILA_GOOD}}})
m = c.recv()
expect_diag(m, URI_LILA, empty=True)
ok("didOpen good .lila -> empty diagnostics")

c.send({"jsonrpc": "2.0", "id": 13, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": URI_LILA}}})
m = c.recv()
assert m.get("id") == 13 and isinstance(m.get("result"), list), repr(m)
syms = m["result"]
names = [s["name"] for s in syms]
assert names == ["score", "helper", "init"], repr(names)
by = {s["name"]: s for s in syms}
assert by["score"]["range"] == {"start": {"line": 2, "character": 2}, "end": {"line": 2, "character": 14}}, repr(by["score"])
assert by["helper"]["range"] == {"start": {"line": 4, "character": 0}, "end": {"line": 6, "character": 1}}, repr(by["helper"])
assert by["init"]["range"] == {"start": {"line": 7, "character": 0}, "end": {"line": 9, "character": 1}}, repr(by["init"])
ok("documentSymbol .lila -> global field and functions with exact ranges")

c.send({"jsonrpc": "2.0", "id": 14, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LILA}, "position": {"line": 5, "character": 3}}})
m = c.recv()
assert m.get("id") == 14, repr(m)
res = m.get("result")
assert res and res.get("uri") == URI_LILA, repr(m)
assert res["range"] == {"start": {"line": 2, "character": 2}, "end": {"line": 2, "character": 14}}, repr(res)
ok("definition .lila -> global declaration range")

c.send({"jsonrpc": "2.0", "id": 15, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LILA}, "position": {"line": 8, "character": 8}}})
m = c.recv()
assert m.get("id") == 15, repr(m)
res = m.get("result")
assert res and res.get("uri") == URI_LILA, repr(m)
assert res["range"] == {"start": {"line": 4, "character": 0}, "end": {"line": 6, "character": 1}}, repr(res)
ok("definition .lila on call -> function declaration range")

# --- unknown extension: no diagnostics, no crash ---------------------------
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_TXT, "languageId": "plaintext", "version": 1, "text": "function ( broken @"}}})
m = c.recv()
expect_diag(m, URI_TXT, empty=True)
ok("unknown extension -> empty diagnostics and no crash")

# --- shutdown + exit status -------------------------------------------------
c.send({"jsonrpc": "2.0", "id": 20, "method": "shutdown", "params": {}})
m = c.recv()
assert m.get("id") == 20 and m.get("result") is None, repr(m)
ok("shutdown -> null result")
c.send({"jsonrpc": "2.0", "method": "exit", "params": {}})
rc = c.p.wait(timeout=10)
assert rc == 0, "exit after shutdown must be 0, got %r" % rc
ok("exit after shutdown -> status 0")

# --- exit without shutdown -> status 1 -------------------------------------
c2 = Client()
c2.send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
m = c2.recv()
assert m.get("id") == 1 and "result" in m, repr(m)
c2.send({"jsonrpc": "2.0", "method": "exit", "params": {}})
rc2 = c2.p.wait(timeout=10)
assert rc2 == 1, "exit without shutdown must be 1, got %r" % rc2
ok("exit without shutdown -> status 1")
PY

# ---------------------------------------------------------------------------
# 3. Static checks for editors/vscode-lila/.
# ---------------------------------------------------------------------------
VSC="$ROOT/editors/vscode-lila"
if python3 - "$VSC" <<'PY'
import json, os, sys
root = sys.argv[1]
pkg = json.load(open(os.path.join(root, "package.json"), encoding="utf-8"))
gram = json.load(open(os.path.join(root, "syntaxes", "lila.tmLanguage.json"), encoding="utf-8"))
cfg = json.load(open(os.path.join(root, "language-configuration.json"), encoding="utf-8"))
assert pkg["contributes"]["languages"][0]["id"] == "lila"
exts = pkg["contributes"]["languages"][0]["extensions"]
assert ".lila" in exts and ".lua" in exts, exts
grammars = pkg["contributes"]["grammars"]
assert grammars and grammars[0]["scopeName"] == "source.lila", grammars
assert grammars[0]["path"].endswith("lila.tmLanguage.json")
assert pkg["main"] == "./extension.js"
assert "dependencies" not in pkg and "devDependencies" not in pkg
assert gram.get("scopeName") == "source.lila" and gram.get("patterns")
assert "comments" in cfg and "brackets" in cfg and "autoClosingPairs" in cfg
print("static json checks ok")
PY
then
  ok "package.json, grammar, language-configuration parse and match the contract"
else
  bad "VS Code extension JSON static checks failed"
fi

if command -v node >/dev/null 2>&1; then
  if node --check "$VSC/extension.js"; then
    ok "node --check editors/vscode-lila/extension.js"
  else
    bad "node --check editors/vscode-lila/extension.js failed"
  fi
else
  bad "node not found on PATH: cannot check editors/vscode-lila/extension.js (not skipped silently)"
fi

# ---------------------------------------------------------------------------
# 4. Real binary transcript gate.
# ---------------------------------------------------------------------------
if timeout 90 python3 "$TMP/lsp_client.py" "$LILAC" >"$TMP/green.log" 2>&1; then
  n=$(grep -c '^ok: ' "$TMP/green.log" || true)
  PASS=$((PASS + n))
  echo "PASS: real lilac lsp transcript ($n client assertions)"
else
  bad "real lilac lsp transcript failed:"
  cat "$TMP/green.log"
fi

# ---------------------------------------------------------------------------
# 5. Three sabotaged-binary legs. Each patch is asserted in the tree before
#    build, then the tree is restored and the binary must make the gate red.
# ---------------------------------------------------------------------------
cp "$ROOT/compiler/src/lsp.rs" "$TMP/lsp.rs.orig"

run_sabotage() {
  local name="$1" marker="$2" anchor="$3" replacement="$4"
  cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
  python3 - "$ROOT/compiler/src/lsp.rs" "$anchor" "$replacement" "$marker" <<'PY'
import sys
path, anchor, replacement, marker = sys.argv[1:5]
s = open(path, encoding="utf-8").read()
assert anchor in s, "sabotage anchor missing: " + anchor
s = s.replace(anchor, replacement, 1)
open(path, "w", encoding="utf-8").write(s)
assert marker in open(path, encoding="utf-8").read(), "marker not in tree"
PY
  if grep -qF "$marker" "$ROOT/compiler/src/lsp.rs" && ! cmp -s "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"; then
    ok "sabotage $name: patch landed in compiler/src/lsp.rs ($marker)"
  else
    bad "sabotage $name: patch did NOT land in compiler/src/lsp.rs"
  fi
  if timeout 420 cargo build --release --manifest-path "$ROOT/compiler/Cargo.toml" >"$TMP/build_$name.log" 2>&1; then
    cp "$LILAC" "$TMP/lilac_$name"
    ok "sabotage $name: sabotaged binary built"
  else
    bad "sabotage $name: sabotaged build failed: $(tail -5 "$TMP/build_$name.log")"
  fi
  cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
  if [ -x "$TMP/lilac_$name" ]; then
    if timeout 90 python3 "$TMP/lsp_client.py" "$TMP/lilac_$name" >"$TMP/sab_$name.log" 2>&1; then
      bad "sabotage $name: gate stayed GREEN (required red)"
    else
      ok "sabotage $name: gate went RED as required ($(tail -1 "$TMP/sab_$name.log"))"
    fi
  fi
}

run_sabotage "col_off_by_one" "SABOTAGE_LSP_COL_LANDED" \
  "    let sc = col1.saturating_sub(1);" \
  "    let sc = col1; // SABOTAGE_LSP_COL_LANDED"

run_sabotage "definition_wrong_range" "SABOTAGE_LSP_DEF_RANGE_LANDED" \
  "    let syms = symbols_for(uri, text);" \
  "    let _ = symbols_for(uri, text); // SABOTAGE_LSP_DEF_RANGE_LANDED
    return Some((String::new(), Range { sl: 99, sc: 0, el: 99, ec: 1 }));
    #[allow(unreachable_code)]
    let syms = symbols_for(uri, text);"

run_sabotage "document_symbol_empty" "SABOTAGE_LSP_SYMS_EMPTY_LANDED" \
  "                        let items: Vec<String> = syms.iter().map(symbol_json).collect();" \
  "                        let syms: Vec<Symbol> = Vec::new(); // SABOTAGE_LSP_SYMS_EMPTY_LANDED
                        let items: Vec<String> = syms.iter().map(symbol_json).collect();"

# Restore the real source and rebuild the real binary (not left sabotaged).
cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
rm -f "$TMP/lsp.rs.orig"
if timeout 420 cargo build --release --manifest-path "$ROOT/compiler/Cargo.toml" >"$TMP/build_real2.log" 2>&1; then
  ok "real source restored and real binary rebuilt"
else
  bad "final real binary rebuild failed: $(tail -5 "$TMP/build_real2.log")"
fi

echo "LSP_GATE PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
