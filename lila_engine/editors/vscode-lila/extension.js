'use strict';

// Plain CommonJS VS Code client for `lilac lsp --stdio`.
// Uses only Node built-ins and the `vscode` module; no bundled language client.

const vscode = require('vscode');
const cp = require('child_process');

const SELECTOR = [{ language: 'lila' }, { language: 'lua' }];
const SOURCE_EXTS = ['.lila', '.lua'];

let proc = null;
let nextId = 1;
let pending = new Map();
let recvBuf = Buffer.alloc(0);
let ready = Promise.resolve();
let diagnostics = null;
let output = null;

function uriPath(uri) {
  try {
    return uri.fsPath || uri.path || String(uri);
  } catch (_) {
    return String(uri);
  }
}

function isSourceDoc(doc) {
  if (!doc || !doc.uri) return false;
  const p = uriPath(doc.uri).toLowerCase();
  return SOURCE_EXTS.some((ext) => p.endsWith(ext)) ||
    doc.languageId === 'lila' || doc.languageId === 'lua';
}

function log(line) {
  if (output) output.appendLine(String(line));
}

function sendRaw(obj) {
  if (!proc || !proc.stdin || proc.killed) return;
  const body = Buffer.from(JSON.stringify(obj), 'utf8');
  proc.stdin.write(`Content-Length: ${body.length}\r\n\r\n`);
  proc.stdin.write(body);
}

function request(method, params) {
  return new Promise((resolve, reject) => {
    if (!proc || !proc.stdin || proc.killed) {
      reject(new Error('lila lsp server is not running'));
      return;
    }
    const id = nextId++;
    pending.set(id, { resolve, reject });
    sendRaw({ jsonrpc: '2.0', id, method, params });
  });
}

function notify(method, params) {
  sendRaw({ jsonrpc: '2.0', method, params });
}

function toRange(r) {
  return new vscode.Range(
    new vscode.Position(r.start.line, r.start.character),
    new vscode.Position(r.end.line, r.end.character)
  );
}

// LSP SymbolKind values are 1..26; VS Code SymbolKind values are 0..25.
function toSymbolKind(kind) {
  if (typeof kind === 'number' && kind >= 1 && kind <= 26) return kind - 1;
  return vscode.SymbolKind.Variable;
}

function toDocumentSymbol(s) {
  const sym = new vscode.DocumentSymbol(
    s.name,
    s.detail || '',
    toSymbolKind(s.kind),
    toRange(s.range),
    toRange(s.selectionRange)
  );
  if (Array.isArray(s.children) && s.children.length) {
    sym.children = s.children.map(toDocumentSymbol);
  }
  return sym;
}

// D1a completion items use LSP symbol kinds for outline entries and kind 6
// for scope locals. Map both to VS Code's 0-based CompletionItemKind.
function toCompletionKind(kind) {
  switch (kind) {
    case 2:
    case 3: return vscode.CompletionItemKind.Module;
    case 6: return vscode.CompletionItemKind.Variable;
    case 8: return vscode.CompletionItemKind.Field;
    case 10: return vscode.CompletionItemKind.Enum;
    case 12: return vscode.CompletionItemKind.Function;
    case 13: return vscode.CompletionItemKind.Variable;
    case 14: return vscode.CompletionItemKind.Constant;
    case 22: return vscode.CompletionItemKind.EnumMember;
    case 23: return vscode.CompletionItemKind.Struct;
    default: return vscode.CompletionItemKind.Text;
  }
}

function handleMessage(msg) {
  if (!msg || typeof msg !== 'object') return;
  if (Object.prototype.hasOwnProperty.call(msg, 'id') && (Object.prototype.hasOwnProperty.call(msg, 'result') || msg.error)) {
    const p = pending.get(msg.id);
    if (!p) return;
    pending.delete(msg.id);
    if (msg.error) p.reject(new Error(msg.error.message || 'LSP error'));
    else p.resolve(msg.result);
    return;
  }
  if (msg.method === 'textDocument/publishDiagnostics' && msg.params) {
    const uri = vscode.Uri.parse(msg.params.uri);
    const list = (msg.params.diagnostics || []).map((d) => {
      const diag = new vscode.Diagnostic(
        toRange(d.range),
        d.message || '',
        vscode.DiagnosticSeverity.Error
      );
      diag.source = d.source || 'lila';
      if (d.code !== undefined) diag.code = d.code;
      return diag;
    });
    if (diagnostics) diagnostics.set(uri, list);
  }
}

function onStdout(chunk) {
  recvBuf = Buffer.concat([recvBuf, chunk]);
  for (;;) {
    const sep = recvBuf.indexOf('\r\n\r\n');
    if (sep < 0) return;
    const header = recvBuf.slice(0, sep).toString('ascii');
    let len = -1;
    for (const line of header.split('\r\n')) {
      const idx = line.indexOf(':');
      if (idx > 0 && line.slice(0, idx).trim().toLowerCase() === 'content-length') {
        const n = parseInt(line.slice(idx + 1).trim(), 10);
        if (Number.isFinite(n) && n >= 0) len = n;
      }
    }
    if (len < 0) {
      recvBuf = recvBuf.slice(sep + 4);
      continue;
    }
    if (recvBuf.length < sep + 4 + len) return;
    const body = recvBuf.slice(sep + 4, sep + 4 + len).toString('utf8');
    recvBuf = recvBuf.slice(sep + 4 + len);
    try {
      handleMessage(JSON.parse(body));
    } catch (e) {
      log(`lila lsp: bad JSON from server: ${e.message}`);
    }
  }
}

function rejectPending(err) {
  for (const [, p] of pending) p.reject(err);
  pending.clear();
}

function stopServer() {
  if (proc) {
    const old = proc;
    proc = null;
    try { old.kill(); } catch (_) { /* ignore */ }
  }
  rejectPending(new Error('lila lsp server stopped'));
  recvBuf = Buffer.alloc(0);
  if (diagnostics) diagnostics.clear();
}

function startServer(context) {
  const cfg = vscode.workspace.getConfiguration('lila');
  const lilacPath = cfg.get('lilacPath', 'lilac') || 'lilac';
  const cwd = (vscode.workspace.workspaceFolders && vscode.workspace.workspaceFolders.length)
    ? vscode.workspace.workspaceFolders[0].uri.fsPath
    : undefined;
  log(`starting: ${lilacPath} lsp --stdio`);
  const child = cp.spawn(lilacPath, ['lsp', '--stdio'], { cwd, stdio: ['pipe', 'pipe', 'pipe'] });
  proc = child;
  recvBuf = Buffer.alloc(0);
  child.stdout.on('data', onStdout);
  child.stderr.on('data', (d) => log(d.toString('utf8').replace(/\s+$/, '')));
  child.on('error', (e) => {
    log(`spawn error: ${e.message}`);
    vscode.window.showErrorMessage(`Lila LSP: cannot start '${lilacPath}': ${e.message}`);
    if (proc === child) rejectPending(new Error(e.message));
  });
  child.on('exit', (code, sig) => {
    log(`server exited code=${code} signal=${sig}`);
    if (proc === child) {
      proc = null;
      rejectPending(new Error(`lila lsp exited (${code})`));
    }
  });
  ready = request('initialize', {
    processId: process.pid,
    rootUri: cwd ? vscode.Uri.file(cwd).toString() : null,
    capabilities: {
      textDocument: {
        synchronization: { dynamicRegistration: false },
        documentSymbol: { dynamicRegistration: false },
        definition: { dynamicRegistration: false },
        hover: { dynamicRegistration: false, contentFormat: ['markdown', 'plaintext'] },
        completion: { dynamicRegistration: false, completionItem: { snippetSupport: false } }
      }
    }
  }).then(() => {
    notify('initialized', {});
  }).catch((e) => {
    log(`initialize failed: ${e.message}`);
  });
  // Re-open documents that were already open before a restart.
  for (const doc of vscode.workspace.textDocuments) {
    if (isSourceDoc(doc)) openDoc(doc);
  }
}

function openDoc(doc) {
  const uri = doc.uri.toString();
  ready.then(() => {
    notify('textDocument/didOpen', {
      textDocument: {
        uri,
        languageId: doc.languageId || 'lila',
        version: doc.version,
        text: doc.getText()
      }
    });
  });
}

function activate(context) {
  diagnostics = vscode.languages.createDiagnosticCollection('lila');
  output = vscode.window.createOutputChannel('Lila LSP');
  context.subscriptions.push(diagnostics, output);

  startServer(context);

  context.subscriptions.push(
    vscode.workspace.onDidOpenTextDocument((doc) => {
      if (isSourceDoc(doc)) openDoc(doc);
    }),
    vscode.workspace.onDidChangeTextDocument((ev) => {
      const doc = ev.document;
      if (!isSourceDoc(doc)) return;
      ready.then(() => {
        notify('textDocument/didChange', {
          textDocument: { uri: doc.uri.toString(), version: doc.version },
          contentChanges: [{ text: doc.getText() }]
        });
      });
    }),
    vscode.workspace.onDidCloseTextDocument((doc) => {
      if (!isSourceDoc(doc)) return;
      const uri = doc.uri.toString();
      ready.then(() => {
        notify('textDocument/didClose', { textDocument: { uri } });
      });
      if (diagnostics) diagnostics.delete(doc.uri);
    }),
    vscode.languages.registerDocumentSymbolProvider(SELECTOR, {
      async provideDocumentSymbols(doc) {
        await ready;
        const res = await request('textDocument/documentSymbol', {
          textDocument: { uri: doc.uri.toString() }
        });
        if (!Array.isArray(res)) return [];
        return res.map(toDocumentSymbol);
      }
    }),
    vscode.languages.registerDefinitionProvider(SELECTOR, {
      async provideDefinition(doc, position) {
        await ready;
        const res = await request('textDocument/definition', {
          textDocument: { uri: doc.uri.toString() },
          position: { line: position.line, character: position.character }
        });
        if (!res || !res.uri || !res.range) return null;
        return new vscode.Location(vscode.Uri.parse(res.uri), toRange(res.range));
      }
    }),
    vscode.languages.registerHoverProvider(SELECTOR, {
      async provideHover(doc, position) {
        await ready;
        const res = await request('textDocument/hover', {
          textDocument: { uri: doc.uri.toString() },
          position: { line: position.line, character: position.character }
        });
        if (!res || !res.contents) return null;
        const value = typeof res.contents === 'string' ? res.contents : (res.contents.value || '');
        const range = res.range ? toRange(res.range) : undefined;
        return new vscode.Hover(new vscode.MarkdownString(value), range);
      }
    }),
    vscode.languages.registerCompletionItemProvider(SELECTOR, {
      async provideCompletionItems(doc, position) {
        await ready;
        const res = await request('textDocument/completion', {
          textDocument: { uri: doc.uri.toString() },
          position: { line: position.line, character: position.character }
        });
        if (!Array.isArray(res)) return [];
        return res.map((item) => {
          const ci = new vscode.CompletionItem(item.label || '', toCompletionKind(item.kind));
          if (item.detail !== undefined && item.detail !== null) ci.detail = String(item.detail);
          return ci;
        });
      }
    }, '.', ':'),
    vscode.commands.registerCommand('lila.restartServer', () => {
      stopServer();
      startServer(context);
      vscode.window.showInformationMessage('Lila language server restarted.');
    })
  );
}

function deactivate() {
  stopServer();
  if (diagnostics) {
    diagnostics.dispose();
    diagnostics = null;
  }
}

module.exports = { activate, deactivate };
