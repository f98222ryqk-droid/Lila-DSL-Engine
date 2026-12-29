#!/usr/bin/env node
// C4 headless harness: runs the real editors/vscode-lila/extension.js client
// code against the real `lilac lsp --stdio` server.
//
// This is NOT real VS Code. The `vscode` API is mocked with plain Node
// objects that implement only what extension.js uses: Uri, Position, Range,
// Location, Diagnostic, DocumentSymbol, Hover, MarkdownString, CompletionItem,
// SymbolKind, CompletionItemKind, workspace events/configuration, diagnostic
// collection, output channel and provider/command registration. The extension
// itself is loaded unchanged, spawns the real server with child_process, and
// speaks real Content-Length JSON-RPC frames.
//
// Usage: node scripts/c4_vscode_lsp_harness.mjs <lilac path> <workspace dir>

import fs from 'node:fs';
import Module from 'node:module';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath, pathToFileURL } from 'node:url';

const require = createRequire(import.meta.url);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const EXTENSION = path.resolve(HERE, '../editors/vscode-lila/extension.js');

const LILAC = process.argv[2];
const WORKSPACE = path.resolve(process.argv[3] || '.');
if (!LILAC || !fs.existsSync(LILAC)) {
  console.error('usage: c4_vscode_lsp_harness.mjs <lilac path> <workspace dir>');
  process.exit(2);
}

let pass = 0;
let failed = 0;
function ok(name) {
  pass++;
  console.log(`PASS: ${name}`);
}
function fail(name, detail) {
  failed++;
  console.log(`FAIL: ${name}`);
  if (detail) console.log(`  ${String(detail).split('\n').join('\n  ')}`);
}
function check(name, fn) {
  try {
    const r = fn();
    if (r === false) throw new Error('returned false');
    ok(name);
  } catch (e) {
    fail(name, e && e.stack ? e.stack : e);
  }
}
function eq(actual, expected, label) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a !== e) throw new Error(`${label || 'value'} mismatch:\n  actual:   ${a}\n  expected: ${e}`);
}
async function withTimeout(p, ms, label) {
  let t;
  try {
    return await Promise.race([
      p,
      new Promise((_, rej) => {
        t = setTimeout(() => rej(new Error(`timeout after ${ms} ms: ${label}`)), ms);
      }),
    ]);
  } finally {
    clearTimeout(t);
  }
}
async function waitFor(fn, ms, label) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    if (fn()) return;
    await new Promise((r) => setTimeout(r, 10));
  }
  throw new Error(`timeout after ${ms} ms waiting for ${label}`);
}

// ---------------------------------------------------------------------------
// Mock vscode API (only the surface extension.js uses).
// ---------------------------------------------------------------------------
function enumObj(names) {
  const o = {};
  names.forEach((n, i) => { o[n] = i; });
  return o;
}

class Position {
  constructor(line, character) { this.line = line; this.character = character; }
}
class Range {
  constructor(start, end) { this.start = start; this.end = end; }
}
class Location {
  constructor(uri, range) { this.uri = uri; this.range = range; }
}
class MarkdownString {
  constructor(value = '') { this.value = String(value); }
}
class Hover {
  constructor(contents, range) { this.contents = contents; this.range = range; }
}
class CompletionItem {
  constructor(label, kind) { this.label = label; this.kind = kind; this.detail = undefined; }
}
class DocumentSymbol {
  constructor(name, detail, kind, range, selectionRange) {
    this.name = name;
    this.detail = detail;
    this.kind = kind;
    this.range = range;
    this.selectionRange = selectionRange;
    this.children = [];
  }
}
class Diagnostic {
  constructor(range, message, severity) {
    this.range = range;
    this.message = message;
    this.severity = severity;
  }
}
class Uri {
  constructor(fsPath, raw) {
    this.fsPath = fsPath;
    this.path = fsPath;
    this.scheme = 'file';
    this._raw = raw || pathToFileURL(fsPath).href;
  }
  toString() { return this._raw; }
  static file(fsPath) { return new Uri(fsPath, pathToFileURL(fsPath).href); }
  static parse(raw) {
    let fsPath = raw;
    try { fsPath = fileURLToPath(raw); } catch (_) { /* keep raw */ }
    return new Uri(fsPath, raw);
  }
}

const SymbolKind = enumObj([
  'File', 'Module', 'Namespace', 'Package', 'Class', 'Method', 'Property',
  'Field', 'Constructor', 'Enum', 'Interface', 'Function', 'Variable',
  'Constant', 'String', 'Number', 'Boolean', 'Array', 'Object', 'Key',
  'Null', 'EnumMember', 'Struct', 'Event', 'Operator', 'TypeParameter',
]);
const CompletionItemKind = enumObj([
  'Text', 'Method', 'Function', 'Constructor', 'Field', 'Variable', 'Class',
  'Interface', 'Module', 'Property', 'Unit', 'Value', 'Enum', 'Keyword',
  'Snippet', 'Color', 'File', 'Reference', 'Folder', 'EnumMember', 'Constant',
  'Struct', 'Event', 'Operator', 'TypeParameter', 'User', 'Issue',
]);

const diagMap = new Map();
const diagnosticsCollection = {
  set(uri, list) { diagMap.set(uri.toString(), list); },
  delete(uri) { diagMap.delete(uri.toString()); },
  clear() { diagMap.clear(); },
  dispose() {},
};
const outputLines = [];
const providers = {};
const commandMap = {};
const providerSelectors = {};
const errorMessages = [];
const infoMessages = [];

function makeEvent() {
  const listeners = [];
  return {
    on(cb) { listeners.push(cb); return { dispose() {} }; },
    fire(...args) { for (const cb of listeners.slice()) cb(...args); },
  };
}
const onOpen = makeEvent();
const onChange = makeEvent();
const onClose = makeEvent();

function registerProvider(kind, name) {
  return (selector, provider) => {
    providers[kind] = provider;
    providerSelectors[kind] = selector;
    return { dispose() { if (providers[kind] === provider) delete providers[kind]; } };
  };
}

const mockVscode = {
  Uri, Position, Range, Location, MarkdownString, Hover, CompletionItem,
  DocumentSymbol, Diagnostic, SymbolKind, CompletionItemKind,
  DiagnosticSeverity: { Error: 0, Warning: 1, Information: 2, Hint: 3 },
  workspace: {
    workspaceFolders: [{ uri: Uri.file(WORKSPACE) }],
    textDocuments: [],
    getConfiguration: () => ({
      get(key, def) { return key === 'lilacPath' ? LILAC : def; },
    }),
    onDidOpenTextDocument: (cb) => onOpen.on(cb),
    onDidChangeTextDocument: (cb) => onChange.on(cb),
    onDidCloseTextDocument: (cb) => onClose.on(cb),
  },
  languages: {
    createDiagnosticCollection: () => diagnosticsCollection,
    registerDocumentSymbolProvider: registerProvider('symbol', 'symbol'),
    registerDefinitionProvider: registerProvider('definition', 'definition'),
    registerHoverProvider: registerProvider('hover', 'hover'),
    registerCompletionItemProvider: registerProvider('completion', 'completion'),
  },
  window: {
    createOutputChannel: () => ({ appendLine(line) { outputLines.push(String(line)); }, dispose() {} }),
    showErrorMessage(msg) { errorMessages.push(String(msg)); },
    showInformationMessage(msg) { infoMessages.push(String(msg)); },
  },
  commands: {
    registerCommand(id, cb) { commandMap[id] = cb; return { dispose() {} }; },
  },
};

// Intercept require('vscode') before loading extension.js.
const originalLoad = Module._load;
Module._load = function (request, parent, isMain) {
  if (request === 'vscode') return mockVscode;
  return originalLoad.call(this, request, parent, isMain);
};

// Capture the server child process, raw stdout/stderr and outbound stdin frames.
const cp = require('node:child_process');
const realSpawn = cp.spawn.bind(cp);
const captured = { proc: null, spawnArgs: null, stdoutChunks: [], stderrChunks: [], stdinChunks: [] };
cp.spawn = (...args) => {
  const child = realSpawn(...args);
  captured.proc = child;
  captured.spawnArgs = args;
  child.stdout.on('data', (c) => captured.stdoutChunks.push(Buffer.from(c)));
  child.stderr.on('data', (c) => captured.stderrChunks.push(Buffer.from(c)));
  const realWrite = child.stdin.write.bind(child.stdin);
  child.stdin.write = (data, ...rest) => {
    try { captured.stdinChunks.push(Buffer.from(data)); } catch (_) { /* ignore */ }
    return realWrite(data, ...rest);
  };
  return child;
};

function rawStdout() { return Buffer.concat(captured.stdoutChunks).toString('utf8'); }
function rawStderr() { return Buffer.concat(captured.stderrChunks).toString('utf8'); }
function rawStdin() { return Buffer.concat(captured.stdinChunks).toString('utf8'); }

// Parse Content-Length framed stream; reject any stray bytes.
function parseFrames(buf) {
  const frames = [];
  let p = 0;
  while (p < buf.length) {
    const sep = buf.indexOf('\r\n\r\n', p);
    if (sep < 0) throw new Error(`stdout has trailing non-frame bytes at ${p}: ${JSON.stringify(buf.slice(p, p + 80))}`);
    const header = buf.slice(p, sep).toString('ascii');
    const m = /^Content-Length: (\d+)$/m.exec(header);
    if (!m) throw new Error(`bad stdout header: ${JSON.stringify(header)}`);
    const len = Number(m[1]);
    const start = sep + 4;
    if (start + len > buf.length) throw new Error('truncated stdout frame');
    const body = buf.slice(start, start + len).toString('utf8');
    frames.push(JSON.parse(body));
    p = start + len;
    if (buf.slice(p, p + 2).toString('ascii') === '\r\n') p += 2;
  }
  return frames;
}

function docFor(rel, languageId) {
  const full = path.join(WORKSPACE, rel);
  const text = fs.readFileSync(full, 'utf8');
  return { uri: Uri.file(full), languageId, version: 1, getText: () => text, fileName: full };
}
async function openDoc(rel, languageId, expectDiagCount = 0, expectCode = null) {
  const doc = docFor(rel, languageId);
  mockVscode.workspace.textDocuments.push(doc);
  onOpen.fire(doc);
  await waitFor(() => diagMap.has(doc.uri.toString()), 10000, `diagnostics for ${rel}`);
  const diags = diagMap.get(doc.uri.toString());
  if (!Array.isArray(diags) || diags.length !== expectDiagCount) {
    throw new Error(`expected ${expectDiagCount} diagnostics for ${rel}, got ${JSON.stringify(diags)}`);
  }
  if (expectCode && diags[0].code !== expectCode) {
    throw new Error(`expected diagnostic ${expectCode} for ${rel}, got ${JSON.stringify(diags)}`);
  }
  return doc;
}
function rng(sl, sc, el, ec) {
  return { start: { line: sl, character: sc }, end: { line: el, character: ec } };
}
function rangeObj(r) {
  return rng(r.start.line, r.start.character, r.end.line, r.end.character);
}
function symTuple(s) {
  return {
    name: s.name,
    kind: s.kind,
    range: rangeObj(s.range),
    selectionRange: rangeObj(s.selectionRange),
    children: s.children.map(symTuple),
  };
}
function hoverValue(h) {
  if (!h) return null;
  const c = h.contents;
  return typeof c === 'string' ? c : (c && c.value !== undefined ? c.value : String(c));
}

async function main() {
  if (!fs.existsSync(EXTENSION)) throw new Error(`missing extension at ${EXTENSION}`);
  const ext = require(EXTENSION);
  const context = { subscriptions: [] };
  await withTimeout(Promise.resolve(ext.activate(context)), 5000, 'activate');
  await waitFor(() => captured.proc && captured.spawnArgs, 5000, 'extension spawn');
  ok('extension.js activated and spawned the language server');

  check('extension spawns exactly `lilac lsp --stdio` with workspace cwd', () => {
    eq(captured.spawnArgs[0], LILAC, 'spawn command');
    eq(captured.spawnArgs[1], ['lsp', '--stdio'], 'spawn args');
    eq(captured.spawnArgs[2].cwd, WORKSPACE, 'spawn cwd');
  });

  check('extension registers documentSymbol, definition, hover and completion providers for lila and lua', () => {
    for (const k of ['symbol', 'definition', 'hover', 'completion']) {
      if (!providers[k]) throw new Error(`missing ${k} provider`);
      eq(providerSelectors[k], [{ language: 'lila' }, { language: 'lua' }], `${k} selector`);
    }
  });

  // Open project files: the real extension sends didOpen and receives diagnostics.
  const docA = await openDoc('proj_a.lila', 'lila');
  const docB = await openDoc('proj_b.lila', 'lila');
  ok('real extension opened proj_a.lila and proj_b.lila and consumed empty diagnostics');

  check('initialize request declares hover and completion client capabilities', () => {
    const frames = parseFrames(Buffer.from(rawStdin(), 'utf8'));
    const init = frames.find((f) => f.method === 'initialize');
    if (!init) throw new Error('no initialize request sent');
    eq(init.params.capabilities.textDocument.hover, { dynamicRegistration: false, contentFormat: ['markdown', 'plaintext'] }, 'hover capability');
    eq(init.params.capabilities.textDocument.completion, { dynamicRegistration: false, completionItem: { snippetSupport: false } }, 'completion capability');
  });

  // ---- 1. nested document symbols (Lila struct fields + namespace members)
  const syms = await withTimeout(
    providers.symbol.provideDocumentSymbols(docA), 10000, 'documentSymbol proj_a');
  check('documentSymbol nested: struct Panel fields w/h and namespace mathx member twice with VS Code kinds/ranges', () => {
    eq(syms.map((s) => s.name), ['score', 'Panel', 'mathx', 'helper', 'init'], 'top-level names');
    eq(symTuple(syms.find((s) => s.name === 'Panel')), {
      name: 'Panel', kind: SymbolKind.Struct,
      range: rng(4, 0, 4, 29), selectionRange: rng(4, 7, 4, 12),
      children: [
        { name: 'w', kind: SymbolKind.Field, range: rng(4, 15, 4, 20), selectionRange: rng(4, 15, 4, 16), children: [] },
        { name: 'h', kind: SymbolKind.Field, range: rng(4, 22, 4, 27), selectionRange: rng(4, 22, 4, 23), children: [] },
      ],
    }, 'Panel');
    eq(symTuple(syms.find((s) => s.name === 'mathx')), {
      name: 'mathx', kind: SymbolKind.Module,
      range: rng(5, 0, 9, 1), selectionRange: rng(5, 10, 5, 15),
      children: [
        { name: 'twice', kind: SymbolKind.Function, range: rng(6, 2, 8, 3), selectionRange: rng(6, 5, 6, 10), children: [] },
      ],
    }, 'mathx');
    eq(syms.find((s) => s.name === 'helper').children, [], 'helper children');
    eq(syms.find((s) => s.name === 'init').children, [], 'init children');
  });

  // ---- 2. cross-file definition
  const defCross = await withTimeout(
    providers.definition.provideDefinition(docA, new Position(16, 12)), 10000, 'definition cross-file');
  check('definition cross-file: remote_fn in proj_a resolves to proj_b declaration with exact uri/range', () => {
    if (!defCross) throw new Error('definition returned null');
    eq(defCross.uri.toString(), docB.uri.toString(), 'target uri');
    eq(rangeObj(defCross.range), rng(0, 0, 2, 1), 'target range');
  });

  // ---- 3. hover: function signature, inferred local, field, cross-file
  const hvHelper = await withTimeout(
    providers.hover.provideHover(docA, new Position(15, 12)), 10000, 'hover helper');
  check('hover: helper call shows `fn helper(x: fixed) -> fixed` with exact range', () => {
    eq(hoverValue(hvHelper), 'fn helper(x: fixed) -> fixed', 'hover value');
    eq(rangeObj(hvHelper.range), rng(15, 10, 15, 16), 'hover range');
  });
  const hvLocal = await withTimeout(
    providers.hover.provideHover(docA, new Position(16, 24)), 10000, 'hover local_delta');
  check('hover: local_delta use shows inferred `local_delta: fixed` with exact range', () => {
    eq(hoverValue(hvLocal), 'local_delta: fixed', 'hover value');
    eq(rangeObj(hvLocal.range), rng(16, 20, 16, 31), 'hover range');
  });
  const hvField = await withTimeout(
    providers.hover.provideHover(docA, new Position(4, 15)), 10000, 'hover field w');
  check('hover: struct field w shows `w: u8` with exact range', () => {
    eq(hoverValue(hvField), 'w: u8', 'hover value');
    eq(rangeObj(hvField.range), rng(4, 15, 4, 16), 'hover range');
  });
  const hvRemote = await withTimeout(
    providers.hover.provideHover(docA, new Position(16, 12)), 10000, 'hover remote_fn');
  check('hover cross-file: remote_fn shows `fn remote_fn(v: fixed) -> fixed` with exact range', () => {
    eq(hoverValue(hvRemote), 'fn remote_fn(v: fixed) -> fixed', 'hover value');
    eq(rangeObj(hvRemote.range), rng(16, 10, 16, 19), 'hover range');
  });

  // ---- 4. completion: exact sorted names, mapped kinds, details
  const compA = await withTimeout(
    providers.completion.provideCompletionItems(docA, new Position(16, 4)), 10000, 'completion proj_a');
  check('completion: exact sorted labels/kinds/details from scope + current and other project files', () => {
    eq(compA.map((i) => i.label), ['Panel', 'h', 'helper', 'init', 'local_delta', 'mathx', 'remote_fn', 'score', 'twice', 'w'], 'labels');
    eq(compA.map((i) => [i.label, i.kind, i.detail === undefined ? null : i.detail]), [
      ['Panel', CompletionItemKind.Struct, null],
      ['h', CompletionItemKind.Field, null],
      ['helper', CompletionItemKind.Function, null],
      ['init', CompletionItemKind.Function, null],
      ['local_delta', CompletionItemKind.Variable, 'fixed'],
      ['mathx', CompletionItemKind.Module, null],
      ['remote_fn', CompletionItemKind.Function, null],
      ['score', CompletionItemKind.Variable, null],
      ['twice', CompletionItemKind.Function, null],
      ['w', CompletionItemKind.Field, null],
    ], 'items');
    for (let i = 1; i < compA.length; i++) {
      if (!(compA[i - 1].label <= compA[i].label)) throw new Error('completion is not sorted');
    }
  });

  // ---- Lua cases: hover signature/local, completion, nested-ish document symbols and definition
  const docLua = await openDoc('lua_hover/hover.lua', 'lua');
  const luaSyms = await withTimeout(
    providers.symbol.provideDocumentSymbols(docLua), 10000, 'documentSymbol lua');
  check('Lua documentSymbol: triple function exact VS Code range/kind', () => {
    eq(luaSyms.map(symTuple), [{
      name: 'triple', kind: SymbolKind.Function,
      range: rng(0, 0, 3, 3), selectionRange: rng(0, 9, 0, 15), children: [],
    }], 'Lua symbols');
  });
  const hvLuaFn = await withTimeout(
    providers.hover.provideHover(docLua, new Position(0, 10)), 10000, 'hover lua triple');
  check('Lua hover: triple signature with exact range', () => {
    eq(hoverValue(hvLuaFn), 'function triple(v: number(f32)) -> number(f32)', 'hover value');
    eq(rangeObj(hvLuaFn.range), rng(0, 9, 0, 15), 'hover range');
  });
  const hvLuaLocal = await withTimeout(
    providers.hover.provideHover(docLua, new Position(2, 10)), 10000, 'hover lua result');
  check('Lua hover: local result type with exact range', () => {
    eq(hoverValue(hvLuaLocal), 'result: number(f32)', 'hover value');
    eq(rangeObj(hvLuaLocal.range), rng(2, 9, 2, 15), 'hover range');
  });
  const compLua = await withTimeout(
    providers.completion.provideCompletionItems(docLua, new Position(2, 2)), 10000, 'completion lua');
  check('Lua completion: exact sorted labels/kinds/details', () => {
    eq(compLua.map((i) => [i.label, i.kind, i.detail === undefined ? null : i.detail]), [
      ['result', CompletionItemKind.Variable, 'number(f32)'],
      ['triple', CompletionItemKind.Function, null],
      ['v', CompletionItemKind.Variable, 'number(f32)'],
    ], 'Lua completion');
  });
  // The real Lua front-end diagnoses an undefined function per file (it does
  // not use the LSP project scan); definition still resolves cross-file below.
  const docLuaCall = await openDoc('lua_def/use.lua', 'lua', 1, 'E_LUA_UNDEFINED');
  const defLua = await withTimeout(
    providers.definition.provideDefinition(docLuaCall, new Position(1, 12)), 10000, 'definition lua cross-file');
  check('Lua cross-file definition: lua_add call resolves to lib.lua declaration', () => {
    if (!defLua) throw new Error('Lua definition returned null');
    const libUri = Uri.file(path.join(WORKSPACE, 'lua_def/lib.lua')).toString();
    eq(defLua.uri.toString(), libUri, 'Lua target uri');
    eq(rangeObj(defLua.range), rng(0, 0, 2, 3), 'Lua target range');
  });

  // ---- negative cases: one per feature
  const docBlank = await openDoc('empty/blank.lila', 'lila');
  const blankSyms = await withTimeout(
    providers.symbol.provideDocumentSymbols(docBlank), 10000, 'documentSymbol blank');
  check('negative nested symbols: empty file returns no symbols', () => {
    eq(blankSyms, [], 'blank symbols');
  });
  const blankComp = await withTimeout(
    providers.completion.provideCompletionItems(docBlank, new Position(0, 0)), 10000, 'completion blank');
  check('negative completion: isolated empty file returns no items', () => {
    eq(blankComp, [], 'blank completion');
  });
  const docUnknown = await openDoc('neg/unknown.lila', 'lila');
  const hvUnknown = await withTimeout(
    providers.hover.provideHover(docUnknown, new Position(1, 14)), 10000, 'hover unknown');
  check('negative hover: unknown name returns empty (null)', () => {
    eq(hvUnknown, null, 'hover unknown');
  });
  const defUnknown = await withTimeout(
    providers.definition.provideDefinition(docUnknown, new Position(1, 14)), 10000, 'definition unknown');
  check('negative definition: unknown name returns empty (null)', () => {
    eq(defUnknown, null, 'definition unknown');
  });

  // ---- bad request on the same server: stays up, no crash, no extra stdout
  const child = captured.proc;
  const beforeRaw = rawStdout();
  child.stdin.write('Content-Length: 4\r\n\r\n{bad');
  await waitFor(() => rawStdout().includes('E_LSP_BAD_JSON'), 5000, 'E_LSP_BAD_JSON response');
  const badMethodBody = Buffer.from('{"jsonrpc":"2.0","id":900001,"method":"nope/method","params":{}}', 'utf8');
  child.stdin.write(Buffer.concat([
    Buffer.from(`Content-Length: ${badMethodBody.length}\r\n\r\n`, 'ascii'),
    badMethodBody,
  ]));
  await waitFor(() => rawStdout().includes('E_LSP_UNKNOWN_METHOD'), 5000, 'E_LSP_UNKNOWN_METHOD response');
  const hvAfterBad = await withTimeout(
    providers.hover.provideHover(docA, new Position(15, 12)), 10000, 'hover after bad request');
  check('bad request: server stays up, same server answers valid hover again, no panic/exit', () => {
    if (rawStdout() === beforeRaw) throw new Error('no bad-request error frames observed');
    if (child.exitCode !== null) throw new Error(`server exited with ${child.exitCode}`);
    if (rawStderr().includes('panicked')) throw new Error('server panicked on stderr');
    eq(hoverValue(hvAfterBad), 'fn helper(x: fixed) -> fixed', 'hover after bad request');
  });
  await new Promise((r) => setTimeout(r, 50));
  check('bad request: stdout contains only valid Content-Length JSON-RPC frames (no extra output)', () => {
    const frames = parseFrames(Buffer.from(rawStdout(), 'utf8'));
    if (!frames.some((f) => f.error && String(f.error.message).includes('E_LSP_BAD_JSON'))) throw new Error('missing E_LSP_BAD_JSON frame');
    if (!frames.some((f) => f.error && String(f.error.message).includes('E_LSP_UNKNOWN_METHOD'))) throw new Error('missing E_LSP_UNKNOWN_METHOD frame');
    for (const f of frames) {
      if (f.jsonrpc !== '2.0') throw new Error(`frame without jsonrpc 2.0: ${JSON.stringify(f)}`);
    }
    const raw = rawStdout();
    if (raw.includes('E_LSP_BAD_JSON') === false) throw new Error('server stopped after bad request');
  });

  // Shutdown through the real client: deactivate kills the server.
  ext.deactivate();
  await waitFor(() => captured.proc.exitCode !== null || captured.proc.signalCode !== null, 5000, 'server exit on deactivate');
  ok('extension deactivate stopped the server');

  // Re-parse raw stdout once more after shutdown to ensure no extra bytes appeared.
  check('final stdout audit: every byte is a valid JSON-RPC frame', () => {
    parseFrames(Buffer.from(rawStdout(), 'utf8'));
  });
}

try {
  await main();
} catch (e) {
  fail('harness exception', e && e.stack ? e.stack : e);
  try {
    const ext = require(EXTENSION);
    ext.deactivate();
  } catch (_) { /* ignore */ }
  if (captured.proc && captured.proc.exitCode === null) {
    try { captured.proc.kill('SIGKILL'); } catch (_) { /* ignore */ }
  }
}
console.log(`C4_HARNESS PASS=${pass} FAIL=${failed}`);
process.exit(failed === 0 ? 0 : 1);
