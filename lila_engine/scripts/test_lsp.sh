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
SABOTAGE=0
for arg in "$@"; do
  [ "$arg" = "--sabotage" ] && SABOTAGE=1
done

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
assert caps.get("hoverProvider") is True, repr(m)
assert caps.get("completionProvider") == {"resolveProvider": False, "triggerCharacters": [".", ":"]}, repr(m)
ok("initialize: textDocumentSync Full, documentSymbolProvider, definitionProvider, hoverProvider, completionProvider")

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

# --- D1a: nested symbols, cross-file definition, hover, completion ---------
def rng(sl, sc, el, ec):
    return {"start": {"line": sl, "character": sc}, "end": {"line": el, "character": ec}}


PROJA = (
    'game { title: "a" width: 64 height: 64 }\n'
    "global {\n"
    "  score: fixed\n"
    "}\n"
    "struct Panel { w: u8  h: u8 }\n"
    "namespace mathx {\n"
    "  fn twice(v: fixed) {\n"
    "    return v * 2;\n"
    "  }\n"
    "}\n"
    "fn helper(x: fixed) {\n"
    "  return x + 1;\n"
    "}\n"
    "fn init() {\n"
    "  let local_delta = 2.5;\n"
    "  score = helper(2.0);\n"
    "  score = remote_fn(local_delta);\n"
    "}\n"
)
PROJB = (
    "fn remote_fn(v: fixed) {\n"
    "  return v * 3;\n"
    "}\n"
)
URI_A = "file:///workspace/proj_a.lila"
URI_B = "file:///workspace/proj_b.lila"
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_A, "languageId": "lila", "version": 1, "text": PROJA}}})
m = c.recv()
expect_diag(m, URI_A, empty=True)
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_B, "languageId": "lila", "version": 1, "text": PROJB}}})
m = c.recv()
expect_diag(m, URI_B, empty=True)
ok("didOpen two project .lila files -> empty diagnostics")

# Nested documentSymbol: struct fields + namespace members with exact ranges.
c.send({"jsonrpc": "2.0", "id": 30, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": URI_A}}})
m = c.recv()
assert m.get("id") == 30 and isinstance(m.get("result"), list), repr(m)
syms = m["result"]
assert [s["name"] for s in syms] == ["score", "Panel", "mathx", "helper", "init"], repr(syms)
by = {s["name"]: s for s in syms}
panel = by["Panel"]
assert panel["kind"] == 23 and panel["range"] == rng(4, 0, 4, 29) and panel["selectionRange"] == rng(4, 7, 4, 12), repr(panel)
assert [(k["name"], k["kind"], k["range"], k["selectionRange"]) for k in panel["children"]] == [
    ("w", 8, rng(4, 15, 4, 20), rng(4, 15, 4, 16)),
    ("h", 8, rng(4, 22, 4, 27), rng(4, 22, 4, 23)),
], repr(panel["children"])
mathx = by["mathx"]
assert mathx["kind"] == 2 and mathx["range"] == rng(5, 0, 9, 1) and mathx["selectionRange"] == rng(5, 10, 5, 15), repr(mathx)
assert [(k["name"], k["kind"], k["range"], k["selectionRange"]) for k in mathx["children"]] == [
    ("twice", 12, rng(6, 2, 8, 3), rng(6, 5, 6, 10)),
], repr(mathx["children"])
assert "children" not in by["helper"] and "children" not in by["init"], repr(syms)
ok("documentSymbol nested: struct Panel fields w/h and namespace mathx member twice with exact children/ranges")

# Nested enum outline (LILA has no enum keyword in the parser; the outline
# still lists the conventional enum form with exact member ranges).
URI_ENUM = "file:///workspace/enum_proj/mode.lila"
ENUM = "enum Mode { OFF, ON }\n"
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_ENUM, "languageId": "lila", "version": 1, "text": ENUM}}})
m = c.recv()
expect_diag(m, URI_ENUM, code="E_LILA_PARSE", line=0, ch=0, empty=False)
c.send({"jsonrpc": "2.0", "id": 31, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": URI_ENUM}}})
m = c.recv()
assert m.get("id") == 31 and isinstance(m.get("result"), list), repr(m)
assert m["result"] == [{
    "name": "Mode", "kind": 10,
    "range": rng(0, 0, 0, 21), "selectionRange": rng(0, 5, 0, 9),
    "children": [
        {"name": "OFF", "kind": 22, "range": rng(0, 12, 0, 15), "selectionRange": rng(0, 12, 0, 15)},
        {"name": "ON", "kind": 22, "range": rng(0, 17, 0, 19), "selectionRange": rng(0, 17, 0, 19)},
    ],
}], repr(m["result"])
ok("documentSymbol nested: enum Mode members OFF/ON with exact ranges")

# Cross-file go-to-definition: remote_fn is defined in proj_b.lila.
c.send({"jsonrpc": "2.0", "id": 32, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_A}, "position": {"line": 16, "character": 12}}})
m = c.recv()
assert m.get("id") == 32, repr(m)
assert m.get("result") == {"uri": URI_B, "range": rng(0, 0, 2, 1)}, repr(m)
ok("definition cross-file: remote_fn call in proj_a -> function in proj_b with exact range")

# Hover: function signature, inferred local type, struct field type, cross-file fn.
def expect_hover(m, req_id, value, range_):
    assert m.get("id") == req_id, repr(m)
    r = m.get("result")
    assert r is not None, repr(m)
    assert r["contents"] == {"kind": "plaintext", "value": value}, repr(r)
    assert r["range"] == range_, repr(r)


c.send({"jsonrpc": "2.0", "id": 33, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_A}, "position": {"line": 15, "character": 12}}})
expect_hover(c.recv(), 33, "fn helper(x: fixed) -> fixed", rng(15, 10, 15, 16))
ok("hover: helper call -> fn helper(x: fixed) -> fixed")

c.send({"jsonrpc": "2.0", "id": 34, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_A}, "position": {"line": 16, "character": 24}}})
expect_hover(c.recv(), 34, "local_delta: fixed", rng(16, 20, 16, 31))
ok("hover: local_delta use -> inferred fixed from 2.5 initializer")

c.send({"jsonrpc": "2.0", "id": 35, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_A}, "position": {"line": 4, "character": 15}}})
expect_hover(c.recv(), 35, "w: u8", rng(4, 15, 4, 16))
ok("hover: struct field w -> w: u8")

c.send({"jsonrpc": "2.0", "id": 36, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_A}, "position": {"line": 16, "character": 12}}})
expect_hover(c.recv(), 36, "fn remote_fn(v: fixed) -> fixed", rng(16, 10, 16, 19))
ok("hover cross-file: remote_fn call -> fn remote_fn(v: fixed) -> fixed")

# Completion: current scope (local_delta) plus current/other project symbols.
c.send({"jsonrpc": "2.0", "id": 37, "method": "textDocument/completion", "params": {"textDocument": {"uri": URI_A}, "position": {"line": 16, "character": 4}}})
m = c.recv()
assert m.get("id") == 37 and isinstance(m.get("result"), list), repr(m)
items = [(i["label"], i["kind"], i.get("detail")) for i in m["result"]]
assert items == [
    ("Panel", 23, None),
    ("h", 8, None),
    ("helper", 12, None),
    ("init", 12, None),
    ("local_delta", 6, "fixed"),
    ("mathx", 2, None),
    ("remote_fn", 12, None),
    ("score", 13, None),
    ("twice", 12, None),
    ("w", 8, None),
], repr(items)
ok("completion: exact deterministic list from current scope + current and other project files")

# Lua hover + completion coverage.
URI_LH = "file:///workspace/lua_hover/hover.lua"
LUA_H = "function triple(v)\n  local result = 3\n  return result\nend\n"
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_LH, "languageId": "lua", "version": 1, "text": LUA_H}}})
m = c.recv()
expect_diag(m, URI_LH, empty=True)
c.send({"jsonrpc": "2.0", "id": 38, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LH}, "position": {"line": 0, "character": 10}}})
expect_hover(c.recv(), 38, "function triple(v: number(f32)) -> number(f32)", rng(0, 9, 0, 15))
c.send({"jsonrpc": "2.0", "id": 39, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LH}, "position": {"line": 2, "character": 10}}})
expect_hover(c.recv(), 39, "result: number(f32)", rng(2, 9, 2, 15))
c.send({"jsonrpc": "2.0", "id": 40, "method": "textDocument/completion", "params": {"textDocument": {"uri": URI_LH}, "position": {"line": 2, "character": 2}}})
m = c.recv()
assert m.get("id") == 40 and isinstance(m.get("result"), list), repr(m)
assert [(i["label"], i["kind"], i.get("detail")) for i in m["result"]] == [
    ("result", 6, "number(f32)"),
    ("triple", 12, None),
    ("v", 6, "number(f32)"),
], repr(m["result"])
ok("Lua hover: function signature + local type; completion: scope locals + function")

# --- D1b: nested Lua function child symbols, cross-file module table -------
LUA_NEST = (
    "local base = 10\n"
    "function make_counter(start)\n"
    "  local count = start\n"
    "  local function inc()\n"
    "    count = count + 1\n"
    "    return count\n"
    "  end\n"
    "  local handler = function()\n"
    "    return count\n"
    "  end\n"
    "  local ops = {\n"
    "    bump = function()\n"
    "      return inc()\n"
    "    end,\n"
    "    nested = {\n"
    "      reset = function()\n"
    "        count = 0\n"
    "        return count\n"
    "      end\n"
    "    }\n"
    "  }\n"
    "  ops.handler = handler\n"
    "  return ops\n"
    "end\n"
    "function outer()\n"
    "  function middle()\n"
    "    local function deep()\n"
    "      return 1\n"
    "    end\n"
    "    return deep()\n"
    "  end\n"
    "  return middle()\n"
    "end\n"
    "function make_adder(n)\n"
    "  local function add(x)\n"
    "    return x + n\n"
    "  end\n"
    "  return add\n"
    "end\n"
    "function factory_return(n)\n"
    "  return function(x)\n"
    "    return x + n\n"
    "  end\n"
    "end\n"
    "-- nested fixtures done\n"
)
LUA_MOD = (
    "local function helper_one(x)\n"
    "  return x + 1\n"
    "end\n"
    "local module = {\n"
    "  mod_inc = function(x)\n"
    "    return x + 1\n"
    "  end,\n"
    "  nested = {\n"
    "    mod_double = function(x)\n"
    "      return x * 2\n"
    "    end\n"
    "  }\n"
    "}\n"
    "return module\n"
)
LUA_CALL = (
    "local function use_module(x)\n"
    "  local a = mod_inc(x)\n"
    "  local b = mod_double(a)\n"
    "  return b\n"
    "end\n"
    "-- caller done\n"
)
URI_LN = "file:///workspace/lua_nested/nested.lua"
URI_LM = "file:///workspace/lua_mod/module.lua"
URI_LC = "file:///workspace/lua_mod/caller.lua"
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_LN, "languageId": "lua", "version": 1, "text": LUA_NEST}}})
m = c.recv()
# The Lua subset lowering rejects returning a function (factory_return), but
# parsing/inference succeed so the LSP outline, hover, definition and
# completion still see every nested function.
expect_diag(m, URI_LN, code="E_LUA_UNSUPPORTED_RETURN", line=37, ch=9, empty=False)
ok("didOpen nested Lua fixture -> expected E_LUA_UNSUPPORTED_RETURN and server stays up")

c.send({"jsonrpc": "2.0", "id": 41, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": URI_LN}}})
m = c.recv()
assert m.get("id") == 41 and isinstance(m.get("result"), list), repr(m)
syms = m["result"]
assert [s["name"] for s in syms] == ["make_counter", "outer", "make_adder", "factory_return"], repr(syms)
by = {s["name"]: s for s in syms}

def kids(s):
    return [(k["name"], k["kind"], k["range"], k["selectionRange"]) for k in s.get("children", [])]


def flat(xs):
    for s in xs:
        yield s
        yield from flat(s.get("children", []))


assert by["make_counter"]["kind"] == 12 and by["make_counter"]["range"] == rng(1, 0, 23, 3), repr(by["make_counter"])
assert by["make_counter"]["selectionRange"] == rng(1, 9, 1, 21), repr(by["make_counter"])
assert kids(by["make_counter"]) == [
    ("inc", 12, rng(3, 2, 6, 5), rng(3, 17, 3, 20)),
    ("handler", 12, rng(7, 8, 9, 5), rng(7, 8, 7, 15)),
    ("bump", 12, rng(11, 4, 13, 7), rng(11, 4, 11, 8)),
    ("reset", 12, rng(15, 6, 18, 9), rng(15, 6, 15, 11)),
], repr(by["make_counter"])
assert by["outer"]["kind"] == 12 and by["outer"]["range"] == rng(24, 0, 32, 3), repr(by["outer"])
assert by["outer"]["selectionRange"] == rng(24, 9, 24, 14), repr(by["outer"])
assert kids(by["outer"]) == [
    ("middle", 12, rng(25, 2, 30, 5), rng(25, 11, 25, 17)),
], repr(by["outer"])
middle = by["outer"]["children"][0]
assert kids(middle) == [
    ("deep", 12, rng(26, 4, 28, 7), rng(26, 19, 26, 23)),
], repr(middle)
assert by["make_adder"]["kind"] == 12 and by["make_adder"]["range"] == rng(33, 0, 38, 3), repr(by["make_adder"])
assert by["make_adder"]["selectionRange"] == rng(33, 9, 33, 19), repr(by["make_adder"])
assert kids(by["make_adder"]) == [
    ("add", 12, rng(34, 2, 36, 5), rng(34, 17, 34, 20)),
], repr(by["make_adder"])
assert by["factory_return"]["kind"] == 12 and by["factory_return"]["range"] == rng(39, 0, 43, 3), repr(by["factory_return"])
assert by["factory_return"]["selectionRange"] == rng(39, 9, 39, 23), repr(by["factory_return"])
assert kids(by["factory_return"]) == [
    ("<anonymous>@41:10", 12, rng(40, 9, 42, 5), rng(40, 9, 40, 17)),
], repr(by["factory_return"])
all_names = [s["name"] for s in flat(syms)]
assert sorted(all_names) == sorted([
    "make_counter", "outer", "make_adder", "factory_return",
    "inc", "handler", "bump", "reset", "middle", "deep", "add",
    "<anonymous>@41:10",
]), repr(all_names)
assert all(all_names.count(n) == 1 for n in all_names), repr(all_names)
ok("documentSymbol nested Lua: closure/local, table + nested-table functions, local-to-field alias, two-level nesting, factory children with exact ranges/kinds and no duplicates")

def expect_def(m, req_id, uri, range_):
    assert m.get("id") == req_id, repr(m)
    assert m.get("result") == {"uri": uri, "range": range_}, repr(m)


c.send({"jsonrpc": "2.0", "id": 42, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 12, "character": 14}}})
expect_def(c.recv(), 42, URI_LN, rng(3, 2, 6, 5))
c.send({"jsonrpc": "2.0", "id": 43, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 12, "character": 14}}})
expect_hover(c.recv(), 43, "function inc() -> number(f32)", rng(12, 13, 12, 16))
c.send({"jsonrpc": "2.0", "id": 44, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 21, "character": 17}}})
expect_def(c.recv(), 44, URI_LN, rng(7, 8, 9, 5))
c.send({"jsonrpc": "2.0", "id": 45, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 21, "character": 17}}})
expect_hover(c.recv(), 45, "function handler() -> number(f32)", rng(21, 16, 21, 23))
c.send({"jsonrpc": "2.0", "id": 46, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 11, "character": 5}}})
expect_def(c.recv(), 46, URI_LN, rng(11, 4, 13, 7))
c.send({"jsonrpc": "2.0", "id": 47, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 11, "character": 5}}})
expect_hover(c.recv(), 47, "function bump() -> number(f32)", rng(11, 4, 11, 8))
c.send({"jsonrpc": "2.0", "id": 48, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 15, "character": 7}}})
expect_def(c.recv(), 48, URI_LN, rng(15, 6, 18, 9))
c.send({"jsonrpc": "2.0", "id": 49, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 15, "character": 7}}})
expect_hover(c.recv(), 49, "function reset() -> number(f32)", rng(15, 6, 15, 11))
c.send({"jsonrpc": "2.0", "id": 50, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 29, "character": 12}}})
expect_def(c.recv(), 50, URI_LN, rng(26, 4, 28, 7))
c.send({"jsonrpc": "2.0", "id": 51, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 29, "character": 12}}})
expect_hover(c.recv(), 51, "function deep() -> number(f32)", rng(29, 11, 29, 15))
c.send({"jsonrpc": "2.0", "id": 52, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 37, "character": 10}}})
expect_def(c.recv(), 52, URI_LN, rng(34, 2, 36, 5))
c.send({"jsonrpc": "2.0", "id": 53, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 37, "character": 10}}})
expect_hover(c.recv(), 53, "function add(x: number(f32)) -> number(f32)", rng(37, 9, 37, 12))
ok("Lua nested definition + hover: inc, handler, table bump/reset, two-level deep, factory add work from anywhere in the file")

c.send({"jsonrpc": "2.0", "id": 54, "method": "textDocument/completion", "params": {"textDocument": {"uri": URI_LN}, "position": {"line": 44, "character": 0}}})
m = c.recv()
assert m.get("id") == 54 and isinstance(m.get("result"), list), repr(m)
assert [(i["label"], i["kind"], i.get("detail")) for i in m["result"]] == [
    ("add", 12, None),
    ("bump", 12, None),
    ("deep", 12, None),
    ("factory_return", 12, None),
    ("handler", 12, None),
    ("inc", 12, None),
    ("make_adder", 12, None),
    ("make_counter", 12, None),
    ("middle", 12, None),
    ("outer", 12, None),
    ("reset", 12, None),
], repr(m["result"])
ok("Lua nested completion: every named child is offered once and anonymous placeholders are hidden")

c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_LM, "languageId": "lua", "version": 1, "text": LUA_MOD}}})
m = c.recv()
expect_diag(m, URI_LM, code="E_LUA_UNSUPPORTED_RETURN", line=13, ch=7, empty=False)
c.send({"jsonrpc": "2.0", "method": "textDocument/didOpen", "params": {"textDocument": {"uri": URI_LC, "languageId": "lua", "version": 1, "text": LUA_CALL}}})
m = c.recv()
expect_diag(m, URI_LC, code="E_LUA_UNDEFINED", line=1, ch=19, empty=False)
ok("didOpen Lua module + caller -> expected per-file front-end diagnostics (module return / caller import) and server stays up")

c.send({"jsonrpc": "2.0", "id": 55, "method": "textDocument/documentSymbol", "params": {"textDocument": {"uri": URI_LM}}})
m = c.recv()
assert m.get("id") == 55 and isinstance(m.get("result"), list), repr(m)
syms = m["result"]
assert [s["name"] for s in syms] == ["helper_one", "mod_inc", "mod_double"], repr(syms)
by = {s["name"]: s for s in syms}
assert by["helper_one"]["kind"] == 12 and by["helper_one"]["range"] == rng(0, 0, 2, 3), repr(by["helper_one"])
assert by["helper_one"]["selectionRange"] == rng(0, 15, 0, 25), repr(by["helper_one"])
assert by["mod_inc"]["kind"] == 12 and by["mod_inc"]["range"] == rng(4, 2, 6, 5), repr(by["mod_inc"])
assert by["mod_inc"]["selectionRange"] == rng(4, 2, 4, 9), repr(by["mod_inc"])
assert by["mod_double"]["kind"] == 12 and by["mod_double"]["range"] == rng(8, 4, 10, 7), repr(by["mod_double"])
assert by["mod_double"]["selectionRange"] == rng(8, 4, 8, 14), repr(by["mod_double"])
assert all("children" not in s for s in syms), repr(syms)
ok("Lua module returning a table of functions: documentSymbol lists top-level helper and nested table functions with exact ranges")

c.send({"jsonrpc": "2.0", "id": 56, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LC}, "position": {"line": 1, "character": 13}}})
expect_def(c.recv(), 56, URI_LM, rng(4, 2, 6, 5))
c.send({"jsonrpc": "2.0", "id": 57, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LC}, "position": {"line": 1, "character": 13}}})
expect_hover(c.recv(), 57, "function mod_inc(x: number(f32)) -> number(f32)", rng(1, 12, 1, 19))
c.send({"jsonrpc": "2.0", "id": 58, "method": "textDocument/definition", "params": {"textDocument": {"uri": URI_LC}, "position": {"line": 2, "character": 14}}})
expect_def(c.recv(), 58, URI_LM, rng(8, 4, 10, 7))
c.send({"jsonrpc": "2.0", "id": 59, "method": "textDocument/hover", "params": {"textDocument": {"uri": URI_LC}, "position": {"line": 2, "character": 14}}})
expect_hover(c.recv(), 59, "function mod_double(x: number(f32)) -> number(f32)", rng(2, 12, 2, 22))
ok("Lua cross-file definition + hover: module table functions mod_inc and mod_double resolve from caller")

c.send({"jsonrpc": "2.0", "id": 60, "method": "textDocument/completion", "params": {"textDocument": {"uri": URI_LC}, "position": {"line": 5, "character": 0}}})
m = c.recv()
assert m.get("id") == 60 and isinstance(m.get("result"), list), repr(m)
assert [(i["label"], i["kind"], i.get("detail")) for i in m["result"]] == [
    ("helper_one", 12, None),
    ("mod_double", 12, None),
    ("mod_inc", 12, None),
    ("use_module", 12, None),
], repr(m["result"])
ok("Lua cross-file completion: caller sees the module's helper and table functions")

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
# D1a --sabotage mode: corrupt the hover type, prove the patch landed, and
# require the real client transcript to go red. Exit 107 (a gate failure, not
# a setup/usage error). Normal mode below keeps the old three legs and adds a
# fourth.
# ---------------------------------------------------------------------------
if [ "$SABOTAGE" -eq 1 ]; then
  echo "== LSP SABOTAGE: corrupt hover type and require the client gate to go red =="
  cp "$LILAC" "$TMP/lilac_real"
  cp "$ROOT/compiler/src/lsp.rs" "$TMP/lsp.rs.orig"
  python3 - "$ROOT/compiler/src/lsp.rs" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
anchor = '        let value = format!("{}: {}", ident, ty);'
assert anchor in s, "sabotage anchor missing"
s = s.replace(anchor, '        let value = format!("{}: u8", ident); // SABOTAGE_LSP_HOVER_TYPE_LANDED', 1)
open(p, "w", encoding="utf-8").write(s)
assert "SABOTAGE_LSP_HOVER_TYPE_LANDED" in open(p, encoding="utf-8").read()
PYEOF
  if grep -qF "SABOTAGE_LSP_HOVER_TYPE_LANDED" "$ROOT/compiler/src/lsp.rs" && ! cmp -s "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"; then
    echo "SABOTAGE landed: hover type line patched in compiler/src/lsp.rs (SABOTAGE_LSP_HOVER_TYPE_LANDED)"
  else
    echo "SABOTAGE NOT LANDED: hover patch missing"
    cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
    exit 3
  fi
  if timeout 420 cargo build --release --manifest-path "$ROOT/compiler/Cargo.toml" >"$TMP/build_hover_sab.log" 2>&1; then
    cp "$LILAC" "$TMP/lilac_hover_sab"
    echo "SABOTAGE landed: sabotaged binary built"
  else
    echo "SABOTAGE build failed: $(tail -5 "$TMP/build_hover_sab.log")"
    cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
    cp "$TMP/lilac_real" "$LILAC"
    exit 2
  fi
  cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
  cp "$TMP/lilac_real" "$LILAC"
  if timeout 90 python3 "$TMP/lsp_client.py" "$TMP/lilac_hover_sab" >"$TMP/sab_hover.log" 2>&1; then
    echo "SABOTAGE NOT CAUGHT: gate stayed GREEN with a corrupted hover type"
    exit 3
  fi
  echo "SABOTAGE PROVEN: corrupted hover type failed the client gate ($(tail -1 "$TMP/sab_hover.log"))"
  echo "SABOTAGE PROVEN: hover type sabotage landed and the gate exits non-zero"
  echo "== LSP SABOTAGE: drop nested Lua function parent link and require the client gate to go red =="
  cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
  python3 - "$ROOT/compiler/src/lsp.rs" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
anchor = "                kids.entry(pid).or_default().push(m.id);"
assert anchor in s, "nested sabotage anchor missing"
s = s.replace(anchor, "                let _ = pid; // SABOTAGE_LSP_NESTED_PARENT_LANDED\n                roots.push(m.id);", 1)
open(p, "w", encoding="utf-8").write(s)
assert "SABOTAGE_LSP_NESTED_PARENT_LANDED" in open(p, encoding="utf-8").read()
PYEOF
  if grep -qF "SABOTAGE_LSP_NESTED_PARENT_LANDED" "$ROOT/compiler/src/lsp.rs" && ! cmp -s "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"; then
    echo "SABOTAGE landed: nested Lua function parent link patched in compiler/src/lsp.rs (SABOTAGE_LSP_NESTED_PARENT_LANDED)"
  else
    echo "SABOTAGE NOT LANDED: nested parent patch missing"
    cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
    exit 3
  fi
  if timeout 420 cargo build --release --manifest-path "$ROOT/compiler/Cargo.toml" >"$TMP/build_nested_sab.log" 2>&1; then
    cp "$LILAC" "$TMP/lilac_nested_sab"
    echo "SABOTAGE landed: sabotaged binary built"
  else
    echo "SABOTAGE build failed: $(tail -5 "$TMP/build_nested_sab.log")"
    cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
    cp "$TMP/lilac_real" "$LILAC"
    exit 2
  fi
  cp "$TMP/lsp.rs.orig" "$ROOT/compiler/src/lsp.rs"
  cp "$TMP/lilac_real" "$LILAC"
  if timeout 90 python3 "$TMP/lsp_client.py" "$TMP/lilac_nested_sab" >"$TMP/sab_nested.log" 2>&1; then
    echo "SABOTAGE NOT CAUGHT: gate stayed GREEN with dropped nested parent links"
    exit 3
  fi
  echo "SABOTAGE PROVEN: dropped nested Lua function parent link failed the client gate ($(tail -1 "$TMP/sab_nested.log"))"
  echo "SABOTAGE PROVEN: nested parent sabotage landed and the gate exits non-zero (rc=107)"
  exit 107
fi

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

run_sabotage "hover_wrong_type" "SABOTAGE_LSP_HOVER_TYPE_LANDED" \
  '        let value = format!("{}: {}", ident, ty);' \
  '        let value = format!("{}: u8", ident); // SABOTAGE_LSP_HOVER_TYPE_LANDED'

run_sabotage "nested_function_parent_link" "SABOTAGE_LSP_NESTED_PARENT_LANDED" \
  "                kids.entry(pid).or_default().push(m.id);" \
  "                let _ = pid; // SABOTAGE_LSP_NESTED_PARENT_LANDED
                roots.push(m.id);"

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
