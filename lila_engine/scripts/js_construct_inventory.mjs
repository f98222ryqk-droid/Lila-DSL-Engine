#!/usr/bin/env node
// scripts/js_construct_inventory.mjs — Slice A12.1 construct inventory.
//
// Extracts the inline <script> from a page, parses it with the project's
// Acorn front end (bundled with Node, run with --expose-internals), and prints
// exact construct counts grouped by kind. Nothing here lowers code; it is a
// read-only reference table generator for the Rust LILA-SSA front end.
//
// Usage:
//   node --expose-internals scripts/js_construct_inventory.mjs [--html FILE]
//        [--out FILE.md] [--json FILE.json] [--extract FILE.js] [--check FILE.md]
//
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
let acorn;
try {
  acorn = require('internal/deps/acorn/acorn/dist/acorn');
} catch (e) {
  console.error('js_construct_inventory: Acorn not found. Run with: node --expose-internals scripts/js_construct_inventory.mjs ...');
  process.exit(2);
}

const argv = process.argv.slice(2);
let htmlPath = 'demo/turbo_rush/turbo_rush_source.html';
let outPath = null, jsonPath = null, extractPath = null, checkPath = null;
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === '--html') htmlPath = argv[++i];
  else if (a === '--out') outPath = argv[++i];
  else if (a === '--json') jsonPath = argv[++i];
  else if (a === '--extract') extractPath = argv[++i];
  else if (a === '--check') checkPath = argv[++i];
  else if (a === '-h' || a === '--help') {
    console.log('usage: node --expose-internals scripts/js_construct_inventory.mjs [--html FILE] [--out FILE.md] [--json FILE.json] [--extract FILE.js] [--check FILE.md]');
    process.exit(0);
  } else {
    console.error('js_construct_inventory: unknown argument ' + a);
    process.exit(2);
  }
}

const html = fs.readFileSync(htmlPath, 'utf8');
const scriptMatch = /<script\b([^>]*)>([\s\S]*?)<\/script\s*>/i.exec(html);
if (!scriptMatch) {
  console.error('js_construct_inventory: no inline <script> in ' + htmlPath);
  process.exit(1);
}
const script = scriptMatch[2];
if (extractPath) {
  fs.mkdirSync(path.dirname(path.resolve(extractPath)), { recursive: true });
  fs.writeFileSync(extractPath, script);
}
const scriptBytes = Buffer.byteLength(script, 'utf8');
const scriptLines = script.split('\n').length;
const htmlSha = (await import('node:crypto')).createHash('sha256').update(html).digest('hex');

const ast = acorn.parse(script, {
  ecmaVersion: 2022,
  sourceType: 'script',
  allowAwaitOutsideFunction: true,
  locations: true,
});

// ---------------------------------------------------------------- node counts
const nodeTypes = {};
function countNode(n) {
  nodeTypes[n.type] = (nodeTypes[n.type] || 0) + 1;
}
function walk(n) {
  if (!n || typeof n !== 'object') return;
  if (Array.isArray(n)) { n.forEach(walk); return; }
  if (typeof n.type === 'string') countNode(n);
  for (const k in n) {
    if (k === 'loc' || k === 'start' || k === 'end' || k === 'type') continue;
    walk(n[k]);
  }
}
walk(ast);

const getNode = (t) => nodeTypes[t] || 0;

// ---------------------------------------------------------------- requested constructs
const functions = [];
const regexes = [];
const host = {
  document: {}, window: {}, localStorage: {}, performance: {}, Math: {},
};
const hostCounts = { document: 0, window: 0, localStorage: 0, performance: 0, Math: 0 };
const callNames = new Set();
const memberNames = new Set();
let audioRefs = 0;
let canvas2dGetContext = 0;
let webglGetContext = 0;
const webglMethodsUsed = {};
let asyncCount = 0;
let generatorCount = 0;
const varKinds = { var: 0, let: 0, const: 0 };
const varDeclarators = { var: 0, let: 0, const: 0 };
const destructuring = { arrayPatterns: 0, objectPatterns: 0, inDeclarations: 0, inParams: 0, inAssignment: 0 };
const templates = { templateLiterals: 0, templateElements: 0, expressions: 0 };
const control = {
  try: 0, catch: 0, finally: 0, throw: 0, switch: 0, labeled: 0,
  forOf: 0, forIn: 0, for: 0, while: 0, doWhile: 0,
};
const accessors = { getters: 0, setters: 0 };
const misc = { this: 0, newExpressions: 0, optionalChaining: 0, nullishCoalescing: 0 };
const newCallees = {};
let properties = 0;
let objectLiterals = 0;
let arrayLiterals = 0;
let spread = 0;

const WEBGL_METHODS = new Set([
  'getExtension', 'getParameter', 'getShaderPrecisionFormat',
  'createShader', 'shaderSource', 'compileShader', 'deleteShader',
  'getShaderParameter', 'getShaderInfoLog', 'getShaderSource',
  'createProgram', 'attachShader', 'detachShader', 'linkProgram', 'useProgram',
  'deleteProgram', 'getProgramParameter', 'getProgramInfoLog',
  'getAttribLocation', 'bindAttribLocation', 'enableVertexAttribArray',
  'disableVertexAttribArray', 'vertexAttribPointer', 'vertexAttrib1f',
  'vertexAttrib2f', 'vertexAttrib3f', 'vertexAttrib4f', 'vertexAttrib3fv',
  'vertexAttrib4fv', 'getUniformLocation', 'getActiveUniform',
  'getActiveAttrib', 'getUniform', 'uniform1f', 'uniform1i', 'uniform2f',
  'uniform3f', 'uniform4f', 'uniform1fv', 'uniform2fv', 'uniform3fv',
  'uniform4fv', 'uniform1iv', 'uniform2iv', 'uniform3iv', 'uniform4iv',
  'uniformMatrix2fv', 'uniformMatrix3fv', 'uniformMatrix4fv',
  'createBuffer', 'bindBuffer', 'bufferData', 'bufferSubData', 'deleteBuffer',
  'createTexture', 'bindTexture', 'texImage2D', 'texSubImage2D',
  'texParameteri', 'texParameterf', 'generateMipmap', 'activeTexture', 'deleteTexture',
  'createFramebuffer', 'bindFramebuffer', 'framebufferTexture2D',
  'checkFramebufferStatus', 'deleteFramebuffer', 'createRenderbuffer',
  'bindRenderbuffer', 'renderbufferStorage', 'framebufferRenderbuffer',
  'deleteRenderbuffer', 'viewport', 'scissor', 'clear', 'clearColor',
  'clearDepth', 'clearStencil', 'colorMask', 'depthMask', 'depthFunc',
  'depthRange', 'enable', 'disable', 'blendFunc', 'blendFuncSeparate',
  'blendEquation', 'blendColor', 'cullFace', 'frontFace', 'lineWidth',
  'polygonOffset', 'pixelStorei', 'drawArrays', 'drawElements',
  'drawArraysInstanced', 'drawElementsInstanced', 'drawRangeElements',
  'readPixels', 'finish', 'flush', 'getError', 'isContextLost',
  'createVertexArray', 'bindVertexArray', 'deleteVertexArray',
  'vertexAttribDivisor', 'stencilFunc', 'stencilOp', 'stencilMask',
]);
const CANVAS2D_METHODS = new Set([
  'save', 'restore', 'scale', 'rotate', 'translate', 'transform', 'setTransform',
  'resetTransform', 'createLinearGradient', 'createRadialGradient',
  'clearRect', 'fillRect', 'strokeRect', 'beginPath', 'closePath', 'moveTo',
  'lineTo', 'bezierCurveTo', 'quadraticCurveTo', 'arc', 'arcTo', 'ellipse',
  'rect', 'fill', 'stroke', 'clip', 'isPointInPath', 'fillText', 'strokeText',
  'measureText', 'drawImage', 'createImageData', 'getImageData', 'putImageData',
  'globalAlpha', 'globalCompositeOperation', 'drawFocusIfNeeded',
]);

function propName(n) {
  if (!n) return null;
  if (n.type === 'Identifier') return n.name;
  if (n.type === 'Literal') return String(n.value);
  return null;
}
function literalString(n) {
  if (n && n.type === 'Literal' && typeof n.value === 'string') return n.value;
  return null;
}

function walkDetailed(n, parentFnDepth, scopeStack) {
  if (!n || typeof n !== 'object') return;
  if (Array.isArray(n)) { n.forEach((x) => walkDetailed(x, parentFnDepth, scopeStack)); return; }
  const t = n.type;

  if (t === 'Literal') {
    if (n.regex) regexes.push({ line: n.loc.start.line, pattern: n.regex.pattern, flags: n.regex.flags });
    return;
  }
  if (t === 'VariableDeclaration') {
    varKinds[n.kind] = (varKinds[n.kind] || 0) + 1;
    for (const d of n.declarations) {
      varDeclarators[n.kind] = (varDeclarators[n.kind] || 0) + 1;
      if (d.id.type === 'ArrayPattern' || d.id.type === 'ObjectPattern') destructuring.inDeclarations++;
    }
  }
  if (t === 'ArrayPattern') destructuring.arrayPatterns++;
  if (t === 'ObjectPattern') destructuring.objectPatterns++;
  if (t === 'AssignmentExpression') {
    if (n.left.type === 'ArrayPattern' || n.left.type === 'ObjectPattern') destructuring.inAssignment++;
  }
  if (t === 'TemplateLiteral') {
    templates.templateLiterals++;
    templates.templateElements += n.quasis.length;
    templates.expressions += n.expressions.length;
  }
  if (t === 'TryStatement') { control.try++; if (n.finalizer) control.finally++; }
  if (t === 'CatchClause') control.catch++;
  if (t === 'ThrowStatement') control.throw++;
  if (t === 'SwitchStatement') control.switch++;
  if (t === 'LabeledStatement') control.labeled++;
  if (t === 'ForOfStatement') control.forOf++;
  if (t === 'ForInStatement') control.forIn++;
  if (t === 'ForStatement') control.for++;
  if (t === 'WhileStatement') control.while++;
  if (t === 'DoWhileStatement') control.doWhile++;
  if (t === 'ThisExpression') misc.this++;
  if (t === 'NewExpression') {
    misc.newExpressions++;
    let cn = '?';
    if (n.callee.type === 'Identifier') cn = n.callee.name;
    else if (n.callee.type === 'MemberExpression') cn = (propName(n.callee.object) || '?') + '.' + (propName(n.callee.property) || '?');
    newCallees[cn] = (newCallees[cn] || 0) + 1;
  }
  if (t === 'SpreadElement') spread++;
  if (t === 'Property') {
    properties++;
    if (n.kind === 'get') accessors.getters++;
    if (n.kind === 'set') accessors.setters++;
  }
  if (t === 'ObjectExpression') objectLiterals++;
  if (t === 'ArrayExpression') arrayLiterals++;
  if (t === 'ChainExpression') misc.optionalChaining++;
  if ((t === 'MemberExpression' || t === 'CallExpression') && n.optional) misc.optionalChaining++;
  if ((t === 'LogicalExpression' || t === 'BinaryExpression') && n.operator === '??') misc.nullishCoalescing++;

  if (t === 'CallExpression') {
    const c = n.callee;
    if (c.type === 'Identifier') callNames.add(c.name);
    else if (c.type === 'MemberExpression') {
      const pn = propName(c.property);
      const on = propName(c.object);
      if (pn) {
        callNames.add((on || '?') + '.' + pn);
        if (pn === 'getContext') {
          const mode = literalString(n.arguments[0]);
          if (mode === '2d') canvas2dGetContext++;
          else if (mode === 'webgl' || mode === 'webgl2' || mode === 'experimental-webgl') webglGetContext++;
        }
        if (WEBGL_METHODS.has(pn)) webglMethodsUsed[pn] = (webglMethodsUsed[pn] || 0) + 1;
        if (CANVAS2D_METHODS.has(pn) && webglMethodsUsed[pn] === undefined) {
          // counted only when the receiver looks like a 2D context; none in this script
        }
      }
    }
  }
  if (t === 'MemberExpression') {
    const on = propName(n.object);
    const pn = propName(n.property);
    if (pn) memberNames.add((on || '?') + '.' + pn);
    if (n.object.type === 'Identifier' && Object.prototype.hasOwnProperty.call(host, n.object.name)) {
      hostCounts[n.object.name]++;
      if (pn) host[n.object.name][pn] = (host[n.object.name][pn] || 0) + 1;
    }
    if (pn === 'AudioContext' || pn === 'webkitAudioContext') audioRefs++;
  }

  // function tracking / closures
  if (t === 'FunctionDeclaration' || t === 'FunctionExpression' || t === 'ArrowFunctionExpression') {
    functions.push({ type: t, name: n.id ? n.id.name : null, line: n.loc.start.line, async: !!n.async });
    if (n.async) asyncCount++;
    if (n.generator) generatorCount++;
    const ownNames = new Set();
    for (const p of n.params) collectPatternBindings(p, ownNames);
    if (n.id) ownNames.add(n.id.name);
    collectBodyBindings(n.body, ownNames);
    const isNested = scopeStack.length > 0;
    if (isNested) {
      const outer = new Set();
      for (const s of scopeStack) for (const nm of s) outer.add(nm);
      const refs = new Set();
      if (n.body.type === 'BlockStatement') collectRefsStmtList(n.body.body, refs);
      else collectRefsExpr(n.body, refs);
      for (const nm of ownNames) refs.delete(nm);
      let closes = false;
      for (const r of refs) if (outer.has(r)) { closes = true; break; }
      if (closes) closures++;
    }
    const nextStack = scopeStack.concat([ownNames]);
    for (const p of n.params) walkDetailed(p, parentFnDepth + 1, nextStack);
    walkDetailed(n.body, parentFnDepth + 1, nextStack);
    return;
  }

  for (const k in n) {
    if (k === 'loc' || k === 'start' || k === 'end' || k === 'type') continue;
    walkDetailed(n[k], parentFnDepth, scopeStack);
  }
}

let closures = 0;
let nestedFunctions = 0;

function collectPatternBindings(p, out) {
  if (!p) return;
  if (p.type === 'Identifier') out.add(p.name);
  else if (p.type === 'ArrayPattern') p.elements.forEach((e) => collectPatternBindings(e, out));
  else if (p.type === 'ObjectPattern') p.properties.forEach((pr) => collectPatternBindings(pr.value, out));
  else if (p.type === 'AssignmentPattern') collectPatternBindings(p.left, out);
  else if (p.type === 'RestElement') collectPatternBindings(p.argument, out);
}
function collectBodyBindings(node, out) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { node.forEach((x) => collectBodyBindings(x, out)); return; }
  if (node.type === 'FunctionDeclaration') { if (node.id) out.add(node.id.name); return; }
  if (node.type === 'FunctionExpression' || node.type === 'ArrowFunctionExpression') return;
  if (node.type === 'VariableDeclarator') collectPatternBindings(node.id, out);
  if (node.type === 'CatchClause' && node.param) collectPatternBindings(node.param, out);
  for (const k in node) {
    if (k === 'loc' || k === 'start' || k === 'end' || k === 'type') continue;
    collectBodyBindings(node[k], out);
  }
}
function collectRefsStmtList(list, refs) {
  for (const s of list) collectRefsStmt(s, refs);
}
function collectRefsStmt(s, refs) {
  if (!s || typeof s !== 'object') return;
  if (s.type === 'FunctionDeclaration' || s.type === 'FunctionExpression' || s.type === 'ArrowFunctionExpression') return;
  for (const k in s) {
    if (k === 'loc' || k === 'start' || k === 'end' || k === 'type') continue;
    const v = s[k];
    if (k === 'left' && s.type === 'AssignmentExpression' && v && v.type !== 'Identifier') {
      // destructuring assignment targets: member expressions are references
      collectRefsInTarget(v, refs);
    } else if (k === 'callee' || k === 'object' || k === 'test' || k === 'argument' || k === 'arguments' ||
        k === 'right' || k === 'init' || k === 'update' || k === 'body' || k === 'consequent' ||
        k === 'alternate' || k === 'block' || k === 'handler' || k === 'finalizer' || k === 'expressions' ||
        k === 'elements' || k === 'properties' || k === 'params' || k === 'value' || k === 'left') {
      collectRefsAny(v, refs);
    } else collectRefsAny(v, refs);
  }
}
function collectRefsInTarget(p, refs) {
  if (!p) return;
  if (p.type === 'Identifier') { refs.add(p.name); return; }
  if (p.type === 'MemberExpression') { collectRefsExpr(p, refs); return; }
  if (p.type === 'ArrayPattern') p.elements.forEach((e) => collectRefsInTarget(e, refs));
  if (p.type === 'ObjectPattern') p.properties.forEach((pr) => { if (pr.value && pr.value.type !== 'Identifier') collectRefsInTarget(pr.value, refs); });
}
function collectRefsExpr(e, refs) {
  if (!e || typeof e !== 'object') return;
  if (Array.isArray(e)) { e.forEach((x) => collectRefsExpr(x, refs)); return; }
  const t = e.type;
  if (t === 'Identifier') { refs.add(e.name); return; }
  if (t === 'Literal' || t === 'ThisExpression' || t === 'Super') return;
  if (t === 'FunctionExpression' || t === 'ArrowFunctionExpression') return;
  if (t === 'MemberExpression') {
    collectRefsExpr(e.object, refs);
    if (e.computed) collectRefsExpr(e.property, refs);
    return;
  }
  if (t === 'Property') {
    if (e.computed) collectRefsExpr(e.key, refs);
    if (e.shorthand) refs.add(e.key.name);
    else collectRefsExpr(e.value, refs);
    return;
  }
  if (t === 'AssignmentExpression') {
    if (e.left.type === 'Identifier') refs.add(e.left.name);
    else if (e.left.type === 'MemberExpression') collectRefsExpr(e.left, refs);
    else collectRefsInTarget(e.left, refs);
    collectRefsExpr(e.right, refs);
    return;
  }
  if (t === 'VariableDeclarator') { collectRefsExpr(e.init, refs); return; }
  if (t === 'ObjectPattern' || t === 'ArrayPattern') { collectRefsInTarget(e, refs); return; }
  if (t === 'CatchClause') { collectRefsStmtList(e.body.body, refs); return; }
  for (const k in e) {
    if (k === 'loc' || k === 'start' || k === 'end' || k === 'type') continue;
    collectRefsExpr(e[k], refs);
  }
}
function collectRefsAny(x, refs) {
  if (!x || typeof x !== 'object') return;
  if (Array.isArray(x)) { x.forEach((y) => collectRefsAny(y, refs)); return; }
  if (typeof x.type === 'string' && /Statement$/.test(x.type)) collectRefsStmt(x, refs);
  else collectRefsExpr(x, refs);
}

// count nested functions separately (scope stack empty = top level function)
function countNested(n, inFn) {
  if (!n || typeof n !== 'object') return;
  if (Array.isArray(n)) { n.forEach((x) => countNested(x, inFn)); return; }
  const isF = n.type === 'FunctionDeclaration' || n.type === 'FunctionExpression' || n.type === 'ArrowFunctionExpression';
  if (isF && inFn) nestedFunctions++;
  for (const k in n) {
    if (k === 'loc' || k === 'start' || k === 'end' || k === 'type') continue;
    countNested(n[k], isF ? true : inFn);
  }
}
countNested(ast, false);
walkDetailed(ast, 0, []);

const topLevel = {};
for (const s of ast.body) topLevel[s.type] = (topLevel[s.type] || 0) + 1;
const topFunctions = ast.body.filter((s) => s.type === 'FunctionDeclaration').length;
const topStatements = ast.body.length - topFunctions;
const sortedCounts = (o) => Object.fromEntries(Object.entries(o).sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0])));
const sortedObj = (o) => Object.fromEntries(Object.entries(o).sort((a, b) => a[0].localeCompare(b[0])));

const result = {
  source: {
    html: htmlPath,
    htmlSha256: htmlSha,
    htmlBytes: Buffer.byteLength(html, 'utf8'),
    scriptBytes,
    scriptLines,
    acorn: acorn.version || 'node-bundled',
    node: process.versions.node,
  },
  topLevel: {
    items: ast.body.length,
    functions: topFunctions,
    statements: topStatements,
    byType: topLevel,
  },
  functions: {
    total: functions.length,
    declarations: getNode('FunctionDeclaration'),
    expressions: getNode('FunctionExpression'),
    arrows: getNode('ArrowFunctionExpression'),
    async: asyncCount,
    generators: generatorCount,
    topLevel: topFunctions,
    nested: nestedFunctions,
    closures,
    closureDefinition: 'nested function/arrow whose own body references a binding declared in an enclosing function scope',
  },
  constructs: {
    classes: getNode('ClassDeclaration') + getNode('ClassExpression'),
    objectLiterals,
    properties,
    arrayLiterals,
    destructuring,
    spread,
    templateStrings: templates.templateLiterals,
    templateType: templates,
    tryCatch: control.try,
    catchClauses: control.catch,
    finallyBlocks: control.finally,
    throwStatements: control.throw,
    switchStatements: control.switch,
    labeledStatements: control.labeled,
    forOf: control.forOf,
    forIn: control.forIn,
    forStatements: control.for,
    whileStatements: control.while,
    doWhileStatements: control.doWhile,
    getters: accessors.getters,
    setters: accessors.setters,
    regexLiterals: regexes.length,
    regexes,
    var: varKinds.var,
    let: varKinds.let,
    const: varKinds.const,
    varDeclarators: varDeclarators,
    this: misc.this,
    newExpressions: misc.newExpressions,
    newCallees: sortedCounts(newCallees),
    optionalChaining: misc.optionalChaining,
    nullishCoalescing: misc.nullishCoalescing,
    awaitExpressions: getNode('AwaitExpression'),
  },
  host: {
    touches: hostCounts,
    methods: {
      document: Object.fromEntries(Object.entries(host.document).sort((a, b) => a[0].localeCompare(b[0]))),
      window: Object.fromEntries(Object.entries(host.window).sort((a, b) => a[0].localeCompare(b[0]))),
      localStorage: Object.fromEntries(Object.entries(host.localStorage).sort((a, b) => a[0].localeCompare(b[0]))),
      performance: Object.fromEntries(Object.entries(host.performance).sort((a, b) => a[0].localeCompare(b[0]))),
      Math: Object.fromEntries(Object.entries(host.Math).sort((a, b) => a[0].localeCompare(b[0]))),
    },
    audioContextRefs: audioRefs,
    canvas2dGetContext,
    webglGetContext,
    webglMethodCalls: Object.values(webglMethodsUsed).reduce((a, b) => a + b, 0),
    webglMethods: sortedCounts(webglMethodsUsed),
  },
  nodeTypes: sortedCounts(nodeTypes),
};

// ---------------------------------------------------------------- markdown table
function table(title, rows) {
  let s = `### ${title}\n\n| Item | Count |\n|---|---:|\n`;
  for (const [k, v] of rows) s += `| ${k} | ${v} |\n`;
  return s + '\n';
}
const c = result.constructs;
const f = result.functions;
const h = result.host;
let md = `# Turbo Rush — JavaScript construct inventory (Slice A12.1)\n\n`;
md += `Generated by \`scripts/js_construct_inventory.mjs\` (Acorn ${result.source.acorn}, Node ${result.source.node}).\n`;
md += `Source page: \`${result.source.html}\` (\`${result.source.htmlSha256}\`, ${result.source.htmlBytes} B).\n`;
md += `Inline script: ${result.source.scriptBytes} B, ${result.source.scriptLines} lines.\n\n`;
md += `Every number below is measured from the Acorn syntax tree of the inline script. This file is a reference table only; it does not lower code.\n\n`;
md += `## Top level\n\n| Item | Count |\n|---|---:|\n`;
md += `| Top-level items (script body) | ${result.topLevel.items} |\n`;
md += `| Top-level function declarations | ${result.topLevel.functions} |\n`;
md += `| Top-level statements (non-function) | ${result.topLevel.statements} |\n`;
for (const [k, v] of Object.entries(result.topLevel.byType).sort((a, b) => a[0].localeCompare(b[0]))) md += `| top-level ${k} | ${v} |\n`;
md += `\n`;
md += table('Functions', [
  ['Function declarations', f.declarations],
  ['Function expressions', f.expressions],
  ['Arrow functions', f.arrows],
  ['Total functions', f.total],
  ['Async functions/arrows', f.async],
  ['Generator functions', f.generators],
  ['Top-level functions', f.topLevel],
  ['Nested functions', f.nested],
  [`Closures (${f.closureDefinition})`, f.closures],
]);
md += table('Data and literals', [
  ['Classes (class declaration/expression)', c.classes],
  ['Object literals', c.objectLiterals],
  ['Object/pattern properties (Property nodes)', c.properties],
  ['Array literals', c.arrayLiterals],
  ['Destructuring — array patterns', c.destructuring.arrayPatterns],
  ['Destructuring — object patterns', c.destructuring.objectPatterns],
  ['Destructuring — in declarations', c.destructuring.inDeclarations],
  ['Destructuring — in parameters', c.destructuring.inParams],
  ['Destructuring — in assignment', c.destructuring.inAssignment],
  ['Spread elements', c.spread],
  ['Template strings', c.templateStrings],
  ['Template elements', c.templateType.templateElements],
  ['Template expressions (${...} holes)', c.templateType.expressions],
  ['Regex literals', c.regexLiterals],
  ['new expressions', c.newExpressions],
]);
md += table('Statements and control flow', [
  ['try statements', c.tryCatch],
  ['catch clauses', c.catchClauses],
  ['finally blocks', c.finallyBlocks],
  ['throw statements', c.throwStatements],
  ['switch statements', c.switchStatements],
  ['labeled statements/loops', c.labeledStatements],
  ['for..of statements', c.forOf],
  ['for..in statements', c.forIn],
  ['for statements', c.forStatements],
  ['while statements', c.whileStatements],
  ['do..while statements', c.doWhileStatements],
  ['async functions/arrows', f.async],
  ['await expressions', c.awaitExpressions],
]);
md += table('Declarations, accessors and operators', [
  ['var declarations', c.var],
  ['let declarations', c.let],
  ['const declarations', c.const],
  ['var declarators', c.varDeclarators.var],
  ['let declarators', c.varDeclarators.let],
  ['const declarators', c.varDeclarators.const],
  ['this expressions', c.this],
  ['getters', c.getters],
  ['setters', c.setters],
  ['optional chaining nodes', c.optionalChaining],
  ['nullish coalescing operators', c.nullishCoalescing],
]);
md += `### new callees\n\n| Callee | Count |\n|---|---:|\n`;
for (const [k, v] of Object.entries(c.newCallees)) md += `| ${k} | ${v} |\n`;
md += `\n`;
md += `### Host API objects\n\n| Host API | Touches | Methods / properties touched |\n|---|---:|---|\n`;
for (const name of ['document', 'window', 'localStorage', 'performance', 'Math']) {
  const ms = Object.entries(h.methods[name]).map(([k, v]) => `${k} ×${v}`).join(', ') || '—';
  md += `| \`${name}\` | ${h.touches[name]} | ${ms} |\n`;
}
const wm = Object.entries(h.webglMethods).map(([k, v]) => `${k} ×${v}`).join(', ') || '—';
md += `| \`AudioContext\` / \`webkitAudioContext\` refs | ${h.audioContextRefs} | window.AudioContext, window.webkitAudioContext |\n`;
md += `| canvas 2D \`getContext('2d')\` | ${h.canvas2dGetContext} | — |\n`;
md += `| WebGL \`getContext('webgl')\` | ${h.webglGetContext} | — |\n`;
md += `| WebGL context method calls | ${h.webglMethodCalls} | ${wm} |\n\n`;
md += `### Regex literals\n\n| Line | Pattern | Flags |\n|---:|---|---|\n`;
for (const r of c.regexes) md += `| ${r.line} | \`${r.pattern.replace(/\|/g, '\\|')}\` | \`${r.flags}\` |\n`;
md += `\n### Acorn node types (all nodes)\n\n| Node type | Count |\n|---|---:|\n`;
for (const [k, v] of Object.entries(result.nodeTypes)) md += `| ${k} | ${v} |\n`;
md += `\n_Total nodes: ${Object.values(result.nodeTypes).reduce((a, b) => a + b, 0)}._\n`;

if (extractPath) {
  // already written
}
if (jsonPath) {
  fs.mkdirSync(path.dirname(path.resolve(jsonPath)), { recursive: true });
  fs.writeFileSync(jsonPath, JSON.stringify(result, null, 2) + '\n');
}
if (outPath) {
  fs.mkdirSync(path.dirname(path.resolve(outPath)), { recursive: true });
  fs.writeFileSync(outPath, md);
}
if (checkPath) {
  const want = fs.readFileSync(checkPath, 'utf8');
  if (want !== md) {
    console.error('FAIL: generated inventory differs from ' + checkPath);
    process.exit(1);
  }
  console.log(`inventory matches ${checkPath} (${md.split('\n').length - 1} lines)`);
  process.exit(0);
}
if (!outPath && !jsonPath && !extractPath) process.stdout.write(md);
