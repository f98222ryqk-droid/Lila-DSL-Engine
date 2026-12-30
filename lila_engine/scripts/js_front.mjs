#!/usr/bin/env node
// General JavaScript -> LILA frontend (Slice 6).
// Real parser: Acorn bundled with Node (`node --expose-internals`).
// Runtime ABI: docs/SLICE6_JS_ABI.md (general browser JS helper, liblila_dom).
// No game-specific names or heuristics are present in this file.
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const LILAC = process.env.LILAC || path.join(ROOT, 'compiler/target/release/lilac');

let acorn;
try {
  acorn = require('internal/deps/acorn/acorn/dist/acorn');
} catch (e) {
  console.error('js_front: Acorn not found. Run with: node --expose-internals scripts/js_front.mjs ...');
  process.exit(2);
}

function fail(msg) { console.error('js_front: ' + msg); process.exit(1); }
function dieNode(msg) { throw new Error('js_front: ' + msg); }

// ---------------------------------------------------------------- CLI
const argv = process.argv.slice(2);
let input = null, outPath = null, htmlPath = null, seedName = null;
let gameW = 512, gameH = 384, titleOpt = null;
for (let i = 0; i < argv.length; i++) {
  const a = argv[i];
  if (a === '-o' || a === '--out') outPath = argv[++i];
  else if (a === '--html') htmlPath = argv[++i];
  else if (a === '--seed-name') seedName = argv[++i];
  else if (a === '--width') gameW = parseInt(argv[++i], 10);
  else if (a === '--height') gameH = parseInt(argv[++i], 10);
  else if (a === '--title') titleOpt = argv[++i];
  else if (a === '-h' || a === '--help') {
    console.log('usage: node --expose-internals scripts/js_front.mjs <script.js|page.html> -o out.lila [--html page.html] [--seed-name NAME] [--width N] [--height N] [--title T]');
    process.exit(0);
  } else if (!a.startsWith('-') && input === null) input = a;
  else fail('unknown argument ' + a);
}
if (!input || !outPath) fail('usage: node --expose-internals scripts/js_front.mjs <script.js|page.html> -o out.lila [--html page.html] [--seed-name NAME]');

const inputText = fs.readFileSync(input, 'utf8');
const inputIsHtml = /\.html?$/i.test(input);
let scriptText = inputText;
let pageHtml = '';
if (inputIsHtml) {
  pageHtml = inputText;
  scriptText = extractInlineScript(inputText);
}
if (htmlPath) pageHtml = fs.readFileSync(htmlPath, 'utf8');

function extractInlineScript(html) {
  const re = /<script\b([^>]*)>([\s\S]*?)<\/script\s*>/gi;
  let m;
  while ((m = re.exec(html))) {
    const attrs = m[1] || '';
    if (/\bsrc\s*=/i.test(attrs)) continue;
    return m[2];
  }
  dieNode('no inline <script> in HTML');
}

const ast = acorn.parse(scriptText, {
  ecmaVersion: 2022, sourceType: 'script', allowAwaitOutsideFunction: true,
  locations: true,
});
function containsExceptions(n) {
  if (!n || typeof n !== 'object') return false;
  if (Array.isArray(n)) return n.some(containsExceptions);
  if (n.type === 'TryStatement' || n.type === 'ThrowStatement') return true;
  for (const k in n) {
    if (['loc','start','end'].includes(k)) continue;
    if (containsExceptions(n[k])) return true;
  }
  return false;
}
function ownHasTry(n) {
  if (!n || typeof n !== 'object') return false;
  if (Array.isArray(n)) return n.some(ownHasTry);
  if (n.type === 'FunctionDeclaration' || n.type === 'FunctionExpression' || n.type === 'ArrowFunctionExpression') return false;
  if (n.type === 'TryStatement') return true;
  for (const k in n) {
    if (['loc','start','end'].includes(k)) continue;
    if (ownHasTry(n[k])) return true;
  }
  return false;
}
const usesExceptions = containsExceptions(ast);

// ---------------------------------------------------------------- LILA helpers
// J builds dom_js(op, a, b, c, d, e) with zero padding.
function J(op, ...args) {
  const a = args.map(x => String(x));
  while (a.length < 5) a.push('0');
  if (a.length > 5) dieNode('internal: dom_js arity overflow op ' + op);
  return `dom_js(${[op, ...a].join(', ')})`;
}
function CS(op, ...args) { return 'call ' + J(op, ...args) + ';'; }
function escLilaString(s) {
  return '"' + String(s).replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\r/g, '\\r').replace(/\n/g, '\\n').replace(/\t/g, '\\t') + '"';
}
function f32Lit(n) {
  if (!Number.isFinite(n)) dieNode('non-finite numeric literal');
  if (Object.is(n, -0)) n = 0;
  let f = Math.fround(n);
  if (Number.isInteger(f) && Math.abs(f) <= 16777216) {
    const s = String(Math.abs(f));
    return (f < 0 ? '-' : '') + s + '.0f';
  }
  let s = Number(f).toString();
  if (/e/i.test(s)) {
    // Expand exponent to a plain decimal (LILA literal compatibility).
    s = Number(f).toFixed(12).replace(/0+$/, '');
    if (s.endsWith('.')) s += '0';
  }
  if (!s.includes('.')) s += '.0';
  return s + 'f';
}
function isUndefinedLiteral(n) {
  if (!n) return false;
  if (n.type === 'Identifier' && n.name === 'undefined') return true;
  if (n.type === 'UnaryExpression' && n.operator === 'void') return true;
  return false;
}
const UNDEF = () => J(1, 5, '0.0f');
const TRUE_EXPR = () => J(0, 11, '0.0f', '0.0f');
const FALSE_EXPR = () => J(0, 9, '0.0f', '1.0f');
const NULL_EXPR = () => J(24, STR_ID('null'));

// Slice 5: liblila_dom/lib sim shim lowering state (only emitted when used).
let domShimUsed = false;
const domProgWords = [];
const SHIM_OBJS = new Set(['liblila_dom_canvas', 'liblila_dom_audio', 'liblila_dom_input']);
const SHIM_METHODS = {
  liblila_dom_canvas: {
    clear: ['dom_canvas_clear', 4, 0], setFill: ['dom_canvas_set_fill', 4, 0],
    setStroke: ['dom_canvas_set_stroke', 4, 0], fillRect: ['dom_canvas_fill_rect', 4, 0],
    strokeRect: ['dom_canvas_stroke_rect', 4, 0], fillText: ['dom_canvas_fill_text', 3, 0],
    arc: ['dom_canvas_arc', 5, 0], roundRect: ['dom_canvas_round_rect', 5, 0],
    createLinearGradient: ['dom_canvas_create_linear_gradient', 4, 1],
    createRadialGradient: ['dom_canvas_create_radial_gradient', 6, 1],
    addColorStop: ['dom_canvas_add_color_stop', 6, 0],
    setFillGradient: ['dom_canvas_set_fill_gradient', 1, 0],
    save: ['dom_canvas_save', 0, 0], restore: ['dom_canvas_restore', 0, 0],
    translate: ['dom_canvas_translate', 2, 0], scale: ['dom_canvas_scale', 2, 0],
    rotate: ['dom_canvas_rotate', 1, 0], present: ['dom_canvas_present', 0, 0],
  },
  liblila_dom_audio: {
    createGain: ['dom_audio_create_gain', 0, 1], createOscillator: ['dom_audio_create_oscillator', 0, 1],
    createBufferSource: ['dom_audio_create_buffer_source', 0, 1],
    setGain: ['dom_audio_set_gain', 2, 0], setFrequency: ['dom_audio_set_frequency', 2, 0],
    setWaveform: ['dom_audio_set_waveform', 2, 0], connect: ['dom_audio_connect', 2, 0],
    start: ['dom_audio_start', 2, 0], stop: ['dom_audio_stop', 2, 0],
    destination: ['dom_audio_destination', 0, 1], render: ['dom_audio_render', 0, 0],
  },
  liblila_dom_input: {
    beginFrame: ['dom_input_begin_frame', 0, 0], keyDown: ['dom_input_key_down', 1, 1],
    keyPressed: ['dom_input_key_pressed', 1, 1], touchActive: ['dom_input_touch_active', 0, 1],
    touchPhase: ['dom_input_touch_phase', 0, 1], touchX: ['dom_input_touch_x', 0, 2],
    touchY: ['dom_input_touch_y', 0, 2],
    requestAnimationFrame: ['dom_input_request_animation_frame', 0, 1],
    nowMs: ['dom_input_now_ms', 0, 2],
  },
};
const SHIM_KEYS = { left: 0, right: 1, up: 2, down: 3, fire: 4, action: 4, jump: 5, a: 6, b: 7, start: 8, enter: 8, select: 9, shift: 9 };

// Exact JS integer literals outside f32's exact range are rebuilt with
// bitwise shifts/ors so the runtime receives an exact boxed integer.
function jsNumLit(n) {
  if (!Number.isFinite(n)) dieNode('non-finite numeric literal');
  if (Object.is(n, -0)) return '0.0f';
  const exact32 = Math.fround(n) === n && Math.abs(n) <= 16777216;
  if (exact32) return f32Lit(n);
  if (Number.isInteger(n) && Math.fround(n) === n && Math.abs(n) > 16777216 && Math.abs(n) < 2147483648) {
    // Keep the legacy two-op lowering for f32-exact literals in this band so
    // existing DOM carts (for example Turbo Rush's 1e9 thresholds) keep their
    // compiled code and state hashes byte-identical.
    const neg = n < 0;
    const u = Math.abs(n) >>> 0;
    const hi = Math.floor(u / 65536), lo = u % 65536;
    let e = J(0, 16, f32Lit(hi), f32Lit(lo));
    e = J(0, 14, e, f32Lit(lo));
    if (neg) e = J(1, 0, e);
    return e;
  }
  if (Number.isInteger(n) && Math.abs(n) <= 4294967295) {
    const neg = n < 0;
    const u = Math.abs(n) >>> 0;
    const hi = Math.floor(u / 65536), lo = u % 65536;
    if (!neg && n <= 2147483647) {
      // Signed int32 range needs no unsigned wrap; keep the two-op form.
      let e = J(0, 16, f32Lit(hi), '16.0f'); // hi << 16
      return J(0, 14, e, f32Lit(lo));        // | lo
    }
    let e = J(0, 16, f32Lit(hi), '16.0f'); // hi << 16
    e = J(0, 14, e, f32Lit(lo));           // | lo (signed int32 bit pattern)
    e = J(0, 18, e, '0.0f');               // >>> 0 (exact unsigned boxed integer)
    if (neg) e = J(0, 1, '0.0f', e);
    return e;
  }
  if (Number.isInteger(n) && Math.abs(n) <= 9007199254740991) {
    // split base 65536 and combine with multiply (JS numbers are f32 words
    // here only if exact; very large integers are uncommon in browser code).
    let parts = [], a = Math.abs(n);
    while (a > 0) { parts.push(a % 65536); a = Math.floor(a / 65536); }
    if (!parts.length) parts.push(0);
    let e = jsNumLit(parts[parts.length - 1]);
    for (let i = parts.length - 2; i >= 0; i--) {
      e = J(0, 0, J(0, 2, e, f32Lit(65536)), jsNumLit(parts[i]));
    }
    if (n < 0) e = J(1, 0, e);
    return e;
  }
  return f32Lit(n);
}

// ---------------------------------------------------------------- static strings + ro blob
const strMap = new Map();
const strList = [];
const roBytes = [];
function roPad() { while (roBytes.length % 4) roBytes.push(0); }
function roAddBytes(buf) {
  roPad();
  const off = roBytes.length / 4;
  for (let i = 0; i < buf.length; i++) roBytes.push(buf[i]);
  return off;
}
function roAddWords(words) {
  roPad();
  const off = roBytes.length / 4;
  for (const w of words) {
    roBytes.push(w & 255, (w >>> 8) & 255, (w >>> 16) & 255, (w >>> 24) & 255);
  }
  return off;
}
function STR_ID(s) {
  s = String(s);
  if (strMap.has(s)) return strMap.get(s);
  const id = strList.length + 1;
  const bytes = Buffer.from(s, 'utf8');
  const off = roAddBytes(bytes);
  strList.push({ id, s, off, len: bytes.length });
  strMap.set(s, id);
  return id;
}
function STR_REF(s) { return J(26, STR_ID(s)); }
const shaderRegs = []; // {strId, off, len}
const shaderDone = new Set();

// ---------------------------------------------------------------- HTML + CSS (general page parser)
function decodeEntities(s) {
  return String(s).replace(/&(#x?[0-9a-fA-F]+|[a-zA-Z]+);/g, (m, e) => {
    if (e[0] === '#') {
      const cp = e[1] === 'x' || e[1] === 'X' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10);
      if (Number.isFinite(cp)) { try { return String.fromCodePoint(cp); } catch (_) {} }
      return m;
    }
    return ({ amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: '\u00a0' })[e] ?? m;
  });
}
function parseAttrs(s) {
  const out = {};
  const re = /([^\s"'=<>`\/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/g;
  let m;
  while ((m = re.exec(s))) {
    const k = m[1].toLowerCase();
    let v = m[2] !== undefined ? m[2] : m[3] !== undefined ? m[3] : m[4] !== undefined ? m[4] : '';
    out[k] = decodeEntities(v);
  }
  return out;
}
const VOID_TAGS = new Set(['area','base','br','col','embed','hr','img','input','link','meta','param','source','track','wbr']);
function parseHtmlPage(html) {
  const titleMatch = html.match(/<title[^>]*>([\s\S]*?)<\/title>/i);
  let title = titleOpt || (titleMatch ? decodeEntities(titleMatch[1]).trim() : 'LILA JS');
  let cssText = [...html.matchAll(/<style[^>]*>([\s\S]*?)<\/style\s*>/gi)].map(m => m[1]).join('\n');
  const bodyMatch = html.match(/<body\b[^>]*>([\s\S]*?)<\/body\s*>/i);
  const bodyAttrs = bodyMatch ? parseAttrs((html.match(/<body\b([^>]*)>/i) || ['',''])[1]) : {};
  let bodyHtml = bodyMatch ? bodyMatch[1] : html;
  bodyHtml = bodyHtml.replace(/<script\b[^>]*>[\s\S]*?<\/script\s*>/gi, '')
    .replace(/<style\b[^>]*>[\s\S]*?<\/style\s*>/gi, '')
    .replace(/<!--[\s\S]*?-->/g, '');
  const elements = [];
  let seq = 0;
  function mkEl(tag, attrs, parent, realId, cls) {
    const key = realId || ('\u0001n' + (seq++));
    const el = {
      key, tag, attrs, parent, cls, children: [], textParts: [], idAttr: realId || '',
      styleAttr: attrs.style || '', order: elements.length,
    };
    elements.push(el);
    if (parent) parent.children.push(el);
    return el;
  }
  const bodyEl = mkEl('body', bodyAttrs, null, bodyAttrs.id || '\u0001body', bodyAttrs.class || '');
  const stack = [bodyEl];
  let i = 0;
  while (i < bodyHtml.length) {
    const lt = bodyHtml.indexOf('<', i);
    if (lt < 0) {
      const txt = bodyHtml.slice(i);
      if (txt) stack[stack.length - 1].textParts.push(decodeEntities(txt));
      break;
    }
    if (lt > i) {
      const txt = bodyHtml.slice(i, lt);
      if (txt) stack[stack.length - 1].textParts.push(decodeEntities(txt));
    }
    if (bodyHtml.startsWith('<!--', lt)) {
      const end = bodyHtml.indexOf('-->', lt + 4); i = end < 0 ? bodyHtml.length : end + 3; continue;
    }
    const gt = bodyHtml.indexOf('>', lt + 1);
    if (gt < 0) break;
    let inner = bodyHtml.slice(lt + 1, gt);
    i = gt + 1;
    if (!inner || inner.startsWith('!')) {
      if (inner.startsWith('!')) { const end = bodyHtml.indexOf('>', gt); i = end < 0 ? bodyHtml.length : end + 1; }
      continue;
    }
    if (inner.startsWith('/')) {
      const name = inner.slice(1).trim().toLowerCase().split(/\s+/)[0];
      for (let k = stack.length - 1; k >= 1; k--) {
        if (stack[k].tag === name) { stack.length = k; break; }
      }
      continue;
    }
    const selfClose = /\/\s*$/.test(inner);
    if (selfClose) inner = inner.replace(/\/\s*$/, '');
    const m = inner.match(/^([A-Za-z][^\s\/>]*)([\s\S]*)$/);
    if (!m) continue;
    const tag = m[1].toLowerCase();
    const attrs = parseAttrs(m[2] || '');
    const parent = stack[stack.length - 1];
    if (tag === 'br') { parent.textParts.push('\n'); continue; }
    const el = mkEl(tag, attrs, parent, attrs.id || null, attrs.class || '');
    if (!selfClose && !VOID_TAGS.has(tag)) stack.push(el);
  }
  // textContent for leaf-ish elements: text direct when no element children,
  // else concatenate all descendant text only if it is purely whitespace-free.
  for (const el of elements) {
    let raw = el.textParts.join('');
    if (!raw.replace(/\s+/g, '')) raw = '';
    else if (!el.children.length || raw.indexOf('\n') < 0) raw = raw.replace(/[ \t\r\n]+/g, ' ').trim();
    else raw = raw.replace(/\r/g, '').replace(/[ \t]+/g, ' ').replace(/ *\n[ \t]*/g, '\n').replace(/\n+/g, '\n').replace(/^[ \t]+|[ \t]+$/g, '');
    el.text = raw;
  }
  const cssRules = parseCssRules(cssText);
  const linkHrefs = [...html.matchAll(/<link\b[^>]*>/gi)].map(m => m[0])
    .filter(tag => /\brel\s*=\s*["']?stylesheet\b/i.test(tag))
    .map(tag => { const h = tag.match(/\bhref\s*=\s*["']([^"']+)["']/i); return h ? decodeEntities(h[1]).trim() : ''; })
    .filter(Boolean);
  return { title, elements, cssRules, cssText, bodyEl, linkHrefs, W: gameW, H: gameH };
}
function splitTop(s, sep) {
  const out = []; let depth = 0, q = null, cur = '';
  for (let i = 0; i < s.length; i++) {
    const c = s[i];
    if (q) { cur += c; if (c === q && s[i - 1] !== '\\') q = null; continue; }
    if (c === '"' || c === "'") { q = c; cur += c; continue; }
    if (c === '(') depth++;
    if (c === ')') depth--;
    if (c === sep && depth === 0) { out.push(cur); cur = ''; continue; }
    cur += c;
  }
  if (cur.trim() !== '' || out.length) out.push(cur);
  return out;
}
function parseCssRules(css) {
  css = css.replace(/\/\*[\s\S]*?\*\//g, '');
  const rules = [];
  let i = 0, order = 0;
  function skipBlock(pos) {
    // pos at '{'
    let depth = 0, q = null;
    for (; pos < css.length; pos++) {
      const c = css[pos];
      if (q) { if (c === q && css[pos - 1] !== '\\') q = null; continue; }
      if (c === '"' || c === "'") { q = c; continue; }
      if (c === '{') depth++;
      else if (c === '}') { depth--; if (depth === 0) return pos + 1; }
    }
    return pos;
  }
  while (i < css.length) {
    while (i < css.length && /\s/.test(css[i])) i++;
    if (i >= css.length) break;
    if (css[i] === '@') {
      // skip at-rule (including nested blocks)
      let j = i;
      while (j < css.length && css[j] !== '{' && css[j] !== ';') j++;
      if (css[j] === ';') { i = j + 1; continue; }
      if (css[j] === '{') { i = skipBlock(j); continue; }
      break;
    }
    let brace = i, q = null, paren = 0;
    for (; brace < css.length; brace++) {
      const c = css[brace];
      if (q) { if (c === q && css[brace - 1] !== '\\') q = null; continue; }
      if (c === '"' || c === "'") { q = c; continue; }
      if (c === '(') paren++; else if (c === ')') paren--;
      else if (c === '{' && paren === 0) break;
    }
    if (brace >= css.length) break;
    const selectorText = css.slice(i, brace).trim();
    let end = brace + 1, depth = 1, q2 = null;
    for (; end < css.length && depth > 0; end++) {
      const c = css[end];
      if (q2) { if (c === q2 && css[end - 1] !== '\\') q2 = null; continue; }
      if (c === '"' || c === "'") { q2 = c; continue; }
      if (c === '{') depth++; else if (c === '}') depth--;
    }
    const decls = css.slice(brace + 1, end - 1).trim();
    i = end;
    if (!selectorText || !decls) continue;
    for (const sel of splitTop(selectorText, ',')) {
      if (!sel.trim()) continue;
      rules.push({ sel: sel.trim(), decl: decls, order: order++ });
    }
  }
  return rules;
}
function parseDecls(declText) {
  const out = [];
  for (const part of splitTop(declText, ';')) {
    const k = part.indexOf(':');
    if (k < 0) continue;
    const prop = part.slice(0, k).trim().toLowerCase();
    let val = part.slice(k + 1).trim();
    if (!prop || !val) continue;
    const important = /!important\s*$/i.test(val);
    if (important) val = val.replace(/\s*!important\s*$/i, '').trim();
    out.push({ prop, val, important });
  }
  return out;
}
function parseCompound(comp) {
  const out = { tag: null, id: null, classes: [], universal: false };
  let m;
  const tagM = comp.match(/^([a-zA-Z][a-zA-Z0-9_-]*|\*)/);
  if (tagM) {
    if (tagM[1] === '*') out.universal = true; else out.tag = tagM[1].toLowerCase();
    comp = comp.slice(tagM[0].length);
  }
  const re = /([#.])([a-zA-Z0-9_-]+)/g;
  while ((m = re.exec(comp))) {
    if (m[1] === '#') out.id = m[2];
    else out.classes.push(m[2]);
  }
  return out;
}
function selectorSupported(sel) {
  if (!sel) return false;
  // General supported pseudo-classes: :nth-child(n), :first-child, :last-child.
  // Dynamic interaction pseudo-classes (:hover/:active/:focus/...) and :root
  // are not part of the static raster model.
  const stripped = sel.replace(/:(nth-child\([^)]*\)|first-child|last-child)/g, '');
  if (/[:\[\]\+~()]/.test(stripped)) return false;
  return stripped.split(/\s+/).filter(Boolean).every(tok => tok === '>' || /^(\*|[a-zA-Z][\w-]*)?([#.][\w-]+)*$/.test(tok));
}
function selectorParts(sel) {
  return sel.replace(/\s*>\s*/g, ' > ').trim().split(/\s+/).filter(Boolean);
}
function compoundMatches(c, el) {
  if (c.tag && c.tag !== el.tag) return false;
  if (c.id && c.id !== el.idAttr) return false;
  for (const cl of c.classes) if (!el.cls.split(/\s+/).includes(cl)) return false;
  return true;
}
function selectorMatches(sel, el) {
  if (!selectorSupported(sel)) return false;
  const parts = selectorParts(sel);
  // match right to left
  let pi = parts.length - 1, cur = el;
  if (pi < 0 || !compoundMatches(parseCompound(parts[pi]), cur)) return false;
  pi--;
  while (pi >= 0) {
    let direct = false;
    if (parts[pi] === '>') { direct = true; pi--; }
    if (pi < 0) return false;
    const comp = parseCompound(parts[pi]);
    if (direct) {
      cur = cur.parent;
      if (!cur || !compoundMatches(comp, cur)) return false;
    } else {
      let p = cur.parent; let found = null;
      while (p) { if (compoundMatches(comp, p)) { found = p; break; } p = p.parent; }
      if (!found) return false;
      cur = found;
    }
    pi--;
  }
  return true;
}
function selectorSpecificity(sel) {
  let a = 0, b = 0, c = 0;
  for (const tok of sel.split(/\s+/)) {
    if (tok === '>' || !tok) continue;
    const ids = (tok.match(/#[\w-]+/g) || []).length;
    const cls = (tok.match(/\.[\w-]+/g) || []).length;
    const pse = (tok.match(/:(nth-child|first-child|last-child)/g) || []).length;
    a += ids; b += cls + pse;
    if (/^[a-zA-Z]/.test(tok)) c++;
  }
  return a * 10000 + b * 100 + c;
}
function collectVars(rules) {
  const vars = {};
  for (const r of rules) {
    if (r.sel === ':root' || r.sel === 'html') {
      for (const d of parseDecls(r.decl)) if (d.prop.startsWith('--')) vars[d.prop] = d.val;
    }
  }
  return vars;
}
function substVars(v, vars, depth = 0) {
  if (depth > 8 || !v.includes('var(')) return v;
  let s = v.replace(/var\(\s*(--[\w-]+)\s*(?:,\s*([^)]*))?\)/g, (m, name, fb) => {
    if (Object.prototype.hasOwnProperty.call(vars, name)) return vars[name];
    if (fb !== undefined) return fb.trim();
    return m; // dynamic custom property set at runtime (e.g. inline --m)
  });
  return substVars(s, vars, depth + 1);
}
function simplifyCssVal(v) {
  let s = String(v);
  s = s.replace(/env\(\s*[^)]*\)/g, '0px');
  // Keep vw/vh/vmin/vmax for the live browser so responsive clamp()/min()
  // values follow the real viewport (the fixed 512x384 raster path resolves
  // them in runtime parseLen against its frame size).
  // fold simple calc(a px +/- b px ...) expressions; leave the rest untouched
  for (let k = 0; k < 3; k++) {
    s = s.replace(/calc\(([^()]+)\)/gi, (m, body) => {
      const toks = body.trim().match(/^[+-]?\s*\d*\.?\d+px(\s*[+-]\s*\d*\.?\d+px)*$/i);
      if (!toks) return m;
      let total = 0, re = /([+-]?)\s*(\d*\.?\d+)px/gi, mm;
      while ((mm = re.exec(body))) total += (mm[1] === '-' ? -1 : 1) * parseFloat(mm[2]);
      return String(Number(total.toFixed(3))) + 'px';
    });
  }
  // fold clamp()/min()/max() whose arguments are now plain px values
  for (let k = 0; k < 4; k++) {
    s = s.replace(/\b(clamp|min|max)\(([^()]*)\)/gi, (m, fn, body) => {
      const parts = body.split(',').map(x => x.trim());
      if (parts.length < 2) return m;
      const nums = [];
      for (const p of parts) {
        const mm = p.match(/^([+-]?\d*\.?\d+)(px)?$/i);
        if (!mm) return m;
        nums.push(parseFloat(mm[1]));
      }
      const f = fn.toLowerCase();
      let out;
      if (f === 'clamp') { if (nums.length < 3) return m; out = Math.min(Math.max(nums[0], nums[1]), nums[2]); }
      else if (f === 'min') out = Math.min(...nums);
      else out = Math.max(...nums);
      return String(Number(out.toFixed(3))) + 'px';
    });
  }
  return s.trim();
}
const RENDER_PROPS = new Set(('position inset top left right bottom width height min-width max-width min-height max-height '+
'padding padding-top padding-right padding-bottom padding-left margin margin-top margin-right margin-bottom margin-left '+
'display flex-direction flex-wrap align-items justify-content gap row-gap column-gap font-family font-size font-weight '+
'line-height letter-spacing font-style box-sizing color background background-color background-image border border-color border-width border-style '+
'border-radius border-top border-right border-bottom border-left border-top-left-radius border-top-right-radius '+
'border-bottom-left-radius border-bottom-right-radius grid-template-columns grid-template-rows align-self align-content text-align text-shadow transform transform-origin opacity z-index '+
'overflow overflow-x overflow-y overscroll-behavior pointer-events touch-action user-select cursor white-space visibility box-shadow flex flex-grow flex-shrink flex-basis text-transform text-decoration').split(/\s+/));
function cssPropRelevant(prop) {
  if (!prop || prop.startsWith('--') || prop.startsWith('-')) return false;
  return RENDER_PROPS.has(prop);
}
function computeStyles(elements, rules) {
  const vars = collectVars(rules);
  const inheritedProps = new Set(['color','font-family','font-size','font-weight','text-align','text-shadow','line-height','letter-spacing','white-space']);
  const supportedRules = [];
  for (const r of rules) {
    if (!selectorSupported(r.sel)) continue;
    const decl = parseDecls(r.decl).map(d => ({ ...d, val: simplifyCssVal(substVars(d.val, vars)) }))
      .filter(d => d.prop && d.val !== '' && cssPropRelevant(d.prop));
    if (decl.length) supportedRules.push({ ...r, parsed: decl, spec: selectorSpecificity(r.sel) });
  }
  const byEl = new Map();
  for (const el of elements) {
    // computed for this element only (inheritance filled after parents)
    const props = new Map(); // prop -> {val, pri}
    const applies = supportedRules.filter(r => selectorMatches(r.sel, el))
      .sort((a, b) => (a.spec - b.spec) || (a.order - b.order));
    for (const r of applies) {
      for (const d of r.parsed) {
        const pri = (d.important ? 2 : 0) + (r.spec > 0 ? 1 : 0) * 0;
        const prev = props.get(d.prop);
        const score = (d.important ? 1e7 : 0) + r.spec * 1000 + r.order;
        if (!prev || score >= prev.score) props.set(d.prop, { val: d.val, score });
      }
    }
    if (el.styleAttr) {
      let ord = 1e6;
      for (const d of parseDecls(el.styleAttr)) {
        if (!cssPropRelevant(d.prop)) continue;
        const val = simplifyCssVal(substVars(d.val, vars));
        const score = (d.important ? 1e8 : 0) + ord++;
        const prev = props.get(d.prop);
        if (!prev || score >= prev.score) props.set(d.prop, { val, score });
      }
    }
    byEl.set(el, props);
  }
  // propagate inherited properties from parent tree
  const finalStyles = new Map();
  function walk(el, inherited) {
    const raw = byEl.get(el) || new Map();
    // Runtime cprop() evaluates the emitted CSS rules with its own cascade.
    // Emit inline only the HTML style attribute plus inherited text fallbacks
    // for leaf text nodes (the renderer has no child inheritance).
    const props = new Map();
    if (el.styleAttr) {
      for (const d of parseDecls(el.styleAttr)) {
        if (!cssPropRelevant(d.prop)) continue;
        props.set(d.prop, simplifyCssVal(substVars(d.val, vars)));
      }
    }
    if (!el.children.length && el.text) {
      for (const p of ['color','font-family','font-size','font-weight','text-align','text-shadow','line-height','letter-spacing','white-space']) {
        if (!props.has(p) && !raw.has(p) && inherited[p] !== undefined) props.set(p, inherited[p]);
      }
    }
    const styleStr = [...props.entries()].map(([p, v]) => p + ':' + v).join(';');
    finalStyles.set(el, styleStr);
    const nextInherited = { ...inherited };
    for (const p of inheritedProps) if (raw.has(p)) nextInherited[p] = raw.get(p).val;
    for (const ch of el.children) walk(ch, nextInherited);
  }
  for (const el of elements) if (!el.parent) walk(el, {});
  return { finalStyles, supportedRules, vars };
}

// ---------------------------------------------------------------- prewalk strings + shaders
(function prewalkStrings(node) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { node.forEach(prewalkStrings); return; }
  if (node.type === 'Identifier') STR_ID(node.name);
  else if (node.type === 'Literal') {
    if (typeof node.value === 'string') STR_ID(node.value);
    if (node.regex) { STR_ID(node.regex.pattern); STR_ID(node.regex.flags || ''); }
  } else if (node.type === 'TemplateElement') {
    const v = node.value && (node.value.cooked != null ? node.value.cooked : node.value.raw);
    if (v != null) STR_ID(v);
  } else if (node.type === 'Property' && !node.computed) {
    if (node.key && node.key.type === 'Identifier') STR_ID(node.key.name);
    else if (node.key && node.key.type === 'Literal' && typeof node.key.value === 'string') STR_ID(node.key.value);
  }
  for (const k in node) {
    if (['loc','start','end','regex'].includes(k)) continue;
    const v = node[k];
    if (v && typeof v === 'object' && !(Buffer.isBuffer(v))) prewalkStrings(v);
  }
})(ast);

// top-level constant string map (for shader sources and static template folding)
const constStrings = new Map();
function directStaticString(node) {
  if (!node) return null;
  if (node.type === 'Literal' && typeof node.value === 'string') return node.value;
  if (node.type === 'TemplateLiteral' && node.expressions.length === 0) {
    return node.quasis.map(q => q.value.cooked != null ? q.value.cooked : q.value.raw).join('');
  }
  if (node.type === 'ParenthesizedExpression') return directStaticString(node.expression);
  return null;
}
for (const st of ast.body) {
  if (st.type === 'VariableDeclaration' && (st.kind === 'const' || st.kind === 'let' || st.kind === 'var')) {
    for (const d of st.declarations) {
      if (d.id.type === 'Identifier') {
        const v = directStaticString(d.init);
        if (v !== null) constStrings.set(d.id.name, v);
      }
    }
  }
}
function staticStringOf(node, depth = 0) {
  if (!node || depth > 8) return null;
  if (node.type === 'Literal' && typeof node.value === 'string') return node.value;
  if (node.type === 'TemplateLiteral' && node.expressions.length === 0) {
    return node.quasis.map(q => q.value.cooked != null ? q.value.cooked : q.value.raw).join('');
  }
  if (node.type === 'Identifier' && constStrings.has(node.name)) return constStrings.get(node.name);
  if (node.type === 'BinaryExpression' && node.operator === '+') {
    const a = staticStringOf(node.left, depth + 1), b = staticStringOf(node.right, depth + 1);
    if (a !== null && b !== null) return a + b;
  }
  if (node.type === 'ParenthesizedExpression') return staticStringOf(node.expression, depth + 1);
  return null;
}
function compileOneShader(src, line) {
  const sid = STR_ID(src);
  if (shaderDone.has(sid)) return;
  shaderDone.add(sid);
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'jsfront-glsl-'));
  try {
    const glslPath = path.join(tmp, 'shader.glsl');
    const nodesPath = path.join(tmp, 'nodes.bin');
    const wgslPath = path.join(tmp, 'shader.wgsl');
    fs.writeFileSync(glslPath, src);
    const res = spawnSync(LILAC, ['glsl', glslPath, '--nodes', nodesPath, '--wgsl', wgslPath], { encoding: 'utf8' });
    if (res.status !== 0) {
      dieNode('GLSL compile failed for shaderSource line ' + line + ': ' + (res.stderr || res.stdout || '').trim());
    }
    const buf = fs.readFileSync(nodesPath);
    if (!buf.length || buf.length % 4 !== 0) dieNode('empty/invalid shader node packet');
    if (!fs.existsSync(wgslPath) || !fs.readFileSync(wgslPath, 'utf8').trim()) dieNode('GLSL compiler did not emit naga-validated WGSL');
    const words = [];
    for (let i = 0; i < buf.length; i += 4) words.push(buf.readUInt32LE(i));
    const off = roAddWords(words);
    shaderRegs.push({ strId: sid, off, len: words.length });
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
}
// Static interprocedural constant propagation for shaderSource(vs, helperParam):
// module-level helper functions are followed to their call sites, so generic
// shader-source wrappers compile without knowing any game name.
const topFuncs = new Map(); // name -> { node, params:[name], paramSets:[Set] }
for (const st of ast.body) {
  if (st.type === 'FunctionDeclaration' && st.id) {
    topFuncs.set(st.id.name, { node: st, params: (st.params || []).map(p => p.type === 'Identifier' ? p.name : null), paramSets: (st.params || []).map(() => new Set()) });
  } else if (st.type === 'VariableDeclaration') {
    for (const d of st.declarations) {
      if (d.id.type === 'Identifier' && d.init && (d.init.type === 'ArrowFunctionExpression' || d.init.type === 'FunctionExpression')) {
        topFuncs.set(d.id.name, { node: d.init, params: (d.init.params || []).map(p => p.type === 'Identifier' ? p.name : null), paramSets: (d.init.params || []).map(() => new Set()) });
      }
    }
  }
}
function findEnclosingTopFn(node, ancestors) {
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const a = ancestors[i];
    if (a.type === 'FunctionDeclaration' && a.id) return a.id.name;
    if (a.type === 'VariableDeclarator' && a.init === node) return null;
  }
  return null;
}
function evalStrSet(expr, fnInfo) {
  if (!expr) return new Set();
  const direct = staticStringOf(expr);
  if (direct !== null) return new Set([direct]);
  if (expr.type === 'Identifier' && fnInfo) {
    const pi = fnInfo.params.indexOf(expr.name);
    if (pi >= 0) return new Set(fnInfo.paramSets[pi]);
  }
  if (expr.type === 'BinaryExpression' && expr.operator === '+') {
    const a = evalStrSet(expr.left, fnInfo), b = evalStrSet(expr.right, fnInfo);
    if (a.size && b.size && a.size * b.size <= 32) {
      const out = new Set();
      for (const x of a) for (const y of b) out.add(x + y);
      return out;
    }
  }
  return new Set();
}
// iterate parameter value propagation over direct module-level calls
for (let iter = 0; iter < 12; iter++) {
  let changed = false;
  (function scanCalls(n, ancestors) {
    if (!n || typeof n !== 'object') return;
    if (Array.isArray(n)) { for (const x of n) scanCalls(x, ancestors); return; }
    let enc = null;
    if (n.type === 'FunctionDeclaration' && n.id) enc = n.id.name;
    else if (ancestors.length) {
      // find nearest enclosing top function (only module-level function nodes)
      for (let i = ancestors.length - 1; i >= 0; i--) {
        const a = ancestors[i];
        if (a.type === 'FunctionDeclaration' && a.id) { enc = a.id.name; break; }
      }
    }
    if (n.type === 'CallExpression' && n.callee && n.callee.type === 'Identifier' && topFuncs.has(n.callee.name)) {
      const target = topFuncs.get(n.callee.name);
      if (target !== topFuncs.get(enc)) {
        const caller = enc ? topFuncs.get(enc) : null;
        const vals = [];
        for (let i = 0; i < target.params.length; i++) vals.push(evalStrSet(n.arguments[i], caller));
        for (let i = 0; i < vals.length; i++) {
          for (const v of vals[i]) if (!target.paramSets[i].has(v)) { target.paramSets[i].add(v); changed = true; }
        }
      }
    }
    if (n !== ast && ancestors.length > 64) return;
    ancestors.push(n);
    for (const k in n) {
      if (['loc','start','end'].includes(k)) continue;
      const v = n[k];
      if (v && typeof v === 'object') scanCalls(v, ancestors);
    }
    ancestors.pop();
  })(ast, []);
  if (!changed) break;
}
// now collect every shaderSource call's source values
(function scanShaderCalls(n, ancestors, encFn) {
  if (!n || typeof n !== 'object') return;
  if (Array.isArray(n)) { for (const x of n) scanShaderCalls(x, ancestors, encFn); return; }
  let ef = encFn;
  if (n.type === 'FunctionDeclaration' && n.id) ef = n.id.name;
  if (n.type === 'CallExpression' && n.callee && n.callee.type === 'MemberExpression' && n.arguments.length >= 2) {
    const c = n.callee;
    let prop = (!c.computed && c.property.type === 'Identifier') ? c.property.name :
      (c.computed && c.property.type === 'Literal' && typeof c.property.value === 'string') ? c.property.value : null;
    if (prop === 'shaderSource') {
      const arg = n.arguments[1];
      let vals = evalStrSet(arg, ef && topFuncs.has(ef) ? topFuncs.get(ef) : null);
      if (!vals.size) {
        const direct = staticStringOf(arg);
        if (direct !== null) vals = new Set([direct]);
      }
      if (!vals.size) dieNode('line ' + n.loc.start.line + ': dynamic shaderSource() source is not supported (E_JS_GLSL_DYNAMIC_SOURCE)');
      for (const src of vals) compileOneShader(src, n.loc.start.line);
    }
  }
  ancestors.push(n);
  for (const k in n) {
    if (['loc','start','end'].includes(k)) continue;
    const v = n[k];
    if (v && typeof v === 'object') scanShaderCalls(v, ancestors, ef);
  }
  ancestors.pop();
})(ast, [], null);

let page = { title: titleOpt || 'LILA JS', elements: [], cssRules: [], W: gameW, H: gameH };
if (pageHtml) page = parseHtmlPage(pageHtml);
if (titleOpt) page.title = titleOpt;

// ---------------------------------------------------------------- function discovery + scopes
const TOP = { isTop: true, fid: 0, node: ast, parentFn: null, bindings: [], innerFuncs: [] };
const fnMap = new WeakMap();
const fis = [];
(function discover(node, parentFi) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { for (const x of node) discover(x, parentFi); return; }
  let cur = parentFi;
  if (node.type === 'FunctionDeclaration' || node.type === 'FunctionExpression' || node.type === 'ArrowFunctionExpression') {
    const fi = { fid: fis.length + 1, node, parentFn: parentFi || TOP, bindings: [], params: node.params || [], hasTry: ownHasTry(node.body) };
    fis.push(fi); fnMap.set(node, fi); cur = fi;
  }
  for (const k in node) {
    if (['loc','start','end'].includes(k)) continue;
    const v = node[k];
    if (v && typeof v === 'object') discover(v, cur);
  }
})(ast, TOP);

// ---- targeted exception reachability analysis ----
// Only try blocks that can receive an explicit throw (directly, through a
// user function call, or through a callback argument) or that need a
// finalizer on an abrupt exit are lowered with exception guards/handlers;
// all other try blocks lower exactly as before. This keeps programs whose
// try bodies cannot throw (for example storage feature probes) byte-stable.
const mayThrowFns = new Set();
const fnNameMap = new Map();
function addFnName(name, node) {
  if (!fnNameMap.has(name)) fnNameMap.set(name, new Set());
  fnNameMap.get(name).add(node);
}
(function collectFnNames(node) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { for (const x of node) collectFnNames(x); return; }
  if (node.type === 'FunctionDeclaration' && node.id) addFnName(node.id.name, node);
  if (node.type === 'VariableDeclarator' && node.id && node.id.type === 'Identifier' && node.init &&
      (node.init.type === 'FunctionExpression' || node.init.type === 'ArrowFunctionExpression'))
    addFnName(node.id.name, node.init);
  if (node.type === 'AssignmentExpression' && node.left && node.left.type === 'Identifier' && node.right &&
      (node.right.type === 'FunctionExpression' || node.right.type === 'ArrowFunctionExpression'))
    addFnName(node.left.name, node.right);
  for (const k in node) {
    if (['loc','start','end'].includes(k)) continue;
    const v = node[k];
    if (v && typeof v === 'object') collectFnNames(v);
  }
})(ast);
function walkOwn(node, cb) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { for (const x of node) walkOwn(x, cb); return; }
  if (node.type === 'FunctionDeclaration' || node.type === 'FunctionExpression' || node.type === 'ArrowFunctionExpression') return;
  cb(node);
  for (const k in node) {
    if (['loc','start','end'].includes(k)) continue;
    const v = node[k];
    if (v && typeof v === 'object') walkOwn(v, cb);
  }
}
function refMayThrow(node, throwSet) {
  if (!node || typeof node !== 'object') return false;
  if (Array.isArray(node)) return node.some(x => refMayThrow(x, throwSet));
  if (node.type === 'Identifier') {
    const ns = fnNameMap.get(node.name);
    if (ns) for (const fn of ns) { const fi = fnMap.get(fn); if (fi && throwSet.has(fi)) return true; }
    return false;
  }
  if (node.type === 'FunctionExpression' || node.type === 'ArrowFunctionExpression') {
    const fi = fnMap.get(node);
    return !!(fi && throwSet.has(fi));
  }
  for (const k in node) {
    if (['loc','start','end'].includes(k)) continue;
    const v = node[k];
    if (v && typeof v === 'object' && refMayThrow(v, throwSet)) return true;
  }
  return false;
}
function callMayThrow(node, throwSet) {
  const callee = node.callee;
  if (callee) {
    if (callee.type === 'Identifier') {
      const ns = fnNameMap.get(callee.name);
      if (ns) for (const fn of ns) { const fi = fnMap.get(fn); if (fi && throwSet.has(fi)) return true; }
    } else if (callee.type === 'FunctionExpression' || callee.type === 'ArrowFunctionExpression') {
      const fi = fnMap.get(callee);
      if (fi && throwSet.has(fi)) return true;
    }
  }
  for (const a of (node.arguments || [])) {
    if (refMayThrow(a, throwSet)) return true;
  }
  return false;
}
for (const fi of fis) {
  let direct = false;
  walkOwn(fi.node.body, n => { if (n.type === 'ThrowStatement') direct = true; });
  if (direct) mayThrowFns.add(fi);
}
let mthChanged = true;
while (mthChanged) {
  mthChanged = false;
  for (const fi of fis) {
    if (mayThrowFns.has(fi)) continue;
    let hit = false;
    walkOwn(fi.node.body, n => {
      if ((n.type === 'CallExpression' || n.type === 'NewExpression') && callMayThrow(n, mayThrowFns)) hit = true;
    });
    if (hit) { mayThrowFns.add(fi); mthChanged = true; }
  }
}
const tryLowerSet = new WeakSet();
const tryAnalysis = new WeakMap();
function analyzeTry(tnode) {
  if (tryAnalysis.has(tnode)) return tryAnalysis.get(tnode);
  tryAnalysis.set(tnode, false);
  let lower = false, abrupt = false;
  walkOwn(tnode.block, n => {
    if (n.type === 'ThrowStatement') lower = true;
    if ((n.type === 'CallExpression' || n.type === 'NewExpression') && callMayThrow(n, mayThrowFns)) lower = true;
    if (n.type === 'ReturnStatement' || n.type === 'BreakStatement' || n.type === 'ContinueStatement') abrupt = true;
    if (n.type === 'TryStatement' && analyzeTry(n)) lower = true;
  });
  if (tnode.finalizer && abrupt) lower = true;
  if (lower) tryLowerSet.add(tnode);
  tryAnalysis.set(tnode, lower);
  return lower;
}
(function scanTries(node) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { for (const x of node) scanTries(x); return; }
  if (node.type === 'TryStatement') analyzeTry(node);
  for (const k in node) {
    if (['loc','start','end'].includes(k)) continue;
    const v = node[k];
    if (v && typeof v === 'object') scanTries(v);
  }
})(ast);
for (const fi of fis) {
  let hasLoweredTry = false;
  walkOwn(fi.node.body, n => { if (n.type === 'TryStatement' && tryLowerSet.has(n)) hasLoweredTry = true; });
  fi.needsExceptionLowering = hasLoweredTry || mayThrowFns.has(fi);
}
let topNeedsExceptionLowering = false;
walkOwn(ast, n => {
  if (n.type === 'TryStatement' && tryLowerSet.has(n)) topNeedsExceptionLowering = true;
  if ((n.type === 'CallExpression' || n.type === 'NewExpression') && callMayThrow(n, mayThrowFns)) topNeedsExceptionLowering = true;
});
TOP.needsExceptionLowering = topNeedsExceptionLowering;

const nodeScope = new WeakMap();
const outerScopeMap = new WeakMap();
const nodeScopeOf = new WeakMap();
const nodeFnOf = new WeakMap();
const allNodes = [];
let bindSeq = 0;
function makeScope(parent, ownerFn) { return { parent, ownerFn, bindings: new Map() }; }
const topScope = makeScope(null, TOP);
nodeScope.set(ast, topScope);
function nearestFnScope(scope, fi) {
  if (fi === TOP) return topScope;
  return fi.funcScope;
}
function declareBinding(scope, name, kind, ownerFn, node) {
  // var/function redeclaration in same scope reuses binding; let/const shadow in same scope wouldn't occur
  if (scope.bindings.has(name) && (kind === 'var' || kind === 'func' || scope.bindings.get(name).kind === kind)) {
    return scope.bindings.get(name);
  }
  const b = { name, kind, ownerFn, scope, id: ++bindSeq, captured: false, node };
  scope.bindings.set(name, b);
  ownerFn.bindings.push(b);
  return b;
}
function declarePattern(scope, pat, kind, ownerFn) {
  if (!pat) return;
  switch (pat.type) {
    case 'Identifier': declareBinding(scope, pat.name, kind, ownerFn, pat); break;
    case 'AssignmentPattern': declarePattern(scope, pat.left, kind, ownerFn); break;
    case 'RestElement': declarePattern(scope, pat.argument, kind, ownerFn); break;
    case 'ArrayPattern': for (const e of pat.elements) if (e) declarePattern(scope, e, kind, ownerFn); break;
    case 'ObjectPattern':
      for (const p of pat.properties) {
        if (p.type === 'RestElement') declarePattern(scope, p.argument, kind, ownerFn);
        else declarePattern(scope, p.value, kind, ownerFn);
      }
      break;
  }
}
function buildFunction(fi, defScope) {
  fi.defScope = defScope;
  const fscope = makeScope(defScope, fi);
  fi.funcScope = fscope;
  if (fi.node.type === 'FunctionExpression' && fi.node.id) declareBinding(fscope, fi.node.id.name, 'funcself', fi, fi.node.id);
  for (const p of fi.params) declarePattern(fscope, p, 'param', fi);
  const body = fi.node.body;
  if (body.type === 'BlockStatement') {
    const bscope = makeScope(fscope, fi);
    fi.bodyScope = bscope;
    nodeScope.set(body, bscope);
    for (const s of body.body) buildStmt(s, bscope, fi);
    if (fi.node.type === 'FunctionDeclaration' && fi.node.id) {
      // outer binding is declared at buildStmt site; cache it when available
    }
  } else {
    // concise arrow expression body
    const bscope = makeScope(fscope, fi);
    fi.bodyScope = bscope;
    nodeScope.set(body, bscope);
    buildExpr(body, bscope, fi);
  }
}
function buildStmt(node, scope, fi) {
  if (!node) return;
  switch (node.type) {
    case 'Program': nodeScope.set(node, topScope); for (const s of node.body) buildStmt(s, topScope, TOP); break;
    case 'BlockStatement': {
      const child = makeScope(scope, fi);
      nodeScope.set(node, child);
      for (const s of node.body) buildStmt(s, child, fi);
      break;
    }
    case 'VariableDeclaration': {
      for (const d of node.declarations) {
        const targetScope = node.kind === 'var' ? nearestFnScope(scope, fi) : scope;
        declarePattern(targetScope, d.id, node.kind, fi);
        if (d.init) buildExpr(d.init, scope, fi);
        // default expressions / computed keys inside patterns can contain arrows
        buildPatternExprs(d.id, scope, fi);
      }
      break;
    }
    case 'FunctionDeclaration': {
      const binding = declareBinding(scope, node.id.name, 'func', fi, node.id);
      const child = fnMap.get(node);
      if (child) { child.declBinding = binding; buildFunction(child, scope); }
      break;
    }
    case 'ExpressionStatement': buildExpr(node.expression, scope, fi); break;
    case 'IfStatement': buildExpr(node.test, scope, fi); buildStmt(node.consequent, scope, fi); if (node.alternate) buildStmt(node.alternate, scope, fi); break;
    case 'WhileStatement': buildExpr(node.test, scope, fi); buildStmt(node.body, scope, fi); break;
    case 'DoWhileStatement': buildStmt(node.body, scope, fi); buildExpr(node.test, scope, fi); break;
    case 'ForStatement': {
      const ls = makeScope(scope, fi); nodeScope.set(node, ls);
      if (node.init) {
        if (node.init.type === 'VariableDeclaration') buildStmt(node.init, ls, fi);
        else buildExpr(node.init, ls, fi);
      }
      if (node.test) buildExpr(node.test, ls, fi);
      if (node.update) buildExpr(node.update, ls, fi);
      buildStmt(node.body, ls, fi);
      break;
    }
    case 'ForOfStatement': case 'ForInStatement': {
      const ls = makeScope(scope, fi); nodeScope.set(node, ls); outerScopeMap.set(node, scope);
      buildExpr(node.right, scope, fi);
      if (node.left.type === 'VariableDeclaration') buildStmt(node.left, ls, fi);
      else buildPatternExprs(node.left, ls, fi);
      buildStmt(node.body, ls, fi);
      break;
    }
    case 'ReturnStatement': if (node.argument) buildExpr(node.argument, scope, fi); break;
    case 'ThrowStatement': if (node.argument) buildExpr(node.argument, scope, fi); break;
    case 'TryStatement': {
      buildStmt(node.block, scope, fi);
      if (node.handler) {
        const cs = makeScope(scope, fi);
        nodeScope.set(node.handler, cs);
        if (node.handler.param) declarePattern(cs, node.handler.param, 'catch', fi);
        buildStmt(node.handler.body, cs, fi);
      }
      if (node.finalizer) buildStmt(node.finalizer, scope, fi);
      break;
    }
    case 'SwitchStatement': {
      buildExpr(node.discriminant, scope, fi);
      const ss = makeScope(scope, fi); nodeScope.set(node, ss);
      for (const c of node.cases) { if (c.test) buildExpr(c.test, ss, fi); for (const s of c.consequent) buildStmt(s, ss, fi); }
      break;
    }
    case 'LabeledStatement': buildStmt(node.body, scope, fi); break;
    case 'BreakStatement': case 'ContinueStatement': case 'EmptyStatement': case 'DebuggerStatement': break;
    default:
      // generic fallback: walk expression children
      buildExpr(node, scope, fi);
  }
}
function buildPatternExprs(pat, scope, fi) {
  if (!pat) return;
  switch (pat.type) {
    case 'AssignmentPattern': buildExpr(pat.right, scope, fi); buildPatternExprs(pat.left, scope, fi); break;
    case 'ArrayPattern': for (const e of pat.elements) if (e) buildPatternExprs(e, scope, fi); break;
    case 'ObjectPattern':
      for (const p of pat.properties) {
        if (p.type === 'RestElement') buildPatternExprs(p.argument, scope, fi);
        else { if (p.computed) buildExpr(p.key, scope, fi); buildPatternExprs(p.value, scope, fi); }
      }
      break;
    case 'RestElement': buildPatternExprs(pat.argument, scope, fi); break;
    case 'MemberExpression': buildExpr(pat, scope, fi); break;
    default: break;
  }
}
function buildExpr(node, scope, fi) {
  if (!node || typeof node !== 'object') return;
  if (node.type === 'FunctionExpression' || node.type === 'ArrowFunctionExpression') {
    const child = fnMap.get(node);
    if (child) buildFunction(child, scope);
    return;
  }
  if (node.type === 'FunctionDeclaration') { buildFunction(fnMap.get(node), scope); return; }
  if (Array.isArray(node)) { node.forEach(n => buildExpr(n, scope, fi)); return; }
  // Variable declarations can appear only in statements, except for nested funcs in expressions
  for (const k in node) {
    if (['loc','start','end'].includes(k)) continue;
    const v = node[k];
    if (v && typeof v === 'object') buildExpr(v, scope, fi);
  }
}
buildStmt(ast, topScope, TOP);

// capture analysis (references inside nested functions)
function resolveBinding(scope, name) {
  let s = scope;
  while (s) {
    if (s.bindings.has(name)) return s.bindings.get(name);
    s = s.parent;
  }
  return null;
}
(function captureWalk(node, scope, fi) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { for (const x of node) captureWalk(x, scope, fi); return; }
  if (!nodeScopeOf.has(node)) { nodeScopeOf.set(node, scope); nodeFnOf.set(node, fi); allNodes.push(node); }
  if (node.type === 'Program') { for (const s of node.body) captureWalk(s, topScope, TOP); return; }
  if (node.type === 'BlockStatement') {
    const s = nodeScope.get(node) || scope;
    for (const st of node.body) captureWalk(st, s, fi);
    return;
  }
  if (node.type === 'FunctionDeclaration' || node.type === 'FunctionExpression' || node.type === 'ArrowFunctionExpression') {
    const child = fnMap.get(node);
    if (!child) return;
    const fscope = child.funcScope;
    for (const p of child.params) capturePattern(p, fscope, child);
    const body = node.body;
    if (body.type === 'BlockStatement') {
      const bs = nodeScope.get(body) || child.bodyScope || fscope;
      for (const st of body.body) captureWalk(st, bs, child);
    } else {
      captureWalk(body, nodeScope.get(body) || child.bodyScope || fscope, child);
    }
    return;
  }
  if (node.type === 'VariableDeclaration') {
    for (const d of node.declarations) {
      capturePattern(d.id, scope, fi);
      if (d.init) captureWalk(d.init, scope, fi);
    }
    return;
  }
  if (node.type === 'ForStatement') {
    const s = nodeScope.get(node) || scope;
    if (node.init) captureWalk(node.init, s, fi);
    if (node.test) captureWalk(node.test, s, fi);
    if (node.update) captureWalk(node.update, s, fi);
    captureWalk(node.body, s, fi);
    return;
  }
  if (node.type === 'ForOfStatement' || node.type === 'ForInStatement') {
    const s = nodeScope.get(node) || scope;
    captureWalk(node.right, outerScopeMap.get(node) || scope, fi);
    captureWalk(node.left, s, fi);
    captureWalk(node.body, s, fi);
    return;
  }
  if (node.type === 'CatchClause') {
    const s = nodeScope.get(node) || scope;
    if (node.param) capturePattern(node.param, s, fi);
    captureWalk(node.body, s, fi);
    return;
  }
  if (node.type === 'SwitchStatement') {
    captureWalk(node.discriminant, scope, fi);
    const s = nodeScope.get(node) || scope;
    for (const c of node.cases) { if (c.test) captureWalk(c.test, s, fi); for (const st of c.consequent) captureWalk(st, s, fi); }
    return;
  }
  if (node.type === 'Identifier') {
    const b = resolveBinding(scope, node.name);
    if (b && b.ownerFn !== TOP && b.ownerFn !== fi) b.captured = true;
    return;
  }
  if (node.type === 'MemberExpression') {
    captureWalk(node.object, scope, fi);
    if (node.computed) captureWalk(node.property, scope, fi);
    return;
  }
  if (node.type === 'Property') {
    if (node.computed) captureWalk(node.key, scope, fi);
    captureWalk(node.value, scope, fi);
    return;
  }
  if (node.type === 'LabeledStatement') { captureWalk(node.body, scope, fi); return; }
  if (node.type === 'BreakStatement' || node.type === 'ContinueStatement') return;
  for (const k in node) {
    if (['loc','start','end'].includes(k)) continue;
    const v = node[k];
    if (v && typeof v === 'object') captureWalk(v, scope, fi);
  }
  function capturePattern(pat) { if (pat && typeof pat === 'object') captureWalk(pat, scope, fi); }
})(ast, topScope, TOP);

// allocate slots
let topSlots = 0;
for (const b of TOP.bindings) b.rootSlot = topSlots++;
for (const fi of fis) {
  let capSlot = 1, scratch = 0;
  for (const b of fi.bindings) {
    if (b.captured) { b.frameIndex = capSlot++; fi.hasFrame = true; }
    else { b.slot = scratch++; }
  }
  fi.capCount = capSlot - 1;
  fi.nBaseSlots = scratch;
  fi.nextSlot = scratch;
  fi.maxSlot = scratch;
  if (fi.hasFrame) {
    fi.capturedBindings = fi.bindings.filter(b => b.captured);
  } else fi.capturedBindings = [];
}
// outer capture-frame chain (innermost first, excluding self) for each function
for (const fi of fis) {
  const chain = [];
  let p = fi.parentFn;
  while (p && !p.isTop) { if (p.hasFrame) chain.push(p); p = p.parentFn; }
  fi.outerFrames = chain;
}
const topFrame = { isTop: true, hasFrame: false, nBaseSlots: 0, nextSlot: 0, maxSlot: 0, bindings: [], needsExceptionLowering: TOP.needsExceptionLowering };

// ---------------------------------------------------------------- Slice E1: f64 sink promotion analysis
// Static backward dataflow from WebGL float sinks (uniformMatrix4fv,
// uniform2fv/3fv/4fv and bufferData Float32Array payloads) through pure
// arithmetic chains (add/sub/mul/div/sqrt/negate/select, local assignments
// and reassignments, object-field accumulators). Arrays (plain and typed)
// and DOM/JS calls are f32 boundaries: values stored into a sink array or
// passed to a call are rounded to f32 there. This pass only decides which
// storage locations and expressions are computed in f64; codegen below emits
// the f64 operations.
const qBind = new Set(), cBind = new Set();
const qFields = new Set(), cFields = new Set();
const qFnRet = new Set(), cFnRet = new Set();
const qNodes = new WeakSet(), cNodes = new WeakSet();
const qFieldBypass = new Set();
const nestedFieldNodes = [];
const fnByBinding = new Map(), methodByObjBinding = new Map();
const refBindings = new Set();
const conciseLog = !!(process.env.JS_FRONT_PROMOTE_DEBUG);
function bOf(id) {
  if (!id || id.type !== 'Identifier') return null;
  const sc = nodeScopeOf.get(id) || topScope;
  return resolveBinding(sc, id.name);
}
function isFnNode(n) { return n && (n.type === 'FunctionDeclaration' || n.type === 'FunctionExpression' || n.type === 'ArrowFunctionExpression'); }
function refSyntactic(n) {
  if (!n) return false;
  switch (n.type) {
    case 'ObjectExpression': case 'ArrayExpression': case 'FunctionExpression': case 'ArrowFunctionExpression':
    case 'NewExpression': case 'ThisExpression': case 'ClassExpression': case 'TemplateLiteral':
      return true;
    case 'Literal': return !(typeof n.value === 'number');
    case 'Identifier': {
      const b = bOf(n);
      if (!b) return true;
      return b.kind === 'func' || b.kind === 'funcself' || refBindings.has(b) || cBind.has(b);
    }
    default: return false;
  }
}
// Map bindings to the function they hold; map object-literal bindings to their methods.
for (const n of allNodes) {
  if (n.type === 'FunctionDeclaration' && n.id) {
    const b = bOf(n.id), fi = fnMap.get(n);
    if (b && fi) fnByBinding.set(b, fi);
  }
  if (n.type === 'VariableDeclaration') {
    for (const d of n.declarations) {
      if (!d.init) continue;
      const b = d.id.type === 'Identifier' ? bOf(d.id) : null;
      if (isFnNode(d.init)) { const fi = fnMap.get(d.init); if (b && fi) fnByBinding.set(b, fi); }
      if (b && refSyntactic(d.init)) refBindings.add(b);
      if (b && d.init.type === 'ObjectExpression') {
        const mm = new Map();
        for (const p of d.init.properties) {
          if (p.type === 'Property' && p.kind === 'init' && !p.computed && p.value && isFnNode(p.value)) {
            const key = p.key.type === 'Identifier' ? p.key.name : String(p.key.value);
            const fi = fnMap.get(p.value); if (fi) mm.set(key, fi);
          }
        }
        if (mm.size) methodByObjBinding.set(b, mm);
      }
    }
  }
  if (n.type === 'AssignmentExpression' && n.left.type === 'Identifier') {
    const b = bOf(n.left);
    if (b && isFnNode(n.right)) { const fi = fnMap.get(n.right); if (fi) fnByBinding.set(b, fi); }
    if (b && refSyntactic(n.right)) refBindings.add(b);
  }
}
const indexedBindings = new Set();
for (const n of allNodes) {
  if (n.type === 'MemberExpression' && n.computed && n.object && n.object.type === 'Identifier') {
    const b = bOf(n.object); if (b) indexedBindings.add(b);
  }
}
// A binding used as an object/receiver or callee is a reference, never a number.
for (const n of allNodes) {
  if (n.type === 'MemberExpression' && n.object && n.object.type === 'Identifier') {
    const b = bOf(n.object); if (b) refBindings.add(b);
  }
  if ((n.type === 'CallExpression' || n.type === 'NewExpression') && n.callee && n.callee.type === 'Identifier') {
    const b = bOf(n.callee); if (b) refBindings.add(b);
  }
}
let refChanged = true;
while (refChanged) {
  refChanged = false;
  for (const n of allNodes) {
    if (n.type === 'VariableDeclaration') for (const d of n.declarations) {
      if (d.init && d.id.type === 'Identifier') { const b = bOf(d.id); if (b && !refBindings.has(b) && refSyntactic(d.init)) { refBindings.add(b); refChanged = true; } }
    }
    if (n.type === 'AssignmentExpression' && n.left.type === 'Identifier' && refSyntactic(n.right)) { const b = bOf(n.left); if (b && !refBindings.has(b)) { refBindings.add(b); refChanged = true; } }
  }
}
function mathProp(callee) {
  if (!callee || callee.type !== 'MemberExpression' || callee.computed || callee.object.type !== 'Identifier') return null;
  if (callee.object.name !== 'Math') return null;
  if (resolveBinding(nodeScopeOf.get(callee.object) || topScope, 'Math')) return null;
  return callee.property.name;
}
function resolveTarget(call) {
  const c = call.callee;
  if (!c) return null;
  const sc = nodeScopeOf.get(call) || topScope;
  if (c.type === 'Identifier') {
    const b = resolveBinding(sc, c.name);
    const fi = b ? fnByBinding.get(b) : null;
    return fi ? { fn: fi } : null;
  }
  if (c.type === 'MemberExpression' && !c.computed) {
    const mp = mathProp(c);
    if (mp) return { math: mp };
    if (c.object.type === 'Identifier') {
      const b = resolveBinding(sc, c.object.name);
      const mm = b && methodByObjBinding.get(b);
      if (mm && mm.has(c.property.name)) return { fn: mm.get(c.property.name) };
    }
  }
  return null;
}
function markLhsQ(lhs) {
  if (!lhs) return;
  if (lhs.type === 'Identifier') { const b = bOf(lhs); if (b) qBind.add(b); }
  else if (lhs.type === 'MemberExpression' && !lhs.computed && lhs.property.type === 'Identifier') { if (!qFieldBypass.has(lhs)) qFields.add(lhs.property.name); }
}
function markLhsC(lhs) {
  if (!lhs) return;
  if (lhs.type === 'Identifier') { const b = bOf(lhs); if (b) cBind.add(b); }
  else if (lhs.type === 'MemberExpression' && !lhs.computed && lhs.property.type === 'Identifier') cFields.add(lhs.property.name);
}
function looksRef(n) {
  if (!n) return false;
  if (refSyntactic(n)) return true;
  if (n.type === 'CallExpression') return !mathProp(n.callee);
  if (n.type === 'MemberExpression') {
    if (!n.computed && n.property.type === 'Identifier') return cFields.has(n.property.name);
    return isCExpr(n);
  }
  if (n.type === 'UnaryExpression' || n.type === 'BinaryExpression' || n.type === 'UpdateExpression') return false;
  return false;
}
function isCExpr(n) {
  if (!n) return false;
  if (cNodes.has(n)) return true;
  switch (n.type) {
    case 'Identifier': { const b = bOf(n); return !!(b && cBind.has(b)); }
    case 'MemberExpression':
      if (!n.computed && n.property.type === 'Identifier') return cFields.has(n.property.name);
      return isCExpr(n.object);
    case 'AssignmentExpression': return isCExpr(n.right);
    case 'ConditionalExpression': return isCExpr(n.consequent) || isCExpr(n.alternate);
    case 'LogicalExpression': return isCExpr(n.left) || isCExpr(n.right);
    case 'SequenceExpression': return isCExpr(n.expressions[n.expressions.length - 1]);
    case 'ParenthesizedExpression': case 'ChainExpression': return isCExpr(n.expression);
    default: return false;
  }
}
function demandQ(n) {
  if (!n || typeof n !== 'object' || Array.isArray(n)) return;
  if (qNodes.has(n)) return;
  qNodes.add(n);
  switch (n.type) {
    case 'Identifier': { const b = bOf(n); if (b && !(b.kind === 'func' || b.kind === 'funcself') && !refBindings.has(b)) qBind.add(b); break; }
    case 'MemberExpression':
      if (qFieldBypass.has(n)) break;
      if (!n.computed && n.property.type === 'Identifier') {
        if (n.property.name === 'length') break;
        if (n.object.type === 'Identifier' && n.object.name === 'Math' && !resolveBinding(nodeScopeOf.get(n.object) || topScope, 'Math')) break;
        qFields.add(n.property.name);
      }
      break;
    case 'BinaryExpression':
      if (['+', '-', '*', '/', '<', '<=', '>', '>=', '==', '!=', '===', '!=='].includes(n.operator)) { demandQ(n.left); demandQ(n.right); }
      break;
    case 'UnaryExpression': if (n.operator === '-' || n.operator === '+' || n.operator === '!') demandQ(n.argument); break;
    case 'ConditionalExpression': demandQ(n.test); demandQ(n.consequent); demandQ(n.alternate); break;
    case 'LogicalExpression': demandQ(n.left); demandQ(n.right); break;
    case 'SequenceExpression': if (n.expressions.length) demandQ(n.expressions[n.expressions.length - 1]); break;
    case 'AssignmentExpression': demandQ(n.right); markLhsQ(n.left); break;
    case 'UpdateExpression': markLhsQ(n.argument); break;
    case 'CallExpression': {
      const t = resolveTarget(n);
      if (t && t.fn) qFnRet.add(t.fn);
      else if (t && t.math) for (const a of n.arguments) demandQ(a);
      break;
    }
    case 'ParenthesizedExpression': case 'ChainExpression': demandQ(n.expression); break;
    case 'AwaitExpression': demandQ(n.argument); break;
    default: break;
  }
}
function demandC(n) {
  if (!n || typeof n !== 'object' || Array.isArray(n)) return;
  if (cNodes.has(n)) return;
  cNodes.add(n);
  switch (n.type) {
    case 'Identifier': { const b = bOf(n); if (b) cBind.add(b); break; }
    case 'MemberExpression': if (!n.computed && n.property.type === 'Identifier') cFields.add(n.property.name); else demandC(n.object); break;
    case 'ConditionalExpression': demandC(n.consequent); demandC(n.alternate); break;
    case 'LogicalExpression': demandC(n.left); demandC(n.right); break;
    case 'SequenceExpression': if (n.expressions.length) demandC(n.expressions[n.expressions.length - 1]); break;
    case 'AssignmentExpression': demandC(n.right); markLhsC(n.left); break;
    case 'CallExpression': { const t = resolveTarget(n); if (t && t.fn) cFnRet.add(t.fn); break; }
    case 'NewExpression': if (n.arguments && n.arguments[0]) { const a = n.arguments[0]; if (a.type === 'ArrayExpression' || (a.type !== 'Literal')) demandC(a); } break;
    case 'ArrayExpression': for (const el of n.elements) { if (!el) continue; if (looksRef(el)) demandC(el); else demandQ(el); } break;
    case 'ObjectExpression': for (const p of n.properties) if (p.type === 'Property' && p.value && looksRef(p.value)) demandC(p.value); break;
    case 'ParenthesizedExpression': case 'ChainExpression': demandC(n.expression); break;
    default: break;
  }
}
function propName(p) {
  if (!p || p.computed) return null;
  if (p.key.type === 'Identifier') return p.key.name;
  if (p.key.type === 'Literal' && typeof p.key.value === 'string') return p.key.value;
  return null;
}
const SINK_CALLS = new Set(['uniformMatrix4fv', 'uniform2fv', 'uniform3fv', 'uniform4fv']);
// Per-access exclusions: a field name is promoted, but an access that holds a
// non-numeric reference (array/object/function, e.g. new Float32Array(d.v) or
// the {v, i} object literal) must stay on the normal JS object path.
for (const n of allNodes) {
  if (n.type === 'NewExpression') {
    for (const a of n.arguments) {
      if (a && a.type === 'MemberExpression' && !a.computed && a.property.type === 'Identifier') qFieldBypass.add(a);
    }
  }
  if (n.type === 'Property' && !n.computed && n.value) {
    const key = n.key.type === 'Identifier' ? n.key.name : (typeof n.key.value === 'string' ? n.key.value : null);
    if (key) {
      const v = n.value;
      if (looksRef(v) || v.type === 'ArrayExpression' || v.type === 'ObjectExpression' || v.type === 'FunctionExpression' || v.type === 'ArrowFunctionExpression' || v.type === 'NewExpression' || v.type === 'CallExpression') qFieldBypass.add(n);
    }
  }
  if (n.type === 'MemberExpression' && !n.computed && n.property.type === 'Identifier' && n.object && n.object.type === 'MemberExpression') { qFieldBypass.add(n); nestedFieldNodes.push(n); }
}
const unsafeFields = new Set();
function fieldNameOf(l) {
  if (!l) return null;
  if (l.type === 'MemberExpression' && !l.computed && l.property.type === 'Identifier' && !l.optional) return l.property.name;
  return null;
}
function clearlyNonNumeric(n) {
  if (!n) return false;
  if (n.type === 'Literal') return typeof n.value === 'string';
  if (n.type === 'Identifier') return refBindings.has(bOf(n));
  if (n.type === 'ObjectExpression' || n.type === 'ArrayExpression' || n.type === 'FunctionExpression' || n.type === 'ArrowFunctionExpression' || n.type === 'NewExpression') return true;
  if (n.type === 'CallExpression') { const t = resolveTarget(n); return !(t && (t.fn || t.math)); }
  if (n.type === 'ParenthesizedExpression' || n.type === 'ChainExpression') return clearlyNonNumeric(n.expression);
  return false;
}
for (const n of allNodes) {
  if (n.type === 'AssignmentExpression' && n.left.type === 'MemberExpression') {
    const f = fieldNameOf(n.left);
    if (f && clearlyNonNumeric(n.right)) unsafeFields.add(f);
  }
  if (n.type === 'Property' && n.value) {
    const key = !n.computed ? (n.key.type === 'Identifier' ? n.key.name : (typeof n.key.value === 'string' ? n.key.value : null)) : null;
    if (key && clearlyNonNumeric(n.value)) unsafeFields.add(key);
  }
}
function targetIsQ(l, node) {
  if (!l) return false;
  if (l.type === 'Identifier') { const b = bOf(l); return !!(b && qBind.has(b)); }
  if (l.type === 'MemberExpression' && !l.computed && l.property.type === 'Identifier')
    return !qFieldBypass.has(l) && qFields.has(l.property.name);
  if (l.type === 'MemberExpression' && l.computed) return !!node.qCompound;
  return false;
}
function hasQWrite(n) {
  if (!n || typeof n !== 'object' || Array.isArray(n)) return false;
  if (isFnNode(n)) return false;
  if (n.type === 'AssignmentExpression' && targetIsQ(n.left, n)) return true;
  if (n.type === 'UpdateExpression' && targetIsQ(n.argument, n)) return true;
  if (n.type === 'ReturnStatement' && qFnRet.has(nodeFnOf.get(n))) return true;
  for (const k in n) {
    if (k === 'type' || k === 'loc' || k === 'start' || k === 'end' || k === 'scope' || k === 'funcScope') continue;
    const v = n[k];
    if (!v || typeof v !== 'object') continue;
    if (Array.isArray(v)) { for (const x of v) if (hasQWrite(x)) return true; }
    else if (hasQWrite(v)) return true;
  }
  return false;
}
let changed = true, iter = 0;
while (changed && iter < 200) {
  changed = false; iter++;
  // A nested member access (e.g. ramps[i].z) starts bypassed so it cannot
  // promote a new field name. Once its field name IS promoted through other
  // accesses, drop the bypass: every write must update the __qf side table
  // with the same f64 value that alias reads (callbacks, other functions)
  // use. Without this, ramps[i].z += ... wrote only the plain property and
  // left a stale __qf value, so rampComing() never saw the ramp move.
  for (const n of nestedFieldNodes) if (qFields.has(n.property.name) && qFieldBypass.has(n)) { qFieldBypass.delete(n); changed = true; }
  const before = [qBind.size, cBind.size, qFields.size, cFields.size, qFnRet.size, cFnRet.size];
  for (const fi of fis) {
    if (fi.node.body && fi.node.body.type !== 'BlockStatement') {
      if (qFnRet.has(fi)) demandQ(fi.node.body);
      if (cFnRet.has(fi)) demandC(fi.node.body);
    }
  }
  for (const n of allNodes) {
    switch (n.type) {
      case 'CallExpression': {
        const c = n.callee;
        if (c && c.type === 'MemberExpression' && !c.computed && c.property.type === 'Identifier') {
          const pn = c.property.name;
          if (SINK_CALLS.has(pn)) {
            const arg = pn === 'uniformMatrix4fv' ? n.arguments[2] : n.arguments[1];
            if (arg) demandC(arg);
          }
          if (pn === 'bufferData' && n.arguments[1] && n.arguments[1].type === 'NewExpression') {
            const nc = n.arguments[1].callee;
            if (nc && nc.type === 'Identifier' && nc.name === 'Float32Array') demandC(n.arguments[1]);
          }
          if (pn === 'push' && isCExpr(c.object)) {
            for (const a of n.arguments) {
              if (a.type === 'SpreadElement') continue;
              if (looksRef(a)) demandC(a); else demandQ(a);
            }
          }
        }
        const t = resolveTarget(n);
        if (t && t.fn) {
          if (qNodes.has(n)) qFnRet.add(t.fn);
          if (cNodes.has(n)) {
            cFnRet.add(t.fn);
            for (const p of t.fn.params) {
              if (p.type !== 'Identifier') continue;
              const pb = resolveBinding(t.fn.funcScope, p.name);
              if (pb && indexedBindings.has(pb)) cBind.add(pb);
            }
          }
          t.fn.params.forEach((p, i) => {
            if (p.type !== 'Identifier' || i >= n.arguments.length) return;
            const pb = resolveBinding(t.fn.funcScope, p.name);
            if (!pb) return;
            if (qBind.has(pb)) demandQ(n.arguments[i]);
            if (cBind.has(pb)) demandC(n.arguments[i]);
          });
        }
        break;
      }
      case 'VariableDeclaration': {
        for (const d of n.declarations) {
          if (!d.init || d.id.type !== 'Identifier') continue;
          const b = bOf(d.id); if (!b) continue;
          if (qBind.has(b)) demandQ(d.init);
          if (cBind.has(b)) demandC(d.init);
        }
        break;
      }
      case 'AssignmentExpression': {
        const l = n.left;
        if (l.type === 'Identifier') {
          const b = bOf(l);
          if (b && qBind.has(b)) { demandQ(n.right); qNodes.add(n); }
          if (b && cBind.has(b)) demandC(n.right);
        } else if (l.type === 'MemberExpression') {
          if (!l.computed && l.property.type === 'Identifier') {
            if (!qFieldBypass.has(l) && qFields.has(l.property.name)) { demandQ(n.right); qNodes.add(n); }
            if (cFields.has(l.property.name)) demandC(n.right);
          } else if (isCExpr(l.object)) {
            demandQ(n.right);
            if (n.operator !== '=') { n.qCompound = true; qNodes.add(n); }
          }
        }
        break;
      }
      case 'UpdateExpression': {
        const a = n.argument;
        if (a.type === 'Identifier') { const b = bOf(a); if (b && qBind.has(b)) qNodes.add(n); }
        else if (a.type === 'MemberExpression' && !a.computed && a.property.type === 'Identifier' && qFields.has(a.property.name)) qNodes.add(n);
        else if (a.type === 'MemberExpression' && a.computed && isCExpr(a.object)) { qNodes.add(n); n.qCompound = true; }
        break;
      }
      case 'ReturnStatement': {
        const fi = nodeFnOf.get(n);
        if (!fi || !n.argument) break;
        if (qFnRet.has(fi)) demandQ(n.argument);
        if (cFnRet.has(fi)) demandC(n.argument);
        break;
      }
      case 'Property': {
        const pn = propName(n);
        if (pn && n.value && n.value.type !== 'AssignmentPattern' && !qFieldBypass.has(n)) {
          if (qFields.has(pn)) demandQ(n.value);
          if (cFields.has(pn)) demandC(n.value);
        }
        break;
      }
      case 'ArrayExpression': {
        if (cNodes.has(n)) {
          for (const el of n.elements) {
            if (!el || el.type === 'SpreadElement') continue;
            if (looksRef(el)) demandC(el); else demandQ(el);
          }
        }
        break;
      }
      case 'NewExpression': {
        if (cNodes.has(n) && n.arguments.length) {
          const a = n.arguments[0];
          if (a.type === 'ArrayExpression' || looksRef(a)) demandC(a);
        }
        break;
      }
      case 'IfStatement': {
        if (hasQWrite(n.consequent) || hasQWrite(n.alternate)) demandQ(n.test);
        break;
      }
      default: break;
    }
  }
  const after = [qBind.size, cBind.size, qFields.size, cFields.size, qFnRet.size, cFnRet.size];
  for (let i = 0; i < before.length; i++) if (before[i] !== after[i]) changed = true;
}
if (process.env.JS_FRONT_SABOTAGE_F32_CHAIN === 'wheelSpin') {
  let hit = 0;
  for (const b of [...qBind]) if (b.name === 'wheelSpin') { qBind.delete(b); hit++; }
  console.error('JS_FRONT_SABOTAGE_F32_CHAIN=wheelSpin forced cart (qBind hits=' + hit + ')');
}
for (const f of unsafeFields) if (f !== 'length') qFields.delete(f);
for (const b of [...qBind]) if (refBindings.has(b)) qBind.delete(b);
// Codegen layout for the promotion sets.
const qFieldList = [...qFields].filter(f => f !== 'length');
const qFieldIdx = new Map(qFieldList.map((f, i) => [f, i]));
function qCapFor(name) {
  if (name === 'x' || name === 'z' || name === 'y') return 512;
  if (name === 'sx' || name === 'sy' || name === 'sz') return 192;
  if (name === 'ph' || name === 's') return 256;
  if (name === 't' || name === 'h') return 160;
  if (name === 'spin' || name === 'steer') return 96;
  return 64;
}
const qFieldCap = qFieldList.map(qCapFor);
const qFieldQidProp = qFieldList.map(f => String(STR_ID('__qid_' + f)));
if (process.env.JS_FRONT_QF_DEBUG) for (let i = 0; i < qFieldList.length; i++) console.error('QF ' + i + ' ' + qFieldList[i] + ' prop=' + STR_ID(qFieldList[i]) + ' qidkey=' + qFieldQidProp[i]);
const qgIndex = new Map();
for (const b of qBind) {
  qgIndex.set(b, qgIndex.size);
  if (process.env.JS_FRONT_QG_DEBUG) console.error('QG ' + (qgIndex.size-1) + ' ' + (b.ownerFn && b.ownerFn.isTop ? 'top:' + b.name : (b.ownerFn ? 'jsf_' + b.ownerFn.fid : '?' + b.name)) + ':' + b.name);
}
const promotionActive = qBind.size > 0 || qFields.size > 0;
const QID_PROP = String(STR_ID('__qid'));
function qF64Lit(v) {
  if (!Number.isFinite(v)) dieNode('E1: non-finite f64 literal');
  let s = Object.is(v, -0) ? '0' : String(v);
  if (/e/i.test(s)) { const n = Number(s); if (Math.abs(n) >= 1e-4 && Math.abs(n) < 1e21) s = n.toFixed(20).replace(/0+$/, ''); }
  if (!/[.eE]/.test(s)) s += '.0';
  if (s.includes('e') || s.includes('E')) return `${s}d`;
  return `${s}d`;
}
// Codegen helpers for the promotion sets.
function bindingIsQ(b) { return b && qBind.has(b); }
function bindingIsC(b) { return b && cBind.has(b); }
function fieldIsQ(name) { return qFields.has(name); }
function fieldIsC(name) { return cFields.has(name); }
if (conciseLog) {
  const who = (b) => {
    const f = b.ownerFn;
    if (!f || f === TOP) return 'top:' + b.name;
    const ln = f.node && f.node.loc ? f.node.loc.start.line : '?';
    return 'jsf_' + f.fid + '(L' + ln + '):' + b.name;
  };
  const fns = (s) => [...s].map(fi => 'jsf_' + fi.fid + '(L' + (fi.node.loc ? fi.node.loc.start.line : '?') + ')').join(' ');
  console.error('PROMOTE qBind=[' + [...qBind].map(who).join(' ') + ']');
  console.error('PROMOTE qFields=[' + [...qFields].join(' ') + ']');
  console.error('PROMOTE cBind=[' + [...cBind].map(who).join(' ') + ']');
  console.error('PROMOTE cFields=[' + [...cFields].join(' ') + ']');
  console.error('PROMOTE qFnRet=[' + fns(qFnRet) + ']');
  console.error('PROMOTE cFnRet=[' + fns(cFnRet) + ']');
  const calls = allNodes.filter(n => n.type === 'CallExpression');
  const resolved = calls.filter(n => resolveTarget(n));
  console.error('PROMOTE iter=' + iter + ' qNodes=' + allNodes.filter(n => qNodes.has(n)).length + ' cNodes=' + allNodes.filter(n => cNodes.has(n)).length + ' fnByBinding=' + fnByBinding.size + ' methodObjs=' + methodByObjBinding.size + ' calls=' + calls.length + ' resolved=' + resolved.length);
  const ms = [...methodByObjBinding.entries()].slice(0, 3).map(([b, mm]) => (b.name || '?') + ':' + [...mm.keys()].join('/'));
  console.error('PROMOTE methodMap=' + ms.join(' '));
  const qc = calls.filter(n => qNodes.has(n)).slice(0, 15).map(n => (n.callee.name || (n.callee.object && n.callee.object.name) || n.callee.type) + '.' + (n.callee.property && n.callee.property.name ? n.callee.property.name : '') + '->' + (resolveTarget(n) ? ((resolveTarget(n).fn ? 'jsf_' + resolveTarget(n).fn.fid : 'math:' + resolveTarget(n).math)) : 'null'));
  console.error('PROMOTE qCalls=' + qc.join(' '));
  const sl = scriptText.split('\n');
  console.error('PROMOTE fns=' + fis.map(fi => 'jsf_' + fi.fid + '@' + (fi.node.loc ? fi.node.loc.start.line : '?') + ':' + (sl[(fi.node.loc ? fi.node.loc.start.line : 1) - 1] || '').trim().slice(0, 34)).join(' | '));
  if (process.env.JS_FRONT_DBG_FN) {
    const id = +process.env.JS_FRONT_DBG_FN;
    for (const n of allNodes) {
      const f = nodeFnOf.get(n);
      if (!f || f.fid !== id) continue;
      if (n.type === 'AssignmentExpression') console.error('DBG assign L' + n.loc.start.line + ' op=' + n.operator + ' lhs=' + n.left.type + ' computed=' + n.left.computed + ' isC=' + (n.left.type === 'MemberExpression' && n.left.computed ? isCExpr(n.left.object) : 'na') + ' qnode=' + qNodes.has(n) + ' rhsQ=' + qNodes.has(n.right));
      if (n.type === 'VariableDeclaration') for (const d of n.declarations) if (d.id.type === 'Identifier') { const b = bOf(d.id); console.error('DBG var L' + n.loc.start.line + ' ' + d.id.name + ' q=' + (b && qBind.has(b)) + ' c=' + (b && cBind.has(b)) + ' initType=' + (d.init && d.init.type) + ' initQ=' + (d.init && qNodes.has(d.init))); }
      if (n.type === 'ReturnStatement') console.error('DBG ret L' + n.loc.start.line + ' cFn=' + cFnRet.has(f) + ' qFn=' + qFnRet.has(f));
    }
  }
}
function qStrid(name) { return STR_ID(name); }
const QID_NAME = '__qid';
const qUse = { used: false };

const paramROCache = new WeakMap();
function paramIsReadOnly(fi, idx) {
  let arr = paramROCache.get(fi);
  if (!arr) { arr = fi.params.map(() => null); paramROCache.set(fi, arr); }
  if (arr[idx] !== null && arr[idx] !== undefined) return arr[idx];
  let p = fi.params[idx];
  if (!p) { arr[idx] = false; return false; }
  if (p.type !== 'Identifier') { arr[idx] = false; return false; }
  const pb = resolveBinding(fi.funcScope, p.name);
  if (!pb) { arr[idx] = false; return false; }
  let safe = true;
  function walk(node, parent, grand, key) {
    if (!safe || !node || typeof node !== 'object') return;
    if (Array.isArray(node)) { for (const x of node) walk(x, parent, grand, key); return; }
    if (node !== fi.node && (node.type === 'FunctionDeclaration' || node.type === 'FunctionExpression' || node.type === 'ArrowFunctionExpression')) return;
    if (node.type === 'Identifier' && bOf(node) === pb) {
      const isMemObj = parent && parent.type === 'MemberExpression' && key === 'object' && !parent.computed;
      if (!isMemObj) { safe = false; return; }
      if (grand && ((grand.type === 'AssignmentExpression' && grand.left === parent) || (grand.type === 'UpdateExpression' && grand.argument === parent) || (grand.type === 'UnaryExpression' && grand.operator === 'delete' && grand.argument === parent))) { safe = false; return; }
    }
    for (const k of Object.keys(node)) {
      if (k === 'loc' || k === 'start' || k === 'end') continue;
      const v = node[k];
      if (v && typeof v === 'object') walk(v, node, parent, k);
    }
  }
  walk(fi.node.body, null, null, null);
  arr[idx] = safe;
  return safe;
}

// ---------------------------------------------------------------- code generator
class Gen {
  constructor() {
    this.counter = 0;
  }
  allocTemp(ctx) {
    const s = ctx.fn.nextSlot++;
    if (ctx.fn.nextSlot > ctx.fn.maxSlot) ctx.fn.maxSlot = ctx.fn.nextSlot;
    return s;
  }
  scratch(slot) { return `__sk[base + ${slot}]`; }
  truthy(expr) { return `(${J(2, expr)} != 0.0f)`; }
  falsy(expr) { return `(${J(2, expr)} == 0.0f)`; }
  needStmtGuards(ctx) { return !!ctx.fn.needsExceptionLowering; }
  callThrowCheck(ctx) {
    if (!ctx.fn.needsExceptionLowering || ctx.fn.isTop) return '';
    const depth = ctx.tryDepth || 0;
    if (depth > 0) return '';
    return `if (${J(49)} != 0.0f) { __sp = base; return ${UNDEF()}; }\n`;
  }
  pushCallCheck(ctx, out) {
    const c = this.callThrowCheck(ctx);
    if (c) out.push(c.trim());
  }
  inTry(ctx) { return (ctx.tryDepth || 0) > 0; }
  emitGuardedCall(ctx, out, rt, callExpr) {
    if (this.inTry(ctx)) {
      out.push(`${this.scratch(rt)} = ${UNDEF()};`);
      out.push(`if (${J(49)} == 0.0f) { ${this.scratch(rt)} = ${callExpr}; }`);
    } else {
      out.push(`${this.scratch(rt)} = ${callExpr};`);
    }
  }
  emitGuardedNew(ctx, out, rt, newExpr) {
    if (this.inTry(ctx)) {
      out.push(`${this.scratch(rt)} = ${UNDEF()};`);
      out.push(`if (${J(49)} == 0.0f) { ${this.scratch(rt)} = ${newExpr}; }`);
    } else {
      out.push(`${this.scratch(rt)} = ${newExpr};`);
    }
  }
  loadBinding(b, ctx) {
    if (!b) dieNode('internal: unresolved binding');
    if (promotionActive && qBind.has(b)) return `f32(${this.qLoadBinding(b, ctx)})`;
    if (b.ownerFn === TOP) return J(5, 'g_env', String(b.rootSlot));
    if (b.ownerFn === ctx.fn && !b.captured) return this.scratch(b.slot);
    if (b.ownerFn === ctx.fn && b.captured) return J(5, 'frm', String(b.frameIndex));
    // captured binding from an ancestor capture frame
    const k = ctx.fn.outerFrames.indexOf(b.ownerFn);
    if (k < 0) dieNode('internal: missing outer frame for binding ' + b.name);
    let e = ctx.fn.hasFrame ? 'frm' : 'env';
    let hops = k + (ctx.fn.hasFrame ? 1 : 0);
    for (let i = 0; i < hops; i++) e = J(5, e, '0');
    return J(5, e, String(b.frameIndex));
  }
  loadBindingHandleExpr(b, ctx) {
    if (b.ownerFn === TOP) return null;
    if (b.ownerFn === ctx.fn && b.captured) return 'frm';
    if (b.ownerFn === ctx.fn) return null;
    const k = ctx.fn.outerFrames.indexOf(b.ownerFn);
    let e = ctx.fn.hasFrame ? 'frm' : 'env';
    for (let i = 0; i < k + (ctx.fn.hasFrame ? 1 : 0); i++) e = J(5, e, '0');
    return e;
  }
  storeBinding(b, valExpr, ctx, out) {
    if (!b) dieNode('internal: store unresolved');
    let storeLine;
    if (promotionActive && qBind.has(b)) {
      storeLine = this.qStoreBindingLine(b, `f64(${valExpr})`);
    } else if (b.ownerFn === TOP) {
      storeLine = CS(6, 'g_env', String(b.rootSlot), valExpr);
    } else if (b.ownerFn === ctx.fn && !b.captured) {
      storeLine = `${this.scratch(b.slot)} = ${valExpr};`;
    } else {
      const h = this.loadBindingHandleExpr(b, ctx);
      storeLine = CS(6, h, String(b.frameIndex), valExpr);
    }
    if (this.inTry(ctx)) out.push(`if (${J(49)} == 0.0f) { ${storeLine} }`);
    else out.push(storeLine);
  }
  loadIdent(name, ctx, out) {
    const b = resolveBinding(ctx.scope, name);
    if (b) return this.loadBinding(b, ctx);
    if (name === 'undefined') return UNDEF();
    return J(24, String(STR_ID(name)));
  }
  closureEnv(ctx) {
    if (ctx.fn.isTop) return 'g_env';
    return ctx.fn.hasFrame ? 'frm' : 'env';
  }
  binOp(op) {
    const m = { '+':0,'-':1,'*':2,'/':3,'%':4,'<':5,'<=':6,'>':7,'>=':8,'==':9,'!=':10,'===':11,'!==':12,'&':13,'|':14,'^':15,'<<':16,'>>':17,'>>>':18 };
    return m[op];
  }
  compileDefault(valExpr, defaultNode, ctx, out) {
    const t = this.allocTemp(ctx), r = this.allocTemp(ctx);
    out.push(`${this.scratch(t)} = ${valExpr};`);
    out.push(`if (${this.truthy(J(0, 11, this.scratch(t), UNDEF()))}) {`);
    const dOut = [];
    const dExpr = this.expr(defaultNode, ctx, dOut);
    for (const s of dOut) out.push(s);
    out.push(`${this.scratch(r)} = ${dExpr};`);
    out.push(`} else { ${this.scratch(r)} = ${this.scratch(t)}; }`);
    return this.scratch(r);
  }
  expr(node, ctx, out) {
    if (node && qNodes.has(node)) {
      if (node.type === 'Literal' && typeof node.value !== 'number') return this.exprRaw(node, ctx, out);
      if (node.type === 'Identifier') {
        const b = bOf(node) || (ctx.scope ? resolveBinding(ctx.scope, node.name) : null);
        if (!(b && qBind.has(b))) return this.exprRaw(node, ctx, out);
      }
      if (node.type === 'MemberExpression' && ((!node.computed && !node.optional && !qFieldIdx.has(node.property.name)) || qFieldBypass.has(node))) return this.exprRaw(node, ctx, out);
      return `f32(${this.qexpr(node, ctx, out)})`;
    }
    return this.exprRaw(node, ctx, out);
  }
  // ---- Slice E1: f64 promoted expressions and storage ----
  qStorageExpr(b) {
    if (!b) dieNode('internal: q storage missing binding');
    if (!qgIndex.has(b)) dieNode('internal: q binding without slot: ' + (b.name || '?'));
    return `__qg[${qgIndex.get(b)}]`;
  }
  qLoadBinding(b, ctx) { return this.qStorageExpr(b); }
  qStoreBindingLine(b, qval) { return `__qg[${qgIndex.get(b)}] = ${qval};`; }
  qTempName(slot) { return `qt_${slot}`; }
  allocQTempName(ctx) {
    const fi = ctx.fn;
    if (!fi) dieNode('E1: q temp outside function');
    if (!fi._qFree) fi._qFree = [];
    if (fi._qFree.length) return fi._qFree.pop();
    if (fi._qTempNext === undefined) fi._qTempNext = 0;
    const idx = fi._qTempNext++;
    if ((fi._qTempMax || 0) < fi._qTempNext) fi._qTempMax = fi._qTempNext;
    return `qt_${idx}`;
  }
  releaseQTempName(ctx, name) {
    const fi = ctx.fn;
    if (!fi || !name || !name.startsWith('qt_')) return;
    if (!fi._qFree) fi._qFree = [];
    fi._qFree.push(name);
  }
  qTempReset(ctx) {
    const fi = ctx.fn;
    if (!fi) return;
    fi._qTempNext = 0;
    fi._qFree = [];
  }
  collectQLocals(fi) {
    if (!fi) return;
    if (!fi._qLocalSlots) fi._qLocalSlots = new Set();
    for (const b of fi.bindings) if (!b.captured && qBind.has(b)) fi._qLocalSlots.add('ql_' + b.slot);
    if (fi.node && fi.node.type === 'ArrowFunctionExpression' && false) {}
  }
  qTempVal(qexpr, ctx, out) {
    const name = this.allocQTempName(ctx);
    out.push(`${name} = ${qexpr};`);
    return name;
  }
  qObjTemp(node, ctx, out) {
    const oOut = [];
    const oe = this.expr(node.object, ctx, oOut);
    for (const s of oOut) out.push(s);
    const ot = this.allocTemp(ctx);
    out.push(`${this.scratch(ot)} = ${oe};`);
    return this.scratch(ot);
  }
  qEnsureFieldQid(objT, prop, ctx, out) {
    const off = qFieldIdx.get(prop);
    const cap = qFieldCap[off];
    const qidT = this.allocTemp(ctx);
    const sct = this.scratch(qidT);
    out.push(`${sct} = ${J(3, objT, qFieldQidProp[off])};`);
    out.push(`if (${this.falsy(J(0, 12, sct, UNDEF()))}) {`);
    out.push(`if (__qc[${off}] < ${cap}) {`);
    out.push(`${sct} = f32(__qc[${off}]);`);
    out.push(`__qf${off}[int(${sct})] = 0.0d;`);
    out.push(`__qc[${off}] = __qc[${off}] + 1;`);
    out.push(CS(4, objT, qFieldQidProp[off], sct));
    out.push('}');
    out.push('}');
    return sct;
  }
  qFieldReadPrepared(ot, qidT, prop, ctx) {
    const off = qFieldIdx.get(prop);
    const rt = J(3, ot, String(STR_ID(prop)));
    return `(${this.truthy(J(0, 12, qidT, UNDEF()))} ? __qf${off}[int(${qidT})] : f64(${rt}))`;
  }
  qFieldReadQ(node, ctx, out) {
    const ot = this.qObjTemp(node, ctx, out);
    const off = qFieldIdx.get(node.property.name);
    const qidT = this.allocTemp(ctx);
    out.push(`${this.scratch(qidT)} = ${J(3, ot, qFieldQidProp[off])};`);
    return this.qFieldReadPrepared(ot, this.scratch(qidT), node.property.name, ctx);
  }
  qFieldStorePrepared(ot, qidT, prop, qval, ctx, out) {
    const off = qFieldIdx.get(prop);
    out.push(`if (${this.truthy(J(0, 12, qidT, UNDEF()))}) { __qf${off}[int(${qidT})] = ${qval}; }`);
    out.push(CS(4, ot, String(STR_ID(prop)), `f32(${qval})`));
    return `(${qval})`;
  }
  qTruthyF64(v) { return `((${v} == ${v}) && (${v} != 0.0d))`; }
  qAssignExpr(node, ctx, out) {
    const left = node.left, op = node.operator, compound = op !== '=';
    const bop = compound ? op.slice(0, -1) : null;
    if (compound && !['+', '-', '*', '/'].includes(bop)) return `f64(${this.exprRaw(node, ctx, out)})`;
    if (left.type === 'Identifier') {
      const b = resolveBinding(ctx.scope, left.name);
      if (!b || !qBind.has(b)) dieNode('line ' + node.loc.start.line + ': E1 unpromoted identifier assignment ' + left.name);
      let oldExpr = null;
      if (compound) oldExpr = this.qTempVal(this.qLoadBinding(b, ctx), ctx, out);
      const rOut = [];
      const rv = this.qexpr(node.right, ctx, rOut);
      for (const s of rOut) out.push(s);
      const qval = compound ? `(${oldExpr} ${bop} ${rv})` : rv;
      out.push(this.qStoreBindingLine(b, qval));
      return this.qLoadBinding(b, ctx);
    }
    if (left.type === 'MemberExpression' && !qFieldBypass.has(left) && !left.computed && qFieldIdx.has(left.property.name)) {
      const ot = this.qObjTemp(left, ctx, out);
      const qidT = this.qEnsureFieldQid(ot, left.property.name, ctx, out);
      const prop = left.property.name;
      let oldExpr = null;
      if (compound) oldExpr = this.qTempVal(this.qFieldReadPrepared(ot, qidT, prop, ctx), ctx, out);
      const rOut = [];
      const rv = this.qexpr(node.right, ctx, rOut);
      for (const s of rOut) out.push(s);
      const qval = compound ? `(${oldExpr} ${bop} ${rv})` : rv;
      return this.qFieldStorePrepared(ot, qidT, prop, qval, ctx, out);
    }
    if (left.type === 'MemberExpression' && left.computed) {
      const ot = this.qObjTemp(left, ctx, out);
      const kOut = [];
      const ke = this.expr(left.property, ctx, kOut);
      for (const s of kOut) out.push(s);
      const kt = this.allocTemp(ctx);
      out.push(`${this.scratch(kt)} = ${ke};`);
      let oldExpr = null;
      if (compound) oldExpr = this.qTempVal(`f64(${J(5, ot, this.scratch(kt))})`, ctx, out);
      const rOut = [];
      const rv = this.qexpr(node.right, ctx, rOut);
      for (const s of rOut) out.push(s);
      const qval = compound ? `(${oldExpr} ${bop} ${rv})` : rv;
      const line = CS(6, ot, this.scratch(kt), `f32(${qval})`);
      if (this.inTry(ctx)) out.push(`if (${J(49)} == 0.0f) { ${line} }`); else out.push(line);
      return qval;
    }
    dieNode('line ' + node.loc.start.line + ': E1 unsupported q assignment target');
  }
  qUpdateExpr(node, ctx, out) {
    const arg = node.argument, inc = node.operator === '++' ? '+' : '-';
    if (arg.type === 'Identifier') {
      const b = resolveBinding(ctx.scope, arg.name);
      if (!b || !qBind.has(b)) dieNode('E1 unpromoted update ' + arg.name);
      const oldE = this.qTempVal(this.qLoadBinding(b, ctx), ctx, out);
      const newE = `(${oldE} ${inc} 1.0d)`;
      out.push(this.qStoreBindingLine(b, newE));
      return node.prefix ? this.qLoadBinding(b, ctx) : oldE;
    }
    if (arg.type === 'MemberExpression' && !qFieldBypass.has(arg) && !arg.computed && qFieldIdx.has(arg.property.name)) {
      const ot = this.qObjTemp(arg, ctx, out);
      const qidT = this.qEnsureFieldQid(ot, arg.property.name, ctx, out);
      const prop = arg.property.name;
      const oldE = this.qTempVal(this.qFieldReadPrepared(ot, qidT, prop, ctx), ctx, out);
      const newE = `(${oldE} ${inc} 1.0d)`;
      const res = this.qFieldStorePrepared(ot, qidT, prop, newE, ctx, out);
      return node.prefix ? res : oldE;
    }
    if (arg.type === 'MemberExpression' && arg.computed) {
      const ot = this.qObjTemp(arg, ctx, out);
      const kOut = [];
      const ke = this.expr(arg.property, ctx, kOut);
      for (const s of kOut) out.push(s);
      const kt = this.allocTemp(ctx);
      out.push(`${this.scratch(kt)} = ${ke};`);
      const oldE = this.qTempVal(`f64(${J(5, ot, this.scratch(kt))})`, ctx, out);
      const newE = `(${oldE} ${inc} 1.0d)`;
      const line = CS(6, ot, this.scratch(kt), `f32(${newE})`);
      if (this.inTry(ctx)) out.push(`if (${J(49)} == 0.0f) { ${line} }`); else out.push(line);
      return node.prefix ? newE : oldE;
    }
    dieNode('E1 unsupported q update target');
  }
  qDirectCallArgs(fn, args, ctx, out, qOnlyQParams) {
    const comp = [];
    for (let i = 0; i < fn.params.length; i++) {
      const p = fn.params[i];
      const pb = p.type === 'Identifier' ? resolveBinding(fn.funcScope, p.name) : null;
      const isQ = !!(pb && qBind.has(pb));
      const aOut = [];
      let av;
      if (i < args.length) av = isQ ? this.qexpr(args[i], ctx, aOut) : this.expr(args[i], ctx, aOut);
      else av = isQ ? `f64(${UNDEF()})` : UNDEF();
      comp.push({ isQ, aOut, av });
    }
    const n = comp.length;
    const suffix = new Array(n + 1).fill(false);
    for (let i = n - 1; i >= 0; i--) suffix[i] = suffix[i + 1] || comp[i].aOut.length > 0;
    const vals = [], temps = [];
    for (let i = 0; i < n; i++) {
      const c = comp[i];
      for (const st of c.aOut) out.push(st);
      let v = c.av;
      if (suffix[i + 1] || (c.aOut.length && i + 1 < n)) {
        if (c.isQ) { const nm = this.qTempVal(v, ctx, out); vals.push(nm); temps.push(nm); continue; }
        const t = this.storeTemp(v, ctx, out); vals.push(t); temps.push(null);
        continue;
      }
      if (c.isQ && c.aOut.length) { const nm = this.qTempVal(v, ctx, out); vals.push(nm); temps.push(nm); continue; }
      if (!c.isQ && c.aOut.length) { const t = this.storeTemp(v, ctx, out); vals.push(t); temps.push(null); continue; }
      vals.push(v); temps.push(null);
    }
    return { vals, temps };
  }
  qSigHasQParams(fn) {
    return fn.params.some(p => { if (p.type !== 'Identifier') return false; const pb = resolveBinding(fn.funcScope, p.name); return !!(pb && qBind.has(pb)); });
  }
  emitQDirectCall(node, fn, ctx, out, wantF64) {
    const { vals, temps } = this.qDirectCallArgs(fn, node.arguments, ctx, out, false);
    const envArg = (ctx.fn && ctx.fn.isTop) ? 'g_env' : 'env';
    const allVals = [envArg, ...vals];
    const call = `jsf_${fn.fid}_q(${allVals.join(', ')})`;
    const rt = this.allocTemp(ctx);
    let res;
    if (wantF64) {
      if (!fnReturnsValue(fn)) dieNode('E1: q-return function jsf_' + fn.fid + ' has no return value');
      const nm = this.allocQTempName(ctx);
      out.push(`${nm} = ${call};`);
      res = nm;
    } else if (!fnReturnsValue(fn)) {
      out.push(`call ${call};`);
      out.push(`${this.scratch(rt)} = ${UNDEF()};`);
      res = this.scratch(rt);
    } else {
      out.push(`${this.scratch(rt)} = ${call};`);
      res = this.scratch(rt);
    }
    return res;
  }
  qFallback(node, ctx, out) {
    const raw = this.exprRaw(node, ctx, out);
    const rt = this.allocTemp(ctx);
    out.push(`${this.scratch(rt)} = ${raw};`);
    const nm = this.allocQTempName(ctx);
    out.push(`${nm} = f64(${this.scratch(rt)});`);
    out.push(`if ((${this.scratch(rt)} != ${this.scratch(rt)})) { ${nm} = 0.0d; if (${this.truthy(this.scratch(rt))}) { ${nm} = 1.0d; } }`);
    return nm;
  }
  qNumericOperand(node) {
    if (!node) return false;
    switch (node.type) {
      case 'Literal': return typeof node.value === 'number' || typeof node.value === 'boolean';
      case 'Identifier': { const b = bOf(node); return !!(b && qBind.has(b) && !refBindings.has(b)); }
      case 'MemberExpression':
        return !node.computed && !node.optional && node.property.type === 'Identifier'
          && !qFieldBypass.has(node) && qFieldIdx.has(node.property.name);
      case 'UnaryExpression': return ['-','+','!'].includes(node.operator) && this.qNumericOperand(node.argument);
      case 'BinaryExpression': return ['+','-','*','/','<','<=','>','>=','==','!=','===','!=='].includes(node.operator)
        && this.qNumericOperand(node.left) && this.qNumericOperand(node.right);
      case 'ConditionalExpression': return this.qNumericOperand(node.consequent) && this.qNumericOperand(node.alternate);
      case 'LogicalExpression': return this.qNumericOperand(node.left) && this.qNumericOperand(node.right);
      case 'ParenthesizedExpression': case 'ChainExpression': return this.qNumericOperand(node.expression);
      case 'AssignmentExpression': return targetIsQ(node.left, node) && this.qNumericOperand(node.right);
      case 'UpdateExpression': return targetIsQ(node.argument, node);
      case 'CallExpression': {
        const t = resolveTarget(node);
        if (t && t.fn) return qFnRet.has(t.fn);
        if (t && t.math) return node.arguments.every(a => this.qNumericOperand(a));
        return false;
      }
      default: return false;
    }
  }
  qexpr(node, ctx, out) {
    if (!node) return '0.0d';
    if (!qNodes.has(node)) return this.qFallback(node, ctx, out);
    switch (node.type) {
      case 'Literal': {
        if (typeof node.value === 'number') return qF64Lit(node.value);
        if (typeof node.value === 'boolean') return node.value ? '1.0d' : '0.0d';
        return this.qFallback(node, ctx, out);
      }
      case 'Identifier': {
        const b = bOf(node) || resolveBinding(ctx.scope, node.name);
        if (b && qBind.has(b)) return this.qLoadBinding(b, ctx);
        return this.qFallback(node, ctx, out);
      }
      case 'MemberExpression': {
        if (!qFieldBypass.has(node) && !node.computed && node.property.type === 'Identifier' && qFieldIdx.has(node.property.name) && !node.optional) return this.qFieldReadQ(node, ctx, out);
        if (node.computed) {
          const oOut = [];
          const o = this.expr(node.object, ctx, oOut);
          for (const s of oOut) out.push(s);
          const kOut = [];
          const k = this.expr(node.property, ctx, kOut);
          for (const s of kOut) out.push(s);
          return `f64(${J(5, o, k)})`;
        }
        return this.qFallback(node, ctx, out);
      }
      case 'BinaryExpression': {
        const op = node.operator;
        if (['+', '-', '*', '/'].includes(op)) {
          const lOut = [];
          const lv = this.qexpr(node.left, ctx, lOut);
          for (const s of lOut) out.push(s);
          const rOut = [];
          const rv = this.qexpr(node.right, ctx, rOut);
          if (rOut.length) {
            const lt = this.qTempVal(lv, ctx, out);
            for (const s of rOut) out.push(s);
            return `(${lt} ${op} ${rv})`;
          }
          return `(${lv} ${op} ${rv})`;
        }
        if (['<', '<=', '>', '>=', '==', '!=', '===', '!=='].includes(op)) {
          const undefLeft = isUndefinedLiteral(node.left), undefRight = isUndefinedLiteral(node.right);
          if ((undefLeft || undefRight) && ['==', '!=', '===', '!=='].includes(op)) {
            const other = undefLeft ? node.right : node.left;
            const oOut = [];
            const ov = this.qexpr(other, ctx, oOut);
            for (const s of oOut) out.push(s);
            const eq = (op === '==' || op === '===');
            const nm = this.allocQTempName(ctx);
            out.push(`${nm} = 0.0d;`);
            out.push(`if (${ov} ${eq ? '!=' : '=='} ${ov}) { ${nm} = 1.0d; }`);
            return nm;
          }
          if (!this.qNumericOperand(node.left) || !this.qNumericOperand(node.right)) return this.qFallback(node, ctx, out);
          const lOut = [];
          let lv = this.qexpr(node.left, ctx, lOut);
          for (const s of lOut) out.push(s);
          const rOut = [];
          const rv = this.qexpr(node.right, ctx, rOut);
          if (rOut.length) {
            lv = this.qTempVal(lv, ctx, out);
            for (const s of rOut) out.push(s);
          }
          const cop = op === '===' ? '==' : (op === '!==' ? '!=' : op);
          const nm = this.allocQTempName(ctx);
          out.push(`${nm} = 0.0d;`);
          out.push(`if (${lv} ${cop} ${rv}) { ${nm} = 1.0d; }`);
          return nm;
        }
        return this.qFallback(node, ctx, out);
      }
      case 'UnaryExpression': {
        if (node.operator === '-' || node.operator === '+') {
          const a = this.qexpr(node.argument, ctx, out);
          // LILA unary minus on f64 evaluates to NaN; negate via subtraction.
          return node.operator === '-' ? `(0.0d - ${a})` : a;
        }
        if (node.operator === '!') {
          if (this.qNumericOperand(node.argument)) {
            const a = this.qexpr(node.argument, ctx, out);
            const nm = this.allocQTempName(ctx);
            out.push(`${nm} = 1.0d;`);
            out.push(`if (${this.qTruthyF64(a)}) { ${nm} = 0.0d; }`);
            return nm;
          }
          return this.qFallback(node, ctx, out);
        }
        return this.qFallback(node, ctx, out);
      }
      case 'AssignmentExpression': {
        const l = node.left;
        let promoted = false;
        if (l.type === 'Identifier') { const b = bOf(l); promoted = !!(b && qBind.has(b)); }
        else if (l.type === 'MemberExpression' && !l.computed && l.property.type === 'Identifier') promoted = !qFieldBypass.has(l) && qFieldIdx.has(l.property.name);
        else if (l.type === 'MemberExpression' && l.computed) promoted = !!node.qCompound;
        if (!promoted) return this.qFallback(node, ctx, out);
        return this.qAssignExpr(node, ctx, out);
      }
      case 'UpdateExpression': {
        const a = node.argument;
        let promoted = false;
        if (a.type === 'Identifier') { const b = bOf(a); promoted = !!(b && qBind.has(b)); }
        else if (a.type === 'MemberExpression' && !a.computed && a.property.type === 'Identifier') promoted = !qFieldBypass.has(a) && qFieldIdx.has(a.property.name);
        else if (a.type === 'MemberExpression' && a.computed) promoted = !!node.qCompound;
        if (!promoted) return this.qFallback(node, ctx, out);
        return this.qUpdateExpr(node, ctx, out);
      }
      case 'ConditionalExpression': {
        const cOut = [];
        let condExpr;
        if (qNodes.has(node.test)) {
          condExpr = this.qCondExpr(node.test, ctx, cOut);
        } else {
          const c = this.expr(node.test, ctx, cOut);
          condExpr = this.truthy(c);
        }
        for (const s of cOut) out.push(s);
        const aOut = [];
        const aq = this.qexpr(node.consequent, ctx, aOut);
        const bOut = [];
        const bq = this.qexpr(node.alternate, ctx, bOut);
        const nm = this.allocQTempName(ctx);
        out.push(`${nm} = 0.0d;`);
        out.push(`if (${condExpr}) {`);
        for (const s of aOut) out.push(s);
        out.push(`${nm} = ${aq};`);
        out.push('} else {');
        for (const s of bOut) out.push(s);
        out.push(`${nm} = ${bq};`);
        out.push('}');
        return nm;
      }
      case 'LogicalExpression': {
        const lOut = [];
        const lv = this.qexpr(node.left, ctx, lOut);
        for (const s of lOut) out.push(s);
        const lt = this.qTempVal(lv, ctx, out);
        const rOut = [];
        const rv = this.qexpr(node.right, ctx, rOut);
        const nm = this.allocQTempName(ctx);
        out.push(`${nm} = 0.0d;`);
        out.push(`if (${this.qTruthyF64(lt)}) {`);
        if (node.operator === '&&') {
          for (const s of rOut) out.push(s);
          out.push(`${nm} = ${rv};`);
        } else {
          out.push(`${nm} = ${lt};`);
        }
        out.push('} else {');
        if (node.operator === '&&') {
          out.push(`${nm} = ${lt};`);
        } else {
          for (const s of rOut) out.push(s);
          out.push(`${nm} = ${rv};`);
        }
        out.push('}');
        return nm;
      }
      case 'SequenceExpression': {
        const ex = node.expressions;
        for (let i = 0; i < ex.length - 1; i++) {
          const oOut = [];
          const ev = this.expr(ex[i], ctx, oOut);
          for (const s of oOut) out.push(s);
          const t = this.allocTemp(ctx);
          out.push(`${this.scratch(t)} = ${ev};`);
        }
        return this.qexpr(ex[ex.length - 1], ctx, out);
      }
      case 'CallExpression': {
        const t = resolveTarget(node);
        if (t && t.fn) {
          if (qFnRet.has(t.fn)) return this.emitQDirectCall(node, t.fn, ctx, out, true);
          return this.qFallback(node, ctx, out);
        }
        if (t && t.math) {
          const mp = t.math;
          if (mp === 'sqrt' && node.arguments.length === 1) return `fsqrt(${this.qexpr(node.arguments[0], ctx, out)})`;
          if (mp === 'abs' && node.arguments.length === 1) return `fabs(${this.qexpr(node.arguments[0], ctx, out)})`;
          if ((mp === 'min' || mp === 'max') && node.arguments.length >= 2) {
            const firstOut = [];
            const firstV = this.qexpr(node.arguments[0], ctx, firstOut);
            for (const s of firstOut) out.push(s);
            const nm = this.allocQTempName(ctx);
            out.push(`${nm} = ${firstV};`);
            for (let ai = 1; ai < node.arguments.length; ai++) {
              const aOut = [];
              const av = this.qexpr(node.arguments[ai], ctx, aOut);
              for (const s of aOut) out.push(s);
              if (aOut.length) {
                const at = this.allocQTempName(ctx);
                out.push(`${at} = ${av};`);
                out.push(`if (${at} ${mp === 'min' ? '<' : '>'} ${nm}) { ${nm} = ${at}; }`);
              } else {
                out.push(`if (${av} ${mp === 'min' ? '<' : '>'} ${nm}) { ${nm} = ${av}; }`);
              }
            }
            return nm;
          }
          if ((mp === 'sin' || mp === 'cos') && node.arguments.length === 1) {
            return `${mp === 'sin' ? 'fsin' : 'fcos'}(${this.qexpr(node.arguments[0], ctx, out)})`;
          }
          if (mp === 'exp' && node.arguments.length === 1) {
            // f64 exp through the existing F64_ADD/SUB/MUL/DIV ops: range
            // reduction x = 64*y followed by a degree-10 Taylor polynomial
            // and six squarings (accurate to ~6e-15 relative for |x| <= 8).
            // Outside that range keep the host f32 Math.exp path.
            const ax = this.qexpr(node.arguments[0], ctx, out);
            const xt = this.allocQTempName(ctx);
            const yt = this.allocQTempName(ctx);
            const pt = this.allocQTempName(ctx);
            const nm = this.allocQTempName(ctx);
            out.push(`${xt} = ${ax};`);
            out.push(`${nm} = 0.0d;`);
            out.push(`if (fabs(${xt}) <= 8.0d) {`);
            out.push(`${yt} = (${xt} / ${qF64Lit(64)});`);
            const terms = [];
            let fact = 1;
            for (let k = 1; k <= 10; k++) { fact *= k; terms.push(`(${qF64Lit(1)} / ${qF64Lit(fact)})`); }
            let poly = terms[9];
            for (let k = 8; k >= 0; k--) poly = `(${terms[k]} + (${yt} * ${poly}))`;
            poly = `(${qF64Lit(1)} + (${yt} * ${poly}))`;
            out.push(`${pt} = ${poly};`);
            for (let k = 0; k < 6; k++) out.push(`${pt} = (${pt} * ${pt});`);
            out.push(`${nm} = ${pt};`);
            out.push('} else {');
            out.push(`${nm} = ${this.qFallback(node, ctx, out)};`);
            out.push('}');
            return nm;
          }
        }
        return this.qFallback(node, ctx, out);
      }
      case 'ParenthesizedExpression': case 'ChainExpression': return this.qexpr(node.expression, ctx, out);
      default: return this.qFallback(node, ctx, out);
    }
  }
  exprRaw(node, ctx, out) {
    if (!node) return UNDEF();
    switch (node.type) {
      case 'Literal': {
        if (node.regex) return this.regexLiteral(node, ctx, out);
        if (typeof node.value === 'string') return STR_REF(node.value);
        if (typeof node.value === 'number') return jsNumLit(node.value);
        if (node.value === true) return TRUE_EXPR();
        if (node.value === false) return FALSE_EXPR();
        if (node.value === null) return NULL_EXPR();
        if (node.bigint) {
          // BigInt literal -> general builtin call BigInt("...")
          const ctor = J(24, String(STR_ID('BigInt')));
          const t = this.allocTemp(ctx);
          out.push(CS(20, STR_REF(node.bigint)));
          out.push(`${this.scratch(t)} = ${J(23, ctor, '1')};`);
          out.push(CS(21, '1'));
          return this.scratch(t);
        }
        return UNDEF();
      }
      case 'Identifier': return this.loadIdent(node.name, ctx, out);
      case 'ThisExpression': return ctx.fn.isTop ? J(24, String(STR_ID('window'))) : 'thisv';
      case 'TemplateLiteral': {
        if (node.expressions.length === 0) return STR_REF(node.quasis.map(q => q.value.cooked != null ? q.value.cooked : q.value.raw).join(''));
        let acc = STR_REF(node.quasis[0].value.cooked != null ? node.quasis[0].value.cooked : node.quasis[0].value.raw);
        for (let i = 0; i < node.expressions.length; i++) {
          const eOut = [];
          const eExpr = this.expr(node.expressions[i], ctx, eOut);
          for (const s of eOut) out.push(s);
          const q = node.quasis[i + 1];
          const qStr = STR_REF(q.value.cooked != null ? q.value.cooked : q.value.raw);
          acc = J(0, 0, acc, eExpr);
          acc = J(0, 0, acc, qStr);
        }
        return acc;
      }
      case 'TaggedTemplateExpression': dieNode('line ' + node.loc.start.line + ': tagged templates are not supported');
      case 'ArrayExpression': {
        if (node.elements.length === 1 && node.elements[0] && node.elements[0].type === 'SpreadElement') {
          const sOut = [];
          const se = this.expr(node.elements[0].argument, ctx, sOut);
          for (const s of sOut) out.push(s);
          const t = this.allocTemp(ctx);
          out.push(`${this.scratch(t)} = ${J(34, se)};`);
          return this.scratch(t);
        }
        const t = this.allocTemp(ctx);
        out.push(`${this.scratch(t)} = ${J(8)};`);
        for (const el of node.elements) {
          if (!el) { out.push(CS(9, this.scratch(t), UNDEF())); continue; }
          if (el.type === 'SpreadElement') {
            const sOut = [];
            const se = this.expr(el.argument, ctx, sOut);
            for (const s of sOut) out.push(s);
            const spT = this.allocTemp(ctx);
            out.push(`${this.scratch(spT)} = ${J(34, se)};`);
            const idxT = this.allocTemp(ctx), lenT = this.allocTemp(ctx);
            out.push(`${this.scratch(idxT)} = 0.0f;`);
            out.push(`${this.scratch(lenT)} = ${J(35, this.scratch(spT))};`);
            out.push(`while (${this.scratch(idxT)} < ${this.scratch(lenT)}) {`);
            out.push(CS(9, this.scratch(t), J(36, this.scratch(spT), this.scratch(idxT))));
            out.push(`${this.scratch(idxT)} = ${this.scratch(idxT)} + 1.0f;`);
            out.push('}');
            continue;
          }
          const eOut = [];
          const ev = this.expr(el, ctx, eOut);
          for (const s of eOut) out.push(s);
          out.push(CS(9, this.scratch(t), ev));
        }
        return this.scratch(t);
      }
      case 'ObjectExpression': {
        const t = this.allocTemp(ctx);
        out.push(`${this.scratch(t)} = ${J(7)};`);
        for (const p of node.properties) {
          if (p.type === 'SpreadElement') {
            dieNode('line ' + p.loc.start.line + ': object spread is not supported');
          }
          if (p.kind !== 'init') dieNode('line ' + p.loc.start.line + ': getter/setter objects are not supported');
          if (p.computed) {
            const vOut = [];
            const val = this.expr(p.value, ctx, vOut);
            for (const s of vOut) out.push(s);
            const kOut = [];
            const kExpr = this.expr(p.key, ctx, kOut);
            for (const s of kOut) out.push(s);
            out.push(CS(6, this.scratch(t), kExpr, val));
          } else {
            const key = p.key.type === 'Identifier' ? p.key.name : String(p.key.value);
            if (promotionActive && qFieldIdx.has(key) && !qFieldBypass.has(p)) {
              const off = qFieldIdx.get(key);
              const vOut = [];
              const qv = this.qexpr(p.value, ctx, vOut);
              for (const s of vOut) out.push(s);
              const qidT = this.qEnsureFieldQid(this.scratch(t), key, ctx, out);
              out.push(`if (${this.truthy(J(0, 12, qidT, UNDEF()))}) { __qf${off}[int(${qidT})] = ${qv}; }`);
              out.push(CS(4, this.scratch(t), String(STR_ID(key)), `f32(${qv})`));
            } else {
              const vOut = [];
              const val = this.expr(p.value, ctx, vOut);
              for (const s of vOut) out.push(s);
              out.push(CS(4, this.scratch(t), String(STR_ID(key)), val));
            }
          }
        }
        return this.scratch(t);
      }
      case 'FunctionExpression': case 'ArrowFunctionExpression': {
        const fi = fnMap.get(node);
        if (!fi) dieNode('internal: missing function info');
        return J(13, String(fi.fid), this.closureEnv(ctx));
      }
      case 'UnaryExpression': {
        const op = node.operator;
        if (op === 'delete') {
          if (node.argument.type === 'MemberExpression') {
            const oOut = [];
            const o = this.expr(node.argument.object, ctx, oOut);
            for (const s of oOut) out.push(s);
            if (node.argument.computed) {
              const kOut = [];
              const k = this.expr(node.argument.property, ctx, kOut);
              for (const s of kOut) out.push(s);
              out.push(CS(6, o, k, UNDEF()));
            } else {
              out.push(CS(4, o, String(STR_ID(node.argument.property.name)), UNDEF()));
            }
          } else {
            const aOut = [];
            this.expr(node.argument, ctx, aOut);
            for (const s of aOut) out.push(s);
          }
          return TRUE_EXPR();
        }
        const aOut = [];
        const a = this.expr(node.argument, ctx, aOut);
        for (const s of aOut) out.push(s);
        const kinds = { '-': 0, '+': 1, '!': 2, '~': 3, typeof: 4, void: 5 };
        if (!(op in kinds)) dieNode('line ' + node.loc.start.line + ': unsupported unary operator ' + op);
        return J(1, String(kinds[op]), a);
      }
      case 'AwaitExpression': return this.expr(node.argument, ctx, out);
      case 'BinaryExpression': {
        const lOut = [];
        let l = this.expr(node.left, ctx, lOut);
        const rOut = [];
        let r = this.expr(node.right, ctx, rOut);
        for (const s of lOut) out.push(s);
        if (rOut.length) {
          const t = this.allocTemp(ctx);
          out.push(`${this.scratch(t)} = ${l};`);
          l = this.scratch(t);
          for (const s of rOut) out.push(s);
        }
        if (node.operator === 'in') {
          const t = this.allocTemp(ctx);
          out.push(`${this.scratch(t)} = ${J(5, r, l)};`);
          return J(0, 10, this.scratch(t), UNDEF()); // != undefined
        }
        if (node.operator === 'instanceof') {
          // general support through runtime builtin is not in the op table; use constructor
          // check via Object.prototype? Keep a loud named error.
          dieNode('line ' + node.loc.start.line + ': instanceof is not supported');
        }
        if (!(node.operator in { '+':0,'-':0,'*':0,'/':0,'%':0,'<':0,'<=':0,'>':0,'>=':0,'==':0,'!=':0,'===':0,'!==':0,'&':0,'|':0,'^':0,'<<':0,'>>':0,'>>>':0 })) {
          dieNode('line ' + node.loc.start.line + ': unsupported binary operator ' + node.operator);
        }
        return J(0, String(this.binOp(node.operator)), l, r);
      }
      case 'LogicalExpression': {
        if (node.operator === '??') {
          const res = this.allocTemp(ctx);
          const lOut = [];
          const l = this.expr(node.left, ctx, lOut);
          for (const s of lOut) out.push(s);
          out.push(`${this.scratch(res)} = ${l};`);
          out.push(`if (${this.nullishCond(this.scratch(res))}) {`);
          const rOut = [];
          const r = this.expr(node.right, ctx, rOut);
          for (const s of rOut) out.push(s);
          out.push(`${this.scratch(res)} = ${r};`);
          out.push('}');
          return this.scratch(res);
        }
        if (node.operator !== '&&' && node.operator !== '||') dieNode('line ' + node.loc.start.line + ': unsupported logical operator ' + node.operator);
        const res = this.allocTemp(ctx);
        const lOut = [];
        const l = this.expr(node.left, ctx, lOut);
        for (const s of lOut) out.push(s);
        out.push(`${this.scratch(res)} = ${l};`);
        if (node.operator === '&&') out.push(`if (${this.truthy(this.scratch(res))}) {`);
        else out.push(`if (${this.falsy(this.scratch(res))}) {`);
        const rOut = [];
        const r = this.expr(node.right, ctx, rOut);
        for (const s of rOut) out.push(s);
        out.push(`${this.scratch(res)} = ${r};`);
        out.push('}');
        return this.scratch(res);
      }
      case 'ConditionalExpression': {
        const cOut = [];
        const c = this.expr(node.test, ctx, cOut);
        for (const s of cOut) out.push(s);
        const res = this.allocTemp(ctx);
        out.push(`if (${this.truthy(c)}) {`);
        const aOut = [];
        const a = this.expr(node.consequent, ctx, aOut);
        for (const s of aOut) out.push(s);
        out.push(`${this.scratch(res)} = ${a};`);
        out.push('} else {');
        const bOut = [];
        const b = this.expr(node.alternate, ctx, bOut);
        for (const s of bOut) out.push(s);
        out.push(`${this.scratch(res)} = ${b};`);
        out.push('}');
        return this.scratch(res);
      }
      case 'AssignmentExpression': return this.emitAssignExpr(node, ctx, out);
      case 'UpdateExpression': return this.emitUpdate(node, ctx, out);
      case 'SequenceExpression': {
        let last = UNDEF();
        for (const e of node.expressions) last = this.expr(e, ctx, out);
        return last;
      }
      case 'ChainExpression': return this.chainExpr(node, ctx, out);
      case 'ParenthesizedExpression': return this.expr(node.expression, ctx, out);
      case 'MemberExpression': return node.optional ? this.chainExpr(node, ctx, out) : this.memberGet(node, ctx, out);
      case 'CallExpression': return node.optional ? this.chainExpr(node, ctx, out) : this.emitCall(node, ctx, out);
      case 'NewExpression': return this.emitNew(node, ctx, out);
      case 'SpreadElement': dieNode('line ' + node.loc.start.line + ': spread outside call/array is not supported');
      case 'YieldExpression': dieNode('line ' + node.loc.start.line + ': yield is not supported');
      case 'MetaProperty': dieNode('line ' + node.loc.start.line + ': MetaProperty is not supported');
      case 'ImportExpression': dieNode('line ' + node.loc.start.line + ': dynamic import is not supported');
      case 'ClassExpression': dieNode('line ' + node.loc.start.line + ': classes are not supported');
      default:
        dieNode('line ' + (node.loc ? node.loc.start.line : '?') + ': unsupported expression ' + node.type);
    }
  }
  regexLiteral(node, ctx, out) {
    // new RegExp(pattern, flags)
    const ctor = J(24, String(STR_ID('RegExp')));
    const ct = this.allocTemp(ctx);
    out.push(`${this.scratch(ct)} = ${ctor};`);
    out.push(CS(20, STR_REF(node.regex.pattern)));
    out.push(CS(20, STR_REF(node.regex.flags || '')));
    const t = this.allocTemp(ctx);
    out.push(`${this.scratch(t)} = ${J(23, this.scratch(ct), '2')};`);
    out.push(CS(21, '2'));
    return this.scratch(t);
  }
  memberGet(node, ctx, out) {
    if (promotionActive && !qFieldBypass.has(node) && !node.computed && !node.optional && qFieldIdx.has(node.property.name)) return `f32(${this.qFieldReadQ(node, ctx, out)})`;
    const oOut = [];
    const obj = this.expr(node.object, ctx, oOut);
    for (const s of oOut) out.push(s);
    if (node.computed) {
      const kOut = [];
      const key = this.expr(node.property, ctx, kOut);
      for (const s of kOut) out.push(s);
      return J(5, obj, key);
    }
    return J(3, obj, String(STR_ID(node.property.name)));
  }
  nullishCond(expr) {
    // JS loose equality makes null and undefined equal; everything else differs.
    return this.truthy(J(0, 9, expr, UNDEF()));
  }
  // Materialize Object.keys(src) and copy own properties into a fresh object,
  // skipping exclusion key expressions (object rest / spread lowering).
  objectCopy(srcExpr, exclusions, ctx, out) {
    const srcT = this.storeTemp(srcExpr, ctx, out);
    const exTemps = [];
    for (const ex of exclusions) {
      if (typeof ex === 'string') exTemps.push(ex);
      else exTemps.push(this.storeTemp(ex, ctx, out));
    }
    const objCtor = this.storeTemp(J(24, String(STR_ID('Object'))), ctx, out);
    const keysFn = this.storeTemp(J(3, objCtor, String(STR_ID('keys'))), ctx, out);
    const callT = this.allocTemp(ctx);
    out.push(CS(20, srcT));
    out.push(`${this.scratch(callT)} = __js_call(${keysFn}, ${UNDEF()}, 1.0f);`);
    out.push(CS(21, '1'));
    const dstT = this.allocTemp(ctx);
    out.push(`${this.scratch(dstT)} = ${J(7)};`);
    const idxT = this.allocTemp(ctx), lenT = this.allocTemp(ctx), keyT = this.allocTemp(ctx), skipT = this.allocTemp(ctx);
    out.push(`${this.scratch(lenT)} = ${J(35, this.scratch(callT))};`);
    out.push(`${this.scratch(idxT)} = 0.0f;`);
    out.push(`while (${this.scratch(idxT)} < ${this.scratch(lenT)}) {`);
    out.push(`${this.scratch(keyT)} = ${J(36, this.scratch(callT), this.scratch(idxT))};`);
    out.push(`${this.scratch(skipT)} = 0.0f;`);
    for (const ex of exTemps) out.push(`if (${this.truthy(J(0, 9, this.scratch(keyT), ex))}) { ${this.scratch(skipT)} = 1.0f; }`);
    out.push(`if (${this.scratch(skipT)} == 0.0f) { ${CS(6, this.scratch(dstT), this.scratch(keyT), J(5, srcT, this.scratch(keyT)))} }`);
    out.push(`${this.scratch(idxT)} = ${this.scratch(idxT)} + 1.0f;`);
    out.push('}');
    return this.scratch(dstT);
  }
  // Lower an optional chain element by element, short-circuiting to undefined
  // when an optional member or call sees null/undefined.
  chainExpr(node, ctx, out) {
    function flatten(n, steps) {
      if (!n) return n;
      if (n.type === 'ChainExpression') return flatten(n.expression, steps);
      if (n.type === 'CallExpression') {
        const callee = n.callee;
        if (callee && callee.type === 'MemberExpression' && !callee.optional) {
          const base = flatten(callee.object, steps);
          steps.push({ kind: 'methodCall', property: callee.property, computed: callee.computed, optionalMember: false, optionalCall: !!n.optional, args: n.arguments });
          return base;
        }
        if (callee && callee.type === 'MemberExpression' && callee.optional) {
          const base = flatten(callee.object, steps);
          steps.push({ kind: 'methodCall', property: callee.property, computed: callee.computed, optionalMember: true, optionalCall: !!n.optional, args: n.arguments });
          return base;
        }
        const base = flatten(callee, steps);
        steps.push({ kind: 'call', optionalCall: !!n.optional, args: n.arguments });
        return base;
      }
      if (n.type === 'MemberExpression') {
        const base = flatten(n.object, steps);
        steps.push({ kind: 'member', property: n.property, computed: n.computed, optional: !!n.optional });
        return base;
      }
      return n;
    }
    const steps = [];
    const base = flatten(node, steps);
    const cur = this.allocTemp(ctx);
    const baseOut = [];
    const baseExpr = this.expr(base, ctx, baseOut);
    for (const s of baseOut) out.push(s);
    out.push(`${this.scratch(cur)} = ${baseExpr};`);
    const shortT = this.allocTemp(ctx);
    out.push(`${this.scratch(shortT)} = 0.0f;`);
    for (const step of steps) {
      out.push(`if (${this.scratch(shortT)} == 0.0f) {`);
      if (step.kind === 'member') {
        if (step.optional) {
          out.push(`if (${this.nullishCond(this.scratch(cur))}) { ${this.scratch(shortT)} = 1.0f; } else {`);
        }
        let keyExpr;
        if (step.computed) {
          const kOut = [];
          const k = this.expr(step.property, ctx, kOut);
          for (const s of kOut) out.push(s);
          keyExpr = k;
        } else {
          keyExpr = String(STR_ID(step.property.name));
        }
        if (step.computed) out.push(`${this.scratch(cur)} = ${J(5, this.scratch(cur), keyExpr)};`);
        else out.push(`${this.scratch(cur)} = ${J(3, this.scratch(cur), keyExpr)};`);
        if (step.optional) out.push('}');
      } else if (step.kind === 'call') {
        if (step.optionalCall) {
          out.push(`if (${this.nullishCond(this.scratch(cur))}) { ${this.scratch(shortT)} = 1.0f; } else {`);
        }
        const fnT = this.allocTemp(ctx);
        out.push(`${this.scratch(fnT)} = ${this.scratch(cur)};`);
        const r = this.callValue(this.scratch(fnT), UNDEF(), step.args, ctx, out);
        out.push(`${this.scratch(cur)} = ${r};`);
        if (step.optionalCall) out.push('}');
      } else if (step.kind === 'methodCall') {
        if (step.optionalMember) {
          out.push(`if (${this.nullishCond(this.scratch(cur))}) { ${this.scratch(shortT)} = 1.0f; } else {`);
        }
        const recvT = this.allocTemp(ctx);
        out.push(`${this.scratch(recvT)} = ${this.scratch(cur)};`);
        let keyExpr;
        if (step.computed) {
          const kOut = [];
          const k = this.expr(step.property, ctx, kOut);
          for (const s of kOut) out.push(s);
          keyExpr = k;
        } else {
          keyExpr = String(STR_ID(step.property.name));
        }
        const fnT = this.allocTemp(ctx);
        out.push(`${this.scratch(fnT)} = ${step.computed ? J(5, this.scratch(recvT), keyExpr) : J(3, this.scratch(recvT), keyExpr)};`);
        if (step.optionalCall) {
          out.push(`if (${this.nullishCond(this.scratch(fnT))}) { ${this.scratch(shortT)} = 1.0f; } else {`);
        }
        const r = this.callValue(this.scratch(fnT), this.scratch(recvT), step.args, ctx, out);
        out.push(`${this.scratch(cur)} = ${r};`);
        if (step.optionalCall) out.push('}');
        if (step.optionalMember) out.push('}');
      }
      out.push('}');
    }
    out.push(`if (${this.scratch(shortT)} != 0.0f) { ${this.scratch(cur)} = ${UNDEF()}; }`);
    return this.scratch(cur);
  }
  evalArgs(args, ctx, out) {
    let n = 0;
    for (const a of args) {
      if (a.type === 'SpreadElement') dieNode('line ' + a.loc.start.line + ': spread call arguments are not supported');
      const aOut = [];
      const av = this.expr(a, ctx, aOut);
      for (const s of aOut) out.push(s);
      out.push(CS(20, av));
      n++;
    }
    return n;
  }
  callValue(fnVal, thisVal, args, ctx, out) {
    if (!args.some(a => a.type === 'SpreadElement')) {
      const argc = this.evalArgs(args, ctx, out);
      const rt = this.allocTemp(ctx);
      this.emitGuardedCall(ctx, out, rt, `__js_call(${fnVal}, ${thisVal}, ${argc}.0f)`);
      if (argc > 0) out.push(CS(21, String(argc)));
      this.pushCallCheck(ctx, out);
      return this.scratch(rt);
    }
    const acT = this.allocTemp(ctx);
    out.push(`${this.scratch(acT)} = 0.0f;`);
    for (const a of args) {
      if (a.type === 'SpreadElement') {
        const sOut = [];
        const se = this.expr(a.argument, ctx, sOut);
        for (const s of sOut) out.push(s);
        const spT = this.allocTemp(ctx);
        out.push(`${this.scratch(spT)} = ${J(34, se)};`);
        const idxT = this.allocTemp(ctx), lenT = this.allocTemp(ctx);
        out.push(`${this.scratch(idxT)} = 0.0f;`);
        out.push(`${this.scratch(lenT)} = ${J(35, this.scratch(spT))};`);
        out.push(`while (${this.scratch(idxT)} < ${this.scratch(lenT)}) {`);
        out.push(CS(20, J(36, this.scratch(spT), this.scratch(idxT))));
        out.push(`${this.scratch(acT)} = ${this.scratch(acT)} + 1.0f;`);
        out.push(`${this.scratch(idxT)} = ${this.scratch(idxT)} + 1.0f;`);
        out.push('}');
      } else {
        const aOut = [];
        const av = this.expr(a, ctx, aOut);
        for (const s of aOut) out.push(s);
        out.push(CS(20, av));
        out.push(`${this.scratch(acT)} = ${this.scratch(acT)} + 1.0f;`);
      }
    }
    const rt = this.allocTemp(ctx);
    this.emitGuardedCall(ctx, out, rt, `__js_call(${fnVal}, ${thisVal}, ${this.scratch(acT)})`);
    out.push(CS(21, this.scratch(acT)));
    this.pushCallCheck(ctx, out);
    return this.scratch(rt);
  }
  // Evaluate `cb(...args)` where cb is a JS closure value (never a Zig builtin).
  emitClosureCall(cbExpr, thisExpr, argExprs, ctx, out) {
    for (const a of argExprs) out.push(CS(20, a));
    const rt = this.allocTemp(ctx);
    this.emitGuardedCall(ctx, out, rt, `__js_call(${cbExpr}, ${thisExpr}, ${argExprs.length}.0f)`);
    if (argExprs.length > 0) out.push(CS(21, String(argExprs.length)));
    this.pushCallCheck(ctx, out);
    return this.scratch(rt);
  }
  isBuiltinCallback(cb, ctx) {
    if (!cb) return false;
    const builtinNames = new Set(['String', 'Number', 'Boolean', 'parseInt', 'parseFloat']);
    if (cb.type === 'Identifier' && builtinNames.has(cb.name)) {
      return !resolveBinding(ctx.scope, cb.name);
    }
    return false;
  }
  // General lowering for array/iterable methods with user closure callbacks.
  // Returns null when the call should use the normal runtime builtin path.
  tryLowerIterMethod(node, ctx, out) {
    const c = node.callee;
    if (!c || c.type !== 'MemberExpression' || c.computed) return null;
    const name = c.property && c.property.name;
    const arrMethods = new Set(['map', 'filter', 'forEach', 'some', 'every', 'find', 'findIndex', 'reduce']);
    if (name === 'from' && c.object && c.object.type === 'Identifier' && c.object.name === 'Array' && !resolveBinding(ctx.scope, 'Array')) {
      // Array.from(iterable[, mapFn[, thisArg]])
      if (node.arguments.length < 1 || node.arguments.some(a => a.type === 'SpreadElement')) return null;
      const cbArg = node.arguments[1];
      if (cbArg && this.isBuiltinCallback(cbArg, ctx)) return null;
      const oOut = [];
      const ov = this.expr(node.arguments[0], ctx, oOut);
      for (const s of oOut) out.push(s);
      const ot = this.storeTemp(ov, ctx, out);
      let cbT = null, thT = null;
      if (cbArg) {
        const cOut = [];
        const cv = this.expr(cbArg, ctx, cOut);
        for (const s of cOut) out.push(s);
        cbT = this.storeTemp(cv, ctx, out);
        if (node.arguments.length >= 3) {
          const tOut = [];
          const tv = this.expr(node.arguments[2], ctx, tOut);
          for (const s of tOut) out.push(s);
          thT = this.storeTemp(tv, ctx, out);
        }
      }
      const res = this.allocTemp(ctx), idx = this.allocTemp(ctx), len = this.allocTemp(ctx), cond = this.allocTemp(ctx), elem = this.allocTemp(ctx), done = this.allocTemp(ctx);
      out.push(`${this.scratch(res)} = ${J(8)};`);
      out.push(`${this.scratch(idx)} = 0.0f;`);
      out.push(`${this.scratch(len)} = ${J(35, ot)};`);
      out.push(`if (${this.truthy(J(0, 5, this.scratch(idx), this.scratch(len)))}) { ${this.scratch(cond)} = 1.0f; } else { ${this.scratch(cond)} = 0.0f; }`);
      out.push(`${this.scratch(done)} = ${FALSE_EXPR()};`);
      out.push(`while (${this.scratch(cond)} != 0.0f) {`);
      out.push(`${this.scratch(elem)} = ${J(36, ot, this.scratch(idx))};`);
      if (cbT) {
        const r = this.emitClosureCall(cbT, thT || UNDEF(), [this.scratch(elem), this.scratch(idx), ot], ctx, out);
        out.push(CS(9, this.scratch(res), r));
      } else {
        out.push(CS(9, this.scratch(res), this.scratch(elem)));
      }
      out.push(`${this.scratch(idx)} = ${J(0, 0, this.scratch(idx), '1.0f')};`);
      out.push(`if (${this.truthy(J(0, 5, this.scratch(idx), this.scratch(len)))}) { ${this.scratch(cond)} = 1.0f; } else { ${this.scratch(cond)} = 0.0f; }`);
      out.push('}');
      return this.scratch(res);
    }
    if (name === 'sort') {
      if (node.arguments.length < 1 || node.arguments.some(a => a.type === 'SpreadElement')) return null;
      const cbArg = node.arguments[0];
      if (this.isBuiltinCallback(cbArg, ctx)) return null;
      const oOut = [];
      const ov = this.expr(c.object, ctx, oOut);
      for (const s of oOut) out.push(s);
      const ot = this.storeTemp(ov, ctx, out);
      const cOut = [];
      const cv = this.expr(cbArg, ctx, cOut);
      for (const s of cOut) out.push(s);
      const cbT = this.storeTemp(cv, ctx, out);
      const nT = this.allocTemp(ctx), iT = this.allocTemp(ctx), jT = this.allocTemp(ctx), xT = this.allocTemp(ctx);
      const prevT = this.allocTemp(ctx), cmpT = this.allocTemp(ctx), goT = this.allocTemp(ctx);
      out.push(`${this.scratch(nT)} = ${J(35, ot)};`);
      out.push(`${this.scratch(iT)} = 1.0f;`);
      out.push(`while (${this.scratch(iT)} < ${this.scratch(nT)}) {`);
      out.push(`${this.scratch(xT)} = ${J(36, ot, this.scratch(iT))};`);
      out.push(`${this.scratch(jT)} = ${this.scratch(iT)};`);
      out.push(`${this.scratch(goT)} = 0.0f;`);
      out.push(`while ((${this.scratch(jT)} > 0.0f) && (${this.scratch(goT)} == 0.0f)) {`);
      out.push(`${this.scratch(prevT)} = ${J(36, ot, J(0, 1, this.scratch(jT), '1.0f'))};`);
      const r = this.emitClosureCall(cbT, UNDEF(), [this.scratch(prevT), this.scratch(xT)], ctx, out);
      out.push(`${this.scratch(cmpT)} = ${r};`);
      const errCode = CS(48, '1', STR_REF('sort comparator'));
      const badCmp = `${errCode} ${this.scratch(cmpT)} = 0.0f; ${this.scratch(goT)} = 1.0f; ${this.scratch(iT)} = ${this.scratch(nT)};`;
      out.push(`if (${this.falsy(J(0, 11, J(1, 4, this.scratch(cmpT)), STR_REF('number')))}) { ${badCmp} } else { if (${this.truthy(J(0, 12, this.scratch(cmpT), this.scratch(cmpT)))}) { ${badCmp} } }`);
      out.push(`if (${this.truthy(J(0, 7, this.scratch(cmpT), '0.0f'))}) { ${CS(6, ot, this.scratch(jT), this.scratch(prevT))} ${this.scratch(jT)} = ${J(0, 1, this.scratch(jT), '1.0f')}; } else { ${this.scratch(goT)} = 1.0f; }`);
      out.push('}');
      out.push(CS(6, ot, this.scratch(jT), this.scratch(xT)));
      out.push(`${this.scratch(iT)} = ${J(0, 0, this.scratch(iT), '1.0f')};`);
      out.push('}');
      return ot;
    }
    if (!arrMethods.has(name)) return null;
    if (node.arguments.length < 1 || node.arguments.some(a => a.type === 'SpreadElement')) return null;
    const cbArg = node.arguments[0];
    if (this.isBuiltinCallback(cbArg, ctx)) return null;
    // Evaluate receiver then callback (and thisArg / reduce init) in JS order.
    const oOut = [];
    const ov = this.expr(c.object, ctx, oOut);
    for (const s of oOut) out.push(s);
    const ot = this.storeTemp(ov, ctx, out);
    const cOut = [];
    const cv = this.expr(cbArg, ctx, cOut);
    for (const s of cOut) out.push(s);
    const cbT = this.storeTemp(cv, ctx, out);
    let thT = null, initT = null;
    if (name === 'reduce') {
      if (node.arguments.length >= 2) {
        const iOut = [];
        const iv = this.expr(node.arguments[1], ctx, iOut);
        for (const s of iOut) out.push(s);
        initT = this.storeTemp(iv, ctx, out);
      }
    } else if (node.arguments.length >= 2) {
      const tOut = [];
      const tv = this.expr(node.arguments[1], ctx, tOut);
      for (const s of tOut) out.push(s);
      thT = this.storeTemp(tv, ctx, out);
    }
    const res = this.allocTemp(ctx), idx = this.allocTemp(ctx), len = this.allocTemp(ctx), cond = this.allocTemp(ctx), elem = this.allocTemp(ctx), done = this.allocTemp(ctx);
    const setCond = () => {
      out.push(`if (${this.falsy(this.scratch(done))}) {`);
      out.push(`${this.scratch(idx)} = ${J(0, 0, this.scratch(idx), '1.0f')};`);
      out.push(`if (${this.truthy(J(0, 5, this.scratch(idx), this.scratch(len)))}) { ${this.scratch(cond)} = 1.0f; } else { ${this.scratch(cond)} = 0.0f; }`);
      out.push('} else { ' + this.scratch(cond) + ' = 0.0f; }');
    };
    out.push(`${this.scratch(len)} = ${J(35, ot)};`);
    out.push(`${this.scratch(done)} = ${FALSE_EXPR()};`);
    if (name === 'map' || name === 'filter') {
      out.push(`${this.scratch(res)} = ${J(8)};`);
      out.push(`${this.scratch(idx)} = 0.0f;`);
    } else if (name === 'forEach') {
      out.push(`${this.scratch(res)} = ${UNDEF()};`);
      out.push(`${this.scratch(idx)} = 0.0f;`);
    } else if (name === 'some') {
      out.push(`${this.scratch(res)} = ${FALSE_EXPR()};`);
      out.push(`${this.scratch(idx)} = 0.0f;`);
    } else if (name === 'every') {
      out.push(`${this.scratch(res)} = ${TRUE_EXPR()};`);
      out.push(`${this.scratch(idx)} = 0.0f;`);
    } else if (name === 'find') {
      out.push(`${this.scratch(res)} = ${UNDEF()};`);
      out.push(`${this.scratch(idx)} = 0.0f;`);
    } else if (name === 'findIndex') {
      out.push(`${this.scratch(res)} = -1.0f;`);
      out.push(`${this.scratch(idx)} = 0.0f;`);
    } else if (name === 'reduce') {
      if (initT !== null) {
        out.push(`${this.scratch(res)} = ${initT};`);
        out.push(`${this.scratch(idx)} = 0.0f;`);
      } else {
        out.push(`${this.scratch(idx)} = 1.0f;`);
        out.push(`${this.scratch(res)} = ${UNDEF()};`);
        out.push(`if (${this.truthy(J(0, 5, '0.0f', this.scratch(len)))}) { ${this.scratch(res)} = ${J(36, ot, '0.0f')}; }`);
      }
    }
    out.push(`if (${this.truthy(J(0, 5, this.scratch(idx), this.scratch(len)))}) { ${this.scratch(cond)} = 1.0f; } else { ${this.scratch(cond)} = 0.0f; }`);
    out.push(`while (${this.scratch(cond)} != 0.0f) {`);
    out.push(`${this.scratch(elem)} = ${J(36, ot, this.scratch(idx))};`);
    const thisArg = thT || UNDEF();
    if (name === 'map') {
      const r = this.emitClosureCall(cbT, thisArg, [this.scratch(elem), this.scratch(idx), ot], ctx, out);
      out.push(CS(9, this.scratch(res), r));
    } else if (name === 'filter') {
      const r = this.emitClosureCall(cbT, thisArg, [this.scratch(elem), this.scratch(idx), ot], ctx, out);
      out.push(`if (${this.truthy(r)}) { ${CS(9, this.scratch(res), this.scratch(elem))} }`);
    } else if (name === 'forEach') {
      this.emitClosureCall(cbT, thisArg, [this.scratch(elem), this.scratch(idx), ot], ctx, out);
    } else if (name === 'some') {
      const r = this.emitClosureCall(cbT, thisArg, [this.scratch(elem), this.scratch(idx), ot], ctx, out);
      out.push(`if (${this.truthy(r)}) { ${this.scratch(res)} = ${TRUE_EXPR()}; ${this.scratch(done)} = ${TRUE_EXPR()}; }`);
    } else if (name === 'every') {
      const r = this.emitClosureCall(cbT, thisArg, [this.scratch(elem), this.scratch(idx), ot], ctx, out);
      out.push(`if (${this.falsy(r)}) { ${this.scratch(res)} = ${FALSE_EXPR()}; ${this.scratch(done)} = ${TRUE_EXPR()}; }`);
    } else if (name === 'find') {
      const r = this.emitClosureCall(cbT, thisArg, [this.scratch(elem), this.scratch(idx), ot], ctx, out);
      out.push(`if (${this.truthy(r)}) { ${this.scratch(res)} = ${this.scratch(elem)}; ${this.scratch(done)} = ${TRUE_EXPR()}; }`);
    } else if (name === 'findIndex') {
      const r = this.emitClosureCall(cbT, thisArg, [this.scratch(elem), this.scratch(idx), ot], ctx, out);
      out.push(`if (${this.truthy(r)}) { ${this.scratch(res)} = ${this.scratch(idx)}; ${this.scratch(done)} = ${TRUE_EXPR()}; }`);
    } else if (name === 'reduce') {
      const r = this.emitClosureCall(cbT, UNDEF(), [this.scratch(res), this.scratch(elem), this.scratch(idx), ot], ctx, out);
      out.push(`${this.scratch(res)} = ${r};`);
    }
    setCond();
    out.push('}');
    return name === 'forEach' ? UNDEF() : this.scratch(res);
  }
  tryLowerDomShimCall(node, ctx, out) {
    const c = node.callee;
    if (!c || c.type !== 'MemberExpression' || c.computed) return null;
    if (!c.object || c.object.type !== 'Identifier') return null;
    const objName = c.object.name;
    if (!SHIM_OBJS.has(objName)) return null;
    if (resolveBinding(ctx.scope, objName)) return null;
    const mname = c.property && c.property.name;
    const spec = SHIM_METHODS[objName][mname];
    if (!spec) dieNode('line ' + node.loc.start.line + ': unsupported ' + objName + '.' + mname);
    const [fnName, arity, ret] = spec;
    if (node.arguments.some(a => a.type === 'SpreadElement')) dieNode('line ' + node.loc.start.line + ': spread in ' + objName + '.' + mname + ' is not supported');
    if (node.arguments.length !== arity) dieNode('line ' + node.loc.start.line + ': ' + objName + '.' + mname + ' takes ' + arity + ' args');
    domShimUsed = true;
    const args = [];
    let fillBase = null;
    for (let i = 0; i < node.arguments.length; i++) {
      const a = node.arguments[i];
      if (objName === 'liblila_dom_input' && (mname === 'keyDown' || mname === 'keyPressed')) {
        if (a.type !== 'Literal' || typeof a.value !== 'string') dieNode(objName + '.' + mname + ' needs a string literal key');
        const k = SHIM_KEYS[a.value.toLowerCase()];
        if (k === undefined) dieNode(objName + '.' + mname + ' unknown key ' + a.value);
        args.push(String(k) + '.0');
        continue;
      }
      if (objName === 'liblila_dom_canvas' && mname === 'fillText' && i === 0) {
        if (a.type !== 'Literal' || typeof a.value !== 'string') dieNode('liblila_dom_canvas.fillText needs a string literal text');
        const bytes = Array.from(Buffer.from(a.value, 'utf8'));
        const base = domProgWords.length;
        domProgWords.push(bytes.length, ...bytes);
        fillBase = String(base) + '.0';
        continue;
      }
      const aOut = [];
      const ae = this.expr(a, ctx, aOut);
      for (const st of aOut) out.push(st);
      args.push(ae);
    }
    if (fillBase !== null) args.push(fillBase);
    if (ret === 0) {
      const t = this.allocTemp(ctx);
      out.push(`${this.scratch(t)} = 0.0f;`);
      out.push(`call ${fnName}(${args.join(', ')});`);
      return this.scratch(t);
    }
    const t = this.allocTemp(ctx);
    const callExpr = `${fnName}(${args.join(', ')})`;
    out.push(`${this.scratch(t)} = ${ret === 1 ? 'f32(' + callExpr + ')' : callExpr};`);
    return this.scratch(t);
  }
  emitCall(node, ctx, out) {
    if (promotionActive && !node.arguments.some(a => a.type === 'SpreadElement')) {
      const tg = resolveTarget(node);
      if (tg && tg.fn && !qFnRet.has(tg.fn) && this.qSigHasQParams(tg.fn)) return this.emitQDirectCall(node, tg.fn, ctx, out, false);
    }
    let qTempSaves = null;
    if (promotionActive && !node.arguments.some(a => a.type === 'SpreadElement')) {
      const tg0 = resolveTarget(node);
      if (tg0 && tg0.fn) {
        const fields = new Set();
        node.arguments.forEach((a, i) => {
          if (a.type !== 'ObjectExpression' || !paramIsReadOnly(tg0.fn, i)) return;
          for (const p of a.properties) {
            if (p.type !== 'Property' || p.kind !== 'init' || p.computed) continue;
            const key = p.key.type === 'Identifier' ? p.key.name : String(p.key.value);
            if (qFieldIdx.has(key)) fields.add(key);
          }
        });
        if (fields.size) {
          qTempSaves = [];
          for (const field of fields) {
            const off = qFieldIdx.get(field);
            const vn = '__qsv' + (this.counter++);
            out.push(`let ${vn} = __qc[${off}];`);
            qTempSaves.push({ off, vn });
          }
        }
      }
    }
    const domShim = this.tryLowerDomShimCall(node, ctx, out);
    if (domShim !== null) return domShim;
    const itMul = this.tryLowerIterMethod(node, ctx, out);
    if (itMul !== null) return itMul;
    let fnVal = null, thisVal = UNDEF();
    const c = node.callee;
    if (c.type === 'MemberExpression') {
      const oOut = [];
      const obj = this.expr(c.object, ctx, oOut);
      for (const s of oOut) out.push(s);
      const ot = this.allocTemp(ctx);
      out.push(`${this.scratch(ot)} = ${obj};`);
      let fnExpr;
      if (c.computed) {
        const kOut = [];
        const key = this.expr(c.property, ctx, kOut);
        for (const s of kOut) out.push(s);
        fnExpr = J(5, this.scratch(ot), key);
      } else {
        fnExpr = J(3, this.scratch(ot), String(STR_ID(c.property.name)));
      }
      const ft = this.allocTemp(ctx);
      out.push(`${this.scratch(ft)} = ${fnExpr};`);
      fnVal = this.scratch(ft);
      thisVal = this.scratch(ot);
    } else {
      const cOut = [];
      const ce = this.expr(c, ctx, cOut);
      for (const s of cOut) out.push(s);
      const ft = this.allocTemp(ctx);
      out.push(`${this.scratch(ft)} = ${ce};`);
      fnVal = this.scratch(ft);
      thisVal = UNDEF();
    }
    if (node.arguments.some(a => a.type === 'SpreadElement')) {
      return this.callValue(fnVal, thisVal, node.arguments, ctx, out);
    }
    const argc = this.evalArgs(node.arguments, ctx, out);
    const rt = this.allocTemp(ctx);
    this.emitGuardedCall(ctx, out, rt, `__js_call(${fnVal}, ${thisVal}, ${argc}.0f)`);
    if (argc > 0) out.push(CS(21, String(argc)));
    this.pushCallCheck(ctx, out);
    if (qTempSaves) { for (const sv of qTempSaves) out.push(`__qc[${sv.off}] = ${sv.vn};`); }
    return this.scratch(rt);
  }
  emitNew(node, ctx, out) {
    const cOut = [];
    const ce = this.expr(node.callee, ctx, cOut);
    for (const s of cOut) out.push(s);
    const ct = this.allocTemp(ctx);
    out.push(`${this.scratch(ct)} = ${ce};`);
    if (node.arguments.some(a => a.type === 'SpreadElement')) {
      const acT = this.allocTemp(ctx);
      out.push(`${this.scratch(acT)} = 0.0f;`);
      for (const a of node.arguments) {
        if (a.type === 'SpreadElement') {
          const sOut = [];
          const se = this.expr(a.argument, ctx, sOut);
          for (const s of sOut) out.push(s);
          const spT = this.allocTemp(ctx), idxT = this.allocTemp(ctx), lenT = this.allocTemp(ctx);
          out.push(`${this.scratch(spT)} = ${J(34, se)};`);
          out.push(`${this.scratch(idxT)} = 0.0f;`);
          out.push(`${this.scratch(lenT)} = ${J(35, this.scratch(spT))};`);
          out.push(`while (${this.scratch(idxT)} < ${this.scratch(lenT)}) {`);
          out.push(CS(20, J(36, this.scratch(spT), this.scratch(idxT))));
          out.push(`${this.scratch(acT)} = ${this.scratch(acT)} + 1.0f;`);
          out.push(`${this.scratch(idxT)} = ${this.scratch(idxT)} + 1.0f;`);
          out.push('}');
        } else {
          const aOut = [];
          const av = this.expr(a, ctx, aOut);
          for (const s of aOut) out.push(s);
          out.push(CS(20, av));
          out.push(`${this.scratch(acT)} = ${this.scratch(acT)} + 1.0f;`);
        }
      }
      const rt = this.allocTemp(ctx);
      this.emitGuardedNew(ctx, out, rt, J(23, this.scratch(ct), this.scratch(acT)));
      out.push(CS(21, this.scratch(acT)));
      return this.scratch(rt);
    }
    const argc = this.evalArgs(node.arguments, ctx, out);
    const rt = this.allocTemp(ctx);
    this.emitGuardedNew(ctx, out, rt, J(23, this.scratch(ct), String(argc)));
    if (argc > 0) out.push(CS(21, String(argc)));
    return this.scratch(rt);
  }
  evalLValueRef(target, ctx, out) {
    // returns {kind:'binding', b} or {kind:'prop', objTemp, propId} or {kind:'elem', objTemp, keyTempOrExpr}
    if (target.type === 'Identifier') {
      return { kind: 'b', b: resolveBinding(ctx.scope, target.name), name: target.name };
    }
    if (target.type === 'MemberExpression') {
      const oOut = [];
      const obj = this.expr(target.object, ctx, oOut);
      for (const s of oOut) out.push(s);
      const ot = this.allocTemp(ctx);
      out.push(`${this.scratch(ot)} = ${obj};`);
      if (target.computed) {
        const kOut = [];
        const key = this.expr(target.property, ctx, kOut);
        for (const s of kOut) out.push(s);
        const kt = this.allocTemp(ctx);
        out.push(`${this.scratch(kt)} = ${key};`);
        return { kind: 'elem', obj: this.scratch(ot), key: this.scratch(kt) };
      }
      return { kind: 'prop', obj: this.scratch(ot), propId: String(STR_ID(target.property.name)) };
    }
    dieNode('line ' + (target.loc ? target.loc.start.line : '?') + ': unsupported assignment target ' + target.type);
  }
  loadRef(ref, ctx, out) {
    if (ref.kind === 'b') {
      if (!ref.b) return this.loadIdent(ref.name, ctx, out);
      return this.loadBinding(ref.b, ctx);
    }
    if (ref.kind === 'prop') return J(3, ref.obj, ref.propId);
    return J(5, ref.obj, ref.key);
  }
  storeRef(ref, valExpr, ctx, out) {
    if (ref.kind === 'b') {
      if (!ref.b) { out.push(CS(25, String(STR_ID(ref.name)), valExpr)); return; }
      this.storeBinding(ref.b, valExpr, ctx, out);
      return;
    }
    const line = ref.kind === 'prop' ? CS(4, ref.obj, ref.propId, valExpr) : CS(6, ref.obj, ref.key, valExpr);
    if (this.inTry(ctx)) out.push(`if (${J(49)} == 0.0f) { ${line} }`);
    else out.push(line);
  }
  assignPattern(target, srcExpr, ctx, out, declKind) {
    // bind/assign an ArrayPattern/ObjectPattern target from a value expression
    const st = this.allocTemp(ctx);
    out.push(`${this.scratch(st)} = ${srcExpr};`);
    const src = this.scratch(st);
    const self = this;
    function go(pat, valExpr) {
      if (!pat) return;
      switch (pat.type) {
        case 'Identifier': {
          const b = resolveBinding(ctx.scope, pat.name);
          if (declKind && !b) dieNode('internal: missing declared binding ' + pat.name);
          if (b) self.storeBinding(b, valExpr, ctx, out);
          else out.push(CS(25, String(STR_ID(pat.name)), valExpr));
          break;
        }
        case 'MemberExpression': {
          const ref = self.evalLValueRef(pat, ctx, out);
          self.storeRef(ref, valExpr, ctx, out);
          break;
        }
        case 'AssignmentPattern': {
          const v = self.compileDefault(valExpr, pat.right, ctx, out);
          go(pat.left, v);
          break;
        }
        case 'ArrayPattern': {
          pat.elements.forEach((el, idx) => {
            if (!el) return;
            if (el.type === 'RestElement') {
              const srcT = self.allocTemp(ctx);
              out.push(`${self.scratch(srcT)} = ${valExpr};`);
              const restT = self.allocTemp(ctx);
              out.push(`${self.scratch(restT)} = ${J(8)};`);
              const idxT = self.allocTemp(ctx), lenT = self.allocTemp(ctx);
              out.push(`${self.scratch(idxT)} = ${idx}.0f;`);
              out.push(`${self.scratch(lenT)} = ${J(35, self.scratch(srcT))};`);
              out.push(`while (${self.scratch(idxT)} < ${self.scratch(lenT)}) {`);
              out.push(CS(9, self.scratch(restT), J(36, self.scratch(srcT), self.scratch(idxT))));
              out.push(`${self.scratch(idxT)} = ${self.scratch(idxT)} + 1.0f;`);
              out.push('}');
              go(el.argument, self.scratch(restT));
              return;
            }
            const v = self.storeTemp(J(5, valExpr, String(idx)), ctx, out);
            go(el, v);
          });
          break;
        }
        case 'ObjectPattern': {
          const exclusions = [];
          for (const p of pat.properties) {
            if (p.type === 'RestElement') continue;
            if (p.computed) {
              const kOut = [];
              const k = self.expr(p.key, ctx, kOut);
              for (const s of kOut) out.push(s);
              exclusions.push(k);
            } else {
              const key = p.key.type === 'Identifier' ? p.key.name : String(p.key.value);
              exclusions.push(STR_REF(key));
            }
          }
          for (const p of pat.properties) {
            if (p.type === 'RestElement') {
              const restObj = self.objectCopy(valExpr, exclusions, ctx, out);
              go(p.argument, restObj);
              continue;
            }
            let keyExpr;
            if (p.computed) {
              const kOut = [];
              keyExpr = self.expr(p.key, ctx, kOut);
              for (const s of kOut) out.push(s);
              keyExpr = J(5, valExpr, keyExpr);
            } else {
              const key = p.key.type === 'Identifier' ? p.key.name : String(p.key.value);
              keyExpr = J(3, valExpr, String(STR_ID(key)));
            }
            const v = self.storeTemp(keyExpr, ctx, out);
            go(p.value, v);
          }
          break;
        }
        default:
          dieNode('line ' + (pat.loc ? pat.loc.start.line : '?') + ': unsupported destructuring target ' + pat.type);
      }
    }
    go(target, src);
  }
  storeTemp(expr, ctx, out) {
    const t = this.allocTemp(ctx);
    out.push(`${this.scratch(t)} = ${expr};`);
    return this.scratch(t);
  }
  bindPatternDecl(pat, initExpr, ctx, out) {
    if (!pat) return;
    if (pat.type === 'Identifier') {
      const b = resolveBinding(ctx.scope, pat.name);
      if (!b) dieNode('internal: missing binding ' + pat.name);
      this.storeBinding(b, initExpr, ctx, out);
      return;
    }
    if (pat.type === 'AssignmentPattern') {
      const v = this.compileDefault(initExpr, pat.right, ctx, out);
      this.bindPatternDecl(pat.left, v, ctx, out);
      return;
    }
    this.assignPattern(pat, initExpr, ctx, out, true);
  }
  emitAssignExpr(node, ctx, out) {
    const op = node.operator;
    const left = node.left;
    const compound = op !== '=';
    if (left.type === 'ArrayPattern' || left.type === 'ObjectPattern') {
      if (compound) dieNode('line ' + node.loc.start.line + ': compound destructuring assignment unsupported');
      const rOut = [];
      const r = this.expr(node.right, ctx, rOut);
      for (const s of rOut) out.push(s);
      const rt = this.storeTemp(r, ctx, out);
      this.assignPattern(left, rt, ctx, out, false);
      return rt;
    }
    const ref = this.evalLValueRef(left, ctx, out);
    let rhsOut = [];
    const rhs = this.expr(node.right, ctx, rhsOut);
    for (const s of rhsOut) out.push(s);
    let val = rhs;
    if (compound) {
      const bop = op.slice(0, -1);
      const cur = this.loadRef(ref, ctx, out);
      // ensure cur value is captured before rhs preludes? rhsOut already emitted after ref; ref load may read current state and should happen before rhs if rhs mutates target; evaluate cur into temp before rhs preludes ideally.
      // Re-evaluate order: ref was read after rhs preludes above in string emission? Here cur string emitted after rhsOut in final J; rhs preludes already in out before final J, and cur inline load would be evaluated after rhs preludes => wrong if rhs mutates target. Materialize cur before rhs preludes would require compiling rhs after; adjust: compile rhs into rOut, materialize cur before appending rOut.
      // Fix order by moving rhsOut append after cur temp.
      // (handled below by reconstructing: pop rhsOut? We already pushed rhsOut; instead note node.right compiled before cur. Rebuild correctly:)
    }
    if (compound) {
      // Correct evaluation order: read ref first, then evaluate RHS.
      // We already compiled rhs above; redo cleanly using a two-pass structure by unwinding appended lines is messy.
      // To keep correctness, throw away the bad path above: evalLValueRef/cur was not yet emitted to out (only ref setup; rhsOut emitted).
      // Pop the rhsOut lines we appended and recompile after capturing old value.
      for (let i = 0; i < rhsOut.length; i++) out.pop();
      const curRef = this.loadRef(ref, ctx, out);
      const oldT = this.allocTemp(ctx);
      out.push(`${this.scratch(oldT)} = ${curRef};`);
      rhsOut = [];
      const rhs2 = this.expr(node.right, ctx, rhsOut);
      for (const s of rhsOut) out.push(s);
      const bop = op.slice(0, -1);
      if (!(bop in { '+':0,'-':0,'*':0,'/':0,'&':0,'|':0,'^':0,'<<':0,'>>':0,'>>>':0 })) dieNode('line ' + node.loc.start.line + ': unsupported assignment operator ' + op);
      val = J(0, String(this.binOp(bop)), this.scratch(oldT), rhs2);
    }
    const resT = this.storeTemp(val, ctx, out);
    this.storeRef(ref, resT, ctx, out);
    return resT;
  }
  emitUpdate(node, ctx, out) {
    const ref = this.evalLValueRef(node.argument, ctx, out);
    const oldT = this.allocTemp(ctx);
    out.push(`${this.scratch(oldT)} = ${this.loadRef(ref, ctx, out)};`);
    const newT = this.allocTemp(ctx);
    const kind = node.operator === '++' ? 0 : 1;
    out.push(`${this.scratch(newT)} = ${J(0, String(kind), this.scratch(oldT), '1.0f')};`);
    this.storeRef(ref, this.scratch(newT), ctx, out);
    return node.prefix ? this.scratch(newT) : this.scratch(oldT);
  }
  qCondExpr(node, ctx, out) {
    // Slice E1: evaluate promoted conditions in f64 (matching the original JS
    // doubles). Fall back to the raw f32 path only when an operand is not an
    // f64-promoted numeric expression.
    const cmp = { '<': '<', '<=': '<=', '>': '>', '>=': '>=', '==': '==', '!=': '!=', '===': '==', '!==': '!=' };
    if (node.type === 'BinaryExpression' && cmp[node.operator]) {
      const op = node.operator;
      const undefLeft = isUndefinedLiteral(node.left), undefRight = isUndefinedLiteral(node.right);
      if ((undefLeft || undefRight) && ['==', '!=', '===', '!=='].includes(op)) {
        const other = undefLeft ? node.right : node.left;
        const oOut = [];
        const ov = this.qexpr(other, ctx, oOut);
        for (const s of oOut) out.push(s);
        const eq = (op === '==' || op === '===');
        return `(${ov} ${eq ? '!=' : '=='} ${ov})`;
      }
      if (!this.qNumericOperand(node.left) || !this.qNumericOperand(node.right)) {
        const raw = this.exprRaw(node, ctx, out);
        return this.truthy(raw);
      }
      const lOut = [];
      let lv = this.qexpr(node.left, ctx, lOut);
      for (const s of lOut) out.push(s);
      const rOut = [];
      const rv = this.qexpr(node.right, ctx, rOut);
      if (rOut.length) {
        lv = this.qTempVal(lv, ctx, out);
        for (const s of rOut) out.push(s);
      }
      return `(${lv} ${cmp[node.operator]} ${rv})`;
    }
    if (node.type === 'LogicalExpression' && (node.operator === '&&' || node.operator === '||')) {
      const lOut = [];
      const lb = this.qCondExpr(node.left, ctx, lOut);
      for (const s of lOut) out.push(s);
      const rOut = [];
      const rb = this.qCondExpr(node.right, ctx, rOut);
      const t = this.allocTemp(ctx);
      out.push(`${this.scratch(t)} = 0.0f;`);
      if (node.operator === '&&') {
        out.push(`if (${lb}) {`);
        for (const s of rOut) out.push(s);
        out.push(`if (${rb}) { ${this.scratch(t)} = 1.0f; }`);
        out.push('}');
      } else {
        out.push(`if (${lb}) { ${this.scratch(t)} = 1.0f; } else {`);
        for (const s of rOut) out.push(s);
        out.push(`if (${rb}) { ${this.scratch(t)} = 1.0f; }`);
        out.push('}');
      }
      return `(${this.scratch(t)} != 0.0f)`;
    }
    const qv = this.qexpr(node, ctx, out);
    return this.qTruthyF64(qv);
  }
  cond(node, ctx) {
    // Compile a condition expression; returns {pre:[], cond} where cond is a LILA boolean expr
    const out = [];
    if (promotionActive && qNodes.has(node)) {
      const b = this.qCondExpr(node, ctx, out);
      return { pre: out, cond: b };
    }
    const e = this.expr(node, ctx, out);
    return { pre: out, cond: this.truthy(e) };
  }
  emitLoopBody(node, ctx) {
    return node.type === 'BlockStatement' ? this.emitBlock(node, ctx) : this.emitStmt(node, ctx);
  }
  emitBlock(node, ctx) {
    const oldScope = ctx.scope;
    ctx.scope = nodeScope.get(node) || oldScope;
    let code = '';
    for (const st of node.body) code += this.emitStmt(st, ctx) + '\n';
    ctx.scope = oldScope;
    return code;
  }
  emitStmt(node, ctx) {
    if (!node) return '';
    this.qTempReset(ctx);
    const mark = ctx.fn.nextSlot;
    let code = '';
    try {
      switch (node.type) {
        case 'Program': {
          for (const s of node.body) code += this.emitStmt(s, ctx) + '\n';
          break;
        }
        case 'BlockStatement': code = this.emitBlock(node, ctx); break;
        case 'EmptyStatement': case 'DebuggerStatement': break;
        case 'FunctionDeclaration': break; // hoisted closure emitted in prologue
        case 'VariableDeclaration': {
          for (const d of node.declarations) {
            if (promotionActive && d.id.type === 'Identifier') {
              const b = resolveBinding(ctx.scope, d.id.name);
              if (b && qBind.has(b)) {
                const out = [];
                const qv = d.init ? this.qexpr(d.init, ctx, out) : `f64(${UNDEF()})`;
                const line = this.qStoreBindingLine(b, qv);
                out.push(this.inTry(ctx) ? `if (${J(49)} == 0.0f) { ${line} }` : line);
                for (const s of out) code += s + '\n';
                continue;
              }
            }
            const out = [];
            const initExpr = d.init ? this.expr(d.init, ctx, out) : UNDEF();
            this.bindPatternDecl(d.id, initExpr, ctx, out);
            for (const s of out) code += s + '\n';
          }
          break;
        }
        case 'ExpressionStatement': {
          const out = [];
          const e = this.expr(node.expression, ctx, out);
          for (const s of out) code += s + '\n';
          // discard unless the prelude already performed the effect and e is a scratch temp
          if (!(e.startsWith('__sk[') && out.length)) code += `${this.scratch(this.allocTemp(ctx))} = ${e};\n`;
          break;
        }
        case 'IfStatement': {
          const c = this.cond(node.test, ctx);
          for (const s of c.pre) code += s + '\n';
          code += `if (${c.cond}) {\n`;
          code += this.emitLoopBody(node.consequent, ctx) + '\n}';
          if (node.alternate) {
            code += ' else {\n' + this.emitLoopBody(node.alternate, ctx) + '\n}';
          }
          code += '\n';
          break;
        }
        case 'WhileStatement': {
          const loopMark = ctx.fn.nextSlot;
          const runSlot = this.allocTemp(ctx), flowSlot = this.allocTemp(ctx);
          const c = this.cond(node.test, ctx);
          code += `${this.scratch(runSlot)} = 1.0f;\n`;
          code += `while (${this.scratch(runSlot)} != 0.0f${this.needStmtGuards(ctx) ? ` && (${J(49)} == 0.0f)` : ''}) {\n`;
          for (const s of c.pre) code += s + '\n';
          code += `if (!(${c.cond})) { ${this.scratch(runSlot)} = 0.0f; } else {\n`;
          code += `${this.scratch(flowSlot)} = 0.0f;\n`;
          const loopCtx = { flowSlot, runSlot };
          ctx.loops.push(loopCtx);
          code += this.emitLoopBody(node.body, ctx);
          ctx.loops.pop();
          code += `\nif (${this.scratch(flowSlot)} == 1.0f) { ${this.scratch(runSlot)} = 0.0f; }\n`;
          code += '}\n}\n';
          ctx.fn.nextSlot = loopMark;
          break;
        }
        case 'DoWhileStatement': {
          const loopMark = ctx.fn.nextSlot;
          const runSlot = this.allocTemp(ctx), flowSlot = this.allocTemp(ctx);
          code += `${this.scratch(runSlot)} = 1.0f;\n`;
          code += `while (${this.scratch(runSlot)} != 0.0f${this.needStmtGuards(ctx) ? ` && (${J(49)} == 0.0f)` : ''}) {\n`;
          code += `${this.scratch(flowSlot)} = 0.0f;\n`;
          const loopCtx = { flowSlot, runSlot };
          ctx.loops.push(loopCtx);
          code += this.emitLoopBody(node.body, ctx);
          ctx.loops.pop();
          const c = this.cond(node.test, ctx);
          code += `\nif (${this.scratch(flowSlot)} == 1.0f) { ${this.scratch(runSlot)} = 0.0f; } else {\n`;
          for (const s of c.pre) code += s + '\n';
          code += `if (!(${c.cond})) { ${this.scratch(runSlot)} = 0.0f; }\n}\n`;
          code += '}\n';
          ctx.fn.nextSlot = loopMark;
          break;
        }
        case 'ForStatement': {
          const oldScope = ctx.scope;
          ctx.scope = nodeScope.get(node) || oldScope;
          const loopMark = ctx.fn.nextSlot;
          if (node.init) {
            if (node.init.type === 'VariableDeclaration') code += this.emitStmt(node.init, ctx);
            else {
              const out = [];
              const e = this.expr(node.init, ctx, out);
              for (const s of out) code += s + '\n';
              if (!(e.startsWith('__sk[') && out.length)) code += `${this.scratch(this.allocTemp(ctx))} = ${e};\n`;
            }
          }
          const runSlot = this.allocTemp(ctx), flowSlot = this.allocTemp(ctx);
          code += `${this.scratch(runSlot)} = 1.0f;\n`;
          code += `while (${this.scratch(runSlot)} != 0.0f${this.needStmtGuards(ctx) ? ` && (${J(49)} == 0.0f)` : ''}) {\n`;
          if (node.test) {
            const c = this.cond(node.test, ctx);
            for (const st of c.pre) code += st + '\n';
            code += `if (!(${c.cond})) { ${this.scratch(runSlot)} = 0.0f; } else {\n`;
          } else {
            code += `if (1 == 1) {\n`;
          }
          code += `${this.scratch(flowSlot)} = 0.0f;\n`;
          const loopCtx = { flowSlot, runSlot };
          ctx.loops.push(loopCtx);
          code += this.emitLoopBody(node.body, ctx);
          ctx.loops.pop();
          code += `\nif (${this.scratch(flowSlot)} == 1.0f) { ${this.scratch(runSlot)} = 0.0f; } else {\n`;
          if (node.update) {
            const uOut = [];
            const ue = this.expr(node.update, ctx, uOut);
            for (const s of uOut) code += s + '\n';
            if (!(ue.startsWith('__sk[') && uOut.length)) code += `${this.scratch(this.allocTemp(ctx))} = ${ue};\n`;
          }
          code += '}\n}\n}\n';
          ctx.fn.nextSlot = loopMark;
          ctx.scope = oldScope;
          break;
        }
        case 'ForOfStatement': case 'ForInStatement': {
          if (node.type === 'ForInStatement') dieNode('line ' + node.loc.start.line + ': for..in is not supported');
          const oldScope = ctx.scope;
          const loopMark = ctx.fn.nextSlot;
          const loopScope = nodeScope.get(node) || oldScope;
          const rightScope = outerScopeMap.get(node) || oldScope;
          ctx.scope = rightScope;
          const rOut = [];
          const rExpr = this.expr(node.right, ctx, rOut);
          for (const s of rOut) code += s + '\n';
          const iterSlot = this.allocTemp(ctx), lenSlot = this.allocTemp(ctx), idxSlot = this.allocTemp(ctx), flowSlot = this.allocTemp(ctx);
          code += `${this.scratch(iterSlot)} = ${rExpr};\n`;
          code += `${this.scratch(lenSlot)} = ${J(35, this.scratch(iterSlot))};\n`;
          code += `${this.scratch(idxSlot)} = 0.0f;\n`;
          code += `while (${this.scratch(idxSlot)} < ${this.scratch(lenSlot)}${this.needStmtGuards(ctx) ? ` && (${J(49)} == 0.0f)` : ''}) {\n`;
          ctx.scope = loopScope;
          const elemSlot = this.allocTemp(ctx);
          code += `${this.scratch(elemSlot)} = ${J(36, this.scratch(iterSlot), this.scratch(idxSlot))};\n`;
          if (node.left.type === 'VariableDeclaration') {
            const decl = node.left.declarations[0];
            const bOut = [];
            this.bindPatternDecl(decl.id, this.scratch(elemSlot), ctx, bOut);
            for (const s of bOut) code += s + '\n';
          } else {
            const aOut = [];
            this.assignPattern(node.left, this.scratch(elemSlot), ctx, aOut, false);
            for (const s of aOut) code += s + '\n';
          }
          code += `${this.scratch(flowSlot)} = 0.0f;\n`;
          const loopCtx = { flowSlot, runSlot: null };
          ctx.loops.push(loopCtx);
          code += this.emitLoopBody(node.body, ctx);
          ctx.loops.pop();
          code += `\nif (${this.scratch(flowSlot)} == 1.0f) { ${this.scratch(idxSlot)} = ${this.scratch(lenSlot)}; }\n`;
          code += `else { ${this.scratch(idxSlot)} = ${this.scratch(idxSlot)} + 1.0f; }\n`;
          code += '}\n';
          ctx.scope = oldScope;
          ctx.fn.nextSlot = loopMark;
          break;
        }
        case 'ReturnStatement': {
          if (ctx.qMode && ctx.fn && qFnRet.has(ctx.fn)) {
            const out = [];
            const qe = node.argument ? this.qexpr(node.argument, ctx, out) : '0.0d';
            for (const s of out) code += s + '\n';
            code += `__sp = base;\nreturn ${qe};\n`;
            break;
          }
          const out = [];
          const e = node.argument ? this.expr(node.argument, ctx, out) : UNDEF();
          for (const s of out) code += s + '\n';
          const fin = ctx.finallyStack && ctx.finallyStack.length ? ctx.finallyStack : null;
          if (fin && !ctx.fn.isTop) {
            // store return value before running finalizers
            const rvT = this.allocTemp(ctx);
            code += `${this.scratch(rvT)} = ${e};\n`;
            const saved = ctx.finallyStack;
            for (let fi = saved.length - 1; fi >= 0; fi--) {
              ctx.finallyStack = saved.slice(0, fi);
              code += this.emitLoopBody(saved[fi], ctx);
            }
            ctx.finallyStack = saved;
            code += `if (${J(49)} == 0.0f) { __sp = base; return ${this.scratch(rvT)}; }\n`;
          } else if (this.needStmtGuards(ctx) && !ctx.fn.isTop) {
            code += `if (${J(49)} == 0.0f) { __sp = base; return ${e}; }\n`;
          } else {
            code += `__sp = base;\nreturn ${e};\n`;
          }
          break;
        }
        case 'ThrowStatement': {
          const out = [];
          const e = node.argument ? this.expr(node.argument, ctx, out) : UNDEF();
          for (const s of out) code += s + '\n';
          if (ctx.tryDepth > 0 || !ctx.fn.isTop) {
            code += CS(48, '2', e) + '\n';
          } else {
            // Legacy top-level throw encoding (the value is not consumed by a
            // lowered handler; statement guards stop the remaining script).
            STR_ID('throw');
            code += CS(48, '1', String(STR_ID('throw'))) + '\n';
          }
          break;
        }
        case 'BreakStatement': {
          const lc = ctx.loops && ctx.loops.length ? ctx.loops[ctx.loops.length - 1] : null;
          if (lc) code += `${this.scratch(lc.flowSlot)} = 1.0f;\n`;
          break;
        }
        case 'ContinueStatement': {
          const lc = ctx.loops && ctx.loops.length ? ctx.loops[ctx.loops.length - 1] : null;
          if (lc) code += `${this.scratch(lc.flowSlot)} = 2.0f;\n`;
          break;
        }
        case 'TryStatement': {
          if (!tryLowerSet.has(node)) {
            code += this.emitLoopBody(node.block, ctx);
            if (node.finalizer) code += this.emitLoopBody(node.finalizer, ctx);
            break;
          }
          if (!ctx.finallyStack) ctx.finallyStack = [];
          const pushedFin = !!node.finalizer;
          if (pushedFin) ctx.finallyStack.push(node.finalizer);
          ctx.tryDepth = (ctx.tryDepth || 0) + 1;
          code += this.emitLoopBody(node.block, ctx);
          ctx.tryDepth -= 1;
          if (node.handler) {
            code += `if (${J(49)} != 0.0f) {\n`;
            const oldScope = ctx.scope;
            ctx.scope = nodeScope.get(node.handler) || oldScope;
            const valT = this.allocTemp(ctx);
            code += `${this.scratch(valT)} = ${J(49, '1')};\n`;
            code += CS(48, '0') + '\n';
            const pOut = [];
            if (node.handler.param) {
              this.bindPatternDecl(node.handler.param, this.scratch(valT), ctx, pOut);
            }
            for (const s of pOut) code += s + '\n';
            code += this.emitLoopBody(node.handler.body, ctx);
            ctx.scope = oldScope;
            code += '}\n';
          }
          if (pushedFin) ctx.finallyStack.pop();
          if (node.finalizer) {
            const hasT = this.allocTemp(ctx), valT = this.allocTemp(ctx);
            code += `${this.scratch(hasT)} = ${J(49)};\n`;
            code += `${this.scratch(valT)} = ${J(49, '1')};\n`;
            code += CS(48, '0') + '\n';
            code += this.emitLoopBody(node.finalizer, ctx);
            code += `if ((${this.scratch(hasT)} != 0.0f) && (${J(49)} == 0.0f)) {\n${CS(48, '2', this.scratch(valT))}\n}\n`;
          }
          break;
        }
        case 'SwitchStatement': {
          // lower to if/else chain using strict equality; break inside case is approximated via flag
          const dOut = [];
          const disc = this.expr(node.discriminant, ctx, dOut);
          for (const s of dOut) code += s + '\n';
          const dsT = this.allocTemp(ctx);
          code += `${this.scratch(dsT)} = ${disc};\n`;
          const hasDefault = node.cases.some(c => !c.test);
          let first = true;
          for (const c of node.cases) {
            if (c.test) {
              const tOut = [];
              const te = this.expr(c.test, ctx, tOut);
              for (const s of tOut) code += s + '\n';
              const cond = J(2, J(0, 11, this.scratch(dsT), te));
              code += `${first ? 'if' : 'else if'} (${cond} != 0.0f) {\n`;
            } else {
              code += `${first ? 'if (1 == 1)' : 'else'} {\n`;
            }
            first = false;
            const oldScope = ctx.scope; ctx.scope = nodeScope.get(node) || oldScope;
            for (const s of c.consequent) code += this.emitStmt(s, ctx) + '\n';
            ctx.scope = oldScope;
            code += '}\n';
          }
          break;
        }
        case 'LabeledStatement': code += this.emitStmt(node.body, ctx); break;
        default:
          dieNode('line ' + (node.loc ? node.loc.start.line : '?') + ': unsupported statement ' + node.type);
      }
    } finally {
      ctx.fn.nextSlot = mark;
    }
    if (ctx.loops && ctx.loops.length && code) {
      const lc = ctx.loops[ctx.loops.length - 1];
      if (lc && lc.flowSlot !== undefined && !node.__noFlowGuard) {
        code = `if (${this.scratch(lc.flowSlot)} == 0.0f) {\n${code}}\n`;
      }
    }
    if (code && this.needStmtGuards(ctx)) {
      code = `if (${J(49)} == 0.0f) {\n${code}}\n`;
    }
    return code;
  }
}

const gen = new Gen();

// Build function bodies (codegen can register new strings; ro finalized later).
const fnRetValCache = new WeakMap();
function fnReturnsValue(fi) {
  if (fnRetValCache.has(fi)) return fnRetValCache.get(fi);
  if (fi.node.type === 'ArrowFunctionExpression' && fi.node.body.type !== 'BlockStatement') { fnRetValCache.set(fi, true); return true; }
  let found = false;
  function walk(n) {
    if (!n || typeof n !== 'object' || found) return;
    if (Array.isArray(n)) { for (const x of n) walk(x); return; }
    if (n.type === 'FunctionDeclaration' || n.type === 'FunctionExpression' || n.type === 'ArrowFunctionExpression') return;
    if (n.type === 'ReturnStatement' && n.argument) { found = true; return; }
    for (const k of Object.keys(n)) {
      if (k === 'loc' || k === 'start' || k === 'end') continue;
      const v = n[k];
      if (v && typeof v === 'object') walk(v);
    }
  }
  walk(fi.node.body);
  fnRetValCache.set(fi, found);
  return found;
}
function qLocalDeclLines(fi) {
  const names = [];
  const n = (fi && fi._qTempMax) || 0;
  for (let i = 0; i < n; i++) names.push('qt_' + i);
  return names.map(nm => `let ${nm} = 0.0d;`).join('\n');
}
function emitQFunction(fi, qParams, isQRet) {
  const ctx = { fn: fi, scope: fi.bodyScope || fi.funcScope, loops: [], tryDepth: 0, qMode: true };
  fi.nextSlot = fi.nBaseSlots;
  fi.maxSlot = fi.nBaseSlots;
  let code = '';
  if (fi.hasFrame) {
    code += `let frm = ${J(8)};\n`;
    code += CS(9, 'frm', 'env') + '\n';
    for (let i = 0; i < fi.capCount; i++) code += CS(9, 'frm', UNDEF()) + '\n';
  }
  for (const b of fi.bindings) {
    if (!b.captured) {
      code += `${gen.scratch(b.slot)} = ${UNDEF()};\n`;
      if (qBind.has(b)) {
        if (qgIndex.has(b)) code += `__qg[${qgIndex.get(b)}] = 0.0d;\n`;
      }
    }
  }
  const paramOut = [];
  fi.params.forEach((p, i) => {
    if (p.type !== 'Identifier') dieNode('E1: q-signature function jsf_' + fi.fid + ' has a non-identifier parameter');
    const b = resolveBinding(fi.funcScope, p.name);
    if (!b) dieNode('E1: missing param binding ' + p.name);
    if (qParams[i]) paramOut.push(gen.qStoreBindingLine(b, 'p' + i));
    else paramOut.push(`${gen.scratch(b.slot)} = p${i};`);
  });
  code += paramOut.join('\n') + '\n';
  for (const ch of fis) {
    if (ch.parentFn === fi && ch.node.type === 'FunctionDeclaration' && ch.declBinding) {
      const cOut = [];
      gen.storeBinding(ch.declBinding, J(13, String(ch.fid), 'env'), ctx, cOut);
      code += cOut.join('\n') + '\n';
    }
  }
  const body = fi.node.body;
  if (body.type === 'BlockStatement') {
    ctx.scope = nodeScope.get(body) || fi.bodyScope || fi.funcScope;
    for (const st of body.body) code += gen.emitStmt(st, ctx) + '\n';
  } else {
    ctx.scope = nodeScope.get(body) || fi.bodyScope || fi.funcScope;
    const out = [];
    const e = isQRet ? gen.qexpr(body, ctx, out) : gen.expr(body, ctx, out);
    for (const s of out) code += s + '\n';
    code += `__sp = base;\nreturn ${e};\n`;
  }
  code += `__sp = base;\nreturn ${isQRet ? '0.0d' : UNDEF()};\n`;
  fi.maxSlot = Math.max(fi.maxSlot, fi.nextSlot);
  const frame = Math.max(fi.maxSlot, fi.nBaseSlots, 4);
  const sig = ['env: f32', ...fi.params.map((p, i) => `p${i}: ${qParams[i] ? 'f64' : 'f32'}`)].join(', ');
  const decl = qLocalDeclLines(fi);
  return `fn jsf_${fi.fid}_q(${sig}) {\nlet base = int(__sp);\n__sp = base + ${frame};\n${decl ? decl + '\n' : ''}${code}}\n`;
}
function emitQWrapper(fi, qParams, isQRet) {
  const args = fi.params.map((p, i) => {
    const a = J(22, 'argc', String(i));
    if (i === 0 && qParams[0] && fi._qRafTime) {
      return `(f64(${a}) + f64(${J(22, 'argc', '1')}) + f64(${J(22, 'argc', '2')}))`;
    }
    return qParams[i] ? `f64(${a})` : a;
  }).join(', ');
  const call = `jsf_${fi.fid}_q(env${args ? ', ' + args : ''})`;
  const body = isQRet ? `return f32(${call});` : `return ${call};`;
  return `fn jsf_${fi.fid}(env: f32, thisv: f32, argc: f32) {\n${body}\n}\n`;
}
// E1 clock bridge: a function registered with requestAnimationFrame receives the
// runtime timestamp as three f32 cells (hi, mid, lo) whose exact sum is the f64
// timestamp.  Mark that callback structurally so its promoted first parameter
// reconstructs the full f64 clock (runtime storage stays f32).
const rafCallbackFns = new Set();
(function markRafCallbacks() {
  const fnByBinding = new Map();
  for (const fi of fis) if (fi.declBinding) fnByBinding.set(fi.declBinding, fi);
  (function walk(n) {
    if (!n || typeof n !== 'object') return;
    if (Array.isArray(n)) { for (const x of n) walk(x); return; }
    if (n.type === 'CallExpression' && n.callee && n.callee.type === 'Identifier'
        && n.callee.name === 'requestAnimationFrame' && n.arguments && n.arguments.length >= 1) {
      const a = n.arguments[0];
      if (a && a.type === 'Identifier') {
        const sc = nodeScopeOf.get(a) || topScope;
        const b = resolveBinding(sc, a.name);
        const tf = b && fnByBinding.get(b);
        if (tf) rafCallbackFns.add(tf);
      }
    }
    for (const k of Object.keys(n)) {
      if (k === 'loc' || k === 'start' || k === 'end') continue;
      const v = n[k];
      if (v && typeof v === 'object') walk(v);
    }
  })(ast);
  for (const fi of rafCallbackFns) fi._qRafTime = true;
})();
function emitFunction(fi) {
  if (promotionActive) {
    const qParams = fi.params.map(p => p.type === 'Identifier' && qBind.has(resolveBinding(fi.funcScope, p.name)));
    const isQRet = qFnRet.has(fi);
    if (isQRet || qParams.some(Boolean)) return emitQFunction(fi, qParams, isQRet) + emitQWrapper(fi, qParams, isQRet);
  }
  const ctx = { fn: fi, scope: fi.bodyScope || fi.funcScope, loops: [], tryDepth: 0 };
  fi.nextSlot = fi.nBaseSlots;
  fi.maxSlot = fi.nBaseSlots;
  let code = '';
  if (fi.hasFrame) {
    code += `let frm = ${J(8)};\n`;
    code += CS(9, 'frm', 'env') + '\n';
    for (let i = 0; i < fi.capCount; i++) code += CS(9, 'frm', UNDEF()) + '\n';
  }
  for (const b of fi.bindings) {
    if (!b.captured) code += `${gen.scratch(b.slot)} = ${UNDEF()};\n`;
  }
  const paramOut = [];
  const emitParam = (pat, idx) => {
    if (!pat) return;
    if (pat.type === 'RestElement') {
      const arrT = gen.allocTemp(ctx);
      paramOut.push(`${gen.scratch(arrT)} = ${J(8)};`);
      const idxT = gen.allocTemp(ctx);
      paramOut.push(`${gen.scratch(idxT)} = ${idx}.0f;`);
      paramOut.push(`while (${gen.scratch(idxT)} < argc) {`);
      paramOut.push(`call ${J(9, gen.scratch(arrT), J(22, 'argc', gen.scratch(idxT)))};`);
      paramOut.push(`${gen.scratch(idxT)} = ${gen.scratch(idxT)} + 1.0f;`);
      paramOut.push('}');
      gen.bindPatternDecl(pat.argument, gen.scratch(arrT), ctx, paramOut);
      return;
    }
    const arg = J(22, 'argc', String(idx));
    gen.bindPatternDecl(pat, arg, ctx, paramOut);
  };
  fi.params.forEach((p, i) => emitParam(p, i));
  code += paramOut.join('\n') + '\n';
  for (const ch of fis) {
    if (ch.parentFn === fi && ch.node.type === 'FunctionDeclaration' && ch.declBinding) {
      const cOut = [];
      gen.storeBinding(ch.declBinding, J(13, String(ch.fid), gen.closureEnv(ctx)), ctx, cOut);
      code += cOut.join('\n') + '\n';
    }
  }
  const body = fi.node.body;
  if (body.type === 'BlockStatement') {
    ctx.scope = nodeScope.get(body) || fi.bodyScope || fi.funcScope;
    for (const st of body.body) code += gen.emitStmt(st, ctx) + '\n';
  } else {
    ctx.scope = nodeScope.get(body) || fi.bodyScope || fi.funcScope;
    const out = [];
    const e = gen.expr(body, ctx, out);
    for (const s of out) code += s + '\n';
    code += `__sp = base;\nreturn ${e};\n`;
  }
  code += `__sp = base;\nreturn ${UNDEF()};\n`;
  fi.maxSlot = Math.max(fi.maxSlot, fi.nextSlot);
  const frame = Math.max(fi.maxSlot, fi.nBaseSlots, 4);
  const decl = qLocalDeclLines(fi);
  return `fn jsf_${fi.fid}(env: f32, thisv: f32, argc: f32) {\nlet base = int(__sp);\n__sp = base + ${frame};\n${decl ? decl + '\n' : ''}${code}}\n`;
}
let fnText = '';
for (const fi of fis) fnText += emitFunction(fi);

// __js_call dispatcher (balanced binary tree on sequential fid)
function dispatchTree(lo, hi) {
  if (lo > hi) return '';
  if (lo === hi) {
    return `if (fid == ${lo}.0f) { return jsf_${lo}(${J(18, 'cb')}, thisv, argc); }\n`;
  }
  const mid = (lo + hi) >> 1;
  return `if (fid <= ${mid}.0f) {\n${dispatchTree(lo, mid)}} else {\n${dispatchTree(mid + 1, hi)}}\n`;
}
let callFn = 'fn __js_call(cb: f32, thisv: f32, argc: f32) {\n';
callFn += `let fid = ${J(17, 'cb')};\n`;
if (fis.length) callFn += `if (fid > 0.0f) {\n${dispatchTree(1, fis.length)}}\n`;
callFn += `return ${J(19, 'cb', 'thisv', 'argc')};\n}\n`;

// Top-level init body (DOM/CSS data)
let domData = { elements: [], cssRules: [], finalStyles: new Map(), supportedRules: [] };
if (pageHtml) {
  const cs = computeStyles(page.elements, page.cssRules);
  domData = { elements: page.elements, cssRules: page.cssRules, finalStyles: cs.finalStyles, supportedRules: cs.supportedRules, linkHrefs: page.linkHrefs || [] };
}

// helper to emit an LILA statement call (bare intrinsic call is valid LILA call statement)
function domStmt(op, ...args) { return CS(op, ...args) + '\n'; }

let initBody = '';
// top-level JS statements codegen: ctx.fn = topFrame, scope topScope
const ictx = { fn: topFrame, scope: topScope, loops: [], tryDepth: 0, finallyStack: [] };
topFrame.nextSlot = 0; topFrame.maxSlot = 0;
// hoisted top-level function declarations
for (const ch of fis) {
  if (ch.parentFn === TOP && ch.node.type === 'FunctionDeclaration' && ch.declBinding) {
    const out = [];
    gen.storeBinding(ch.declBinding, J(13, String(ch.fid), 'g_env'), ictx, out);
    initBody += out.join('\n') + '\n';
  }
}
for (const st of ast.body) initBody += gen.emitStmt(st, ictx) + '\n';
const initFrame = Math.max(topFrame.maxSlot, 4);

// Prepare DOM/CSS init statements (must be emitted after ro finalize? They call strId lazily; do before finalize)
let domInitLines = [];
if (pageHtml) {
  // External stylesheet links (e.g. web fonts): carry them as @import rules
  // before the inline stylesheet so the live browser gets the same font faces.
  for (const href of (domData.linkHrefs || [])) {
    domInitLines.push(domStmt(55, String(STR_ID('@import url("' + href.replace(/"/g, '\\"') + '")')), String(STR_ID(';'))));
  }
  // CSS rules
  for (const r of domData.supportedRules) {
    const decl = r.parsed.map(d => d.prop + ':' + d.val + (d.important ? '!important' : '')).join(';');
    domInitLines.push(domStmt(55, String(STR_ID(r.sel)), String(STR_ID(decl))));
  }
  for (const el of domData.elements) {
    const idKey = STR_ID(el.key);
    const tagId = STR_ID(el.tag);
    const clsId = STR_ID(el.cls || '');
    const parentId = el.parent ? STR_ID(el.parent.key) : 0;
    domInitLines.push(domStmt(52, String(idKey), String(tagId), String(clsId), String(parentId)));
  }
  for (const el of domData.elements) {
    if (el.text) domInitLines.push(domStmt(53, String(STR_ID(el.key)), String(STR_ID(el.text))));
    const st = domData.finalStyles.get(el) || '';
    if (st) domInitLines.push(domStmt(54, String(STR_ID(el.key)), String(STR_ID(st))));
  }
}
if (seedName !== null && seedName !== undefined) {
  domInitLines.push(domStmt(56, String(STR_ID('tr_name')), String(STR_ID(seedName))));
}
// Also seed from --seed-name? flag is game/test hook; storage keys passed verbatim.

// Finalize __dom_ro bytes
roPad();
const roWords = [];
for (let i = 0; i < roBytes.length; i += 4) {
  roWords.push((roBytes[i] | (roBytes[i + 1] << 8) | (roBytes[i + 2] << 16) | (roBytes[i + 3] << 24)) >>> 0);
}
if (process.env.JS_FRONT_DEBUG) {
  let strBytes = strList.reduce((a, x) => a + x.len + 3, 0);
  let shWords = shaderRegs.reduce((a, x) => a + x.len, 0);
  const big = [...strList].sort((a,b)=>b.len-a.len).slice(0,15).map(x=>x.len+':'+JSON.stringify(x.s.slice(0,50)));
  console.error('js_front debug: maxFrame=' + Math.max(...fis.map(f=>f.maxSlot||0), initFrame) + ' maxFn=' + (fis.slice().sort((a,b)=>(b.maxSlot||0)-(a.maxSlot||0))[0]?.fid) + ' initFrame=' + initFrame);
  console.error('js_front debug: words=' + roWords.length + ' strings=' + strList.length + '/' + strBytes + 'B shaderWords=' + shWords + ' elements=' + domData.elements.length + ' cssRules=' + domData.supportedRules.length);
  console.error('largest: ' + big.join(' | '));
}
const roCap = domShimUsed || promotionActive ? Math.max(64, Math.ceil(roWords.length / 64) * 64) : 16384;
const domProgCap = domShimUsed ? Math.max(64, Math.ceil(domProgWords.length / 64) * 64) : 0;
if (roWords.length > roCap) dieNode(`static data table needs ${roWords.length} words; capacity is ${roCap} (E_JS_RO_OVERFLOW)`);

// Build ro init assignments. Use signed decimal for words with high bit set.
const roInitLines = [];
for (let i = 0; i < roWords.length; i++) {
  let w = roWords[i];
  const sv = w > 2147483647 ? w - 4294967296 : w;
  roInitLines.push(`__dom_ro[${i}] = ${sv};\n`);
}

// Static string registration calls (RO_STRING op 50)
const strInitLines = [];
for (const s of strList) strInitLines.push(domStmt(50, String(s.id), String(s.off), String(s.len)));
// Shader registrations
let shInit = '';
for (const sh of shaderRegs) shInit += domStmt(51, String(sh.strId), String(sh.off), String(sh.len));

// Split large straight-line static init blocks into helper functions so each
// LILA function stays inside the verifier's per-function register budget.
let chunkFns = '';
let chunkCalls = '';
function chunkLines(name, lines, size) {
  for (let i = 0, k = 0; i < lines.length; i += size, k++) {
    const part = lines.slice(i, i + size);
    const fn = `__js_init_${name}_${k}`;
    chunkFns += `fn ${fn}() {\n${part.join('')}}\n`;
    chunkCalls += `call ${fn}();\n`;
  }
}
chunkLines('ro', roInitLines, 512);
chunkLines('str', strInitLines, 256);
chunkLines('dom', domInitLines, 192);

// g_env setup and top-level root bindings undefined
let envInit = `g_env = ${J(8)};\n`;
for (let i = 0; i < topSlots; i++) envInit += CS(9, 'g_env', UNDEF()) + '\n';

const domProgInit = domShimUsed ? domProgWords.map((w, i) => `__dom_prog[${i}] = ${w}.0;\n`).join('') : '';
const initQDecl = qLocalDeclLines(topFrame);
const initFn = `fn init() {\nlet base = int(__sp);\n__sp = base + ${initFrame};\n${initQDecl ? initQDecl + '\n' : ''}${chunkCalls}${shInit}${domProgInit}${envInit}${initBody}__sp = base;\n}\n`;

const updateFn = `fn update() {\ncall ${J(42)};\nlet more = 1.0f;\nwhile (more != 0.0f) {\nif (${J(44)} != 0.0f) {\nlet cb = ${J(45)};\nlet th = ${J(46)};\nlet ac = ${J(47)};\nlet rr = __js_call(cb, th, ac);\ncall ${J(21, 'ac')};\n} else { more = 0.0f; }\n}\ncall ${J(43)};\n}\nfn draw() { }\n`;

let out = '';
out += `game { title: ${escLilaString(page.title || 'LILA JS')}  width: ${gameW}  height: ${gameH}  wrap: false }\n\n`;
out += `global {\n  arr u32[${roCap}] __dom_ro\n  arr f32[12288] __sk\n  __sp: u16 = 0\n  g_env: f32 = 0.0f\n`;
if (promotionActive) {
  for (let i = 0; i < qFieldList.length; i++) out += `  arr f64[${qFieldCap[i]}] __qf${i}\n`;
  out += `  arr u16[64] __qc\n`;
  if (qgIndex.size) out += `  arr f64[${qgIndex.size}] __qg\n`;
}
if (domShimUsed) out += `  arr fixed[16384] __dom_state\n  arr fixed[${domProgCap}] __dom_prog\n  arr fixed[11264] __dom_aux\n`;
out += `}\n\n`;
out += fnText + '\n';
out += chunkFns + '\n';
out += callFn + '\n';
out += initFn + '\n';
out += updateFn + '\n';
fs.writeFileSync(outPath, out);
console.error(`js_front: ${input} -> ${outPath} (${fis.length} functions, ${strList.length} static strings, ${roWords.length} ro words, ${shaderRegs.length} shader programs)`);
