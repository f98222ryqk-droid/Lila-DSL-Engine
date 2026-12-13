// AUTO-GENERATED BUNDLE — do not edit. Source: scripts/build_bundle.mjs
// Lila TS/C# -> .lila transpiler, bundled as a single IIFE for <script> tag use.
// Public API on window.LilaTranspiler: { transpile, transpileSurvey,
//   summarizeViolations, renderDiag, detectLang }
(function (global) {
"use strict";
var __lila = {};

// === scripts/front/lexer.mjs ===
// front/lexer.mjs — the shared C-family lexer for the Lila host frontends.
//
// v2: a PERMISSIVE superset of the Rust host_lex.rs reference. Where the
// reference panics on the first unknown character, this lexer accepts the
// full TS + C# lexical surface that a real game uses and lets the PARSER
// decide what lowers and what needs guidance:
//   * single-quoted strings  'x'    -> Str (accepted, no violation)
//   * template literals      `x`   -> Str when interpolation-free;
//                              a `report` callback fires for ${...}
//   * C# interpolated        $"x"   -> Str when interpolation-free
//   * C# verbatim            @"x"   -> Str
//   * numeric separators     1_000 -> 1000
//   * `**` power, `?.`, `??`        -> single tokens (parser lowers/rejects)
// All spans (line, col) are kept so diagnostics point at real code.
__lila.PUNCTS = [
  // v66.1: ">>>" / ">>>=" BEFORE ">>=" — the list is longest-first matched.
  ">>>=", ">>>", "**=", "<<=", ">>=", "===", "!==", "**", "==", "!=", "<=", ">=", "&&", "||", "+=", "-=",
  "*=", "/=", "%=", "&=", "|=", "^=", "?.", "??", "<<", ">>", "=>", "->", "++", "--",
  "(", ")", "{", "}", "[", "]", ";", ",", ":", ".", "?", "!", "~", "+", "-",
  "*", "/", "%", "<", ">", "=", "&", "|", "^",
];

/** @typedef {"Ident"|"Str"|"Int"|"Float"|"Punct"|"Eof"} TokKind */

function isIdentStart(c) { return /[A-Za-z_$]/.test(c); }
function isIdentCont(c)  { return /[A-Za-z0-9_$]/.test(c); }
function isDigit(c)      { return /[0-9]/.test(c); }
function isHexDigit(c)   { return /[0-9a-fA-F]/.test(c); }

/**
 * Tokenize TS or C# source.
 * @param {string} text
 * @param {object} [opts]
 * @param {(msg: string, line: number, col: number) => void} [opts.report]
 *   called for lexical constructs that carry semantic weight the parser
 *   cannot see (template-literal interpolation). Does NOT fail the lex.
 * @param {boolean} [opts.tolerant] skip truly alien characters with a
 *   report instead of throwing (survey mode).
 * @returns {{toks: LexTok[], notes: string[]}}
 */
__lila.tokenize = function tokenize(text, opts = {}) {
  const report = opts.report || (() => {});
  const tolerant = !!opts.tolerant;
  const notes = [];
  const src = text;
  let pos = 0, line = 1, col = 1;
  /** @type {LexTok[]} */
  const out = [];
  const peek = (n = 0) => src.charCodeAt(pos + n) || 0;
  const bump = () => {
    const c = peek();
    pos += 1;
    if (c === 0x0A) { line += 1; col = 1; }
    else if (c !== 0) { col += 1; }
    return c;
  };
  const push = (tok) => { tok.line = line; tok.col = col; out.push(tok); };
  /** the last significant token pushed (for regex detection) */
  const prev = () => out.length ? out[out.length - 1] : null;
  /** `true` when a `/` here must be DIVISION (vs a regex literal start) */
  const regexCanFollow = () => {
    const p = prev();
    if (!p) return true; // start of file: a regex can open
    if (p.k === "Int" || p.k === "Float") return false;
    if (p.k === "Ident") {
      // keywords that expect an operand => regex; a value => division
      return ["return", "typeof", "case", "in", "of", "new", "delete", "void", "do", "else", "await"].includes(p.s);
    }
    if (p.k === "Punct") return [")", "]", "}", "++", "--"].includes(p.p) === false;
    return true;
  };

  const readStringBody = (quote, allowNewline) => {
    let s = "";
    while (pos < src.length) {
      const e = peek();
      if (e === quote) { bump(); return { s, closed: true }; }
      if (e === 0x0A && !allowNewline) return { s, closed: false };
      if (e === 0x24 && quote === 0x60 && peek(1) === 0x7B) {
        // ${ inside a template literal — interpolation
        return { s, closed: false, interp: true };
      }
      if (e === 0x5C) {
        bump();
        const esc = peek();
        bump();
        s += ({ 0x6E: "\n", 0x74: "\t", 0x72: "\r", 0x22: '"', 0x27: "'", 0x60: "`", 0x30: "\0", 0x5C: "\\" })[esc] || String.fromCharCode(esc);
      } else {
        const start = pos;
        bump();
        while (pos < src.length && (peek() & 0xC0) === 0x80) bump();
        s += src.slice(start, pos);
      }
    }
    return { s, closed: false };
  };

  while (true) {
    // ---- trivia ----
    while (pos < src.length) {
      const c = peek();
      if (c === 0x20 || c === 0x09 || c === 0x0D || c === 0x0A) { bump(); }
      else if (c === 0x2F && peek(1) === 0x2F) { while (pos < src.length && peek() !== 0x0A) bump(); }
      else if (c === 0x2F && peek(1) === 0x2A) {
        bump(); bump();
        while (pos < src.length && !(peek() === 0x2A && peek(1) === 0x2F)) bump();
        if (pos < src.length) { bump(); bump(); }
      } else break;
    }
    if (pos >= src.length) { out.push({ k: "Eof", line, col }); return { toks: out, notes }; }

    const c = peek();
    const c0 = String.fromCharCode(c);

    // ---- identifiers ----
    if (isIdentStart(c0)) {
      const start = pos;
      while (pos < src.length && isIdentCont(String.fromCharCode(peek()))) bump();
      push({ k: "Ident", s: src.slice(start, pos) });
      continue;
    }

    // ---- strings: "..." '...' @"..." $"..." `...` ----
    // (regex literals are lexed BEFORE this — see above)
    if (c === 0x22 || c === 0x27 || c === 0x60) {
      const quote = c;
      // C# prefixes on double-quoted strings: @ / $ punct immediately before
      if (c === 0x22 && out.length > 0) {
        const prev = out[out.length - 1];
        if (prev.k === "Punct" && (prev.p === "@" || prev.p === "$")) {
          out.pop();
          const startLine = prev.line, startCol = prev.col;
          bump();
          const r = readStringBody(0x22, true);
          if (!r.closed) {
            if (r.interp) report(`interpolated string ($"...") — runtime string interpolation has no deterministic lowering`, startLine, startCol);
            else throw new Error(`lex error at line ${startLine}:${startCol}: unterminated string`);
            while (pos < src.length && peek() !== 0x22) bump();
            if (pos < src.length) bump();
          }
          push({ k: "Str", s: r.s, line: startLine, col: startCol });
          continue;
        }
      }
      if (c === 0x27) {
        bump();
        const r = readStringBody(0x27, false);
        if (!r.closed) throw new Error(`lex error at line ${line}:${col}: unterminated string`);
        push({ k: "Str", s: r.s });
        continue;
      }
      if (c === 0x60) {
        const startLine = line, startCol = col;
        bump();
        const r = readStringBody(0x60, true);
        if (r.interp) {
          report(`template literal with \`\${...}\` interpolation — runtime strings do not exist in LILA`, startLine, startCol);
          while (pos < src.length && peek() !== 0x60) bump();
          if (pos < src.length) bump();
          push({ k: "Str", s: r.s });
          continue;
        }
        if (!r.closed) throw new Error(`lex error at line ${startLine}:${startCol}: unterminated template literal`);
        push({ k: "Str", s: r.s });
        continue;
      }
      bump();
      const r = readStringBody(0x22, false);
      if (!r.closed) throw new Error(`lex error at line ${line}:${col}: unterminated string`);
      push({ k: "Str", s: r.s });
      continue;
    }

    // ---- numbers ----
    // Leading-dot floats: .5, .25, .0 (common in JS/TS game code)
    if (c === 0x2E && isDigit(String.fromCharCode(peek(1)))) {
      const start = pos;
      bump(); // consume .
      while (pos < src.length && isDigit(String.fromCharCode(peek()))) bump();
      const text = "0" + src.slice(start, pos);
      push({ k: "Float", s: text });
      continue;
    }
    if (isDigit(c0)) {
      const start = pos;
      let isFloat = false, isHex = false;
      if (peek() === 0x30 && (peek(1) === 0x78 || peek(1) === 0x58)) {
        isHex = true; bump(); bump();
        while (pos < src.length && isHexDigit(String.fromCharCode(peek()))) bump();
      } else {
        while (pos < src.length && isDigit(String.fromCharCode(peek()))) bump();
        if (peek() === 0x2E && isDigit(String.fromCharCode(peek(1)))) {
          isFloat = true; bump();
          while (pos < src.length && isDigit(String.fromCharCode(peek()))) bump();
        } else if (peek() === 0x2E && !isIdentStart(String.fromCharCode(peek(1))) && peek(1) !== 0x2E) {
          isFloat = true; bump();
        }
        if (peek() === 0x65 || peek() === 0x45) {
          const save = pos; bump();
          if (peek() === 0x2B || peek() === 0x2D) bump();
          if (isDigit(String.fromCharCode(peek()))) {
            isFloat = true;
            while (pos < src.length && isDigit(String.fromCharCode(peek()))) bump();
          } else { pos = save; }
        }
      }
      const numEnd = pos;
      let text = src.slice(start, numEnd).replace(/_/g, "");
      if (!isHex) text = text.replace(/[uUlLfFdDmM]+$/, "");
      push(isFloat ? { k: "Float", s: text } : { k: "Int", s: text });
      continue;
    }

    // ---- regex literals (TS: /ab+c/g in operator position) ----
    if (c === 0x2F && regexCanFollow()) {
      // scan a regex literal: skip to the closing unescaped '/', then flags
      let j = pos + 1, inClass = false, closed = false;
      while (j < src.length) {
        const ch = src.charCodeAt(j);
        if (ch === 0x5C) { j += 2; continue; } // \x
        if (ch === 0x0A) break;                 // unterminated: line ends
        if (ch === 0x5B) inClass = true;        // [
        else if (ch === 0x5D) inClass = false;  // ]
        else if (ch === 0x2F && !inClass) { closed = true; break; } // /
        j += 1;
      }
      if (closed) {
        const startLine = line, startCol = col;
        while (j + 1 < src.length && /[a-z]/.test(src[j + 1])) j += 1; // flags
        while (pos <= j) bump();
        report(`regex literal (host pattern matching) — dropped from the lowering`, startLine, startCol);
        notes.push(`regex at ${startLine}:${startCol} dropped`);
        continue;
      }
    }

    // ---- punctuation ----
    let matched = null;
    for (const p of __lila.PUNCTS) {
      if (src.startsWith(p, pos)) { matched = p; break; }
    }
    if (matched === null) {
      if (tolerant) {
        report(`character \`${c0}\` is not lexable in the TS/C# surface (dropped in survey mode)`, line, col);
        bump();
        continue;
      }
      throw new Error(`lex error at line ${line}:${col}: unexpected character '${c0}'`);
    }
    for (let i = 0; i < matched.length; i++) bump();
    push({ k: "Punct", p: matched });
  }
}


// === scripts/front/mathmap.mjs ===
// front/mathmap.mjs — the Math.* / host-API -> Lila intrinsic mapping.
//
// THE ANG CONTRACT (verified against runtime/src/core.zig): the engine's
// angle unit is 4096 ang = 360° = 2π rad (the 4096-entry Q15 sine LUT).
// TS/C# code speaks radians; the transpiler converts at the boundary:
//   Math.sin(rad)  ->  sin(ang(rad * 651.89844))    [4096 / (2*pi) = 651.8986]
//   Math.cos(rad)  ->  cos(ang(rad * 651.89844))
// If the argument is ALREADY an ang(...) call the author took control and
// the conversion is skipped (the demo/front/game.ts convention).
//
// OTHER MAPPINGS (all verified against compiler/src/checker/expr.rs):
//   Math.abs/floor/ceil/round/min/max/sign  -> same-name intrinsics
//   Math.random()                          -> rand(256) / 256.0   (deterministic PRNG)
//   Math.sqrt(x)                           -> fixed(fsqrt(f64(x)))  (exact softfloat sqrt)
//   Math.atan2(dy, dx)                     -> atan2(dy, dx)          (returns ANG, screen-convention)
//   Math.hypot(dx, dy)                     -> dist(0.0, 0.0, dx, dy)
//   Math.pow(x, N) N a literal 0..16       -> powi(x, N)
//   Math.trunc(x)                          -> fixed(int(x))
//   Math.PI                                -> 3.14159265 (Q24.8 rounds to 3.140625)
//   Date.now() / performance.now()        -> frame()     (the engine's 60Hz counter)
//
// Everything with no deterministic lowering (log/exp/tan/cbrt/...) reports
// with guidance instead of guessing.

// 4096 / (2 * PI), snapped to the Q24.8 literal grid (max 2 decimal digits).
// Error vs the exact 651.8986: 0.0014 rad-scaled -> at most 0.08 degrees
// over the full circle — deterministic, documented, and far below gameplay
// perceptibility.
__lila.RAD_TO_ANG = "651.9";

/** Build `x**n` as text: an unrolled left-assoc multiply chain. */
__lila.powChainText = function powChainText(x, n) {
  if (n <= 0) return "1";
  if (n === 1) return `(${x})`;
  let s = `(${x})`;
  for (let i = 2; i <= n; i++) s = `(${s} * (${x}))`;
  return s;
}
/** Math.* members with a direct intrinsic mapping (name -> lila name). */
__lila.MATH_DIRECT = new Map([
  ["abs", "abs"], ["floor", "floor"], ["ceil", "ceil"], ["round", "round"],
  ["min", "min"], ["max", "max"], ["sign", "sign"], ["trunc", null], ["fround", null],
]);

/** Host roots with NO deterministic mapping — classified once, with guidance. */
__lila.HOST_ROOTS = new Map([
  ["document", ["the DOM is a reference-typed host tree", "the engine draws via Lila.draw()/Lila.drawq(); input via Lila.key()"]],
  ["window", ["the host window object", "the engine owns input (Lila.key) and the canvas; use Lila.game({width, height})"]],
  ["localStorage", ["storage is host I/O", "persist via Lila.save(slot, v) / Lila.saved(slot) (slots 0..63)"]],
  ["sessionStorage", ["storage is host I/O", "persist via Lila.save(slot, v) / Lila.saved(slot)"]],
  ["AudioContext", ["audio is host I/O", "synthesize via Lila.sfx()/Lila.music() (the engine's own synth)"]],
  ["webkitAudioContext", ["audio is host I/O", "synthesize via Lila.sfx()/Lila.music()"]],
  ["fetch", ["network is host I/O", "embed assets in the cart via the forge pipeline / Lila.asset(i)"]],
  ["XMLHttpRequest", ["network is host I/O", "embed assets in the cart via the forge pipeline"]],
  ["setTimeout", ["timers are non-deterministic host state", "use the engine's frame counter: frame() or a u16 global"]],
  ["setInterval", ["timers are non-deterministic host state", "use the engine's frame counter: frame() or a u16 global"]],
  ["clearTimeout", ["timers are non-deterministic host state", "the engine has no host timers"]],
  ["clearInterval", ["timers are non-deterministic host state", "the engine has no host timers"]],
  ["requestAnimationFrame", ["RAF is the host's loop", "the engine owns the 60Hz tick — put per-frame code in update()"]],
  ["cancelAnimationFrame", ["RAF is the host's loop", "the engine owns the tick"]],
  ["navigator", ["navigator is host I/O", "the cart has no user-agent surface"]],
  ["history", ["history is host I/O", "the cart has no URL surface"]],
  ["location", ["location is host I/O", "the cart has no URL surface"]],
  ["screen", ["screen is host I/O", "declare the screen via Lila.game({width, height})"]],
  ["console", ["console is host I/O (but semantically inert)", "dropped from the lowering — logging has no game semantics"]],
  ["alert", ["alert is host I/O", "draw a message via Lila.text()"]],
  ["performance", ["performance.now is wall-clock", "the engine's time IS the frame counter: frame()"]],
  ["Date", ["wall-clock is non-deterministic", "the engine's time IS the frame counter: frame()"]],
]);

/** C# host roots (same treatment, spelled the C# way). */
__lila.HOST_ROOTS_CS = new Map([
  ["Console", ["console is host I/O (but semantically inert)", "dropped from the lowering — logging has no game semantics"]],
  ["System", ["the System namespace is host I/O", "persist via Lila.Save(slot, v)/Lila.Saved(slot); time via frame()"]],
  ["Environment", ["environment is host I/O", "the cart has no process surface"]],
  ["File", ["file I/O is host state", "embed assets in the cart via the forge pipeline"]],
  ["Directory", ["file I/O is host state", "embed assets in the cart via the forge pipeline"]],
  ["Random", ["System.Random is non-deterministic", "use Lila.Rand(n) — the engine's deterministic PRNG"]],
  ["Thread", ["threads are non-deterministic", "the engine is single-tick deterministic by design"]],
  ["Task", ["async has no deterministic lowering", "put per-frame code in Update(); the engine owns the tick"]],
]);

/** Math.* members with NO deterministic lowering (rejected with guidance). */
__lila.MATH_UNSUPPORTED = new Map([
  ["log", "Math.log is not in the LUT set — precompute into a table (a `math fn` or an arr global of values)"],
  ["exp", "Math.exp is not in the LUT set — precompute into a table"],
    ["asin", "Math.asin is not in the LUT set — precompute into a table"],
  ["acos", "Math.acos is not in the LUT set — precompute into a table"],
  ["cbrt", "Math.cbrt is not in the LUT set — precompute into a table"],
  ["log2", "Math.log2 is not in the LUT set — precompute into a table"],
  ["log10", "Math.log10 is not in the LUT set — precompute into a table"],
  ["sinh", "Math.sinh is not in the LUT set — precompute into a table"],
  ["cosh", "Math.cosh is not in the LUT set — precompute into a table"],
  ["tanh", "Math.tanh is not in the LUT set — precompute into a table"],
]);

/**
 * Map a Math.X(...) call to a lila expression AST fragment (as text pieces).
 * Returns {ok:true, text} or {ok:false, why, hint}.
 * argsText: array of already-emitted argument expression strings.
 */
__lila.mapMathCall = function mapMathCall(name, argsText) {
  const lower = name.toLowerCase();
  const a = argsText;
  const one = () => a.length === 1 ? a[0] : "0";
  if (lower === "tan") {
    // v66.1: tan = sin/cos — the engine's own law (the twin's tan shim
    // is divF(sin,cos); the .lila '/' on fixed is the same trunc div).
    // v67: args arrive in RADIANS (JS tan) — the sin/cos LUTs eat ang
    // units; wrap the rad->ang conversion like sin/cos do.
    const arg = one();
    const conv = /^(\d+(\.\d+)?|ang\([^)]*\))$/.test(arg) ? `ang(${arg} * 651.9)` : `ang(${arg} * 651.9)`;
    return { ok: true, text: `(sin(${conv}) / cos(${conv}))`, note: "Math.tan -> sin(ang(x))/cos(ang(x)), parenthesized (v67 rad->ang)" };
  }
  if (lower === "sin" || lower === "cos") {
    const arg = one();
    // author-controlled ang: skip the rad->ang conversion
    const isAng = /^ang\s*\(/.test(arg.trim());
    const conv = isAng ? arg : `ang(${arg} * ${__lila.RAD_TO_ANG})`;
    return { ok: true, text: `${lower}(${conv})`, note: isAng ? null : `${name}: radians converted to ang units (4096 = 2π)` };
  }
  if (lower === "random") {
    if (a.length !== 0) return { ok: true, text: `rand(256) / 256.0`, note: "Math.random() -> rand(256)/256.0 (deterministic PRNG, [0,1))" };
    return { ok: true, text: `rand(256) / 256.0`, note: "Math.random() -> rand(256)/256.0 (deterministic PRNG, [0,1))" };
  }
  if (lower === "sqrt") {
    return { ok: true, text: `fixed(fsqrt(f64(${one()})))`, note: "Math.sqrt -> fsqrt (exact softfloat square root on the f64 path)" };
  }
  if (lower === "atan2") {
    return { ok: true, text: `atan2(${a[0] || "0"}, ${a[1] || "0"})`, note: "Math.atan2 -> atan2 (returns ANG units, screen-convention 0=up clockwise — feeds draw rot directly)" };
  }
  if (lower === "hypot") {
    if (a.length === 2) return { ok: true, text: `dist(0.0, 0.0, ${a[0]}, ${a[1]})`, note: "Math.hypot -> dist(0,0,dx,dy)" };
    return { ok: true, text: `dist(0.0, 0.0, ${a[0] || "0"}, ${a[1] || "0"})`, note: null };
  }
  if (lower === "pow") {
    // literal exponent 0..16 -> unrolled multiplies (the same desugar the
    // native compiler's powi() expands to — the shipped wasm lacks the
    // powi intrinsic, so the transpiler unrolls it itself)
    const n = a[1] !== undefined ? Number(a[1]) : NaN;
    if (Number.isInteger(n) && n >= 0 && n <= 16) {
      return { ok: true, text: __lila.powChainText(a[0], n), note: `Math.pow -> ${n} unrolled multiplies` };
    }
    return { ok: false, why: "Math.pow's exponent is not a literal 0..16", hint: "literal exponents 0..16 unroll into multiplies; for anything else expand by hand" };
  }
  if (lower === "pi") {
    return { ok: true, text: "3.14", note: "Math.PI -> 3.14 (Q24.8 stores 3.140625)" };
  }
  if (lower === "trunc") {
    return { ok: true, text: `fixed(int(${one()}))`, note: "Math.trunc -> int() truncation toward 0" };
  }
  if (lower === "fround") {
    return { ok: true, text: `f32(${one()})`, note: "Math.fround -> f32 cast" };
  }
  if (__lila.MATH_DIRECT.has(lower)) {
    const intr = __lila.MATH_DIRECT.get(lower);
    return { ok: true, text: `${intr}(${a.join(", ")})`, note: null };
  }
  if (__lila.MATH_UNSUPPORTED.has(lower)) {
    return { ok: false, why: `Math.${name} has no deterministic lowering`, hint: __lila.MATH_UNSUPPORTED.get(lower) };
  }
  return { ok: false, why: `Math.${name} is not a tracked intrinsic`, hint: "the LUT set is sin/cos/abs/min/max/floor/ceil/round/sqrt/atan2/hypot/pow(literal)/sign/clamp — anything richer must be precomputed" };
}


// === scripts/front/meshes.mjs ===
// front/meshes.mjs — Law 5's baked mesh vocabulary.
//
// The transpiler folds `draw(G.<shape>, M.mul(M.trans(x,y,z), M.scale(sx,sy,sz)), col)`
// into a baked mesh slot (one per distinct shape+dims, compiled to a global
// array through the .obj door — zero init instructions) plus a draw3d
// translate. Mesh local space is LILA draw-space: x right, y forward, z up.
// draw3d consumes a triangle SOUP (3 verts per tri, file order), so the .obj
// files are position-only (v lines, no faces) and the winding of every tri
// is authored COUNTER-CLOCKWISE seen from OUTSIDE the solid. WHY: the engine
// culls a tri iff its pixel-space signed area is >= 0 (render3d.zig:871:
// area = (x1-x0)*(y2-y0) - (x2-x0)*(y1-y0), keep area < 0). Screen y grows
// downward, so a tri that reads CCW to an outside viewer projects with
// negative area — CCW-from-outside is exactly the kept orientation. (The v3
// tables got this backwards per-face: 4/12 box faces, 0/6 pyr, 2/8 wedge
// survived culling, rendering solids hollow with diagonal slashes — the
// "deformed car"/"cut horizon" defect class. Verified by the engine-math
// projection test in scripts/winding_check3.mjs; every builder's output is
// re-verified by orient() at bake time.)
//
// Q24.8 note: the .obj door quantizes to Q24.8 with scale 1.0, so the obj
// coordinates are written in 1/256 world units (256 = 1.0 unit).

/** Vertex counts per shape (3 verts per tri). cyl: 8-seg prism, 32 tris. */
__lila.SHAPE_VERTS = { box: 36, pyr: 18, wedge: 24, cyl: 96 };

function f(v) {
  const q = Math.round(v * 256);
  return q + ".0";
}

// WINDING (v4, the empirical fix): the engine keeps a tri iff its pixel-space
// signed area is NEGATIVE (render3d.zig:871-876), which — under the y-down
// screen — means the tri reads COUNTER-CLOCKWISE to a viewer standing OUTSIDE
// the solid. Verified by projecting every face through the engine's exact
// Q24.8 pipeline (scripts/winding_check3.mjs): the v3 tables kept only 4/12
// box faces, 0/6 pyr, 2/8 wedge — every convex solid rendered hollow with
// diagonal half-quad slashes (the "deformed car" and "cut horizon" bugs).
// v4 therefore authors EVERY face CCW-from-outside through a canonical face
// basis: given outward normal n and tangents t1,t2 with t1×t2 = n, the quad
// BL,BR,TR,TL (in t1,t2 space) is CCW seen from the +n side. No per-face
// flip tables — and orient() double-checks each tri before it ships.

/** Signed area of the tri's projection through the engine's yaw-0 camera
 *  basis (r=+x, f=+y, u=+z; screen y grows downward). < 0 = kept. */
function pixelArea(tri) {
  const Q = 256, HALF = 256 * Q;
  const div = (a, b) => Math.trunc((a * Q) / b);
  // camera 6 units out along the tri's outward normal (passed in tri.n)
  const n = tri.n;
  const pos = tri.map(v => v);
  const cam = pos.map(p => p.map((c, i) => (c - n[i] * 6) * Q));
  // basis: f = -n; r = f x upRef; u = r x f
  const f3 = [-n[0], -n[1], -n[2]];
  const upRef = Math.abs(n[2]) > 0.93 ? [0, 1, 0] : [0, 0, 1];
  let rx = f3[1] * upRef[2] - f3[2] * upRef[1];
  let ry = f3[2] * upRef[0] - f3[0] * upRef[2];
  let rz = f3[0] * upRef[1] - f3[1] * upRef[0];
  const rl = Math.hypot(rx, ry, rz) || 1; rx /= rl; ry /= rl; rz /= rl;
  const ux = ry * f3[2] - rz * f3[1];
  const uy = rz * f3[0] - rx * f3[2];
  const uz = rx * f3[1] - ry * f3[0];
  const pts = pos.map((p, i) => {
    const dx = p[0] * Q - cam[i][0], dy = p[1] * Q - cam[i][1], dz = p[2] * Q - cam[i][2];
    const fwd = dx * f3[0] + dy * f3[1] + dz * f3[2];
    const right = dx * rx + dy * ry + dz * rz;
    const up = dx * ux + dy * uy + dz * uz;
    if (fwd < 1) return null;
    return [(HALF + div(right * HALF, fwd)) >> 8, (HALF - div(up * HALF, fwd)) >> 8];
  });
  if (pts.some(p => p === null)) return -1; // treat as kept (degen camera)
  return (pts[1][0] - pts[0][0]) * (pts[2][1] - pts[0][1]) -
         (pts[2][0] - pts[0][0]) * (pts[1][1] - pts[0][1]);
}

/** Canonical CCW-from-outside quad: basis (t1, t2, n) with t1×t2 = n,
 *  origin o; corners BL, BR, TR, TL in (t1, t2) space. Returns 2 tris. */
function ccwQuad(o, t1, t2, a, b) {
  const at = (u, v) => [o[0] + t1[0] * u + t2[0] * v, o[1] + t1[1] * u + t2[1] * v, o[2] + t1[2] * u + t2[2] * v];
  return [[at(-a, -b), at(a, -b), at(a, b)], [at(-a, -b), at(a, b), at(-a, b)]];
}

/** Auto-orient safety net: if a tri's pixel area is >= 0 (engine culls it
 *  from outside), flip it. Deterministic, and orient() would only ever fire
 *  on a builder-table bug — the shipped tables are already CCW (tested). */
function orient(tris) {
  return tris.map(t => {
    const [p, q, r] = t;
    const ux = q[0] - p[0], uy = q[1] - p[1], uz = q[2] - p[2];
    const vx = r[0] - p[0], vy = r[1] - p[1], vz = r[2] - p[2];
    let nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
    const l = Math.hypot(nx, ny, nz) || 1;
    const withN = [p, q, r]; withN.n = [nx / l, ny / l, nz / l];
    return pixelArea(withN) >= 0 ? [p, r, q] : [p, q, r];
  });
}

/** Axis-aligned box soup: 12 tris, centered at the origin.
 *  sx along x (right), sy along y (forward), sz along z (up).
 *  Each face: basis tangents chosen so t1×t2 = outward normal. */
function boxSoup(sx, sy, sz) {
  const ax = sx / 2, ay = sy / 2, az = sz / 2;
  const O = [0, 0, 0];
  const X = [1, 0, 0], Y = [0, 1, 0], Z = [0, 0, 1];
  // ccwQuad(o, t1, t2, a, b): spans t1*±a, t2*±b. The extent along each
  // tangent MUST match that tangent's axis: t1=Y needs ay, t1=Z needs az,
  // t1=X needs ax (the v3.2 first pass crossed them on the NEGATIVE faces
  // — invisible on cubes, catastrophic on slabs: a 405x60x1 ground box
  // grew 60-unit garbage side walls that occluded the right apron).
  return [].concat(
    ccwQuad([ ax, 0, 0], Y, Z, ay, az),  // +X: t1=Y(ay) t2=Z(az), Y×Z=+X
    ccwQuad([-ax, 0, 0], Z, Y, az, ay),  // -X: t1=Z(az) t2=Y(ay), Z×Y=-X
    ccwQuad([0,  ay, 0], Z, X, az, ax),  // +Y: t1=Z(az) t2=X(ax), Z×X=+Y
    ccwQuad([0, -ay, 0], X, Z, ax, az),  // -Y: t1=X(ax) t2=Z(az), X×Z=-Y
    ccwQuad([0, 0,  az], X, Y, ax, ay),  // +Z: t1=X(ax) t2=Y(ay), X×Y=+Z
    ccwQuad([0, 0, -az], Y, X, ay, ax)   // -Z: t1=Y(ay) t2=X(ax), Y×X=-Z
  );
}

/** Pyramid soup: square base sx×sy at z=-sz/2, apex at (0,0,+sz/2). 6 tris.
 *  Side faces: t1 runs around the base CCW seen from above (+z), t2 points
 *  up-slope; base CCW seen from below. */
function pyrSoup(sx, sy, sz) {
  const ax = sx / 2, ay = sy / 2, z0 = -sz / 2, z1 = sz / 2;
  const apex = [0, 0, z1];
  // base ring CCW seen from ABOVE (+z): (-x,-y) → (+x,-y) → (+x,+y) → (-x,+y)
  const ring = [[-ax, -ay, z0], [ax, -ay, z0], [ax, ay, z0], [-ax, ay, z0]];
  const tris = [];
  // base: CCW seen from BELOW = the ring reversed; fan from ring[0]
  tris.push([ring[0], ring[2], ring[3]], [ring[0], ring[1], ring[2]]);
  // sides: edge ring[i]→ring[i+1] + apex. For the ring wound CCW from above,
  // (ring[i+1]-ring[i]) × (apex-ring[i]) points OUTWARD.
  for (let i = 0; i < 4; i++) {
    tris.push([ring[i], ring[(i + 1) % 4], apex]);
  }
  return tris;
}

/** Wedge soup (ramp): rises toward +y. Base spans z in [0, sz] (sits on the
 *  ground when translated to z=0). sx wide, sy deep, sz tall. 8 tris.
 *  All faces authored CCW-from-outside via the basis rule. */
function wedgeSoup(sx, sy, sz) {
  const ax = sx / 2, ay = sy / 2;
  const A = [-ax, -ay, 0], B = [ax, -ay, 0];   // low front corners (ground)
  const C = [ax, ay, 0], D = [-ax, ay, 0];     // bottom back corners
  const E = [ax, ay, sz], F = [-ax, ay, sz];   // top back corners
  // bottom (-z): viewed from below, CCW = A,D,C then A,C,B
  // side -x: tri A,D,F — (D-A)×(F-A) = (+y)×(+z) = -x ✓ outward
  // side +x: tri B,E,C — (E-B)×(C-B) = (+z)×(+y)... use (C-B)×(E-B)= +y×+z=+x? verify via orient()
  return orient([
    [A, D, C], [A, C, B],        // bottom, CCW from below (-z)
    [A, D, F],                   // x0 side (-x)
    [B, E, C],                   // x1 side (+x)
    [C, E, F], [C, F, D],        // back quad at y1 (+y)
    [A, B, E], [A, E, F],        // slope quad (up & -y)
  ]);
}

/** Cylinder (octagonal prism) soup — WHEELS. Axle along x (the car rolls
 *  along y): the 8-segment rim lives in the (y,z) plane, sx = tire width,
 *  sy = sz = diameter. 8 side quads + 2 octagonal cap fans = 32 tris, 96
 *  verts. Sides: t1 = around-the-rim, t2 = +x on one cap, -x on the other,
 *  so both caps' quads read CCW from their own outside. */
function cylSoup(sx, sy, sz) {
  const w = sx / 2, r = Math.min(sy, sz) / 2;
  const N = 8, tris = [];
  const rim = [];
  for (let i = 0; i < N; i++) {
    const a = (i / N) * Math.PI * 2;
    // ring CCW seen from +x: (y,z) = (cos, sin) sweeps +y→+z→-y→-z
    rim.push([Math.cos(a) * r, Math.sin(a) * r]);
  }
  for (let i = 0; i < N; i++) {
    const j = (i + 1) % N;
    // side quad i: rim[i]→rim[j] is CCW from +x; from OUTSIDE this segment
    // (looking -radially), around-the-rim runs the same way for both caps
    // when the second tangent flips — emit CCW quads, let orient() verify.
    const p0 = [-w, rim[i][0], rim[i][1]], p1 = [w, rim[i][0], rim[i][1]];
    const p2 = [w, rim[j][0], rim[j][1]], p3 = [-w, rim[j][0], rim[j][1]];
    tris.push([p0, p1, p2], [p0, p2, p3]);
  }
  // caps: fan from the center. +x cap CCW from +x (rim order); -x cap reversed.
  for (let i = 0; i < N; i++) {
    const j = (i + 1) % N;
    tris.push([[ w, 0, 0], [w, rim[i][0], rim[i][1]], [w, rim[j][0], rim[j][1]]]);
    tris.push([[-w, 0, 0], [-w, rim[j][0], rim[j][1]], [-w, rim[i][0], rim[i][1]]]);
  }
  return orient(tris);
}

const BUILDERS = { box: boxSoup, pyr: pyrSoup, wedge: wedgeSoup, cyl: cylSoup };

/** Post-bake pose rotations (v3.1 Law 5): the original's model chains roll
 *  (M.rotZ) and pitch (M.rotX) the car body. draw3d only rotates yaw at
 *  runtime, so a LITERAL roll/pitch angle is baked into the mesh soup at
 *  __lila.transpile time — same trick as the dims fold, one slot per distinct
 *  shape+dims+pose. Angles arrive in ang units (4096 = 360 deg), matching
 *  the rotY convention the dynamic yaw fold already uses.
 *  LILA space: x right, y forward, z up — so
 *    roll (rotZ) rotates the x-z plane: top tips toward +x on positive a
 *    pitch (rotX) rotates the y-z plane: nose (front, +y) rises on positive a
 */
function rotXYZ(v, rollRad, pitchRad) {
  let [x, y, z] = v;
  if (pitchRad) { // pitch around the x (right) axis: +a lifts the nose
    const cp = Math.cos(pitchRad), sp = Math.sin(pitchRad);
    const ny = y * cp - z * sp;
    const nz = y * sp + z * cp;
    y = ny; z = nz;
  }
  if (rollRad) { // roll around the y (forward) axis: +a tips the top to +x
    const cr = Math.cos(rollRad), sr = Math.sin(rollRad);
    const nx = x * cr + z * sr;
    const nz = z * cr - x * sr;
    x = nx; z = nz;
  }
  return [x, y, z];
}

const ANG_TO_RAD = Math.PI * 2 / 4096;

/** The .obj text for a folded mesh: v lines (1/256 units) + one f face per
 *  soup tri (1-based, in file order) — the baker keeps face order, so the
 *  baked array is exactly the triangle soup draw3d consumes. */
__lila.meshObjText = function meshObjText(shape, sx, sy, sz, rollAng = 0, pitchAng = 0) {
  const build = BUILDERS[shape] || boxSoup;
  const tris = build(sx, sy, sz);
  const rollRad = (rollAng || 0) * ANG_TO_RAD;
  const pitchRad = (pitchAng || 0) * ANG_TO_RAD;
  const posed = (rollRad || pitchRad)
    ? tris.map(tri => tri.map(v => rotXYZ(v, rollRad, pitchRad)))
    : tris;
  const pose = (rollRad || pitchRad)
    ? ` pose: rotZ ${rollAng} rotX ${pitchAng} (ang units, 4096 = 360 deg)` : "";
  const rows = [`# ${shape} ${sx}x${sy}x${sz}${pose} — Law 5 baked mesh (LILA space: x right, y forward, z up)`];
  for (const tri of posed) {
    for (const v of tri) rows.push(`v ${f(v[0])} ${f(v[1])} ${f(v[2])}`);
  }
  for (let t = 0; t < posed.length; t++) {
    const a = t * 3 + 1;
    rows.push(`f ${a} ${a + 1} ${a + 2}`);
  }
  return rows.join("\n") + "\n";
}

/** A readable ident for the dims: 400 → "400", 0.55 → "55". */
function dimTag(v) {
  return String(Math.round(v * 100));
}

/** The deterministic mesh ident for a shape+dims fold (+ pose tags when the
 *  mesh carries a baked roll/pitch). Negative angles use an `m` sign prefix
 *  (`_rm113` = roll -113) — a bare `-` splits the ident at the lilac lexer. */
__lila.meshName = function meshName(shape, sx, sy, sz, rollAng = 0, pitchAng = 0) {
  let n = `${shape}_${dimTag(sx)}_${dimTag(sy)}_${dimTag(sz)}`;
  const pose = (ang) => (ang < 0 ? `m${Math.abs(Math.round(ang))}` : `${Math.round(ang)}`);
  if (rollAng) n += `_r${pose(rollAng)}`;
  if (pitchAng) n += `_p${pose(pitchAng)}`;
  return n;
}


// === scripts/front/emit.mjs ===
// front/emit.mjs — the LilaFrontIr -> .lila pretty-printer (v2).
//
// Ports compiler/src/front/emit_lila.rs plus the v2 additions:
//   * `comment` statements (host-exclusion markers, lowering notes)
//   * 64-bit literal coercion: assigning an Int literal to a declared
//     i64/u64 global emits the `i64`/`u64` suffix the .lila checker demands
//   * `arrInit` blocks: `arr` global initializers emitted into init()
// The statement-per-line discipline is kept (the host line map relies on
// it).

// ---- binary op tables (precedence-aware, minimal parens) ----
__lila.BIN_OP_SYM = { lor:"||", land:"&&", or:"|", xor:"^", and:"&", eq:"==", ne:"!=",
  lt:"<", gt:">", le:"<=", ge:">=", shl:"<<", shr:">>", ushr:">>",
  add:"+", sub:"-", mul:"*", div:"/", mod:"%" };
__lila.BIN_OP_PREC = { lor:1, land:2, or:3, xor:4, and:5, eq:6, ne:6, lt:7, gt:7, le:7, ge:7,
  shl:8, shr:8, ushr:8, add:9, sub:9, mul:10, div:10, mod:10 };

function precText(e, minPrec) {
  const s = __lila.exprText(e);
  const prec = e.kind === "binary" ? __lila.BIN_OP_PREC[e.data.op] :
               e.kind === "unary" ? 10 :
               e.kind === "ternary" ? 0 : 11;
  if (prec < minPrec) return `(${s})`;
  return s;
}
__lila.exprText = function exprText(e) {
  if (!e) return "0";
  switch (e.kind) {
    case "lit": return e.data.text;
    case "ident": return STAGE_NAMES.has(e.data.name) ? `__ST[${STAGE_SLOTS.get(e.data.name)}]` : e.data.name;
    case "atomRef": return "#" + e.data.name;
    case "raw": {
      // v67: raw pre-rendered text may name ST riders (renamed capture
      // globals like initLambert_dot__nlq). Resolve each stage name in the
      // text to its __ST[slot] form so the .lila never references a bare
      // variable that is not a page-0 field.
      let t = e.data.text;
      if (STAGE_NAMES.size > 0) {
        for (const nm of STAGE_NAMES) {
          if (nm.length < 2) continue;   // never rewrite 1-letter names
          if (!t.includes(nm)) continue;
          // v67: never rewrite a call position — dist(...) is the intrinsic;
          // the game's `dist` STATE var only appears bare/operand.
          t = t.replace(new RegExp("\\b" + nm.replace(/[$]/g, "\\$") + "\\b(?!\\s*\\()", "g"), `__ST[${STAGE_SLOTS.get(nm)}]`);
        }
      }
      return t;
    }
    case "hostCall": return "0"; // excluded from the lowering; value irrelevant
    case "postfix": return __lila.exprText(e.data.target); // value position: TS i++ value semantics reported by the parser
    case "field": return `${__lila.exprText(e.data.base)}.${e.data.name}`;
    case "index": {
      // v67 P8c-emit: indexing an __arrLit literal — arr[k] emits the k-th
      // item expr (P8b inline substitutions leave these constructed nodes).
      if (e.data.base && e.data.base.kind === "call" && e.data.base.data && e.data.base.data.name === "__arrLit" && e.data.idx && e.data.idx.kind === "lit") {
        const q2 = parseInt(e.data.idx.data.text, 10);
        const its2 = e.data.base.data.args || [];
        if (Number.isInteger(q2) && q2 >= 0 && q2 < its2.length) return __lila.exprText(its2[q2]);
      }
      // v67 __intIdx: .lila array indices must be Int. Bare int literals
      // and int()/key() forms pass; other expressions wrap in int(...).
      // __ST cell reads are Fixed (arr fixed) — pool-count cells in index
      // position wrap: __ST[base + int(__ST[coinn])].
      const __intIdx = (idx) => {
        const t = __lila.exprText(idx);
        if (/^-?\d+$/.test(t)) return t;
        if (/^int\(/.test(t)) return t;
        if (/^__ST\[\d+\]$/.test(t)) return `int(${t})`;                    // bare cell read -> int()
        if (/^__ST\[\d+ \+ \(\w+\)\]$/.test(t)) return `int(${t})`;       // indexed cell read -> int()
        // u16 params (t, car) and locals: int() of Int is a no-op cast;
        // Fixed locals (l) get the needed wrap. Everything wraps.
        return `int(${t})`;
        return `int(${t})`;
      };
      // v67: indexing the POOL ITSELF (parts[i]) — the handle IS the index.
      if (e.data.base && e.data.base.kind === "ident" && (typeof POOLS_EMIT !== "undefined") && POOLS_EMIT.has(e.data.base.data.name)) {
        return __lila.exprText(e.data.idx);
      }
      // v66.1: pool arrays relocated to __ST: traffic_z[i] -> __ST[slot + (i)]
      if (e.data.base && e.data.base.kind === "ident" && STAGE_NAMES.has(e.data.base.data.name)) {
        const slot = STAGE_SLOTS.get(e.data.base.data.name);
        // base+index form: index must be int — fixed locals (lane) wrap.
        // slot itself is an int literal; the ADD keeps Int when idx is Int.
        const it2 = __intIdx(e.data.idx);
        if (it2 === __lila.exprText(e.data.idx)) return `__ST[${slot} + (${__lila.exprText(e.data.idx)})]`;
        return `__ST[int(${slot} + ${it2})]`;
      }
      // v67 P20: a hoisted pool riding __ST (PR/PG/PB-style const arrays)
      // lowers its base to a bare __ST[slot] cell read; indexing that
      // must FOLD into __ST[slot + (idx)] — the chained __ST[slot][idx]
      // form is a parse error ("1-D array, 2 indices").
      {
        const bt = __lila.exprText(e.data.base);
        const m2 = bt.match(/^__ST\[(\d+)\]$/);
        if (m2) {
          const it3 = __intIdx(e.data.idx);
          if (it3 === __lila.exprText(e.data.idx)) return `__ST[${m2[1]} + (${__lila.exprText(e.data.idx)})]`;
          return `__ST[int(${m2[1]} + ${it3})]`;
        }
      }
      return `${__lila.exprText(e.data.base)}[${__intIdx(e.data.idx)}]`;
    }
    case "unary": {
      const inner = e.data.expr;
      if (e.data.op === "neg") {
        if (inner.kind === "unary" && inner.data.op === "neg") return `-(${__lila.exprText(inner)})`;
        return `-${precText(inner, 10)}`;
      }
      if (e.data.op === "not") {
        // v67: TS truthiness NOT — .lila ! needs bool; numeric operands
        // compare != 0 first.
        const it = precText(inner, 10);
        const isBool = /^(true|false)$/.test(it) || /\b(key|projok)\s*\(/.test(it) || (/&&|\|\|/.test(it) && !it.includes("?")) || /[<>]=?|==|!=/.test(it) || (/!\s*[A-Za-z_(]/.test(it) && !/!=/.test(it));
        return isBool ? `!${it}` : `!(${it} != 0)`;
      }
      return __lila.exprText(inner);
    }
    case "binary": {
      const op = e.data.op;
      const sym = __lila.BIN_OP_SYM[op];
      const prec = __lila.BIN_OP_PREC[op];
      // v67 P7: bitwise ops need Int operands — Fixed locals/reads in shift
      // positions wrap int() (the JS game ran these on plain numbers).
      const isIntish = (t) => /^-?\d+$/.test(t) || /^int\(/.test(t) || /^u16\b/.test(t) || /^(count|frame|ang)\(/.test(t);
      if (["shl","shr","ushr","and","or","xor"].includes(op)) {
        const lt = precText(e.data.lhs, prec);
        const rt = precText(e.data.rhs, prec + 1);
        return `${isIntish(lt) ? lt : `int(${lt})`} ${sym} ${isIntish(rt) ? rt : `int(${rt})`}`;
      }
      // v67 P9: NUMERIC TRUTHINESS OR — `dist(..) || 1` (JS falsy-or on
      // numbers, the game's divide guards). .lila || needs bool; lower to
      // (a) != 0 ? (a) : (b) when operands are not bool-shaped. AND ->
      // (a) != 0 ? (b) : 0.
      if (op === "lor" || op === "land") {
        const lt = precText(e.data.lhs, prec);
        const rt = precText(e.data.rhs, prec + 1);
        const boolish = (t) => (/&&|\|\|/.test(t) && !t.includes("?")) || /[<>]=?|==|!=/.test(t) || /^\s*(true|false)\s*$/.test(t) || /\bkey\s*\(/.test(t) || (/!\s*[A-Za-z_(]/.test(t) && !/!=/.test(t)) || (BOOL_LOCALS.has(t) && /^\w+$/.test(t));
        if (!boolish(lt) && !boolish(rt)) {
          // JS `A || B`: A truthy -> A, else B.  JS `A && B`: A truthy -> B, else 0-equivalent (A's falsy value — numerically 0).
          return op === "lor" ? `(${lt}) != 0 ? (${lt}) : (${rt})` : `(${lt}) != 0 ? (${rt}) : 0`;
        }
        return `${lt} ${op === "lor" ? "||" : "&&"} ${rt}`;
      }
      return `${precText(e.data.lhs, prec)} ${sym} ${precText(e.data.rhs, prec + 1)}`;
    }
    case "ternary":
      return `${__condText(e.data.cond)} ? ${__lila.exprText(e.data.then)} : ${__lila.exprText(e.data.els)}`;
    case "call": {
      const up = (typeof U16_PARAMS !== "undefined" && U16_PARAMS.get(e.data.name)) || null;
      const bp = (typeof BITOP_PARAMS !== "undefined" && BITOP_PARAMS.get(e.data.name)) || null;
      const a = e.data.args.map((x, i) => {
        const t = precText(x, 0);
        if (up && up.has(i) && !/^-?\d+$/.test(t) && !/^int\(/.test(t)) return `int(${t})`;
        if (bp && bp.has(i) && !/^-?\d+$/.test(t) && !/^int\(/.test(t)) return `int(${t})`;
        return t;
      }).join(", ");
      return `${e.data.name}(${a})`;
    }
    case "matOp": return "0";   // Law 5: folded by foldMatrix; residue reads as 0
    case "geomRef": return "0"; // Law 5: consumed by the draw() lowering
    // v66.1 pools: value-position push/splice lower to their side-effect
    // text via the emit layer (only valid as whole statements; in a value
    // position they degrade to the count)
    case "poolPush": case "poolSplice": case "poolPop": case "poolPushCall": return "0";
  }
  return "?";
}

const TY_SPELL = {
  fixed: "fixed", f32: "f32", f64: "f64", bool: "bool", ang: "ang",
  i64: "i64", u64: "u64",
};
__lila.tySpelling = function tySpelling(ty) {
  if (TY_SPELL[ty]) return TY_SPELL[ty];
  // v66.1: the .lila grammar has NO s32/u32 — fold to i64/u64 (the engine
  // widens 32-bit TS ints anyway; the resolveType 'widened' flag says so).
  if (ty === "s32") return "i64";
  if (ty === "u32") return "u64";
  if (/^[us]\d+$/.test(ty)) {
    const bits = parseInt(ty.slice(1), 10);
    if (bits > 16) return ty.startsWith("s") ? "i64" : "u64";
    return ty;
  }
  return "fixed";
}

function trimF64(v) {
  if (Math.abs(v - Math.round(v)) < 1e-9) return String(Math.round(v));
  return String(v);
}
function hexU32(v) { return "0x" + (v >>> 0).toString(16).padStart(6, "0").toUpperCase(); }

// v66.1: page-0 global space is 128 bytes. Stage/tuple/promotion globals
// (names containing '__') move to ONE shared engine array __ST: emitField
// allocates sequential slots; emitStageRefs rewrites every ident in that
// set to __ST[slot] at .lila emit time.
const STAGE_SLOTS = new Map();   // globalName -> slot idx
const STAGE_NAMES = new Set();
let __stNext = 0;
function stageSlotOf(name) {
  if (!STAGE_SLOTS.has(name)) { STAGE_SLOTS.set(name, __stNext++); }
  return STAGE_SLOTS.get(name);
}
function isStageGlobal(name) {
  if (typeof name !== "string") return false;
  if (name.startsWith("#")) return false;
  if (name === "__ST") return false;
  if (/^MESH/.test(name)) return false;   // real engine arrays (the soup channel)
  return true;   // v66.1: page-0 is 128B — ALL other globals ride __ST
}
function emitField(f, fromEntity) {
  // v67: ENTITY fields are page-0 rows (scalar fields of the entity) —
  // NEVER __ST riders. A bare field name (z, lane) staged as a rider
  // relocated every same-named param/local in every fn (spawnTraffic's z
  // read __ST[769] — a param reading a stage cell). Only GLOBALS ride.
  if (fromEntity === true) {
    if (f.arr) {
      if (f.ty === "i64" || f.ty === "u64") return `  ${f.name}: ${__lila.tySpelling(f.ty)}`;
      const d2 = f.def ? ` = ${f.def.text}` : "";
      return `  ${f.name}: ${__lila.tySpelling(f.ty)}${d2}`;
    }
    return `  ${f.name}: ${__lila.tySpelling(f.ty)}`;
  }
  if (f.arr) {
    // v66.1: pool arrays (indexed access) also ride __ST — reserve slots
    if (isStageGlobal(f.name)) {
      const base = stageSlotOf(f.name);
      for (let q = 1; q < f.arr; q++) stageSlotOf(f.name + "#" + q);   // reserve the span
      STAGE_NAMES.add(f.name);
      return null;
    }
    return `  arr ${__lila.tySpelling(f.ty)}[${f.arr}] ${f.name};`;
  }
  // v66.1: stage/tuple globals ride the __ST array (page-0 is 128B)
  if (isStageGlobal(f.name)) {
    stageSlotOf(f.name);
    STAGE_NAMES.add(f.name);
    return null;   // not emitted as a page-0 field
  }
  // v66.1: i64/u64 fields must default 0 (.lila rule) — the wide literal
  // moves to an init() assign with the i64 suffix (probe-verified).
  if ((f.ty === "i64" || f.ty === "u64") && f.def && f.def.text && f.def.text !== "0") {
    if (typeof WIDE_INITS !== "undefined") WIDE_INITS.push({ name: f.name, text: f.def.text });
    return `  ${f.name}: ${__lila.tySpelling(f.ty)}`;
  }
  const d = f.def ? ` = ${f.def.text}` : "";
  return `  ${f.name}: ${__lila.tySpelling(f.ty)}${d}`;
}
const WIDE_INITS = [];

/** Coerce an Int literal to the declared type where the .lila checker is strict. */
function coerceAssign(target, expr, globalTypes) {
  // The .lila checker rejects Int -> i64/u64; emit the typed suffix.
  if (expr && expr.kind === "lit" && expr.data.litKind === "Int") {
    const g = globalTypes && globalTypes.get(target);
    if (g === "i64") return { ...expr, data: { ...expr.data, text: expr.data.text + "i64" } };
    if (g === "u64") return { ...expr, data: { ...expr.data, text: expr.data.text + "u64" } };
  }
  return expr;
}

// engine builtins that ARE statements on their own (`name(args);`); anything
// else called as a statement is a USER helper and needs `call name(args);`
// (the .lila grammar's CallStmt — verified against parser.rs `eat_kw("call")`)
const BUILTIN_CALL_STMTS = new Set([
  "camera", "cam3", "sfx", "music", "music_vol", "shake", "save", "goto",
  "spawn", "kill", "remove", "push", "draw", "draw_text", "draw_num",
  "draw3d", "drawq", "qpush", "spush", "nop", "__expr", "__blk",
]);

// v66.1: pool registry for the emit layer (filled by the parser as pools
// are declared; keyed by pool name)
const POOLS_EMIT = new Map();
// v67: record-param call-arg coercion table (module scope — precText reads it)
let U16_PARAMS = new Map();
// v67 P7: bitop/int-typed helper params — call args need int() coercion
// (fn decls say u16; the checker requires Int args at those positions).
let BITOP_PARAMS = new Map();
function buildBitopParams(ir) {
  BITOP_PARAMS = new Map();
  for (const f of (ir && ir.fns) || []) {
    const pos = new Set();
    (f.params || []).forEach((pp, i) => {
      if (pp && pp.ty && pp.ty.kind === "scalar" && pp.ty.ty === "u16") pos.add(i);
    });
    if (pos.size) BITOP_PARAMS.set(f.lilaName || f.hostName, pos);
  }
}
function buildU16Params(ir) {
  U16_PARAMS = new Map();
  for (const f of (ir && ir.fns) || []) {
    const pos = new Set();
    (f.params || []).forEach((pp, i) => { if (pp.ty && pp.ty.kind === "entity") pos.add(i); });
    if (pos.size) U16_PARAMS.set(f.lilaName || f.hostName, pos);
  }
}
// v67: local let inits emit as Fix. .lila infers Int from `let x = 0`;
// later Fixed assigns (ground = __ST[..], h from helpers) then fail
// "cannot assign Fixed to Int". Game locals are numeric state: Fix
// uniformly (index sites already wrap int() where Int is required).
function __fixInit(e) {
  if (e && e.kind === "lit" && e.data && e.data.litKind === "Int" && /^\d+$/.test(e.data.text || "")) {
    return (parseInt(e.data.text, 10) || 0).toFixed(2);
  }
  return __lila.exprText(e);
}
// v67: emit-time truthiness coercion for .lila bool-typed conditions.
// TS numeric truthiness (init ? a : b; if (num)) is not in the surface:
// wrap non-bool conditions as (expr) != 0. Recognized bool forms pass.
let BOOL_LOCALS = new Set();
function __condText(e) {
  let t = __lila.exprText(e);
  if (/^(true|false)$/.test(t)) return t;
  if (/\b(key|projok)\s*\(/.test(t)) return t;
  if (/&&|\|\|/.test(t)) return t;
  if (/!\s*[A-Za-z_(]/.test(t) && !/!=/.test(t)) return t;   // boolean not
  if (/\b(air|boosting|boostWas|dead|alive|onGround|hit)\b/.test(t) && /^\w+$/.test(t)) return t;  // v67: known bool locals pass bare
  if (BOOL_LOCALS.has(t) && /^\w+$/.test(t)) return t;
  if (/[<>]=?|==|!=/.test(t)) return t;   // already relational
  return `(${t}) != 0`;
}
function emitStmt(s, ind, globalTypes) {
  const pad = "  ".repeat(ind);
  switch (s.kind) {
    case "comment": return `${pad}// ${s.data.text}`;
    case "let": {
      // locals typed u64/i64 with Int init need the suffix too
      let e = s.data.expr;
      if (e && e.kind === "lit" && e.data.litKind === "Int") {
        if (s.data.ty === "i64") e = { ...e, data: { ...e.data, text: e.data.text + "i64" } };
        else if (s.data.ty === "u64") e = { ...e, data: { ...e.data, text: e.data.text + "u64" } };
        // a `let x: fixed = 0` declaration must produce a FIXED local, not an
        // Int local (the .lila checker infers from the literal)
        else if (s.data.ty === "fixed" || s.data.ty === "f64" || s.data.ty === "f32") {
          if (!/\./.test(e.data.text)) e = { ...e, data: { ...e.data, text: e.data.text + ".0" } };
        }
        // v67: UNTYPED local with int-literal init emits Fix — .lila would
        // infer Int; later Fixed assigns (ground = __ST[..]) then fail.
        if (!s.data.ty && e && e.kind === "lit" && e.data.litKind === "Int" && /^\d+$/.test(e.data.text || "")) {
          e = { ...e, data: { ...e.data, text: (parseInt(e.data.text, 10) || 0).toFixed(2), litKind: "Fix" } };
        }
      }
      return `${pad}let ${s.data.name} = ${__lila.exprText(e)};`;
    }
    case "assign": {
      // v67 P10: writes to an ARR-SELECT local (arr[o] = v with arr an
      // alias of MESH0..2 by selector): emit one guarded write per mesh.
      const __alTgt = s.data.target;
      if (__alTgt && __alTgt.kind === "index" && __alTgt.data.base && __alTgt.data.base.kind === "ident"
          && ARR_ALIASES.has(__alTgt.data.base.data.name)) {
        const al = ARR_ALIASES.get(__alTgt.data.base.data.name);
        const idxTxt = __lila.exprText(__alTgt.data.idx);
        const valTxt = __lila.exprText(s.data.expr);
        const parts = al.meshes.map((m, mi) => {
          const head = mi === 0 ? `if (${__lila.exprText(al.conds[mi])}) { `
            : (al.conds[mi] ? `else if (${__lila.exprText(al.conds[mi])}) { ` : `else { `);
          return `${head}${m}[int(${idxTxt})] = ${valTxt}; }`;
        });
        return parts.map(x => `${pad}${x}`).join("\n");
      }
      const tgt = __lila.exprText(s.data.target);
      let v0 = __lila.exprText(coerceAssign(tgt, s.data.expr, globalTypes));
      // v67: bool->fixed storage. JS game state (boosting = cond && cond)
      // stores bools in numeric vars; __ST cells are Fixed. A bool-typed
      // value needs int-ification: (b) ? 1 : 0. Recognized bool forms:
      // && || ! key() == != < <= > >=.
      const __isBoolVal = (t) => {
        if (t.includes("?")) return false;   // already a ternary VALUE (fixed)
        // v67 P18: numeric-builtin-headed expressions are never bool —
        // the comparison-char heuristic below misfired on clamp chains
        // like min(x >> 8, 256) produced by shadeT-style TS code.
        if (/^(min|max|floor|round|ceil|fixed|int|abs|dist|clampV|ang|sin|cos)\s*\(/.test(t.trim())) return false;
        if (/^key\s*\(/.test(t)) return true;
        if (/!\s*[A-Za-z_(]/.test(t) && !/!=/.test(t)) return true;
        if (/&&|\|\|/.test(t)) return true;
        if (/[^<>=!](==|!=)|[<>]=?/.test(t)) return true;
        return false;
      };
      if (tgt.startsWith("__ST[") && __isBoolVal(v0) && !/^\(.*\) != 0$/.test(v0)) {
        v0 = `(${v0}) ? 1 : 0`;
      }
      // v67: bare true/false literals stored into fixed cells.
      if (tgt.startsWith("__ST[") && /^\s*(true|false)\s*$/.test(v0)) {
        v0 = v0.trim() === "true" ? "1" : "0";
      }
      const v = v0;
      if (s.data.op === "set") return `${pad}${tgt} = ${v};`;
      const sym = __lila.BIN_OP_SYM[{ add:"add",sub:"sub",mul:"mul",div:"div",mod:"mod",
        and:"and",or:"or",xor:"xor",shl:"shl",shr:"shr" }[s.data.op]];
      // compound-assign expansion: the RHS is ALWAYS parenthesized —
      // `x += c ? -1 : 1` must expand to `x = x + (c ? -1 : 1)`, not
      // `x = x + c ? -1 : 1` (the ternary binds looser than +)
      return `${pad}${tgt} = ${tgt} ${sym} (${v});`;
    }
    case "if": {
      const head = `${pad}if (${__condText(s.data.cond)}) {`;
      const then = s.data.then.map(st => emitStmt(st, ind + 1, globalTypes)).join("\n");
      return head + "\n" + then + "\n" + emitIfTail(s.data.els, pad, ind, globalTypes);
    }
    case "while": {
      const body = s.data.body.map(st => emitStmt(st, ind + 1, globalTypes)).join("\n");
      return `${pad}while (${__condText(s.data.cond)}) {\n${body || pad + "  "}\n${pad}}`;
    }
    case "forEnt": {
      const body = s.data.body.map(st => emitStmt(st, ind + 1, globalTypes)).join("\n");
      return `${pad}for (${s.data.var}: ${s.data.ty}) {\n${body}\n${pad}}`;
    }
    case "forNum": {
      const body = s.data.body.map(st => emitStmt(st, ind + 1, globalTypes)).join("\n");
      // v67 P16: engine for-range bounds are Int; Fixed bounds (a local
      // count like seg) wrap int(). Literal ints and int() forms pass.
      const boundTxt = (e) => {
        const t = __lila.exprText(e);
        if (/^-?\d+$/.test(t) || /^int\(/.test(t) || /^\s*\(/.test(t) && /^int\(/.test(t)) return t;
        return `int(${t})`;
      };
      const fromT = boundTxt(s.data.from);
      const toT = boundTxt(s.data.to);
      return `${pad}for (${s.data.var}: ${fromT}..${toT}) {\n${body}\n${pad}}`;
    }
    case "break": return `${pad}break;`;
    case "continue": return `${pad}continue;`;
    case "return": return s.data.val ? `${pad}return ${__lila.exprText(s.data.val)};` : `${pad}return;`;
    case "spawn": {
      const inits = s.data.fields.map(([n, e]) => `${n}: ${__lila.exprText(e)}`).join("  ");
      return `${pad}spawn ${s.data.ty} { ${inits} };`;
    }
    case "kill": return `${pad}kill(${__lila.exprText(s.data.target)});`;
    case "poolPush": {
      // v66.1 dual form: {fields} (engine entity push) or {rec} (POOL push:
      // write each field at index _n, then _n++ — JS Array.push order).
      if (s.data.fields) {
        const inits = s.data.fields.map(([n, e]) => `${n}: ${__lila.exprText(e)}`).join("  ");
        return `${pad}push ${s.data.pool} { ${inits} };`;
      }
      const rec = s.data.rec;   // __obj([key, val, ...])
      const out = [];
      const pool = POOLS_EMIT.get(s.data.pool);
      // v67: the count rides __ST — index references go through exprText
      // (ident arm relocates pool counts to __ST[slot]); the cell read is
      // Fixed so the WRITE index wraps int(): __ST[base + int(__ST[n])].
      const nId = { span: SP0, kind: "ident", data: { name: `${s.data.pool}_n` } };
      const idxRaw = __lila.exprText(nId);
      const idx = /^\d+$/.test(idxRaw) ? idxRaw : `int(${idxRaw})`;
      for (let q = 0; q + 1 < rec.data.args.length; q += 2) {
        const fname = rec.data.args[q].data.name;
        const fval = rec.data.args[q + 1];
        const fld = pool.fields.find(f => f.name === fname);
        // v67: ST-relocated write (bare pool-array text does not resolve)
        if (fld) {
          if (STAGE_NAMES.has(fld.arr)) {
            const b = STAGE_SLOTS.get(fld.arr);
            out.push(`__ST[${b} + (${idx})] = ${__lila.exprText(fval)};`);
          } else out.push(`${fld.arr}[${idx}] = ${__lila.exprText(fval)};`);
        }
      }
      out.push(`${idxRaw} = ${idxRaw} + 1;`);
      return out.map(l => `${pad}${l}`).join("\n");
    }
    case "poolSplice": {
      // x.splice(i, d) with d==1 (the cart's only form): shift [i+1..n)
      // down one per field; n = n - 1. General d: loop.
      const pool = POOLS_EMIT.get(s.data.pool);
      const nId2 = { span: SP0, kind: "ident", data: { name: pool.n } };
      const n = __lila.exprText(nId2);
      const i = __lila.exprText(s.data.start);
      const out = [ `let __sh = ${i} + 1;`,
        `while (__sh < ${n}) {` ];
      // v67: ST-relocated shift — the arrays ride __ST (slots known at
      // emit via STAGE_SLOTS); bare pool-array text would not resolve.
      for (const f of pool.fields) {
        if (STAGE_NAMES.has(f.arr)) {
          const b = STAGE_SLOTS.get(f.arr);
          out.push(`  __ST[${b} + (int(__sh) - 1)] = __ST[${b} + (int(__sh))];`);
        } else out.push(`  ${f.arr}[int(__sh) - 1] = ${f.arr}[int(__sh)];`);
      }
      out.push(`  __sh = __sh + 1;`);
      out.push(`}`);
      out.push(`${n} = ${n} - 1;`);   // n is already the relocated reference
      return out.map(l => `${pad}${l}`).join("\n");
    }
    case "poolPop": {
      const pool = POOLS_EMIT.get(s.data.pool);
      return `${pad}${pool.n} = ${pool.n} - 1;`;
    }
    case "poolPushCall": {
      // v66.1: traffic.push(spawnTraffic(rec, z)) — the call writes the
      // fields at _n (via its record param), then the append.
      const call = s.data.call;
      // v67: u16 arg coercion for the inner call (statement form, same rule
      // as emitStmt call: record-typed params expect Int; wrap int()).
      const up = (typeof U16_PARAMS !== "undefined" && U16_PARAMS.get(call.data.name)) || null;
      const args = (call.data.args || []).map((x, i) => {
        const t = __lila.exprText(x);
        if (up && up.has(i) && !/^-?\d+$/.test(t) && !/^int\(/.test(t)) return `int(${t})`;
        return t;
      }).join(", ");
      const nRef = { span: SP0, kind: "ident", data: { name: `${s.data.pool}_n` } };
      const nTxt = __lila.exprText(nRef);
      return `${pad}call ${call.data.name}(${args});\n${pad}${nTxt} = ${nTxt} + 1;`;
    }
    case "poolRemove": return `${pad}remove(${__lila.exprText(s.data.target)});`;
    case "draw3d": {
      const d = s.data;
      // the .lila draw3d contract: yaw is ang-typed (or a plain int literal
      // 0). A folded M.rotY expression rides inside ang(...) — the Law-5
      // rotY fold keeps the model's spin (coins) without a type error.
      const yawRaw = String(d.yaw).trim();
      const yaw = /^-?\d+$/.test(yawRaw) ? yawRaw : `ang(${d.yaw})`;
      return `${pad}draw3d(${d.mesh}, ${d.n}, ${d.x}, ${d.y}, ${d.z}, ${yaw}, ${d.rgba});`;
    }
    case "drawQ": {
      const a = s.data.args.map(__lila.exprText).join(", ");
      return `${pad}drawq(#${s.data.arch}, ${a});`;
    }
    case "draw": {
      const a = s.data.args.map(__lila.exprText).join(", ");
      return `${pad}draw(#${s.data.sprite}, ${a});`;
    }
    case "drawText": {
      const a = s.data.args.map(__lila.exprText).join(", ");
      return `${pad}draw_text(#${s.data.atom}, ${a});`;
    }
    case "drawNum": {
      const a = [__lila.exprText(s.data.value), ...s.data.args.map(__lila.exprText)].join(", ");
      return `${pad}draw_num(${a});`;
    }
    case "cam3": {
      // The .lila checker demands ang-typed (or int-literal) yaw/pitch (args
      // 3/4). atan2()/ang() already produce ang; every other runtime expr
      // (a fixed local, sin arithmetic) gets the ang() wrap — v3.1: dynamic
      // cameras (orbiting menu pose, yaw shake) now __lila.transpile cleanly.
      const a = s.data.args.map(__lila.exprText);
      for (const i of [3, 4]) {
        const raw = a[i] === undefined ? "" : String(a[i]).trim();
        if (raw !== "" && !/^-?\d+$/.test(raw) && !/^(ang|atan2)\s*\(/.test(raw)) {
          a[i] = `ang(${raw})`;
        }
      }
      return `${pad}cam3(${a.join(", ")});`;
    }
    case "qPush": return `${pad}qpush(${s.data.name}, ${__lila.exprText(s.data.val)});`;
    case "sPush": return `${pad}spush(${s.data.name}, ${__lila.exprText(s.data.val)});`;
    case "call": {
      // v67 P10: draw3d(<arr-alias>, ...) — one guarded call per mesh.
      const __aliasArg = (s.data.args || []).find(a => a && a.kind === "ident" && ARR_ALIASES.has(a.data.name));
      if (__aliasArg) {
        const al = ARR_ALIASES.get(__aliasArg.data.name);
        const restArgs = (s.data.args || []).filter(a => a !== __aliasArg).map(x => __lila.exprText(x)).join(", ");
        const head = BUILTIN_CALL_STMTS.has(s.data.name) ? s.data.name : `call ${s.data.name}`;
        const parts = al.meshes.map((m, mi) => {
          const g = mi === 0 ? `if (${__lila.exprText(al.conds[mi])}) { `
            : (al.conds[mi] ? `else if (${__lila.exprText(al.conds[mi])}) { ` : `else { `);
          // v67 P19: draw3d's color arg is int-typed (0xRRGGBBAA); ST
          // reads (Fixed) wrap int().
          const ra = (s.data.args || []).filter(a => a !== __aliasArg).map((x, xi) => {
            // v67 P19c: the color must pass BARE - int() of the fixed
            // word pre-divides by 256 and blackens every face.
            return __lila.exprText(x);
          }).join(", ");
          return `${g}${head}(${m}${ra ? ", " + ra : ""}); }`;
        });
        return parts.map(x => `${pad}${x}`).join("\n");
      }
      // v67: u16 arg coercion in STATEMENT position (helper call statements
      // don't run through precText's arm). Record-typed params expect Int;
      // Fix locals (s, handle idents) wrap int().
      const up = (typeof U16_PARAMS !== "undefined" && U16_PARAMS.get(s.data.name)) || null;
      const bp0 = (typeof BITOP_PARAMS !== "undefined" && BITOP_PARAMS.get(s.data.name)) || null;
      const a = (s.data.args||[]).map((x, i) => {
        const t = __lila.exprText(x);
        if (up && up.has(i) && !/^-?\d+$/.test(t) && !/^int\(/.test(t)) return `int(${t})`;
        if (bp0 && bp0.has(i) && !/^-?\d+$/.test(t) && !/^int\(/.test(t)) return `int(${t})`;
        // v67 P19c: draw3d's color must arrive as the RAW 32-bit word.
        // int() of a fixed cell pre-divides by 256 and destroys the
        // channels (every face black). Bare __ST reads pass through.
        return t;
      }).join(", ");
      const head = BUILTIN_CALL_STMTS.has(s.data.name) ? s.data.name : `call ${s.data.name}`;
      return `${pad}${head}(${a});`;
    }
  }
  return `${pad}/* unsupported stmt ${s.kind} */`;
}

function emitIfTail(els, pad, ind, globalTypes) {
  if (!els || els.length === 0) return `${pad}}`;
  if (els.length === 1 && els[0].kind === "if") {
    const inner = els[0];
    const head = `${pad}} else if (${__lila.exprText(inner.data.cond)}) {`;
    const then = inner.data.then.map(st => emitStmt(st, ind + 1, globalTypes)).join("\n");
    return head + "\n" + then + "\n" + emitIfTail(inner.data.els, pad, ind, globalTypes);
  }
  const body = els.map(st => emitStmt(st, ind + 1, globalTypes)).join("\n");
  return `${pad}} else {\n${body}\n${pad}}`;
}

// ---- the program emitter ----
// v67: upgrade int-literal local inits to Fixed. .lila infers Int from
// `let x = 0`; a later assignment from a Fixed source (__ST read, rf/ri/
// sin/cos..., bare ident like h) then fails "cannot assign Fixed to Int".
function upgradeLocalInits(p) {
  const FIXEDISH = /__ST\[|rf\(|ri\(|sin\(|cos\(|floor\(|round\(|min\(|max\(|abs\(|clamp\(|\d\.\d/;
  for (const f of p.fns || []) {
    if (!f.body) continue;
    const lits = new Map();
    const assignedFixed = new Set();
    const walk = (sts) => {
      for (const st of sts || []) {
        if (!st || typeof st !== "object") continue;
        if (st.kind === "let" && st.data && st.data.expr && st.data.expr.kind === "lit"
            && st.data.expr.data.litKind === "Int" && /^\\d+$/.test(st.data.expr.data.text || "")) {
          if (!lits.has(st.data.name)) lits.set(st.data.name, st);
        }
        if (st.kind === "assign" && st.data && st.data.target && st.data.target.kind === "ident") {
          const nm = st.data.target.data.name;
          if (lits.has(nm)) {
            const t = __lila.exprText(st.data.expr);
            if (FIXEDISH.test(t) || (st.data.expr && st.data.expr.kind === "ident")) assignedFixed.add(nm);
          }
        }
        if (st.data) for (const bk of ["body", "then", "els"]) if (Array.isArray(st.data[bk])) walk(st.data[bk]);
      }
    };
    walk(f.body);
    for (const nm of assignedFixed) {
      const st = lits.get(nm);
      if (st && st.data.expr) st.data.expr = { span: st.span, kind: "lit", data: { text: (parseInt(st.data.expr.data.text, 10) || 0).toFixed(2), litKind: "Fix" } };
    }
  }
}
let ARR_ALIASES = new Map();
__lila.emitLila = function emitLila(ir) {
  buildU16Params(ir);
  buildBitopParams(ir);
  ARR_ALIASES = (ir && ir.arrAliases) || new Map();
  // v67: bool locals — names whose let-init is boolean (comparison, &&/||,
  // key(), !). Their bare use in cond position passes without != 0.
  BOOL_LOCALS = new Set();
  const isBoolInit = (ex) => {
    if (!ex) return false;
    if (ex.kind === "unary" && ex.data && ex.data.op === "not") return true;
    if (ex.kind === "binary" && ["lt","gt","le","ge","eq","ne"].includes(ex.data.op)) return true;
    if (ex.kind === "binary" && ["and","or"].includes(ex.data.op)) return true;
    if (ex.kind === "call" && /^(key|projok)$/.test(ex.data.name||"")) return true;
    if (ex.kind === "lit" && ex.data && ex.data.litKind === "Bool") return true;
    return false;
  };
  for (const f of (ir && ir.fns) || []) {
    const walkLets = (sts) => {
      for (const st of sts || []) {
        if (st && st.kind === "let" && st.data && isBoolInit(st.data.expr)) BOOL_LOCALS.add(st.data.name);
        if (st && st.data) for (const bk of ["body","then","els"]) if (Array.isArray(st.data[bk])) walkLets(st.data[bk]);
      }
    };
    walkLets(f.body);
  }
  // v67: call-arg Int coercion. Record-typed params emit u16; locals at the
  // call site (rampHeightAt(0, r) with r a Fix local) wrap int(r) — int() of
  // Int is a no-op. Map lives at MODULE scope (precText is module-level).
  const L = [];
  const line = (text) => L.push(text);
  const globalTypes = new Map();
  for (const g of ir.globals) if (!g.arr) globalTypes.set(g.name, g.ty);

  const g = ir.game || { title: "LILA", width: 96, height: 64, wrap: false };
  line(`game { title: "${g.title}"  width: ${g.width}  height: ${g.height}  wrap: ${g.wrap}${g.worldW || g.worldH ? "  world_w: " + (g.worldW || 0) + "  world_h: " + (g.worldH || 0) : ""} }`);

  // ---- Law 5: 3D scene blocks (the declarative surface) ----
  // `world` + `style` are dev-time declarations: zero .libyte bytes, consumed
  // by `lilac render` for the game-specialized renderer synthesis. The cart's
  // own 3D content rides the v11 mesh pass (draw3d → cam3 pinhole → the
  // shared vertex stream), so no `render #scene` slot table is emitted —
  // a render block with no drawq rows is legal but purely decorative.
  if (ir.renderMode === "3d") {
    line(`world { space: free_3D; camera: free_6dof; bounds: 400 200 900; }`);
    // the key light points at the chase camera's back (mostly -y + up), so
    // the faces the player actually sees — car rears, canopy tops, road —
    // read bright, matching the original's WebGL light (0.42, 0.8, 0.5)
    line(`style #toon { light: cel 0.38 0.62 0.95; sun: 0.41 -0.5 0.74; fog: 0x9FDDF7 130 470; hemi: 0x4FB84E 0x9FDDF7; }`);
  }

  // Law 5: the baked mesh slots (the .obj door — compiled to global arrays,
  // zero init instructions; the files ride next to the .lila)
  for (const [, m] of ir.meshes || []) {
    line(`mesh ${m.name} from "${m.name}.obj" scale 1.0;`);
  }

  if (ir.globals.length > 0) {
    const fields = ir.globals.map(g => emitField(g)).filter(x => x).map(x => x.trim());
    // the shared stage array (one entry, engine array section)
    if (STAGE_SLOTS.size > 0) fields.unshift(`arr fixed[${Math.max(16, __stNext)}] __ST;`);
    if (fields.length > 0) {
      line("global {");
      for (const x of fields) line(x);
      line("}");
    }
  }
  for (const c of ir.chans) {
    line(`${c.isQueue ? "queue" : "stack"} ${c.name} (${c.cap});`);
  }
  for (const e of ir.entities) {
    if (e.role === "pool") line(`pool ${e.name} (${e.cap}) {`);
    else line(`entity ${e.name} {`);
    for (const f of e.fields) line(emitField(f, true));
    line("}");
  }

  const rs = ir.renderSpec;
  if (rs) {
    for (const sp of rs.sprites || []) {
      const poly = sp.poly.join(", ");
      let extras = "";
      if (sp.grad) extras += ` grad: ${sp.grad}`;
      if (sp.add)  extras += ` add: true`;
      line(`sprite #${sp.name} (${sp.scale}) { poly [ ${poly} ] fill: ${sp.fill}${extras} }`);
    }
    if (rs.world) {
      const w = rs.world;
      const camera = w.camera === "fixed_angle" && w.angle !== null ? `fixed_angle(${trimF64(w.angle)})` : w.camera;
      const bounds = w.bounds ? ` bounds: ${w.bounds.join(" ")};` : "";
      line(`world { space: ${w.space}; camera: ${camera};${bounds} }`);
    }
    if (rs.layers && rs.layers.length > 0) {
      const rows = rs.layers.map(l => `${l.name}: ${l.class}(${l.max_n});`).join(" ");
      line(`entities { ${rows} }`);
    }
    if (rs.lighting) {
      const sun = rs.lighting.sun ? ` sun: directional(${rs.lighting.sun[0]}, ${rs.lighting.sun[1] ? "soft_penumbra" : "hard"});` : "";
      const lamps = rs.lighting.lamps > 0 ? ` lamps: dynamic_point(${rs.lighting.lamps});` : "";
      line(`lighting {${sun}${lamps} }`);
    }
    if (rs.style) {
      const st = rs.style;
      const sn = st.name || "main";
      const rows = [];
      if (st.cel) rows.push(`light: cel ${st.cel.map(trimF64).join(" ")};`);
      if (st.sun) rows.push(`sun: ${st.sun.map(n => Math.abs(n - Math.round(n)) < 1e-9 ? String(Math.round(n)) : String(n)).join(" ")};`);
      if (st.ramp) rows.push(`ramp: curve { ${st.ramp.map(([k, c]) => `${trimF64(k)}: ${hexU32(c)}`).join("  ")} };`);
      if (st.fog) rows.push(`fog: ${hexU32(st.fog[0])} ${trimF64(st.fog[1])} ${trimF64(st.fog[2])};`);
      if (st.quantize !== null && st.quantize !== undefined) rows.push(`quantize: ${st.quantize};`);
      line(`style #${sn} {`);
      for (const r of rows) line(`  ${r}`);
      line("}");
    }
    if (rs.render) {
      const rc = rs.render;
      line("render #scene {");
      for (const [k, a, c] of rc.prims) line(`  prim ${k} ${a} (${c});`);
      line(`  style: #${rc.style || (rs.style ? rs.style.name : "main")};`);
      if (rc.maxPrims !== null && rc.maxPrims !== undefined) line(`  max_prims: ${rc.maxPrims};`);
      if (rc.tile !== null && rc.tile !== undefined) line(`  tile: ${rc.tile};`);
      line("}");
    }
    if (rs.keys && rs.keys.length > 0) line(`key { ${rs.keys.map(k => "#" + k).join(", ")} }`);
    if (rs.texts && rs.texts.length > 0) {
      const t = rs.texts.map(([n, v]) => `#${n}: "${v}"`).join("  ");
      line(`text { ${t} }`);
    }
    for (const [name, keys] of rs.anims || []) {
      const stops = keys.map(([t, v]) => `(${t},${v})`).join(", ");
      line(`anim #${name} { keys: [ ${stops} ] }`);
    }
    if (rs.sounds && rs.sounds.length > 0) {
      for (const [name, wave, freq, sweep, decay, vol] of rs.sounds) {
        line(`sfx #${name} { wave: ${wave}  freq: ${freq}  sweep: ${sweep}  decay: ${decay}  vol: ${vol} }`);
      }
    }
  }

  for (const f of ir.fns) {
    // v67: entity params that are RECORD interfaces (pool ifaces) emit as
    // u16 pool indices — the body addresses pools (__ST[base + (r)]), and a
    // .lila entity ref type would be Ent() — rejected in arithmetic with int.
    const params = f.params.map(p => {
      if (p.ty.kind === "entity") {
        const isRec = (typeof POOLS_EMIT !== "undefined" && [...POOLS_EMIT.values()].some(pl => pl.iface === p.ty.name))
          || (typeof RECORD_IFACES !== "undefined" && RECORD_IFACES.has(p.ty.name));
        if (isRec) return `${p.name}: u16`;
        return `${p.name}: ${p.ty.name}`;
      }
      return `${p.name}: ${__lila.tySpelling(p.ty.ty)}`;
    });
    line(`fn ${f.lilaName}(${params.join(", ")}) {`);
    // Law 5: the no-arg draw() aims the camera first — cam3 was extracted
    // from M.lookAt at parse time (yaw/pitch folded at compile time)
    if (f.kind === "Draw0" && ir.renderMode === "3d" && ir.cam3) {
      const c = ir.cam3;
      line(`  cam3(${c.ex}, ${c.ey}, ${c.ez}, ${c.yaw}, ${c.pitch});`);
    }
    for (const st of f.body) line(emitStmt(st, 1, globalTypes));
    line("}");
  }
  // v67: __ST length was frozen before fn emission allocated later slots
  // (params first referenced inside a fn body). Rewrite with the final
  // high-water mark.
  if (STAGE_SLOTS.size > 0) {
    const want = `arr fixed[${Math.max(16, __stNext)}] __ST;`;
    for (let i = 0; i < L.length; i++) {
      const li = L[i];
      if (typeof li === "string" && li.startsWith("arr fixed[") && li.endsWith("__ST;")) { L[i] = want; break; }
    }
  }
  return L.join("\n") + "\n";
}

/** Unit box mesh data for draw3d: 12 tris × 3 verts × 3 cells = 108 i32 values.
 *  Q24.8 fixed-point (256 = 0.5), unit cube [-0.5, 0.5]³. */
function boxMeshData() {
  const s = "256", n = "-256";
  return [
    s,n,n, s,n,s, s,s,s,  s,n,n, s,s,s, s,s,n,    // +X
    n,n,n, n,s,n, n,s,s,  n,n,n, n,s,s, n,n,s,    // -X
    n,s,n, n,s,s, s,s,s,  n,s,n, s,s,s, s,s,n,    // +Y
    n,n,n, s,n,n, s,n,s,  n,n,n, s,n,s, n,n,s,    // -Y
    n,n,s, n,s,s, s,s,s,  n,n,s, s,s,s, s,n,s,    // +Z
    n,n,n, s,n,n, s,s,n,  n,n,n, s,s,n, n,s,n,    // -Z
  ];
}


// === scripts/front/parser_ts.mjs ===
// front/parser_ts.mjs — the TypeScript frontend (v2).
//
// WHERE v1 REJECTED, v2 LOWERS. Every construct a real TS game uses that
// has a correct deterministic mapping is lowered automatically; only the
// genuinely unmappable (host surface feeding game state, reference
// semantics, nullability) reports with guidance.
//
// THE LOWERINGS (each records a NOTE so the report shows what happened):
//   module-level let/const/var with a literal init   -> global { name: ty = v }
//   module-level const NAME = [int literals, ...]     -> arr u16[N] NAME + init() writes
//   class Foo { scalar fields }                      -> entity Foo { ... }
//   class methods + this.x                           -> helper fns Foo_m(e: Foo) with this -> e
//   enum E { A, B = 3 } (numeric)                     -> globals E_A, E_B; E.A -> E_A
//   switch (x) { case a: ...; break; default: ... }   -> if/else-if chain (no fallthrough)
//   for (let i = a; i < b; i += k) any step/direction -> while + explicit counter update
//   do { } while (c)                                  -> body; while (c) { body; }
//   bare i++; / --i;                                  -> i = i + 1;
//   x ** n (n a literal int 0..16)                    -> powi(x, n)
//   Math.*                                            -> the intrinsic set (mathmap.mjs)
//   Date.now() / performance.now()                    -> frame()
//   x as T, x!                                        -> stripped (TS type-level only)
//   console.* as a whole statement                    -> dropped, recorded as host-excluded
//   host-call statements that touch no game state     -> dropped, recorded as host-excluded
//   host reads feeding game state (const c = $('x'))  -> HARD violation with guidance
//
// THE REPORT SHAPE: viol[] are hard failures (the __lila.transpile refuses),
// notes[] are the automatic lowerings, hostExcluded[] are the dropped
// presentation-layer call sites with their suggested Lila replacements.



const SP0 = Object.freeze({ line: 0, col: 0 });
__lila.resolveType = function resolveType(tname) {
  switch (tname) {
    case "fixed": case "fp": case "number": case "float": return { kind: "scalar", ty: "fixed" };
    case "f32":   return { kind: "scalar", ty: "f32" };
    case "f64":   case "double": return { kind: "scalar", ty: "f64" };
    case "bool":  case "Boolean": case "boolean": return { kind: "scalar", ty: "bool" };
    case "ang":   return { kind: "scalar", ty: "ang" };
    case "i64":   case "long": return { kind: "scalar", ty: "i64" };
    case "u64":   case "ulong": return { kind: "scalar", ty: "u64" };
  }
  const u = /^u(\d+)$/.exec(tname);
  if (u && +u[1] >= 1 && +u[1] <= 16) return { kind: "scalar", ty: tname };
  const s = /^s(\d+)$/.exec(tname);
  if (s && +s[1] >= 1 && +s[1] <= 16) return { kind: "scalar", ty: tname };
  if (tname === "int" || tname === "i32") return { kind: "scalar", ty: "i64", widened: true };
  if (tname === "uint" || tname === "u32") return { kind: "scalar", ty: "u64", widened: true };
  return { kind: "entity", name: tname };
}

function litInt(n) { return { span: SP0, kind: "lit", data: { text: String(n), litKind: "Int" } }; }
function identE(name, sp) { return { span: sp || SP0, kind: "ident", data: { name } }; }
/** Fold unary-neg-of-literal into a negative literal (TS `-22.5` parses as
 *  unary(lit), but the lowerings want a literal). */
function foldNeg(e) {
  if (e && e.kind === "unary" && e.data.op === "neg" && e.data.expr && e.data.expr.kind === "lit") {
    const t = e.data.expr.data.text;
    return { ...e, kind: "lit", data: { ...e.data.expr.data, text: "-" + t } };
  }
  return e;
}

/** Rewrite bare `this` ident nodes to the auto-bound entity param name
 *  (in-place, used when parseClassMethod injects `(e: Class)`). */
function rewriteThis(body, to) {
  const walk = (x) => {
    if (!x || typeof x !== "object") return;
    if (Array.isArray(x)) { x.forEach(walk); return; }
    if (x.kind === "ident" && x.data && x.data.name === "this") {
      x.data.name = to;
      return;
    }
    for (const k of Object.keys(x)) {
      if (k === "span") continue;
      walk(x[k]);
    }
  };
  walk(body);
}

/** Constant-fold a pure-literal expression (numbers, Math.PI/E, + - * /).
 *  Returns the folded literal token, or null when not foldable. */
function foldConst(e) {
  if (!e) return null;
  if (e.kind === "lit") {
    if (e.data.litKind === "Int") { const v = parseIntLit(e.data.text); return Number.isFinite(v) ? v : null; }
    if (e.data.litKind === "Fix") { const v = parseFloat(e.data.text); return Number.isFinite(v) ? v : null; }
    if (e.data.litKind === "Bool") return e.data.text === "true" ? 1 : 0;
    return null;
  }
  if (e.kind === "raw") {
    // Math.PI / Math.E map to literals — fold their text
    if (/^3\.14$/.test(e.data.text)) return 3.14;
    if (/^2\.72$/.test(e.data.text)) return 2.72;
    return null;
  }
  if (e.kind === "unary" && e.data.op === "neg") {
    const v = foldConst(e.data.expr);
    return v === null ? null : -v;
  }
  if (e.kind === "binary") {
    const a = foldConst(e.data.lhs), b = foldConst(e.data.rhs);
    if (a === null || b === null) return null;
    switch (e.data.op) {
      case "add": return a + b;
      case "sub": return a - b;
      case "mul": return a * b;
      case "div": return b !== 0 ? a / b : null;
      case "mod": return b !== 0 ? a % b : null;
      case "shl": return (a << b);
      case "shr": return (a >> b);
      case "ushr": return (a >>> b);
      case "and": return a & b;
      case "or": return a | b;
      case "xor": return a ^ b;
      default: return null;
    }
  }
  return null;
}

/** A fold result as a global-default literal token. */
function constLit(v) {
  if (Number.isInteger(v)) {
    if (Math.abs(v) < 65536) return { text: String(v), kind: "Int" };
    // wide ints (colors etc.) re-spell as hex — valid for u32/i64 globals
    if (v > 0 && v <= 0xFFFFFFFF) return { text: "0x" + v.toString(16).toUpperCase(), kind: "Int" };
    // v66.1: 64-bit-range integers (DS_K = 400^2*256^2) stay DECIMAL Int —
    // the .lila i64 literal form; never the Q24.8 '.00' spelling (out of
    // fixed range at lex time).
    if (Math.abs(v) <= Number.MAX_SAFE_INTEGER) return { text: String(v), kind: "Int" };
  }
  // Q24.8 literal grid: 2 decimal digits max
  return { text: (Math.round(v * 100) / 100).toFixed(2), kind: "Fix" };
}

/** Parse an int literal honoring 0x hex spelling (the lexer keeps the prefix). */
function parseIntLit(text) {
  if (/^0[xX][0-9a-fA-F]+$/.test(text)) return parseInt(text, 16);
  return parseInt(text, 10);
}

const SUPPORTED_SCALARS = new Set(["fixed","fp","number","float","f32","f64","double","bool","Boolean","boolean","ang","i64","long","u64","ulong","byte","sbyte","short","ushort","u8","u16","s8","s16"]);

/** Best-effort base-name of an expr (for host-assignment labels). */
function exprBase(e) {
  if (!e) return "host";
  if (e.kind === "ident") return e.data.name;
  if (e.kind === "field") return exprBase(e.data.base);
  if (e.kind === "call") return e.data.name;
  return "host";
}
__lila.TsParser = class TsParser {
  constructor(toks) {
    this.toks = toks;
    this.pos = 0;
    this.viol = [];
    this.notes = [];
    this.hostExcluded = [];
    this.game = null;
    this.globals = [];
    this.entities = [];
    this.chans = [];
    this.fns = [];
    this.renderSpec = {
      world: null, layers: [], lighting: null, style: null, render: null,
      keys: [], texts: [], anims: [], sprites: [], sounds: [],
    };
    // ---- Law 5: 3D Scene & Camera Lowering ----
    // When the source uses WebGL/M.* matrix math (M.lookAt, M.persp, gl.drawElements),
    // the transpiler switches to 3D mode and lowers camera → cam3(), draw calls → draw3d().
    // Coordinate convention: WebGL is Y-up, -Z forward; LILA is Z-up, +Y forward.
    // The lowering swaps Y↔Z on all positions and camera params.
    this.renderMode = "2d";      // "2d" | "3d"
    this.cam3 = null;            // { ex, ey, ez, yaw, pitch } — last camera pose
    this.draw3dCalls = [];       // collected static draw3d calls (road, grass, etc.)
    this.meshes = new Map();     // geom name → { name, nVerts, data: [i32,...] }
    this.entityDraw3d = new Map();// entity name → list of { geom, offsetX, offsetY, offsetZ, scaleMul, colorOverride }
    this.enumMembers = new Map();
    this.arrGlobals = new Map();
    this.globalNames = new Set();
    this.classNames = new Set();
    this.arrInits = [];
    this.entityNames = new Set();
    /** module-level globals inferred as Int (candidates for the
     *  float-upgrade pass when later assigned fixed math) */
    this.inferredIntGlobals = new Set();
    /** module-level bindings whose initializers were REJECTED (object
     *  literals, computed values) — calls on them classify as host-surface
     *  (dropped) instead of per-call Law-1 violations. */
    this.hostObjects = new Set();
    // v66.1 POOLS: record-interface arrays as engine parallel arrays.
    // poolName -> { fields: [{name, arr, ty}], n: countGlobal, cap }
    this.pools = new Map();
    this.initHoist = [];   // v66.1: module-scope statements replayed into init()
    // names currently bound as record references (loop vars / params of
    // record type / aliases) -> pool name
    this.poolRefs = new Map();
    // interfaces: name -> [fieldName, ...] (record shapes)
    this.recordIfaces = new Map();
    /** Law 5: detect the matrix library (M = { mul, trans, scale, rotY, lookAt, persp, ... })
     *  and geometry registry (G = { box, cyl, wedge, pyr }) by their field shapes. */
    this.isMatrixLibrary = false;
    this.isGeomRegistry = false;
    /** the class whose method we are inside (for `this`), or null */
    this.methodClass = null;
    this.methodEntityParam = null;
  }

  // ---------------- token plumbing ----------------
  peek() { return this.toks[Math.min(this.pos, this.toks.length - 1)]; }
  peekAt(n) { return this.toks[Math.min(this.pos + n, this.toks.length - 1)]; }
  bump() {
    const t = this.toks[Math.min(this.pos, this.toks.length - 1)];
    if (this.pos < this.toks.length - 1) this.pos += 1;
    return t;
  }
  sp() { const t = this.peek(); return { line: t.line, col: t.col }; }
  atPunct(p) { const t = this.peek(); return t.k === "Punct" && t.p === p; }
  eatPunct(p) { if (this.atPunct(p)) { this.bump(); return true; } return false; }
  expectPunct(p) {
    if (this.eatPunct(p)) return;
    throw new Error(`syntax error at line ${this.peek().line}:${this.peek().col}: expected '${p}', found ${this.tokDesc(this.peek())}`);
  }
  atKw(k) { const t = this.peek(); return t.k === "Ident" && t.s === k; }
  eatKw(k) { if (this.atKw(k)) { this.bump(); return true; } return false; }
  ident() { const t = this.peek(); if (t.k === "Ident") { this.bump(); return t.s; } return null; }
  expectIdent() {
    const v = this.ident();
    if (v === null) throw new Error(`syntax error at line ${this.peek().line}:${this.peek().col}: expected identifier, found ${this.tokDesc(this.peek())}`);
    return v;
  }
  tokDesc(t) {
    if (t.k === "Eof") return "end of file";
    if (t.k === "Punct") return `'${t.p}'`;
    if (t.k === "Str") return "string";
    if (t.k === "Ident") return `identifier \`${t.s}\``;
    return t.k.toLowerCase();
  }
  vi(span, code, msg, hint) { this.viol.push({ span, code, msg, hint }); }
  note(span, from, to) { this.notes.push({ span, from, to }); }
  hostDrop(api, span, replacement) { this.hostExcluded.push({ api, span, replacement }); }

  skipStmt() {
    // bracket-balanced skip: consumes to the `;` at depth 0, or through a
    // balanced block — parens/brackets/braces ALL count so host calls like
    // `canvas.addEventListener('e', (e) => { ... });` skip as one unit
    let depth = 0;
    while (true) {
      const t = this.peek();
      if (t.k === "Eof") return;
      if (t.k === "Punct" && (t.p === "(" || t.p === "[" || t.p === "{")) { depth += 1; this.bump(); continue; }
      if (t.k === "Punct" && (t.p === ")" || t.p === "]" || t.p === "}")) {
        if (depth === 0) return; // the statement belongs to an enclosing scope
        depth -= 1; this.bump();
        if (depth === 0) {
          const n = this.peek();
          // `)` closing a call: a `{` body may follow (if/for/while) — keep going
          if ((t.p === ")" || t.p === "]") && n.k === "Punct" && n.p === "{") continue;
          // statement ended — consume a trailing `;` when present
          if (n.k === "Punct" && n.p === ";") this.bump();
          return;
        }
        continue;
      }
      if (t.k === "Punct" && t.p === ";" && depth === 0) { this.bump(); return; }
      this.bump();
    }
  }
  skipBraces() {
    if (!this.eatPunct("{")) return;
    let depth = 1;
    while (depth > 0) {
      const t = this.peek();
      if (t.k === "Eof") return;
      if (t.k === "Punct" && t.p === "{") { depth += 1; this.bump(); }
      else if (t.k === "Punct" && t.p === "}") { depth -= 1; this.bump(); }
      else this.bump();
    }
  }
  skipBrackets() {
    if (!this.eatPunct("[")) return;
    let depth = 1;
    while (depth > 0) {
      const t = this.peek();
      if (t.k === "Eof") return;
      if (t.k === "Punct" && t.p === "[") { depth += 1; this.bump(); }
      else if (t.k === "Punct" && t.p === "]") { depth -= 1; this.bump(); }
      else this.bump();
    }
  }
  skipGenerics() {
    if (!this.eatPunct("<")) return;
    let depth = 1;
    while (depth > 0 && this.peek().k !== "Eof") {
      const t = this.bump();
      if (t.k === "Punct" && t.p === "<") depth += 1;
      else if (t.k === "Punct" && t.p === ">") depth -= 1;
    }
  }

  // ---------------- top level (resilient: one bad item never stops the survey) ----
  parseTop() {
    while (true) {
      const t = this.peek();
      if (t.k === "Eof") return;
      if (t.k === "Punct" && t.p === ";") { this.bump(); continue; }
      if (t.k !== "Ident") {
        this.vi(this.sp(), "FrontSyntax", `not in the TS surface: ${this.tokDesc(t)}`,
          "the surface is Lila.* config, interface/class/enum decls, functions, module state");
        this.bump();
        continue;
      }
      const start = this.pos;
      try {
        this.parseTopItem();
      } catch (e) {
        // record and skip — a syntax surprise in one item must not stop
        // the survey of the rest of the file
        const m = /line (\d+):(\d+): (.*)$/.exec(e.message || "");
        const sp = m ? { line: +m[1], col: +m[2] } : this.sp();
        const msg = m ? m[3] : String(e.message || e);
        this.viol.push({ span: sp, code: "FrontSyntax", msg, hint: "skipped — the rest of the file is still surveyed" });
        this.pos = Math.max(this.pos, start) ; // ensure progress
        if (this.pos === start) this.bump();
        this.skipStmt();
        this.skipBraces();
      }
    }
  }

  parseTopItem() {
    const t = this.peek();
    const k = t.s;
    if (k === "using" || k === "import" || k === "export" || k === "default" || k === "declare") {
      this.skipStmt();
      if (k === "export") return; // `export function ...` — keep going
      return;
    }
    if (k === "namespace" || k === "module") {
      // namespace blocks are transparent scopes — but bodies contain the
      // same top-level items, so we cannot just skip; record and skip
      const sp = this.sp();
      this.bump();
      while (!this.atPunct("{") && this.peek().k !== "Eof") this.bump();
      this.skipBraces();
      this.vi(sp, "FrontSyntax", `\`${k}\` blocks are not in the deterministic subset`,
        "one flat module per file — qualify names in the identifiers themselves");
      return;
    }
    if (k === "abstract" || k === "sealed") { this.bump(); return; }
    if (k === "class") { this.parseClass(); return; }
    if (k === "interface") { this.parseInterface(); return; }
    if (k === "function") { this.parseFunction(); return; }
    if (k === "async") {
      const sp = this.sp();
      this.bump();
      this.vi(sp, "Law4Systems", "`async` — async semantics have no deterministic lowering",
        "the engine owns the tick; put per-frame code in a plain function called from update()");
      this.skipStmt();
      this.skipBraces();
      return;
    }
    if (k === "type") { this.parseTypeAlias(); return; }
    if (k === "const") {
      const next = this.peekAt(1);
      if (next.k === "Ident" && next.s === "enum") { this.bump(); this.parseEnum(); return; }
      this.parseModuleState("const");
      return;
    }
    if (k === "enum") { this.parseEnum(); return; }
    if (k === "let" || k === "var") { this.parseModuleState(k); return; }
    if (k === "if" || k === "while" || k === "for" || k === "switch" || k === "try") {
      // v66.1: module-level control flow HOISTS into init() — the cart's
      // boot-time pool seeding (the original's initWorld IIFE). Parsed with
      // the normal grammar, queued in source order, replayed in init().
      const sp = this.sp();
      const stmts = this.parseStmt();
      this.initHoist.push(...stmts);
      this.note(sp, `module-level \`${k}\``, "hoisted into init() (v66.1: boot-time seeding)");
      return;
    }
    if (k === "Lila" || k === "lila") { this.parseLilaConfigStmt(); return; }
    this.parseModuleState(null);
  }

  parseTypeAlias() {
    const sp = this.sp();
    this.bump();
    const name = this.ident() || "";
    if (this.atPunct("<")) this.skipGenerics();
    this.expectPunct("=");
    const aliasTok = this.peek();
    if (aliasTok.k === "Ident" && SUPPORTED_SCALARS.has(aliasTok.s)) {
      this.bump();
      this.note(sp, `type ${name} = ${aliasTok.s}`, "type-level alias stripped (scalars erase)");
    } else if (this.atPunct("[")) {
      // Normalization B: Tuple/color scalarization — [number, number, number] → packed u32
      // RGB = [number, number, number] → u32; RGBA = [number, number, number, number] → u32
      // Mat4 = Float32Array → skip (matrix library handles it via Law 5)
      this.skipBrackets();
      // Check if it's a tuple of numbers by looking at what was inside
      // (we already skipped it, so just note the scalarization)
      this.note(sp, `type ${name} = [number, ...]`, `Normalization B: tuple scalarized to packed u32 (RGB → 0xRRGGBB, fields of this type → u32)`);
      this.tupleTypes = this.tupleTypes || new Set();
      this.tupleTypes.add(name);
    } else if (aliasTok.k === "Ident") {
      // Could be: type Mat4 = Float32Array; type RGB = number[]; type GameState = 'MENU' | 'PLAY' | ...
      const target = aliasTok.s;
      this.bump();
      if (target === "Float32Array" || target === "Float64Array" || target === "Array") {
        this.note(sp, `type ${name} = ${target}`, `Normalization B: array type → Law 5 handles via matrix library (M.*) or fixed-capacity arr global`);
      } else if (this.atPunct("|")) {
        // Union type: type GameState = 'MENU' | 'PLAY' | 'PAUSE' | 'OVER' → numeric enum
        this.note(sp, `type ${name} = union`, `Normalization B: union of string literals → numeric enum (0, 1, 2, ...)`);
      } else {
        this.note(sp, `type ${name} = ${target}`, `type-level alias stripped`);
      }
    } else {
      this.vi(sp, "FrontSyntax", `type alias \`${name}\` to a non-scalar shape has no value-level meaning in LILA`,
        "LILA state is scalar fields; alias record shapes via an interface of scalar fields");
    }
    this.skipStmt();
  }

  // ---------------- enum -> globals ----------------
  parseEnum() {
    const sp = this.sp();
    this.bump();
    const name = this.expectIdent();
    this.expectPunct("{");
    let next = 0;
    const seen = [];
    while (!this.atPunct("}")) {
      const member = this.expectIdent();
      let val = next;
      if (this.eatPunct("=")) {
        const t = this.peek();
        if (t.k === "Int") { this.bump(); val = parseInt(t.s, 10); }
        else if (t.k === "Float") { this.bump(); val = parseFloat(t.s); }
        else if (t.k === "Str") {
          this.vi(this.sp(), "FrontSyntax", `string enum member \`${name}.${member}\` — LILA has no runtime strings`,
            "use a numeric enum; strings are compile-time atoms only");
          this.skipStmt();
          if (!this.eatPunct(",")) break;
          continue;
        }
      }
      const gname = `${name}_${member}`;
      this.enumMembers.set(`${name}.${member}`, gname);
      if (!this.globalNames.has(gname)) {
        this.globalNames.add(gname);
        this.globals.push({ name: gname, ty: "u16", arr: null, def: { text: String(val), kind: "Int" }, span: sp });
      }
      seen.push(member);
      next = val + 1;
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct("}");
    this.eatPunct(";");
    this.note(sp, `enum ${name} (${seen.length} members)`, `globals ${name}_A... + E.X -> E_X`);
  }

  /** Skip to the next plausibly-parseable TOP-LEVEL item (balanced), used
   *  by recovery when a module statement is unparseable. */
  skipToTopLevel() {
    const TOP = new Set(["function","class","interface","enum","const","let","var","Lila","lila","export","type","namespace","module","import","using","public","static","async"]);
    let depth = 0;
    while (true) {
      const t = this.peek();
      if (t.k === "Eof") return;
      if (t.k === "Punct" && (t.p === "(" || t.p === "[" || t.p === "{")) { depth += 1; this.bump(); continue; }
      if (t.k === "Punct" && (t.p === ")" || t.p === "]" || t.p === "}")) {
        if (depth === 0) return;
        depth -= 1; this.bump(); continue;
      }
      if (depth === 0) {
        if (t.k === "Punct" && t.p === ";") { this.bump(); return; }
        if (t.k === "Ident" && TOP.has(t.s)) return;
      }
      this.bump();
    }
  }

  // ---------------- Normalization A: Arrow-to-Fn lifting ----------------
  /**
   * Detect `const name = (params) => body` at module scope and lift it to a
   * FnDecl instead of rejecting it as a closure. Top-level arrow functions
   * that don't capture mutable outer locals are just named functions written
   * with const syntax.
   * Returns true if an arrow function was found and lifted.
   */
  tryLiftArrowFn(name, sp) {
    const save = this.pos;
    // Pattern 1: (params) => body   Pattern 2: singleParam => body
    const params = [];
    if (this.atPunct("(")) {
      // Parse parameter list: (a: T, b: T, ...)
      const paramStart = this.pos;
      this.bump(); // consume (
      while (!this.atPunct(")") && this.peek().k !== "Eof") {
        const pname = this.ident();
        if (pname === null) { this.pos = save; return false; }
        // optional type annotation
        if (this.eatPunct(":")) {
          const tname = this.expectIdent();
          if (this.atPunct("<")) this.skipGenerics();
          if (this.atPunct("[")) this.skipBrackets();
        }
        // optional default value
        if (this.eatPunct("=")) {
          try { this.parseExpr(); } catch (e) { this.pos = save; return false; }
        }
        params.push({ name: pname, ty: { kind: "scalar", ty: "fixed" } });
        if (!this.eatPunct(",")) break;
      }
      if (!this.eatPunct(")")) { this.pos = save; return false; }
      // Optional return type annotation: ): RetType =>  OR  ): RetType<T> =>
      if (this.eatPunct(":")) {
        this.expectIdent();
        if (this.atPunct("<")) this.skipGenerics();
        if (this.atPunct("[")) this.skipBrackets();
      }
    } else {
      // single param without parens: x => body  (no type annotation allowed in this form)
      const pname = this.ident();
      if (pname === null) { this.pos = save; return false; }
      // single-param arrows can't have type annotations without parens
      params.push({ name: pname, ty: { kind: "scalar", ty: "fixed" } });
    }
    // Expect =>
    if (!this.atPunct("=>")) { this.pos = save; return false; }
    this.bump(); // consume =>

    // Parse body: either { block } or expression (→ return expr)
    let body;
    if (this.atPunct("{")) {
      body = this.parseBlock();
    } else {
      // expression-bodied arrow: return <expr>;
      try {
        const expr = this.parseExpr();
        // v67 P8: `[a, b, c]` expression body — a tuple-returning lift.
        // Never emit __arrLit (no such fn); lower to per-element tuple
        // globals <name>_0.. and return the tuple site ident.
        if (expr && expr.kind === "call" && expr.data.name === "__arrLit") {
          // v67 P8: tuple-returning lift. Body items are kept ON THE LIFT
          // (consumed by the P8b inline macro at call sites); the lift fn
          // itself is dropped by P5 dead-drop. Mark it.
          this.__tupleLifts = this.__tupleLifts || new Map();
          this.__tupleLifts.set(name, {
            params,
            items: expr.data.args || [],
            retStmt: { span: sp, kind: "return", data: { val: expr } },
          });
          body = [{ span: sp, kind: "return", data: { val: expr } }];
        } else if (body && body.length > 0 && body[body.length - 1].kind === "return"
                   && body[body.length - 1].data && body[body.length - 1].data.val
                   && body[body.length - 1].data.val.kind === "call"
                   && body[body.length - 1].data.val.data
                   && body[body.length - 1].data.val.data.name === "__arrLit") {
          // v67 P8e: BLOCK-bodied tuple lift (pose = (lx,ly,lz) => { ...;
          // return [a,b,c]; }). Lower as an ELEMENT FAMILY: three fns
          // <alias>_e0/_e1/_e2, each the same body but returning element k.
          // Call sites `x = pose(args)` then expand (parseLet) into a
          // localTuple with per-element calls. The block's own writes
          // (captures) are shared stage cells — per-call evaluation order
          // is the JS sequence.
          const retV = body[body.length - 1].data.val;
          const items = retV.data.args || [];
          const base = body.slice(0, body.length - 1);
          for (let k = 0; k < items.length; k++) {
            const ekName = name + "_e" + k;
            const ebody = base.map(st => JSON.parse(JSON.stringify(st)));
            ebody.push({ span: sp, kind: "return", data: { val: JSON.parse(JSON.stringify(items[k])) } });
            this.fns.push({ kind: "Helper", hostName: ekName, lilaName: ekName, params: params.map(pp => ({ ...pp })), body: ebody, span: sp, __liftedArrow: true, __owner: this.curFn || null });
          }
          this.__tupleCallLifts = this.__tupleCallLifts || new Map();
          this.__tupleCallLifts.set(name, { params, items });
          // the ORIGINAL lift fn stays but is dropped by P5 (never called
          // once parseLet expands sites).
        } else {
          body = [{ span: sp, kind: "return", data: { val: expr } }];
        }
      } catch (e) {
        this.pos = save;
        return false;
      }
    }

    // v67 P8e: BLOCK-bodied tuple lift (works for both body forms; the
    // expression form already registered as P8). Three fns <name>_e0/1/2
    // (same body, return element k); parseLet expands call sites into
    // localTuples of per-element calls. The original lift is dropped by P5.
    if (this.__tupleCallLifts === undefined) this.__tupleCallLifts = new Map();
    if (this.__tupleLifts === undefined) this.__tupleLifts = new Map();
    // v67 P8e-composition: `return <other block-lift>(args)` — the lift's
    // value composes the inner lift's tuple; its _e family returns the
    // INNER lift's _e<k> at the same args.
    const __lastVal = body && body.length > 0 && body[body.length - 1].kind === "return" ? body[body.length - 1].data.val : null;
    const __lastCall = __lastVal && __lastVal.kind === "call" ? __lastVal : null;
    const __innerLift = __lastCall && __lastCall.data && this.__tupleCallLifts && this.__tupleCallLifts.has(__lastCall.data.name) ? __lastCall.data.name : null;
    if (body && body.length > 0 && body[body.length - 1].kind === "return"
        && body[body.length - 1].data && body[body.length - 1].data.val
        && body[body.length - 1].data.val.kind === "call"
        && body[body.length - 1].data.val.data
        && body[body.length - 1].data.val.data.name === "__arrLit"
        && !this.__tupleLifts.has(name)) {
      let items = body[body.length - 1].data.val.data.args || [];
      let elemBodies = null;
      if (__innerLift && items.length === 0) {
        // composition: _e<k> body = base + return <inner>_e<k>(call args)
        const innerCall = body[body.length - 1].data.val;
        elemBodies = [0, 1, 2].map(k => {
          const b = body.slice(0, body.length - 1).map(st => JSON.parse(JSON.stringify(st)));
          b.push({ span: sp, kind: "return", data: { val: { span: sp, kind: "call",
            data: { name: __innerLift + "_e" + k, args: (innerCall.data.args || []).map(a => JSON.parse(JSON.stringify(a))), rootName: null, recvName: null } } } });
          return b;
        });
        items = [0, 1, 2];
      }
      const base = body.slice(0, body.length - 1);
      for (let k = 0; k < items.length; k++) {
        const ekName = name + "_e" + k;
        const ebody = elemBodies ? elemBodies[k] : base.map(st => JSON.parse(JSON.stringify(st))).concat([{ span: sp, kind: "return", data: { val: JSON.parse(JSON.stringify(items[k])) } }]);
        this.fns.push({ kind: "Helper", hostName: ekName, lilaName: ekName, params: params.map(pp => ({ ...pp })), body: ebody, span: sp, __liftedArrow: true, __owner: this.curFn || null });
      }
      this.__tupleCallLifts.set(name, { params, items });
    }
    // Determine fn kind: if name is "init"/"update"/"draw", it's a system fn
    let kind = "Helper", lilaName = name;
    const lower = name.toLowerCase();
    if (lower === "init") { kind = "Init"; lilaName = "init"; }
    else if (lower === "update") { kind = params.length === 0 ? "Update0" : "UpdateEnt"; lilaName = "update"; }
    else if (lower === "draw") { kind = params.length === 0 ? "Draw0" : "DrawEnt"; lilaName = "draw"; }

    // Engine caps: helpers <= 3 params
    if (kind === "Helper" && params.length > 3) {
      this.vi(sp, "FrontSyntax", `lifted arrow \`${name}\` takes ${params.length} params — the engine's helpers cap at 3`,
        "pack related params into an entity row, or split the fn");
    }

    this.fns.push({ kind, hostName: name, lilaName, params, body, span: sp, __liftedArrow: true, __owner: this.curFn || null });
    this.__lastLift = { params, body };   // v67 P2: capture walk input
    this.note(sp, `const ${name} = (${params.map(p => p.name).join(", ")}) => ...`,
      `lifted to fn ${lilaName}(${params.map(p => p.name).join(", ")}) — arrow-to-fn normalization (v67: captures staged at the lift site)`);
    return true;
  }

  // ---------------- Normalization C: Host-boundary stripping ----------------
  /**
   * Mark module-level bindings that initialize from known host APIs as
   * HostIgnored. Subsequent references to these bindings are cleanly elided
   * as host-surface exclusions instead of cascading into front_toplevel_residue
   * and law1_mod_computed errors.
   */
  markHostBoundary(name, sp) {
    // Check if the next few tokens contain a known host API call
    const look = this.toks.slice(this.pos, Math.min(this.pos + 8, this.toks.length));
    const src = look.map(t => t.k === "Ident" ? t.s : (t.k === "Punct" ? t.p : (t.k === "Str" ? `"${t.s}"` : ""))).join(" ");
    const isHostInit = /document\.getElementById|getContext\s*\(\s*["']webgl|new\s+AudioContext|requestAnimationFrame|addEventListener|querySelector|getElementById|getBoundingClientRect|getContext/.test(src);
    if (isHostInit) {
      this.note(sp, `module-level \`${name}\``, `host-boundary stripped — references elided as host-surface (no cascade)`);
    }
  }

  // ---------------- module-level state -> globals ----------------
  parseModuleState(kw) {
    const sp = this.sp();
    if (kw) this.bump();
    while (true) {
      const save = this.pos;
      const name = this.ident();
      if (name === null) {
      // v67: multi-declarator module state — `let a = 0, b = 0;` the comma
      // lands here after the first declarator; bump and loop for the next.
      if (this.atPunct(",")) { this.bump(); continue; }
      this.skipStmt(sp); return; }
      // a DECLARATION continues with `:` / `=` / `,` — anything else is a
      // bare expression statement (host call, residue) -> classify it
      if (!this.atPunct(":") && !this.atPunct("=") && !this.atPunct(",") && !this.atPunct(";")) {
        this.pos = save;
        this.classifyModuleStmt(sp);
        return;
      }
      // reserved words reaching here are RECOVERY RESIDUE, not declarations
      if (["else","if","for","while","switch","case","default","return","break","continue","new","typeof","in","of","do","try","catch","finally","await","async","yield"].includes(name)) {
        this.vi(sp, "FrontSyntax", `recovery residue \`${name}\` — the surrounding statement was excluded`, "");
        this.skipToTopLevel();
        return;
      }
      // Law 5: detect matrix library (M) and geometry registry (G) by NAME,
      // before trying to parse the initializer. This avoids the cascade of
      // law1_closure and law1_mod_computed violations from their object
      // literal methods. The M.*/G.* calls in function bodies are intercepted
      // by convertMethodCall and lowered via Law 5.
      if ((name === "M" || name === "G") && (this.atPunct("=") || this.atPunct(":"))) {
        if (name === "M") {
          this.isMatrixLibrary = true;
          this.renderMode = "3d";
          this.hostObjects.add("M");
          this.note(sp, `module-level \`${name}\` (matrix library)`, `Law 5: 3D mode active — M.lookAt→cam3, M.trans/scale/rotY→folded, draw(G.*)→drawq`);
        } else {
          this.isGeomRegistry = true;
          this.renderMode = "3d";
          this.hostObjects.add("G");
          this.note(sp, `module-level \`${name}\` (geometry registry)`, `Law 5: primitives (box/cyl/wedge/pyr) → drawq targets via render #scene + style #toon`);
        }
        this.skipStmt();
        continue;
      }
      let tname = null;
      if (this.eatPunct(":")) {
        tname = this.expectIdent();
        if (this.atPunct("<")) this.skipGenerics();
        if (this.atPunct("[")) { this.skipBrackets(); tname += "[]"; }
      }
      let init = null;
      if (this.eatPunct("=")) {
        // Normalization A: Arrow-to-Fn lifting — `const name = (params) => body`
        // is a top-level named function written with const syntax, not a closure.
        // Lift it straight to a FnDecl instead of rejecting it as law1_closure.
        if (this.tryLiftArrowFn(name, sp)) {
          // v67: top-level lift captures — same treatment as parseLet lifts:
          // frees become <lift>__<name> globals, assigned AT THE LIFT SITE
          // (top-level: hoisted into init()), renamed in the lift body.
          const last = this.__lastLift;
          if (last && last.body) {
            const own = new Set((last.params || []).map(q => q.name));
            const seen = new Set(); const frees = [];
            const walkF = (e) => {
              if (!e || typeof e !== "object") return;
              if (Array.isArray(e)) { e.forEach(walkF); return; }
              if (e.kind === "ident" && !own.has(e.data.name) && !seen.has(e.data.name)) {
                seen.add(e.data.name);
                const nm = e.data.name;
                if (!this.globalNames.has(nm) && !this.hostObjects.has(nm)) frees.push(nm);
              }
              if (e.kind === "call") { (e.data.args || []).forEach(walkF); return; }
              for (const kk of Object.keys(e)) if (kk !== "span") walkF(e[kk]);
            };
            walkF(last.body);
            // v67: over-capture guard — names let-declared INSIDE the lift
            // body are its own locals, not enclosing frees (the raw-arg
            // walk cannot see the decl). Drop them; their decls stay as-is.
            const bodyLets = new Set();
            for (const st of (last.body || [])) {
              if (st && st.kind === "let" && st.data && st.data.name) bodyLets.add(st.data.name);
            }
            for (let qi = frees.length - 1; qi >= 0; qi--) if (bodyLets.has(frees[qi])) frees.splice(qi, 1);
            const lf = this.fns.length && this.fns[this.fns.length - 1];
            const assignStmts = [];
            for (const fr of frees) {
              const g = name + "__" + fr;
              if (!this.globalNames.has(g)) {
                this.globals.push({ name: g, ty: "fixed", arr: null, def: { text: "0", kind: "Fix" }, span: sp });
                this.globalNames.add(g);
                try { if (typeof stageSlotOf === "function" && isStageGlobal(g)) { stageSlotOf(g); STAGE_NAMES.add(g); } } catch (_e) {}
              }
              assignStmts.push({ span: sp, kind: "assign", data: { target: identE(g, sp), op: "set", expr: identE(fr, sp) } });
              if (lf && lf.__liftedArrow && lf.hostName === name) {
                const rn = (e) => {
                  if (!e || typeof e !== "object") return e;
                  if (Array.isArray(e)) return e.map(rn);
                  if (e.kind === "ident" && e.data.name === fr) return identE(g, e.span);
                  for (const kk of Object.keys(e)) if (kk !== "span") e[kk] = rn(e[kk]);
                  return e;
                };
                if (Array.isArray(lf.body)) lf.body = lf.body.map(rn);
              }
            }
            if (assignStmts.length) (this.initHoist = this.initHoist || []).push(...assignStmts);
            this.__lastLift = null;
          }
          this.eatPunct(";");
          continue;
        }
        try {
          init = this.parseExpr();
        } catch (e) {
          // generic arrows / complex initializers — unparseable as a value
          // Law 5: detect the matrix library (M) and geometry registry (G)
          // by name — they're the 3D rendering entry points we lower instead of drop
          if (name === "M") { this.isMatrixLibrary = true; this.renderMode = "3d"; this.note(sp, `module-level \`M\` (matrix library)`, `Law 5: 3D mode active — M.lookAt→cam3, draw(G.*)→draw3d`); }
          if (name === "G") { this.isGeomRegistry = true; this.renderMode = "3d"; this.note(sp, `module-level \`G\` (geometry registry)`, `Law 5: geometry primitives (box/cyl/wedge/pyr) → draw3d mesh targets`); }
          // Normalization C: Host-boundary stripping — mark bindings that init
          // from known host APIs as HostIgnored so references elide cleanly
          this.markHostBoundary(name, sp);
          // v67 P13: numeric computed consts (SOUP_CAP = 3 * 2000) stay as
          // value records for later foldNum consumers (arrGlobal caps).
          const fv = (() => {
            const fn2 = (e) => {
              if (!e) return null;
              if (e.kind === "lit") { const v = parseFloat(e.data.text); return isNaN(v) ? null : v; }
              if (e.kind === "binary") { const a = fn2(e.data.lhs), b = fn2(e.data.rhs);
                if (a === null || b === null) return null;
                if (e.data.op === "add") return a + b; if (e.data.op === "sub") return a - b;
                if (e.data.op === "mul") return a * b; if (e.data.op === "div") return b === 0 ? null : Math.floor(a / b);
                return null; }
              return null; };
            return fn2(init);
          })();
          if (fv !== null) {
            (this.constValues = this.constValues || new Map()).set(name, fv);
          }
          this.hostObjects.add(name);
          this.skipToTopLevel();
          return;
        }
      } else {
        const spec = tname ? __lila.resolveType(tname) : { kind: "scalar", ty: "u16" };
        if (spec.kind === "entity") {
          this.vi(sp, "Law1State", `module-level \`${name}\` has reference type — LILA state is scalar rows`,
            "declare an interface of scalar fields and spawn it, or hold a u16 pool index");
        } else {
          this.declareGlobal(name, spec.ty, { text: "0", kind: "Int" }, sp);
          this.note(sp, `module-level declaration \`${name}\``, `global { ${name}: ${spec.ty} }`);
        }
        if (this.eatPunct(";")) return;
        if (this.eatPunct(",")) continue;
        return;
      }
      // classify the initializer
      init = foldNeg(init);
      if (this.hostDependent(init)) {
        this.vi(sp, "Law2Numbers",
          `module-level \`${name}\` initializes from a HOST value — game state cannot derive from host I/O`,
          "give it a literal init and read the host value inside a system instead");
        this.skipStmt();
        return;
      }
      // ===== v66.1 POOLS: `const x: Rec[] = []` / `= [records...]` =====
      // A pool of record interface Rec lowers to per-field parallel
      // arrays + a u16 count global. JS array semantics are LOWERED per
      // call site (push/splice/length/indexing/for-of) — never re-created.
      const isPoolDecl = (tname || "").endsWith("[]") && this.recordIfaces.has(tname.slice(0, -2));
      const isArrLitInit = init && init.kind === "call" && init.data.name === "__arrLit";
      if (isPoolDecl) {
        const ifaceName = tname.slice(0, -2);
        const fields = this.recordIfaces.get(ifaceName);
        // v67 P6: capacity from source semantics, floor 64. Token scan:
        //  (a) for(k=0;k<N;...){ ... NAME.push(...) ... } -> N * pushes
        //      (dashes: 44 * 2 = 88)
        //  (b) NAME.splice(0, NAME.length - K) -> at least K rows (parts: 240)
        let CAP = 64;
        try {
          const toks = this.toks || [];
          const T = (i) => toks[i];
          const isP = (i, p) => !!(T(i) && T(i).k === "Punct" && T(i).p === p);
          const isI = (i, x) => !!(T(i) && T(i).k === "Ident" && T(i).s === x);
          const intAt = (i) => (T(i) && T(i).k === "Int") ? T(i).s : null;
          let best = 64;
          for (let i = 0; i < toks.length; i++) {
            if (!isI(i, "for") || !isP(i + 1, "(")) continue;
            let d = 0, j = i + 1;
            for (; j < toks.length; j++) {
              if (isP(j, "(")) d++;
              else if (isP(j, ")")) { d--; if (d === 0) break; }
            }
            if (j >= toks.length || !isP(j + 1, "{")) continue;
            let N = -1;
            for (let q = i + 2; q < j; q++) {
              if (isP(q, "<")) { const v = intAt(q + 1); if (v !== null) { N = parseInt(v, 10); break; } }
            }
            if (N < 0) continue;
            let e = j + 1, dd = 0;
            for (; e < toks.length; e++) {
              if (isP(e, "{")) dd++;
              else if (isP(e, "}")) { dd--; if (dd === 0) break; }
            }
            if (e >= toks.length) continue;
            let pushes = 0;
            for (let q = j + 2; q < e; q++) {
              if (isI(q, name) && isP(q + 1, ".") && isI(q + 2, "push") && isP(q + 3, "(")) pushes++;
            }
            if (pushes > 0) best = Math.max(best, N * pushes);
          }
          for (let i = 0; i + 10 < toks.length; i++) {
            if (isI(i, name) && isP(i + 1, ".") && isI(i + 2, "splice") && isP(i + 3, "(") &&
                intAt(i + 4) === "0" && isP(i + 5, ",") &&
                isI(i + 6, name) && isP(i + 7, ".") && isI(i + 8, "length") &&
                isP(i + 9, "-") && intAt(i + 10) !== null) {
              best = Math.max(best, parseInt(intAt(i + 10), 10) + 8);
            }
          }
          CAP = best;
        } catch (_e) { CAP = 64; }
        // register pool: per-field arrays + count
        const pool = { fields: [], n: name + "_n", cap: CAP, iface: ifaceName };
        for (const f of fields) {
          const arrName = name + "_" + f.name;
          this.globals.push({ name: arrName, ty: "fixed", arr: CAP, def: null, span: sp });
          this.arrGlobals.set(arrName, { ty: "fixed", cap: CAP });
          this.globalNames.add(arrName);

          pool.fields.push({ name: f.name, arr: arrName, ty: "fixed" });
        }
        this.globals.push({ name: pool.n, ty: "u16", def: { text: "0", kind: "Int" }, span: sp });
        this.globalNames.add(pool.n);
        this.pools.set(name, pool);
        // v67: EAGER stage registration. Math.* lowering (mapMathCall)
        // pre-renders expression TEXT at parse time; pool arrays only
        // became ST-riders at emit (emitField), so parse-time text baked
        // bare traffic_z[i]. Register slots here — emitField's call is
        // idempotent (same Map, same name -> same slot). The COUNT global
        // rides too: emitted text refers to coins_n directly (value), so
        // keep the NAME resolvable — register as a stage name whose slot
        // expression is the bare ident text (index-arm maps to __ST[slot]).
        for (const f2 of pool.fields) {
          stageSlotOf(f2.arr);
          for (let q = 1; q < CAP; q++) stageSlotOf(f2.arr + "#" + q);
          STAGE_NAMES.add(f2.arr);
        }
        stageSlotOf(pool.n);
        STAGE_NAMES.add(pool.n);
        if (typeof POOLS_EMIT !== "undefined") POOLS_EMIT.set(name, pool);
        this.note(sp, `module-level pool \`${name}\` (${ifaceName})`,
          `parallel arrays ${name}_${fields[0].name}.. + ${name}_n (v66.1 pools)`);
        if (this.eatPunct(";")) return;
        if (this.eatPunct(",")) continue;
        return;
      }
      if (init.kind === "call" && init.data.name === "__arrLit") {
        const items = init.data.args.map(foldNeg);
        init.data.args = items;
        const allInt = items.length > 0 && items.every(e => e && e.kind === "lit" && (e.data.litKind === "Int" || e.data.litKind === "Bool"));
        if (allInt && items.length <= 4096) {
          this.globals.push({ name, ty: "u16", arr: items.length, def: null, span: sp });
          this.arrGlobals.set(name, { ty: "u16", cap: items.length });
          this.globalNames.add(name);
          items.forEach((e, i) => {
            const v = e.data.litKind === "Bool" ? (e.data.text === "true" ? 1 : 0) : (parseInt(e.data.text, 10) || 0);
            this.arrInits.push({ name, idx: i, val: v });
          });
          this.note(sp, `module-level array \`${name}\` (${items.length} values)`, `arr u16[${items.length}] ${name} + init() writes`);
        } else {
          this.vi(sp, "Law3Collections", `module-level array \`${name}\` holds non-literal values — LILA arrays are fixed-capacity`,
            "use literal ints, or initialize the arr global inside init()");
        }
        if (this.eatPunct(";")) return;
        if (this.eatPunct(",")) continue;
        return;
      }
      if (init.kind === "lit") {
        // v66.1: wide color constants (0xRRGGBBAA) inline at use sites —
        // .lila globals cannot hold 32-bit defaults (i64/u64 default to 0)
        const iv0 = parseIntLit(init.data.text);
        if (!tname && init.data.litKind === "Int" && iv0 > 65535 && iv0 <= 0xFFFFFFFF) {
          this.recordConsts = this.recordConsts || new Map();
          this.recordConsts.set(`${name}`, init.data.text);
          this.note(sp, `module-level \`${name}\` (32-bit color)`, `inlined at use sites (v66.1)`);
          if (!this.eatPunct(",")) { this.eatPunct(";"); return; }
          continue;   // next declarator in the multi-const list
        }
        let ty;
        if (tname) {
          const spec = __lila.resolveType(tname);
          if (spec.kind === "entity") {
            this.vi(sp, "Law1State", `module-level \`${name}\` has reference type \`${tname}\``,
              "interfaces/entities are rows; hold scalar state or a u16 pool index");
            this.skipStmt();
            return;
          }
          ty = spec.ty;
        } else {
          if (init.data.litKind === "Fix") ty = "fixed";
          else if (init.data.litKind === "Bool") ty = "bool";
          else {
            // width from VALUE — a 24-bit RGB color is not a u16 (Law 2:
            // numbers keep their width; 0xRRGGBB(A) colors are u32)
            const iv = parseIntLit(init.data.text);
            // v66.1: .lila has no s32; negative ints within fixed's range
            // type as fixed (Q24.8 holds them exactly; -180.00). i64 only
            // beyond 32 bits.
            ty = iv < 0 ? (iv < -2147483648 ? "i64" : "fixed")
               : iv > 0xFFFFFFFF ? "i64"
               : iv > 65535 ? "u32" : "u16";
          }
        }
        this.declareGlobal(name, ty, init.data, sp, true);
        this.note(sp, `module-level state \`${name}\``, `global { ${name}: ${ty} = ${init.data.text} }`);
        if (!this.eatPunct(",")) { this.eatPunct(";"); return; }
        continue;
      }
      // v66.1: `const C = { key: literal, ... }` — a RECORD of constants.
      // Lower each member to its own global <name>_<key>; C.key reads as
      // <name>_<key>. (The cart's palette C.)
      if (init.kind === "call" && init.data.name === "__obj" && init.data.args.length > 0) {
        const pairs = [];
        let allLit = true;
        for (let q = 0; q + 1 < init.data.args.length; q += 2) {
          const k = init.data.args[q].data.name;
          const v = foldNeg(init.data.args[q + 1]);
          const lit = v && v.kind === "lit" ? v : (foldConst(v) !== null ? { kind: "lit", data: { text: String(foldConst(v)), litKind: /\./.test(String(foldConst(v))) ? "Fix" : "Int" } } : null);
          if (!lit) { allLit = false; break; }
          pairs.push([k, lit]);
        }
        if (allLit && pairs.length > 0) {
          // record the mapping: C.grass -> C_grass at field access
          this.recordConsts = this.recordConsts || new Map();
          for (const [k, lit] of pairs) this.recordConsts.set(`${name}.${k}`, lit.data.text);
          this.note(sp, `module-level record \`${name}\``, `const record -> globals ${name}_<key> (v66.1)`);
          if (this.eatPunct(";")) return;
          if (this.eatPunct(",")) continue;
          return;
        }
      }
      // constant-foldable initializer (Math.PI * 2, 3 * 4, 1.5 + 0.25) —
      // evaluated at __lila.transpile time, exactly what a `const` means
      const folded = foldConst(init);
      if (folded !== null) {
        let ty;
        if (tname) {
          const spec0 = __lila.resolveType(tname);
          if (spec0.kind !== "scalar") {
            this.vi(sp, "Law1State", `module-level \`${name}\` has reference type \`${tname}\``, "scalar state only");
            this.skipStmt();
            return;
          }
          ty = spec0.ty;
        } else {
          ty = Number.isInteger(folded) ? (folded < 0 ? (folded < -2147483648 ? "i64" : "fixed") : (folded > 0xFFFFFFFF ? "i64" : (folded > 65535 ? "u32" : "u16"))) : "fixed";
        }
        const def = constLit(folded);
        this.declareGlobal(name, ty, def, sp);
        this.note(sp, `module-level constant \`${name}\``, `global { ${name}: ${ty} = ${def.text} } (constant-folded)`);
        if (this.eatPunct(";")) return;
        if (this.eatPunct(",")) continue;
        return;
      }
      // Law 5: detect the matrix library (M) and geometry registry (G)
      // by name — they're the 3D rendering entry points we lower via Law 5
      if (name === "M") {
        this.isMatrixLibrary = true;
        this.renderMode = "3d";
        this.note(sp, `module-level \`M\` (matrix library)`, `Law 5: 3D mode active — M.lookAt→cam3, M.trans/scale/rotY→folded model matrices, draw(G.*)→drawq(#arch)`);
      }
      if (name === "G") {
        this.isGeomRegistry = true;
        this.renderMode = "3d";
        this.note(sp, `module-level \`G\` (geometry registry)`, `Law 5: geometry primitives (box/cyl/wedge/pyr) → drawq targets via render #scene + style #toon`);
      }
      this.vi(sp, "Law1State",
        `module-level \`${name}\` has a computed initializer — module init order has no deterministic lowering`,
        "move the computation into init() and assign the global there");
      // calls on the rejected binding classify as host-surface (dropped),
      // not per-call Law-1 violations
      this.hostObjects.add(name);
      this.skipStmt();
      return;
    }
  }

  declareGlobal(name, ty, def, sp, inferred = false) {
    if (this.globalNames.has(name)) return;
    this.globalNames.add(name);
    this.globals.push({ name, ty, arr: null, def, span: sp, inferred });
    // v67: EAGER stage slot. Math.* lowering renders expression text at
    // PARSE time; a global's __ST slot was assigned only at emit (emitField)
    // so parse-time text baked the bare name (playerVY). Register here.
    try {
      if (typeof stageSlotOf === "function" && isStageGlobal(name)) {
        stageSlotOf(name);
        STAGE_NAMES.add(name);
      }
    } catch (_e) {}
    const isIntDef = def && (def.kind === "Int" || def.litKind === "Int");
    if (inferred && (ty === "u16" || ty === "s16") && isIntDef) {
      this.inferredIntGlobals.add(name);
    }
  }

  classifyModuleStmt(sp) {
    const t = this.peek();
    // Normalization: if we hit another const/let/var at the top level (from a
    // multi-declaration or after a skip), re-enter parseModuleState for it
    if (t.k === "Ident" && (t.s === "const" || t.s === "let" || t.s === "var")) {
      this.parseModuleState(t.s);
      return;
    }
    // Lila.* config calls at the top level (reached after a skip/multi-decl)
    if (t.k === "Ident" && (t.s === "Lila" || t.s === "lila")) {
      this.parseLilaConfigStmt();
      return;
    }
    // function declarations reached after a skip
    if (t.k === "Ident" && (t.s === "function" || t.s === "interface" || t.s === "class" || t.s === "enum" || t.s === "type")) {
      this.parseTopItem();
      return;
    }
    if (t.k === "Ident" && (__lila.HOST_ROOTS.has(t.s) || t.s === "addEventListener" || t.s === "removeEventListener" ||
                            t.s === "gl" || t.s === "ctx" || t.s === "canvas" || t.s === "cv" || t.s === "AC" || t.s === "actx" ||
                            this.hostObjects.has(t.s))) {
      const replacement = __lila.HOST_ROOTS.has(t.s) ? __lila.HOST_ROOTS.get(t.s)[1]
        : (t.s === "addEventListener" || t.s === "removeEventListener")
          ? "input is Lila.key(\"name\") — declared keys map to the host's arrow/WASD/space bits"
          : (this.hostObjects.has(t.s)
            ? "this module-level object was excluded (reference semantics) — port the helpers as free functions"
            : "the engine owns this surface — express it in a draw()/update() system");
      this.skipStmt();
      this.hostDrop(t.s, sp, replacement);
      return;
    }
    if (t.k !== "Ident") { this.skipStmt(); return; }
    this.vi(sp, "FrontSyntax", `top-level \`${t.s}\` is not in the TS surface`,
      "the surface is: Lila.* config calls, interface/class/enum decls, functions, module state with literal inits");
    this.skipStmt();
  }

  /**
   * Parse a full TYPE ANNOTATION in any of its TS shapes and return the
   * LILA-resolved form:
   *   `T`          -> { spec }
   *   `T[]`        -> { spec, arr: true }
   *   `[A, B, C]`  -> { tuple: true } (reference shape — reported)
   *   `T | null`   -> { spec } (union with null/undefined collapses)
   *   `T | U`     -> { spec } (widened, reported when non-null)
   *   `T<A, B>`    -> { spec } (generic args stripped)
   */
  parseTypeAnnotation(sp) {
    let tname, tuple = false, union = [];
    if (this.atPunct("[")) {
      // tuple type: [A, B, C] — a fixed-shape reference value
      this.skipBrackets();
      tuple = true;
      tname = "u16";
    } else {
      tname = this.expectIdent();
      if (this.atPunct("<")) this.skipGenerics();
    }
    // trailing array marker: T[]
    let arr = false;
    if (this.atPunct("[")) { this.skipBrackets(); arr = true; }
    // union types
    while (this.atPunct("|")) {
      this.bump();
      const u = this.ident() || "null";
      if (this.atPunct("[")) this.skipBrackets();
      union.push(u);
    }
    const spec = __lila.resolveType(tname);
    if (tuple) {
      this.vi(sp, "Law1State", `tuple type — tuples are fixed-shape reference values`,
        "declare a fixed-capacity arr global or separate scalar fields");
    }
    const nullOnly = union.every(u => u === "null" || u === "undefined" || u === "never" || u === "void");
    if (union.length > 0 && !nullOnly) {
      this.note(sp, `union type \`${tname} | ${union.join(" | ")}\``, `collapsed to ${spec.kind === "scalar" ? spec.ty : tname} (LILA has one concrete type per field)`);
    }
    if (union.length > 0 && nullOnly) {
      this.note(sp, `optional type \`${tname} | null\``, `${tname} with a zero default (the zero row IS the null state)`);
    }
    return { spec, arr, tuple, union };
  }

  // ---------------- interface -> entity ----------------
  parseInterface() {
    const sp = this.sp();
    this.bump();
    const name = this.expectIdent();
    this.__ifaceFields = [];
    this.__ifaceName = name;
    if (this.eatPunct("<")) this.skipGenerics();
    if (this.eatKw("extends")) {
      while (this.peek().k !== "Eof" && !(this.peek().k === "Punct" && this.peek().p === "{")) this.bump();
    }
    this.expectPunct("{");
    const fields = [];
    while (!this.atPunct("}")) {
      const t = this.peek();
      if (t.k === "Eof") throw new Error(`syntax error: unterminated interface`);
      if (t.k === "Punct" && t.p === ";") { this.bump(); continue; }
      if (t.k === "Ident" && t.s === "readonly") this.bump();
      const fname = this.expectIdent();
      this.eatPunct("?"); // optional marker
      this.expectPunct(":");
      const ta = this.parseTypeAnnotation(sp);
      let arrCap = ta.arr ? 0 : null;
      let def = null;
      if (this.eatPunct("=")) {
        const lt = this.bump();
        def = { text: lt.s !== undefined ? lt.s : (lt.p || ""), kind: lt.k };
      }
      this.eatPunct(";");
      const spec = ta.spec;
      if (spec.kind === "scalar") {
        if (spec.widened) this.note(this.sp(), `field \`${fname}\` typed \`${spec.ty}\``, `widened from a 32-bit TS int (LILA caps at 16 bits)`);
        fields.push({ name: fname, ty: spec.ty, arr: arrCap, def, span: sp });
      } else {
        this.vi(sp, "Law1State",
          `field \`${fname}\` has reference type \`${spec.name}\` — entities are rows of scalars, not pointers`,
          "store scalar fields directly, or a u16 index into the target pool");
        fields.push({ name: fname, ty: "u16", arr: arrCap, def, span: sp });
      }
    }
    this.expectPunct("}");
    this.entityNames.add(name);
    this.entities.push({ name, role: "entity", cap: 0, fields, span: sp });
    // v66.1: record shape for pools (field name order preserved)
    this.recordIfaces.set(name, fields.map(f => ({ name: f.name, ty: f.ty })));
  }

  // ---------------- class -> entity + helper fns ----------------
  parseClass() {
    const sp = this.sp();
    this.bump();
    const name = this.expectIdent();
    this.classNames.add(name);
    if (this.eatPunct("<")) this.skipGenerics();
    if (this.eatKw("extends") || this.eatKw("implements")) {
      this.vi(sp, "Law1State", `\`class ${name}\` inherits/implements — inheritance is reference semantics`,
        "flatten the fields into one entity; share behavior via helper fns");
      while (this.peek().k !== "Eof" && !(this.peek().k === "Punct" && this.peek().p === "{")) this.bump();
    }
    this.expectPunct("{");
    const fields = [];
    while (!this.atPunct("}")) {
      const t = this.peek();
      if (t.k === "Eof") throw new Error(`syntax error: unterminated class`);
      if (t.k === "Punct" && t.p === ";") { this.bump(); continue; }
      let isStatic = false;
      while (t.k === "Ident" && ["public","private","protected","readonly","static","declare","override","abstract","export"].includes(t.s)) {
        if (t.s === "static") isStatic = true;
        this.bump();
        t.k = this.peek().k; t.s = this.peek().s;
      }
      if (this.atKw("constructor")) {
        this.bump();
        this.skipParens();
        const ctorSp = this.sp();
        this.expectPunct("{");
        while (!this.atPunct("}")) {
          const a = this.peek();
          if (a.k === "Ident" && a.s === "this") {
            this.bump(); this.expectPunct(".");
            const fname = this.expectIdent();
            if (this.eatPunct("=")) {
              const lt = this.bump();
              const existing = fields.find(f => f.name === fname);
              if (existing) existing.def = { text: lt.s !== undefined ? lt.s : (lt.p || ""), kind: lt.k };
              this.eatPunct(";");
              this.note(ctorSp, `constructor default this.${fname}`, `field ${fname} default`);
            } else this.skipStmt();
          } else if (a.k === "Ident" && (a.s === "super" || a.s === "console")) this.skipStmt();
          else this.skipStmt();
        }
        this.expectPunct("}");
        continue;
      }
      if (this.atKw("get") || this.atKw("set")) {
        this.bump();
        this.skipStmt();
        this.skipBraces();
        this.vi(this.sp(), "Law1State", `accessor in class ${name} — properties are reference semantics`,
          "use a scalar field; compute derived values in a helper fn");
        continue;
      }
      // method or field?
      const save = this.pos;
      const mname = this.ident();
      if (mname !== null && (this.atPunct("(") || this.atPunct("<"))) {
        this.pos = save;
        this.parseClassMethod(name, isStatic);
        continue;
      }
      this.pos = save;
      // field
      const fsp = this.sp();
      const fname = this.expectIdent();
      this.eatPunct("?");
      let tname = null;
      if (this.eatPunct(":")) {
        tname = this.expectIdent();
        if (this.atPunct("<")) this.skipGenerics();
        if (this.atPunct("[")) { this.skipBrackets(); tname += "[]"; }
      }
      let def = null;
      if (this.eatPunct("=")) {
        const init = this.parseExpr();
        if (init.kind === "lit") def = init.data;
        else if (this.hostDependent(init)) {
          this.vi(fsp, "Law2Numbers", `field \`${name}.${fname}\` initializes from a HOST value`,
            "use a literal default and set it in init()");
        }
      }
      this.eatPunct(";");
      if (isStatic) {
        if (def) {
          const ty = tname ? ((__lila.resolveType(tname).ty) || "fixed") : (def.litKind === "Fix" ? "fixed" : "u16");
          this.declareGlobal(`${name}_${fname}`, ty, def, fsp);
          this.note(fsp, `static field ${name}.${fname}`, `global { ${name}_${fname} }`);
        }
        continue;
      }
      if (!tname) {
        this.vi(fsp, "Law1State", `field \`${name}.${fname}\` has no type annotation`,
          "annotate with a LILA scalar (fixed, u8, u16, bool, ...)");
        fields.push({ name: fname, ty: "fixed", arr: null, def, span: fsp });
        continue;
      }
      const spec = __lila.resolveType(tname);
      if (spec.kind === "scalar") {
        fields.push({ name: fname, ty: spec.ty, arr: null, def, span: fsp });
      } else {
        this.vi(fsp, "Law1State", `field \`${name}.${fname}\` has reference type \`${tname}\``,
          "hold a u16 pool index instead");
        fields.push({ name: fname, ty: "u16", arr: null, def, span: fsp });
      }
    }
    this.expectPunct("}");
    this.entityNames.add(name);
    this.entities.push({ name, role: "entity", cap: 0, fields, span: sp });
    this.note(sp, `class ${name} (${fields.length} scalar fields)`, `entity ${name} { ... }`);
  }

  skipParens() {
    if (!this.eatPunct("(")) return;
    let depth = 1;
    while (depth > 0 && this.peek().k !== "Eof") {
      const t = this.bump();
      if (t.k === "Punct" && t.p === "(") depth += 1;
      else if (t.k === "Punct" && t.p === ")") depth -= 1;
    }
  }

  parseClassMethod(className, isStatic) {
    const sp = this.sp();
    while (this.atKw("public") || this.atKw("private") || this.atKw("protected") ||
           this.atKw("readonly") || this.atKw("static") || this.atKw("override") || this.atKw("abstract") || this.atKw("async")) {
      if (this.atKw("static")) isStatic = true;
      this.bump();
    }
    const name = this.expectIdent();
    if (this.atPunct("<")) this.skipGenerics();
    this.expectPunct("(");
    const params = [];
    while (!this.atPunct(")")) {
      const psp = this.sp();
      const pname = this.expectIdent();
      this.eatPunct("?");
      this.expectPunct(":");
      const tname = this.expectIdent();
      if (this.atPunct("<")) this.skipGenerics();
      if (this.atPunct("[")) this.skipBrackets();
      const spec = __lila.resolveType(tname);
      let ty;
      if (spec.kind === "scalar") ty = { kind: "scalar", ty: spec.ty };
      else if (spec.kind === "entity") ty = { kind: "entity", name: spec.name };
      else ty = { kind: "scalar", ty: "fixed" };
      params.push({ name: pname, ty });
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct(")");
    if (this.eatPunct(":")) {
      const rt = this.expectIdent();
      if (this.atPunct("<")) this.skipGenerics();
      if (this.atPunct("[")) this.skipBrackets();
      const spec = __lila.resolveType(rt);
      if (spec.kind === "entity") {
        this.vi(sp, "Law1State", `method \`${name}\` returns reference type \`${rt}\``,
          "return a scalar or a u16 pool index");
      }
    }
    // `this` inside a non-static method binds to the first entity param;
    // when the method has NO entity param but uses `this`, AUTO-BIND by
    // injecting `(e: ClassName)` — the lowering a real TS class deserves
    const entParam = isStatic ? null : (params.find(p => p.ty.kind === "entity") || null);
    this.methodClass = className;
    this.methodEntityParam = entParam ? entParam.name : null;
    const body = this.parseBlock();
    this.methodClass = null;
    this.methodEntityParam = null;
    let effectiveParams = params;
    if (!isStatic && !entParam && this.bodyUsesThis(body)) {
      effectiveParams = [{ name: "e", ty: { kind: "entity", name: className } }, ...params];
      rewriteThis(body, "e");
      this.note(sp, `method ${className}.${name}() uses this`, `auto-bound: fn ${className}_${name}(e: ${className}) — this -> e`);
    }
    const hostName = `${className}_${name}`;
    const lower = name.toLowerCase();
    let kind = "Helper", lilaName = hostName;
    const hasEnt = effectiveParams.some(p => p.ty.kind === "entity");
    if (!isStatic && hasEnt) {
      if (lower === "init" || lower === "start") { kind = "Init"; lilaName = "init"; }
      else if (lower === "update") { kind = "UpdateEnt"; lilaName = "update"; }
      else if (lower === "draw")   { kind = "DrawEnt"; lilaName = "draw"; }
    }
    this.fns.push({ kind, hostName, lilaName, params: effectiveParams, body, span: sp });
    this.note(sp, `method ${className}.${name}`, `fn ${lilaName}(...)` + (hasEnt ? ` (this -> ${effectiveParams.find(p => p.ty.kind === "entity").name})` : ""));
  }

  /** Does the body reference `this`? (a scan over ident nodes) */
  bodyUsesThis(body) {
    let found = false;
    const scan = (x) => {
      if (found || !x || typeof x !== "object") return;
      if (Array.isArray(x)) { x.forEach(scan); return; }
      if (x.kind === "ident" && x.data && x.data.name === "this") { found = true; return; }
      for (const k of Object.keys(x)) {
        if (k === "span") continue;
        scan(x[k]);
      }
    };
    scan(body);
    return found;
  }

  // ---------------- functions ----------------
  parseFunction() {
    const sp = this.sp();
    this.bump();
    const name = this.expectIdent();
    if (this.atPunct("<")) this.skipGenerics();
    this.expectPunct("(");
    const params = this.parseParams();
    this.expectPunct(")");
    if (this.eatPunct(":")) {
      const rt = this.expectIdent();
      if (this.atPunct("<")) this.skipGenerics();
      if (this.atPunct("[")) { this.skipBrackets(); }
      while (this.eatPunct("|")) { const ut = this.expectIdent(); if (this.atPunct("<")) this.skipGenerics(); if (this.atPunct("[")) this.skipBrackets(); }
      // v66.1: return annotations are TYPE-LEVEL only:
      //   `: void`/`: undefined` — fn returns nothing (no lowering needed)
      //   `: number` — a valued helper (already handled by emit)
      //   `: TrafficE` (a record) — JS chaining sugar; the value rides a
      //     record that is ALREADY an engine row. Legal: the fn lowers
      //     unchanged; `return t;` on a record is the identity chain.
      const spec = __lila.resolveType(rt);
      if (spec.kind === "entity") {
        this.note(sp, `function \`${name}\` returns record \`${rt}\``,
          "chaining sugar: the record is a row; the fn lowers unchanged (v66.1)");
      }
      this.retType = spec.kind === "scalar" ? spec.ty : null;
    }
    // v66.1: record-typed params are POOL indices — bind the name to the
    // pool of that interface for the body's field routing. One pool per
    // interface (the cart's model); bind the FIRST pool of that iface.
    const __savedRefs = [];
    for (const pp of params) {
      if (pp.ty.kind === "entity" && this.recordIfaces.has(pp.ty.name)) {
        for (const [pn, pool] of this.pools) {
          if (pool.iface === pp.ty.name && !this.poolRefs.has(pp.name)) {
            this.poolRefs.set(pp.name, pn);
            __savedRefs.push(pp.name);
            break;
          }
        }
      }
    }
    const __prevFn = this.curFn || null;
    this.curFn = name;
    // v67 P2: this fn's FN-TYPED param names (pose) — excluded from lift
    // capture globals; a fn name must never ride a global.
    this.__fnParamNames = params.filter(pp => pp.ty && pp.ty.kind === "fn").map(pp => pp.name);
    this.__prevFnParamNames = __prevFn ? null : null;
    // v66.1: tuple params: a[0] in the body -> <fn>__a_0 (localTuples entry)
    const __tupleRegs = [];
    for (const pp of params) if (pp.ty.kind === "tupleArr") {
      this.localTuples = this.localTuples || new Map();
      this.localTuples.set(pp.name, { site: `${name}__${pp.name}`, items: [litInt(0), litInt(0), litInt(0)], tupleParam: true });
      __tupleRegs.push(pp.name);
    }
    const __aliasBase = (this.__aliasStack || []).length;
    const body = this.parseBlock();
    this.curFn = __prevFn;
    this.__fnParamNames = null;
    for (const rn of __tupleRegs) this.localTuples.delete(rn);
    for (const rn of __savedRefs) this.poolRefs.delete(rn);
    // v66.1: drop this fn's local-arrow aliases at scope exit
    if (this.__aliasStack) {
      while (this.__aliasStack.length > __aliasBase) {
        const e = this.__aliasStack.pop();
        if (e.saved === undefined) this.fnAliases.delete(e.name);
        else this.fnAliases.set(e.name, e.saved);
      }
    }
    this.upgradeLocals(body);
    this.pushFn(name, params, body, sp);
  }

  parseParams() {
    const params = [];
    while (!this.atPunct(")")) {
      const psp = this.sp();
      const pname = this.expectIdent();
      this.eatPunct("?");
      // v66.1: the annotation is OPTIONAL — `function f(a, b)` is real TS.
      // Unions `: number | undefined` lower to the base scalar; `|` arms
      // after the first are skipped (undefined is the 0 row).
      if (this.eatPunct(":")) {
        // v66.1: function-typed param `pose: (x: number, y: number, z: number) => number[]`
        // — consume the whole fn type; the param becomes an FN marker. The
        // callee is SPECIALIZED per closure at its call sites (finalize).
        if (this.atPunct("(")) {
          this.skipParens();                       // the param list of the fn type
          if (this.eatPunct("=>")) {
            // return type: ident, ident[], or (nested) — consume
            if (this.atPunct("(")) this.skipParens();
            else { const rt = this.expectIdent(); if (this.atPunct("<")) this.skipGenerics(); if (this.atPunct("[")) this.skipBrackets(); }
          }
          this.note(psp, `param \`${pname}\` (fn type)`, "specialized per closure at call sites (v66.1)");
          params.push({ name: pname, ty: { kind: "fn" } });
          if (!this.eatPunct(",")) break;
          continue;
        }
        let tname = this.expectIdent();
        if (this.atPunct("<")) this.skipGenerics();
        if (this.atPunct("[")) { this.skipBrackets(); tname += "[]"; }
        while (this.eatPunct("|")) {         // union tail (types stripped)
          const ut = this.expectIdent();
          if (this.atPunct("<")) this.skipGenerics();
          if (this.atPunct("[")) this.skipBrackets();
          this.note(psp, `union \`${tname} | ${ut}\``,
            `lowered to \`${__lila.resolveType(tname).kind === "scalar" ? __lila.resolveType(tname).ty : tname}\` — undefined/null are the zero row (v66.1)`);
        }
        const spec = __lila.resolveType(tname);
        let ty;
        if (spec.kind === "scalar") ty = { kind: "scalar", ty: spec.ty };
        else if (tname.endsWith("[]")) {
          // v66.1: number[] params are TUPLE params: 3 element stage globals
          ty = { kind: "tupleArr" };
        }
        else if (spec.kind === "entity") ty = { kind: "entity", name: spec.name };
        else {
          this.vi(psp, "FrontSyntax", `parameter type \`${tname}\` is not a LILA scalar`,
            "params are entity references or LILA scalar types");
          ty = { kind: "scalar", ty: "fixed" };
        }
        params.push({ name: pname, ty });
      } else {
        // un-annotated param: scalar fixed (TS number); entity params come
        // annotated, so un-annotated is always the number case
        params.push({ name: pname, ty: { kind: "scalar", ty: "fixed" } });
      }
      if (!this.eatPunct(",")) break;
    }
    return params;
  }

  pushFn(hostName, params, body, sp) {
    const lower = hostName.toLowerCase();
    const ent = params.find(p => p.ty.kind === "entity");
    let kind, lilaName;
    if (lower === "init" || lower === "start") { kind = "Init"; lilaName = "init"; }
    else if (lower === "update") { kind = ent ? "UpdateEnt" : "Update0"; lilaName = "update"; }
    else if (lower === "draw")   { kind = ent ? "DrawEnt" : "Draw0"; lilaName = "draw"; }
    else { kind = "Helper"; lilaName = hostName; }
    // v66.1: helpers over 3 params STAGE the rest through globals
    // <fn>__<param> — call sites assign the stage globals first (JS arg
    // evaluation order, left to right), then call with the first 3.
    // FN-typed params (pose) NEVER ride the decl — the callee is
    // specialized per closure; they are dropped here.
    // v66.1: tuple (number[]) params -> 3 element stage globals
    const tupleParams = params.filter(pp => pp.ty.kind === "tupleArr");
    if (tupleParams.length > 0) {
      this.tupleParamFns = this.tupleParamFns || new Map();
      const tp = tupleParams.map(pp => ({
        name: pp.name,
        elems: [0, 1, 2].map(k => ({ k, global: `${hostName}__${pp.name}_${k}` }))
      }));
      this.tupleParamFns.set(hostName, tp);
      for (const t of tp) for (const e of t.elems) {
        this.declareGlobal(e.global, "fixed", { text: "0", kind: "Fix" }, sp);
        this.globalNames.add(e.global);
      }
    }
    const fnParams = params.filter(pp => pp.ty.kind === "fn").map(pp => pp.name);
    if (fnParams.length > 0) {
      this.fnParamFns = this.fnParamFns || new Map();
      this.fnParamFns.set(hostName, fnParams);
    }
    const scalarParams = params.filter(pp => pp.ty.kind !== "fn");
    if (kind === "Helper" && scalarParams.length > 3) {
      this.stagedFns = this.stagedFns || new Map();
      const real = scalarParams.slice(0, 3);
      const staged = scalarParams.slice(3).map(pp => ({ name: pp.name, global: `${hostName}__${pp.name}` }));
      this.stagedFns.set(hostName, { real, staged });
      for (const st of staged) {
        this.declareGlobal(st.global, "fixed", { text: "0", kind: "Fix" }, sp);
        this.globalNames.add(st.global);
      }
      this.note(sp, `helper \`${hostName}\` (${params.length} params)`,
        `first 3 are real params; ${staged.map(x => x.name).join(", ")} ride globals ${hostName}__<name> (v66.1)`);
      // v67 P4: rename the staged names to their globals in the BODY
      // (sx -> emitAt__sx at every use); the decl emits 3 params.
      const body2 = body;
      const ren = (e) => {
        if (!e || typeof e !== "object") return e;
        if (Array.isArray(e)) return e.map(ren);
        if (e.kind === "ident") {
          const hit = staged.find(x => x.name === e.data.name);
          if (hit) return identE(hit.global, e.span);
          return e;
        }
        if (e.kind === "raw" && e.data && typeof e.data.text === "string") {
          for (const x of staged) {
            e.data.text = e.data.text.replace(new RegExp("\\b" + x.name.replace(/[$]/g, "\\$") + "\\b", "g"), x.global);
          }
        }
        for (const kk of Object.keys(e)) if (kk !== "span") e[kk] = ren(e[kk]);
        return e;
      };
      if (Array.isArray(body2)) body2.forEach(ren);
      this.fns.push({ kind, hostName, lilaName, params: real, body: body2, span: sp });
      return;
    }
    if ((kind === "UpdateEnt" || kind === "DrawEnt") && params.length !== 1) {
      this.vi(sp, "FrontSyntax", `${kind === "UpdateEnt" ? "update" : "draw"}(e: T) systems take exactly one entity param`,
        "one system per entity type; extra scalars become globals");
    }
    this.fns.push({ kind, hostName, lilaName, params: params.filter(pp => pp.ty.kind !== "fn" && pp.ty.kind !== "tupleArr"), body, span: sp });
  }

  // ---------------- statements ----------------
  parseBlock() {
    this.expectPunct("{");
    // v67 P1b: alias stack snapshot — lifts declared in this block go out
    // of scope at its closing brace (branch-local pose).
    const __ab = (this.__aliasStack || []).length;
    const out = [];
    while (!this.atPunct("}")) {
      const t = this.peek();
      if (t.k === "Eof") throw new Error(`syntax error at line ${t.line}:${t.col}: unterminated block`);
      // STATEMENT-LEVEL RESILIENCE: an error in one statement records a
      // violation and skips to the statement boundary — the survey of the
      // REST of the function continues (errors never cascade out of a body)
      const start = this.pos;
      try {
        out.push(...this.parseStmt());
      } catch (e) {
        const m = /line (\d+):(\d+): (.*)$/.exec(e.message || "");
        this.viol.push({ span: m ? { line: +m[1], col: +m[2] } : this.sp(), code: "FrontSyntax", msg: m ? m[3] : String(e.message || e), hint: "skipped — the rest of the body is still surveyed" });
        if (this.pos === start) this.bump();
        this.skipStmt();
      }
    }
    this.expectPunct("}");
    if (this.__aliasStack) {
      while (this.__aliasStack.length > __ab) {
        const e = this.__aliasStack.pop();
        if (e.saved === undefined) this.fnAliases.delete(e.name);
        else this.fnAliases.set(e.name, e.saved);
      }
    }
    return out;
  }

  parseStmt() {
    const sp = this.sp();
    const t = this.peek();
    if (t.k === "Ident") {
      const k = t.s;
      if (k === "let" || k === "const" || k === "var") return this.parseLet(sp);   // v66.1: returns an array of decls
      if (k === "if") return [this.parseIf(sp)];
      if (k === "else") throw new Error(`syntax error at line ${t.line}:${t.col}: \`else\` without a preceding \`if\``);
      if (k === "while") return [this.parseWhile(sp)];
      if (k === "for") return this.parseFor(sp);
      if (k === "do") return this.parseDoWhile(sp);
      if (k === "switch") return [this.parseSwitch(sp)];
      if (k === "return") {
        this.bump();
        let val = null;
        if (!this.atPunct(";")) val = this.parseExpr();
        this.expectPunct(";");
        return [{ span: sp, kind: "return", data: { val } }];
      }
      if (k === "break" || k === "continue") {
        this.bump(); this.expectPunct(";");
        return [{ span: sp, kind: k }];
      }
      if (k === "async" || k === "await") {
        this.bump();
        this.vi(sp, "Law4Systems", `\`${k}\` — async semantics have no deterministic lowering`,
          "the engine owns the tick; call plain functions from update()");
        this.skipStmt();
        return [{ span: sp, kind: "comment", data: { text: `host surface: ${k} excluded` } }];
      }
      if (k === "try" || k === "throw" || k === "catch" || k === "finally") {
        this.skipStmt();
        this.skipBraces();
        return [{ span: sp, kind: "comment", data: { text: `host surface: ${k} excluded` } }];
      }
      if (k === "debugger") { this.skipStmt(); return [{ span: sp, kind: "comment", data: { text: "debugger excluded" } }]; }
    }
    return this.parseExprOrSpecial(sp);
  }

  parseLet(sp) {
    // v66.1: full multi-declarator form — `let a = 1, b = 2;` lowers to
    // TWO let stmts; `let a;` (no init) lowers to `let a = 0;` (the cart
    // declares-then-assigns; the zero row is JS undefined pre-assignment).
    this.bump();
    const decls = [];
    while (true) {
      const name = this.expectIdent();
      let ty = null;
      if (this.eatPunct(":")) {
        const tname = this.expectIdent();
        if (this.atPunct("<")) this.skipGenerics();
        if (this.atPunct("[")) this.skipBrackets();
        while (this.eatPunct("|")) { const ut = this.expectIdent(); if (this.atPunct("<")) this.skipGenerics(); if (this.atPunct("[")) this.skipBrackets(); }
        const spec = __lila.resolveType(tname);
        if (spec.kind === "scalar") ty = spec.ty;
        else ty = null;   // record types: inference, no violation
      }
      if (!this.eatPunct("=")) {
        decls.push({ span: sp, kind: "let", data: { name, ty, expr: litInt(0) } });
      } else if ((this.atPunct("(")) || (this.peek().k === "Ident" && this.peekAt(1) && this.peekAt(1).k === "Punct" && this.peekAt(1).p === "=>")) {
        // v66.1: LOCAL ARROW LIFT — `const f = (a,b) => E` becomes a helper
        // <enclosing>_<f>; the name aliases for the rest of this fn body.
        // v67 P1: per-fn lift counter — same-name lifts in one fn
        // (pose per branch) become <fn>_pose, <fn>_pose2, <fn>_pose3.
        this.__liftN = this.__liftN || new Map();
        const __k = `${this.curFn || ""}|${name}`;
        const __seq = (this.__liftN.get(__k) || 0) + 1;
        this.__liftN.set(__k, __seq);
        const alias = this.curFn ? `${this.curFn}_${name}${__seq > 1 ? __seq : ""}` : `${name}${__seq > 1 ? __seq : ""}`;
        const savedAlias = this.fnAliases ? this.fnAliases.get(name) : undefined;
        if (this.tryLiftArrowFn(alias, sp)) {
          if (!this.fnAliases) this.fnAliases = new Map();
          this.fnAliases.set(name, alias);
          this.localLifts = this.localLifts || [];
          this.localLifts.push({ scope: this.curFn, name, alias });
          (this.__aliasStack = this.__aliasStack || []).push({ name, saved: savedAlias });
          // v67 P2: lift-site capture block. Frees that are neither
          // globals, tuple locals, nor the enclosing fn's FN-TYPED PARAMS
          // (a fn name must never ride a global) become <lift>__<name>
          // globals, assigned here (values in lexical scope), renamed in
          // the lift body. The lift becomes self-contained.
          const last = this.__lastLift;
          if (last && last.body) {
            const own = new Set((last.params || []).map(q => q.name));
            const excl = new Set(this.__fnParamNames || []);
            if (this.localTuples) for (const tn of this.localTuples.keys()) excl.add(tn);
            const seen = new Set();
            const frees = [];
            const walkF = (e) => {
              if (!e || typeof e !== "object") return;
              if (Array.isArray(e)) { e.forEach(walkF); return; }
              if (e.kind === "ident" && !own.has(e.data.name) && !seen.has(e.data.name)) {
                seen.add(e.data.name);
                const nm = e.data.name;
                if (!excl.has(nm) && !this.globalNames.has(nm) && !this.hostObjects.has(nm)) frees.push(nm);
              }
              // v67: raw Math nodes carry __rawArgs (original arg ASTs) —
              // their ident children are frees trapped in pre-rendered text.
              if (e.__rawArgs) { e.__rawArgs.forEach(walkF); return; }
              if (e.kind === "call") { (e.data.args || []).forEach(walkF); return; }
              for (const kk of Object.keys(e)) if (kk !== "span" && kk !== "__rawArgs") walkF(e[kk]);
            };
            walkF(last.body);
            // v67: over-capture guard — names let-declared INSIDE the lift
            // body are its own locals, not enclosing frees (the raw-arg
            // walk cannot see the decl). Drop them; their decls stay as-is.
            const bodyLets = new Set();
            for (const st of (last.body || [])) {
              if (st && st.kind === "let" && st.data && st.data.name) bodyLets.add(st.data.name);
            }
            for (let qi = frees.length - 1; qi >= 0; qi--) if (bodyLets.has(frees[qi])) frees.splice(qi, 1);
            const lf = this.fns.length && this.fns[this.fns.length - 1];
            for (const fr of frees) {
              const g = `${alias}__${fr}`;
              if (!this.globalNames.has(g)) {
                this.globals.push({ name: g, ty: "fixed", def: { text: "0", kind: "Fix" }, span: sp });
                this.globalNames.add(g);
              }
              decls.push({ span: sp, kind: "assign", data: { target: identE(g, sp), op: "set", expr: identE(fr, sp) } });
              if (lf && lf.__liftedArrow && lf.hostName === alias) {
                const rn = (e) => {
                  if (!e || typeof e !== "object") return e;
                  if (Array.isArray(e)) return e.map(rn);
                  if (e.kind === "ident" && e.data.name === fr) return identE(g, e.span);
                  if (e.kind === "raw" && e.data && typeof e.data.text === "string") {
                    e.data.text = e.data.text.replace(new RegExp("\\b" + fr.replace(/[$]/g, "\\$") + "\\b", "g"), g);
                  }
                  for (const kk of Object.keys(e)) if (kk !== "span") e[kk] = rn(e[kk]);
                  return e;
                };
                if (Array.isArray(lf.body)) lf.body = lf.body.map(rn);
                // v67 P8e2: element-family fns (<alias>_e0/1/2) share the
                // same body text — rename them too so their captures read
                // the staged cells (drawTraffic_pose__x), not bare names.
                for (const ef of this.fns) {
                  if (ef.__liftedArrow && new RegExp('^' + alias.replace(/[$]/g, '\\$') + '_e[012]$').test(ef.hostName)) {
                    if (Array.isArray(ef.body)) ef.body = ef.body.map(rn);
                  }
                }
              }
            }
            this.__lastLift = null;
          }
          if (!this.eatPunct(",")) { this.expectPunct(";"); return decls; }
          continue;
        }
        // not an arrow — parse as a normal initializer
        const expr0 = foldNeg(this.parseExpr());
        this.checkPostfixFree(expr0, sp);
        // v67: pool-ref inheritance — `let car = t` (t a pool ref / record
        // param) binds car to the same pool so car.f routes to pool_f[car].
        // Index form `const p = parts[i]`: the index node's base names the
        // pool; bind p to it (the emitted `let p = i` handle + p.f routing).
        if (expr0.kind === "ident" && this.poolRefs.has(expr0.data.name) && !this.poolRefs.has(name)) {
          this.poolRefs.set(name, this.poolRefs.get(expr0.data.name));
          (this.__localPoolRefs = this.__localPoolRefs || []).push(name);
        }
        if (expr0.kind === "index" && expr0.data.base && expr0.data.base.kind === "ident"
            && this.pools.has(expr0.data.base.data.name) && !this.poolRefs.has(name)) {
          this.poolRefs.set(name, expr0.data.base.data.name);
          (this.__localPoolRefs = this.__localPoolRefs || []).push(name);
        }
        if (expr0.kind === "call" && expr0.data.name === "__obj") {
          this.vi(sp, "Law3Collections", `local array \`${name}\` — LILA arrays are fixed-capacity globals`,
            `declare Lila.arrGlobal("${name}", ${expr0.data.args.length}) or write the cells by index`);
        } else {
          decls.push({ span: sp, kind: "let", data: { name, ty, expr: expr0 } });
        }
        if (!this.eatPunct(",")) { this.expectPunct(";"); return decls; }
        continue;
      } else {
        const expr = foldNeg(this.parseExpr());
        while (this.atKw("as")) {
          this.bump();
          const castT = this.expectIdent();
          if (this.atPunct("[")) this.skipBrackets();
        }
        this.checkPostfixFree(expr, sp);
        // v67: pool-ref inheritance (FINAL else — where `const car = t`
        // actually lands: the else-if only handles arrow forms). Bind car
        // to t's pool so car.f routes to pool_f[car] through this block.
        // Index form `const p = parts[i]`: bind p to the pool named by the
        // index base (p.f -> parts_f[p]).
        if (expr.kind === "ident" && this.poolRefs.has(expr.data.name) && !this.poolRefs.has(name)) {
          this.poolRefs.set(name, this.poolRefs.get(expr.data.name));
          (this.__localPoolRefs = this.__localPoolRefs || []).push(name);
        }
        if (expr.kind === "index" && expr.data.base && expr.data.base.kind === "ident"
            && this.pools.has(expr.data.base.data.name) && !this.poolRefs.has(name)) {
          this.poolRefs.set(name, expr.data.base.data.name);
          (this.__localPoolRefs = this.__localPoolRefs || []).push(name);
        }
        if (this.hostDependent(expr)) {
          this.vi(sp, "Law2Numbers", `local \`${name}\` derives from a HOST value`,
            "replace the host read with a LILA API call (Lila.key, Lila.rand, ...)");
        }
        if (expr.kind === "atomRef") {
          this.vi(sp, "Law1State", `local \`${name}\` holds a runtime string — strings are compile-time atoms`,
            "strings only name atoms: Lila.key(\"left\"), Lila.draw(\"car\", ...)");
        }
        // v67 P8e: `x = pose(args)` where pose is a BLOCK-bodied tuple
        // lift — expand into a localTuple whose items are per-element
        // calls <pose>_e<k>(args). rewriteTupleArgs then stages element
        // globals at consumers (setW reads a[0..2]).
        let __p8eExpr = expr;
        // v67 P10: ARR-SELECT LOCAL. `const arr = sf === 0 ? MESH0 : sf === 1
        // ? MESH1 : MESH2` — the engine cannot select arrs by name at
        // runtime; register the local as an alias: arr[o] writes and
        // draw3d(arr,...) emit as per-arm guarded statements.
        if (expr && expr.kind === "ternary") {
          const isMeshIdent = (n) => n && n.kind === "ident" && /^MESH[012]$/.test(n.data.name);
          const flatArms = []; const flatConds = [];
          const walkT = (n, cond) => {
            if (isMeshIdent(n)) { flatArms.push(n.data.name); flatConds.push(cond); return; }
            if (n && n.kind === "ternary") { walkT(n.data.then, n.data.cond); walkT(n.data.els, null); return; }
            flatArms.push(null); flatConds.push(null);
          };
          walkT(expr.data.then, expr.data.cond); walkT(expr.data.els, null);
          if (flatArms.length === 3 && flatArms.every(x => /^MESH[012]$/.test(x||""))) {
            (this.arrAliases = this.arrAliases || new Map()).set(name, { sel: expr.data.cond, meshes: flatArms, conds: flatConds });
            if (!this.eatPunct(",")) { this.expectPunct(";"); return decls; }
            continue;
          }
        }
        if (expr.kind === "call" && this.__tupleCallLifts && this.__tupleCallLifts.has(expr.data.name)) {
          const tl = this.__tupleCallLifts.get(expr.data.name);
          const cargs = expr.data.args || [];
          const elemCalls = tl.items.map((_, k) => ({ span: sp, kind: "call",
            data: { name: expr.data.name + "_e" + k, args: cargs.map(a => JSON.parse(JSON.stringify(a))), rootName: null, recvName: null } }));
          __p8eExpr = { span: sp, kind: "call", data: { name: "__arrLit", args: elemCalls, rootName: null, recvName: null } };
        }
        let __p8eDone = false;
        if (__p8eExpr !== expr) {
          // lower as localTuple (the tuple branch's work, inlined): element
          // globals <fn>_<name>_0.. assigned the per-element calls; index
          // routing (a0[k] -> site_k) via localTuples. The original
          // call-init let is SKIPPED (the expansion replaces it).
          const site = (this.curFn ? this.curFn + "_" : "") + name;
          this.localTuples = this.localTuples || new Map();
          this.localTuples.set(name, { site, items: __p8eExpr.data.args });
          for (let q = 0; q < __p8eExpr.data.args.length; q++) {
            const gn = `${site}_${q}`;
            this.declareGlobal(gn, "fixed", { text: "0", kind: "Fix" }, sp);
            this.globalNames.add(gn);
            decls.push({ span: sp, kind: "assign", data: {
              target: identE(gn, sp), op: "set", expr: __p8eExpr.data.args[q] } });
          }
          this.note(sp, `local tuple \`${name}\` (pose lift)`, `tuple globals ${site}_0.. (v67 P8e)`);
          __p8eDone = true;
        }
        if (__p8eDone) { /* the P8e expansion replaced this declarator */ }
        else 
        if (expr.kind === "call" && expr.data.name === "__arrLit") {
          // v66.1: local tuple [a,b,c] -> globals <fn>_<name>_0..; init
          // writes inline (JS order); p[k] -> <site>_k at the index pass.
          const items = expr.data.args.map(foldNeg);
          const site = (this.curFn ? this.curFn + "_" : "") + name;
          this.localTuples = this.localTuples || new Map();
          this.localTuples.set(name, { site, items });
          for (let q = 0; q < items.length; q++) {
            const gn = `${site}_${q}`;
            this.declareGlobal(gn, "fixed", { text: "0", kind: "Fix" }, sp);
            this.globalNames.add(gn);
            decls.push({ span: sp, kind: "assign", data: {
              target: identE(gn, sp), op: "set", expr: items[q] } });
          }
          this.note(sp, `local array \`${name}\` (${items.length})`, `tuple globals ${site}_0.. (v66.1)`);
        } else {
          decls.push({ span: sp, kind: "let", data: { name, ty, expr } });
        }
      }
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct(";");
    return decls;
  }

  parseIf(sp) {
    this.bump();
    this.expectPunct("(");
    const cond = this.parseExpr();
    this.expectPunct(")");
    // v66.1: TS unbraced single-statement bodies are legal
    const then = this.atPunct("{") ? this.parseBlock() : this.parseStmt();
    let els = [];
    if (this.atKw("else")) {
      this.bump();
      if (this.atKw("if")) els = [this.parseIf(sp)];
      else els = this.atPunct("{") ? this.parseBlock() : this.parseStmt();
    }
    return { span: sp, kind: "if", data: { cond, then, els } };
  }

  parseWhile(sp) {
    this.bump();
    this.expectPunct("(");
    const cond = this.parseExpr();
    this.expectPunct(")");
    // v66.1: unbraced single-statement while bodies are legal TS
    const body = this.atPunct("{") ? this.parseBlock() : this.parseStmt();
    return { span: sp, kind: "while", data: { cond, body } };
  }

  parseDoWhile(sp) {
    this.bump();
    const body = this.parseBlock();
    if (!this.eatKw("while")) throw new Error(`syntax error at line ${this.peek().line}: expected while`);
    this.expectPunct("(");
    const cond = this.parseExpr();
    this.expectPunct(")");
    this.eatPunct(";");
    this.note(sp, "do-while loop", "body once, then while (c) { body }");
    return [...body, { span: sp, kind: "while", data: { cond, body } }];
  }

  parseFor(sp) {
    this.bump();
    this.expectPunct("(");
    // for-of over Lila.all(T)
    if (this.atKw("const") || this.atKw("let") || this.atKw("var")) {
      const save = this.pos;
      this.bump();
      const varName = this.expectIdent();
      if (this.eatKw("of")) {
        // Lila.all(T)?
        if (this.atKw("Lila") || this.atKw("lila")) {
          this.bump();
          this.expectPunct(".");
          const m = this.ident() || "";
          if (m !== "all" && m !== "All") throw new Error(`syntax error: for-of iterates Lila.all(EntityType)`);
          let ty;
          if (this.eatPunct("<")) {
            ty = this.expectIdent();
            this.expectPunct(">");
            this.expectPunct("(");
            if (!this.atPunct(")")) this.expectIdent();
            this.expectPunct(")");
          } else {
            this.expectPunct("(");
            ty = this.expectIdent();
            this.expectPunct(")");
          }
          this.expectPunct(")");
          const body = this.atPunct("{") ? this.parseBlock() : this.parseStmt();
          return [{ span: sp, kind: "forEnt", data: { var: varName, ty, body } }];
        }
        // for-of over a module arr global -> numeric loop
        const arrBase = this.peek();
        if (arrBase.k === "Ident" && this.arrGlobals.has(arrBase.s)) {
          const arrName = arrBase.s;
          this.bump();
          this.expectPunct(")");
          const body = this.atPunct("{") ? this.parseBlock() : this.parseStmt();
          const cap = this.arrGlobals.get(arrName).cap;
          this.note(sp, `for-of over arr global \`${arrName}\``, `for (i: 0..${cap}) with ${varName} = ${arrName}[i]`);
          return [{
            span: sp, kind: "forNum", data: {
              var: varName,
              from: litInt(0), to: litInt(cap),
              body: [
                { span: sp, kind: "let", data: { name: varName, ty: null, expr: { span: sp, kind: "index", data: { base: identE(arrName, sp), idx: { span: sp, kind: "ident", data: { name: varName } } } } } },
                ...body,
              ],
            },
          }];
        }
        // v66.1: for-of over a POOL -> indexed loop; the var is a pool REF
        // (t.f routes to x_f[t]); mutation through t writes the arrays.
        if (arrBase.k === "Ident" && this.pools.has(arrBase.s)) {
          const pool = this.pools.get(arrBase.s);
          this.bump();
          this.expectPunct(")");
          this.poolRefs.set(varName, arrBase.s);   // BEFORE parseBlock — the body's t.f routes through the ref
          const body = this.atPunct("{") ? this.parseBlock() : this.parseStmt();
          const lowered = [
            { span: sp, kind: "let", data: { name: varName, ty: null, expr: litInt(0) } },
            { span: sp, kind: "while", data: {
              cond: { span: sp, kind: "binary", data: { op: "lt", lhs: identE(varName, sp), rhs: identE(pool.n, sp) } },
              body: [...body, { span: sp, kind: "assign", data: { target: identE(varName, sp), op: "add", expr: litInt(1) } }],
            } },
          ];
          this.poolRefs.delete(varName);
          this.note(sp, `for-of over pool \`${arrBase.s}\``, `for (let ${varName} = 0; ${varName} < ${arrBase.s}_n; ${varName}++) — ${varName} is a pool index (v66.1)`);
          return lowered;
        }
        // v66.1: for-of over an INLINE LITERAL ARRAY [-.5, .5] — hoist it
        // to a boot-time arr global <fn>__lit<N> and run a numeric loop.
        if (arrBase.k === "Punct" && arrBase.p === "[") {
          const arrExpr = this.parseArrayLiteral();
          const items = arrExpr.data.args.map(foldNeg);
          if (items.length > 0 && items.every(e => e && e.kind === "lit")) {
            const hoistName = `${this.curFn || "top"}__lit${this.__litN = (this.__litN || 0) + 1}`;
            this.globals.push({ name: hoistName, ty: "u16", arr: items.length, def: null, span: sp });
            this.arrGlobals.set(hoistName, { ty: "u16", cap: items.length });
            this.globalNames.add(hoistName);
            items.forEach((e, i) => {
              const v = parseIntLit(e.data.text) || 0;
              this.arrInits.push({ name: hoistName, idx: i, val: v });
            });
            this.expectPunct(")");
            const body = this.atPunct("{") ? this.parseBlock() : this.parseStmt();
            this.note(sp, `for-of over a literal array (${items.length})`, `hoisted arr ${hoistName}[0..${items.length}] (v66.1)`);
            return [{
              span: sp, kind: "forNum", data: {
                var: varName,
                from: litInt(0), to: litInt(items.length),
                body: [
                  { span: sp, kind: "let", data: { name: varName, ty: null, expr: { span: sp, kind: "index", data: { base: identE(hoistName, sp), idx: { span: sp, kind: "ident", data: { name: varName } } } } } },
                  ...body,
                ],
              },
            }];
          }
        }
        this.vi(sp, "Law3Collections", `for-of over a non-declared iterable has no deterministic lowering`,
          "iterate Lila.all(EntityType) or a declared arr global");
        this.skipStmt();
        this.skipBraces();
        return [{ span: sp, kind: "comment", data: { text: "for-of excluded" } }];
      }
      this.pos = save;
    }
    // generic for(init; cond; update)
    let init = null, varName = null;
    const initStmts = [];
    if (this.atKw("let") || this.atKw("const") || this.atKw("var")) {
      this.bump();
      varName = this.expectIdent();
      if (this.eatPunct(":")) { const tn = this.expectIdent(); if (this.atPunct("<")) this.skipGenerics(); }
      this.expectPunct("=");
      init = this.parseExpr();
    } else if (!this.atPunct(";")) {
      // C# typed init: `Type name = expr` (the TS `Type x = ...` shape is
      // invalid TS, so this arm only fires for C#)
      const t0 = this.peek(), t1 = this.peekAt(1), t2 = this.peekAt(2);
      if (t0.k === "Ident" && t1.k === "Ident" && t2.k === "Punct" && t2.p === "=") {
        this.bump(); // the type
        varName = this.expectIdent();
        this.expectPunct("=");
        init = this.parseExpr();
      } else {
        // assignment-style init: i = 0
        const e = this.parseExpr();
        if (this.matchAssignOp()) {
          const val = this.parseExpr();
          if (e.kind === "ident") varName = e.data.name;
          initStmts.push({ span: sp, kind: "assign", data: { target: e, op: "set", expr: val } });
        } else {
          this.vi(sp, "FrontSyntax", "the for-init must be a declaration or an assignment",
            "`for (let i = 0; ...) { }`");
          this.skipStmt();
          this.skipBraces();
          return [{ span: sp, kind: "comment", data: { text: "for excluded" } }];
        }
      }
    }
    this.expectPunct(";");
    const cond = this.atPunct(";") ? { span: sp, kind: "lit", data: { text: "1", litKind: "Bool" } } : this.parseExpr();
    this.expectPunct(";");
    const updates = [];
    if (!this.atPunct(")")) {
      while (!this.atPunct(")")) {
        const u = this.parseExpr();
        const aop = this.matchAssignOp();
        if (aop) {
          const val = this.parseExpr();
          updates.push({ span: sp, kind: "assign", data: { target: u, op: aop, expr: val } });
        } else {
          updates.push(this.exprToUpdateStmt(u, sp));
        }
        if (!this.eatPunct(",")) break;
      }
    }
    this.expectPunct(")");
    // v66.1: unbraced single-statement for bodies are legal TS
    const body = this.atPunct("{") ? this.parseBlock() : this.parseStmt();
    // canonical ascending step-1 -> forNum
    if (varName && init !== null && cond.kind === "binary" && cond.data.op === "lt" &&
        cond.data.lhs.kind === "ident" && cond.data.lhs.data.name === varName &&
        updates.length === 1 && updates[0].kind === "assign" && updates[0].data.op === "add" &&
        updates[0].data.target.kind === "ident" && updates[0].data.target.data.name === varName &&
        updates[0].data.expr.kind === "lit" && updates[0].data.expr.data.text === "1") {
      return [{ span: sp, kind: "forNum", data: { var: varName, from: init, to: cond.data.rhs, body } }];
    }
    // everything else -> while + explicit update
    const stmts = [];
    if (varName && init !== null) {
      stmts.push({ span: sp, kind: "let", data: { name: varName, ty: null, expr: init } });
    }
    stmts.push(...initStmts);
    stmts.push({ span: sp, kind: "while", data: { cond, body: [...body, ...updates] } });
    this.note(sp, "non-canonical for(;;) loop", "lowered to while + explicit counter update");
    return stmts;
  }

  exprToUpdateStmt(e, sp) {
    if (e.kind === "postfix") {
      const tgt = e.data.target;
      const op = e.data.op === "inc" ? "add" : "sub";
      return { span: sp, kind: "assign", data: { target: tgt, op, expr: litInt(1) } };
    }
    if (e.kind === "unary" && (e.data.op === "inc" || e.data.op === "dec")) {
      const tgt = e.data.expr;
      const op = e.data.op === "inc" ? "add" : "sub";
      return { span: sp, kind: "assign", data: { target: tgt, op, expr: litInt(1) } };
    }
    this.vi(sp, "FrontSyntax", "the for-update must be an increment, decrement, or assignment",
      "`i++`, `i += k`, or `i = i + k`");
    return { span: sp, kind: "comment", data: { text: "for-update excluded" } };
  }

  parseSwitch(sp) {
    this.bump();
    this.expectPunct("(");
    const subject = this.parseExpr();
    this.expectPunct(")");
    this.expectPunct("{");
    const cases = [];
    let defaultBody = null;
    while (!this.atPunct("}")) {
      const t = this.peek();
      if (t.k === "Eof") throw new Error(`syntax error: unterminated switch`);
      if (t.k === "Ident" && t.s === "case") {
        this.bump();
        const val = this.parseExpr();
        this.expectPunct(":");
        const body = this.parseCaseBody();
        cases.push({ val, body });
      } else if (t.k === "Ident" && t.s === "default") {
        this.bump();
        this.expectPunct(":");
        defaultBody = this.parseCaseBody();
      } else {
        throw new Error(`syntax error at line ${t.line}:${t.col}: expected case/default in switch`);
      }
    }
    this.expectPunct("}");
    this.eatPunct(";");
    this.note(sp, "switch statement", "if / else-if chain (no fallthrough)");
    // lower FORWARD: if (s == c1) {A} else if (s == c2) {B} else {D}
    if (cases.length === 0 && defaultBody) return { span: sp, kind: "call", data: { name: "__blk", args: [] }, block: defaultBody };
    let chain = defaultBody ? defaultBody : [];
    for (let i = cases.length - 1; i >= 0; i--) {
      const c = cases[i];
      const cond = { span: sp, kind: "binary", data: { op: "eq", lhs: subject, rhs: c.val } };
      chain = [{ span: sp, kind: "if", data: { cond, then: c.body, els: chain } }];
    }
    return chain[0];
  }

  parseCaseBody() {
    const body = [];
    // a braced case body is its own statement block (NOT an object literal)
    if (this.atPunct("{")) {
      this.bump();
      while (!this.atPunct("}")) {
        const t = this.peek();
        if (t.k === "Eof") return body;
        // `break` terminates the case — consume it AND the closing `}` of
        // the braced body so the switch loop resyncs on case/default/}
        if (t.k === "Ident" && t.s === "break") {
          this.bump(); this.eatPunct(";");
          this.expectPunct("}");
          return body;
        }
        if (t.k === "Ident" && (t.s === "case" || t.s === "default")) return body;
        body.push(...this.parseStmt());
      }
      this.expectPunct("}");
      return body;
    }
    while (true) {
      const t = this.peek();
      if (t.k === "Eof") return body;
      if (t.k === "Punct" && t.p === "}") return body;
      if (t.k === "Ident" && (t.s === "case" || t.s === "default")) return body;
      if (t.k === "Ident" && t.s === "break") { this.bump(); this.eatPunct(";"); return body; }
      if (t.k === "Ident" && t.s === "fallthrough") { this.vi(this.sp(), "FrontSyntax", "switch fallthrough has no lowering", "each case terminates"); this.skipStmt(); continue; }
      body.push(...this.parseStmt());
    }
  }

  parseExprOrSpecial(sp) {
    const e = this.parseExpr();
    // TS `as` casts erase (type-level only — no runtime conversion)
    while (this.atKw("as")) {
      this.bump();
      const castT = this.expectIdent();
      if (this.atPunct("[")) this.skipBrackets();
      const spec = __lila.resolveType(castT);
      if (spec.kind === "entity") {
        this.vi(sp, "Law1State", `\`as ${castT}\` casts to a reference type — casts cannot create references`,
          "work with the entity pool directly");
      }
    }
    // v66.1: pool method statements FIRST (they arrive as expr nodes but
    // are statements; must precede the no-effect check)
    if (e.kind === "poolPush" || e.kind === "poolSplice" || e.kind === "poolPop") {
      this.eatPunct(";");
      return [{ span: sp, kind: e.kind, data: e.data }];
    }
    if (e.kind === "poolPushCall") {
      this.eatPunct(";");
      return [{ span: sp, kind: e.kind, data: e.data }];
    }
    const op = this.matchAssignOp();
    if (op) {
      // assignment onto the HOST surface (ctx.fillStyle = ...) is a host
      // effect, not game state — drop and record
      if (this.hostDependent(e)) {
        const api = e.kind === "field" ? `${exprBase(e)}.${e.data.name || ""}` : (e.kind === "ident" ? e.data.name : "host");
        this.skipStmt();
        this.hostDrop(`${api} = ...`, sp, "the engine owns this surface (Lila.draw / Lila.sfx) — express it in a draw() system");
        return [{ span: sp, kind: "comment", data: { text: `host surface: ${api} assignment excluded` } }];
      }
      if (e.kind !== "ident" && e.kind !== "field" && e.kind !== "index") {
        this.vi(sp, "FrontSyntax", "assignment target must be a variable, field, or array cell",
          "LILA assignment addresses flat state — no rvalue targets");
      }
      const val = this.parseExpr();
      this.expectPunct(";");
      this.checkPostfixFree(val, sp);
      if (op === "pow") {
        // x **= n -> x = unrolled multiply chain
        if (val.kind === "lit" && val.data.litKind === "Int") {
          const n = parseInt(val.data.text, 10);
          if (n >= 0 && n <= 16) {
            let chain = n <= 1 ? e : e;
            for (let i = 2; i <= n; i++) chain = { span: sp, kind: "binary", data: { op: "mul", lhs: chain, rhs: e } };
            if (n === 0) chain = litInt(1);
            return [{ span: sp, kind: "assign", data: { target: e, op: "set", expr: chain } }];
          }
        }
        this.vi(sp, "FrontSyntax", "`**=` with a non-literal exponent has no lowering", "literal exponents 0..16 unroll into multiplies");
        return [{ span: sp, kind: "comment", data: { text: "**= excluded" } }];
      }
      return [{ span: sp, kind: "assign", data: { target: e, op, expr: val } }];
    }
    this.expectPunct(";");
    return this.stmtFromExpr(e, sp);
  }

  matchAssignOp() {
    const t = this.peek();
    if (t.k !== "Punct") return null;
    const map = {
      "=": "set", "+=": "add", "-=": "sub", "*=": "mul", "/=": "div", "%=": "mod",
      "&=": "and", "|=": "or", "^=": "xor", "<<=": "shl", ">>=": "shr", ">>>=": "ushr", "**=": "pow",
    };
    if (map[t.p]) { this.bump(); return map[t.p]; }
    return null;
  }

  stmtFromExpr(e, sp) {
    if (e.kind === "hostCall") {
      this.hostDrop(e.data.api, sp, e.data.replacement);
      return [{ span: sp, kind: "comment", data: { text: `host surface: ${e.data.api} excluded (see report)` } }];
    }
    if (e.kind === "call") {
      const lower = e.data.name.toLowerCase();
      if (lower === "spawn") {
        const { ty, fields } = takeSpawnArgs(e.data.args, sp, this);
        return [{ span: sp, kind: "spawn", data: { ty, fields } }];
      }
      if (lower === "push") {
        const { ty, fields } = takeSpawnArgs(e.data.args, sp, this);
        return [{ span: sp, kind: "poolPush", data: { pool: ty, fields } }];
      }
      if (lower === "kill") {
        return [{ span: sp, kind: "kill", data: { target: e.data.args[0] || litInt(0) } }];
      }
      if (lower === "remove") {
        return [{ span: sp, kind: "poolRemove", data: { target: e.data.args[0] || litInt(0) } }];
      }
      if (lower === "drawq") {
        const it = e.data.args[Symbol.iterator]();
        const first = it.next().value;
        let arch = "orbs";
        if (first && first.kind === "atomRef") arch = first.data.name;
        else this.vi(sp, "FrontSyntax", "drawq's first argument is the archetype atom (a string)", `Lila.drawq("orbs", x, y, z, r, tok, rgba)`);
        return [{ span: sp, kind: "drawQ", data: { arch, args: [...it] } }];
      }
      if (lower === "draw") {
        const it = e.data.args[Symbol.iterator]();
        const first = it.next().value;
        // Law 5: draw(G.box, model, col) → draw3d lowering. The folded model
        // matrix becomes a baked mesh slot (one per distinct shape+dims) plus
        // a translate — the engine's v11 mesh pass projects the soup through
        // cam3 into the shared vertex stream (Canvas2D-visible).
        if (first && first.kind === "geomRef") {
          const geomName = first.data.name;
          const modelArg = it.next().value;
          const colArg = it.next().value;
          const folded = this.foldMatrix(modelArg);
          if (folded) {
            const rgba = colArg ? __lila.exprText(colArg) : "0xFFFFFFFF";
            const mesh = this.registerFoldedMesh(geomName, folded, sp);
            this.note(sp, `draw(G.${geomName}, model, col)`,
              `Law 5: draw3d(${mesh.name}, ${mesh.nVerts}, ${folded.x}, ${folded.y}, ${folded.z}, ${folded.yaw}, ${rgba}) — model folded to baked mesh + translate`);
            return [{ span: sp, kind: "draw3d", data: {
              mesh: mesh.name, n: mesh.nVerts,
              x: folded.x, y: folded.y, z: folded.z, yaw: folded.yaw, rgba,
            } }];
          }
          // can't fold the model matrix — note and drop
          this.note(sp, `draw(G.${geomName}, model, col)`, `Law 5: model matrix not foldable — use M.mul(M.trans(...), M.scale(...)) with literal dims`);
          return [{ span: sp, kind: "comment", data: { text: `Law 5: draw3d(${geomName}) — model opaque` } }];
        }
        let sprite = "car";
        if (first && first.kind === "atomRef") sprite = first.data.name;
        else this.vi(sp, "FrontSyntax", "Lila.draw's first argument is the sprite atom (a string)", `Lila.draw("car", x, y, rot, scale, rgba)`);
        return [{ span: sp, kind: "draw", data: { sprite, args: [...it] } }];
      }
      if (lower === "text" || lower === "drawtext") {
        const it = e.data.args[Symbol.iterator]();
        const first = it.next().value;
        let atom = "hud";
        if (first && first.kind === "atomRef") atom = first.data.name;
        else this.vi(sp, "FrontSyntax", "draw_text's first argument is a string atom", `Lila.text("hud", x, y, rgba)`);
        // auto-declare the text atom (upper-cased label) — draw_text(#a)
        // needs a `text { #a: "..." }` declaration to compile
        if (!this.renderSpec.texts.some(([n]) => n === atom)) {
          this.renderSpec.texts.push([atom, atom.toUpperCase()]);
        }
        return [{ span: sp, kind: "drawText", data: { atom, args: [...it] } }];
      }
      if (lower === "num" || lower === "drawnum") {
        const it = e.data.args[Symbol.iterator]();
        const value = it.next().value || litInt(0);
        return [{ span: sp, kind: "drawNum", data: { value, args: [...it] } }];
      }
      if (lower === "cam3") return [{ span: sp, kind: "cam3", data: { args: e.data.args } }];
      if (lower === "camera") return [{ span: sp, kind: "call", data: { name: "camera", args: e.data.args } }];
      if (lower === "qpush") {
        const it = e.data.args[Symbol.iterator]();
        const first = it.next().value;
        let name = "q";
        if (first && (first.kind === "ident" || first.kind === "atomRef")) name = first.data.name;
        return [{ span: sp, kind: "qPush", data: { name, val: it.next().value || litInt(0) } }];
      }
      if (lower === "spush") {
        const it = e.data.args[Symbol.iterator]();
        const first = it.next().value;
        let name = "s";
        if (first && (first.kind === "ident" || first.kind === "atomRef")) name = first.data.name;
        return [{ span: sp, kind: "sPush", data: { name, val: it.next().value || litInt(0) } }];
      }
      if (["sfx","music","music_vol","shake","save","goto","goto"].includes(lower)) {
        return [{ span: sp, kind: "call", data: { name: lower, args: e.data.args } }];
      }
      // v66.1: pool method statements (push/splice/pop arrived as expression
      // nodes from convertMethodCall) — route to their statement emitters
      if (e.kind === "poolPush" || e.kind === "poolSplice" || e.kind === "poolPop") {
        return [{ span: sp, kind: e.kind, data: e.data }];
      }
      // host-call statement (console.log, gl.drawElements, ...)?
      const host = this.hostCallInfo(e);
      if (host) {
        this.hostDrop(host.api, sp, host.replacement);
        return [{ span: sp, kind: "comment", data: { text: `host surface: ${host.api} excluded (see report)` } }];
      }
      // init() is AUTO-RUN by the engine — calling it by hand has no lowering
      if (lower === "init" || lower === "start") {
        this.vi(sp, "FrontSyntax", `calling \`${e.data.name}()\` by hand — init is engine-auto-run (once, at boot)`,
          "put the re-spawn logic in a helper (seedWorld()) that init() and your reset both call");
        return [{ span: sp, kind: "comment", data: { text: "init() call excluded (auto-run)" } }];
      }
      return [{ span: sp, kind: "call", data: { name: e.data.name, args: e.data.args } }];
    }
    if (e.kind === "postfix" || (e.kind === "unary" && (e.data.op === "inc" || e.data.op === "dec"))) {
      return [this.exprToUpdateStmt(e, sp)];
    }
    if (e.kind === "call" && e.data.name === "__new") {
      // `new Foo(...)` as a statement -> spawn with defaults
      const { ty, fields } = takeSpawnArgs([e], sp, this);
      this.note(sp, `new ${ty}(...) statement`, `spawn ${ty} { ... }`);
      return [{ span: sp, kind: "spawn", data: { ty, fields } }];
    }
    this.vi(sp, "FrontSyntax", `expression statement has no effect`,
      "statements are calls, assignments, or control flow");
    return [{ span: sp, kind: "call", data: { name: "nop", args: [] } }];
  }

  // ---------------- host-surface classification ----------------
  hostDependent(e) {
    if (!e) return false;
    switch (e.kind) {
      case "ident": {
        const n = e.data.name;
        return __lila.HOST_ROOTS.has(n) || n === "gl" || n === "ctx" || n === "canvas";
      }
      case "hostCall": return true;
      case "field": return this.hostDependent(e.data.base);
      case "index": return this.hostDependent(e.data.base) || this.hostDependent(e.data.idx);
      case "unary": return this.hostDependent(e.data.expr);
      case "binary": return this.hostDependent(e.data.lhs) || this.hostDependent(e.data.rhs);
      case "ternary": return this.hostDependent(e.data.cond) || this.hostDependent(e.data.then) || this.hostDependent(e.data.els);
      case "call": {
        if (e.data.name.startsWith("__")) return false;
        const root = e.data.rootName;
        if (root && (root === "Lila" || root === "lila" || root === "Math" || root === "math")) return false;
        if (e.data.recvName && (__lila.HOST_ROOTS.has(e.data.recvName) || e.data.recvName === "gl" || e.data.recvName === "ctx" || e.data.recvName === "canvas" || e.data.recvName === "cv")) return true;
        return e.data.args.some(a => this.hostDependent(a));
      }
      default: return false;
    }
  }

  hostCallInfo(e) {
    if (e.kind !== "call") return null;
    const recv = e.data.recvName;
    if (recv) {
      if (recv === "gl" || recv === "ctx" || recv === "cv" || recv === "canvas" || recv === "c" || recv === "AC" || recv === "actx") {
        return { api: `${recv}.${e.data.name}()`, replacement: "the engine draws/synthesizes via Lila.draw()/Lila.drawq()/Lila.sfx() — express it in a draw() system" };
      }
      if (__lila.HOST_ROOTS.has(recv)) {
        const [, replacement] = __lila.HOST_ROOTS.get(recv);
        return { api: `${recv}.${e.data.name}()`, replacement };
      }
      return null;
    }
    if (__lila.HOST_ROOTS.has(e.data.name)) {
      const [, replacement] = __lila.HOST_ROOTS.get(e.data.name);
      return { api: `${e.data.name}()`, replacement };
    }
    if (e.data.name === "addEventListener") {
      return { api: "addEventListener()", replacement: "input is Lila.key(\"name\") — declared keys map to the host's arrow/WASD/space bits" };
    }
    return null;
  }

  // ---------------- postfix-in-value detection ----------------
  checkPostfixFree(e, sp) {
    const scan = (x) => {
      if (!x) return;
      switch (x.kind) {
        case "postfix":
        case "unary":
          if (x.kind === "postfix" || x.data.op === "inc" || x.data.op === "dec") {
            this.vi(sp, "FrontSyntax", "`i++` / `i--` as a VALUE has no lowering (its value is the pre-increment)",
              "expand: `let v = i; i = i + 1;`");
          }
          break;
        case "binary": scan(x.data.lhs); scan(x.data.rhs); break;
        case "ternary": scan(x.data.cond); scan(x.data.then); scan(x.data.els); break;
        case "unary_": break;
      }
    };
    scan(e);
  }

  // ---------------- float-upgrade pass for Int locals ----------------
  upgradeLocals(body) {
    // `let x = 0;` (Int literal) later assigned a float literal -> retyping
    // the declaration to 0.0 keeps the .lila checker happy (locals infer
    // from the literal).
    const intLocals = new Map(); // name -> let stmt object
    const walk = (stmts) => {
      for (const s of stmts) {
        if (!s) continue;
        if (s.kind === "let" && s.data.expr && s.data.expr.kind === "lit" && s.data.expr.data.litKind === "Int" && !s.data.ty) {
          intLocals.set(s.data.name, s);
        }
        if (s.kind === "assign" && s.data.expr && s.data.expr.kind === "lit" && s.data.expr.data.litKind === "Fix") {
          const target = s.data.target;
          if (target && target.kind === "ident") {
            const letStmt = intLocals.get(target.data.name);
            if (letStmt) {
              letStmt.data.expr = { ...letStmt.data.expr, data: { ...letStmt.data.expr.data, text: letStmt.data.expr.data.text + ".0", litKind: "Fix" } };
              intLocals.delete(target.data.name); // only once
            }
          }
        }
        const sub = s.data && (s.data.then || s.data.els || s.data.body);
        if (Array.isArray(sub)) walk(sub);
        if (s.kind === "if") { walk(s.data.then); walk(s.data.els || []); }
        if (s.kind === "while" || s.kind === "forEnt" || s.kind === "forNum") walk(s.data.body);
      }
    };
    walk(body);
  }

  // ---------------- expressions ----------------
  parseExpr() { return this.parseTernary(); }
  parseTernary() {
    const cond = this.parseBinary(1);
    const sp = cond.span;
    if (this.eatPunct("?")) {
      const then = this.parseExpr();
      this.expectPunct(":");
      const els = this.parseExpr();
      return { span: sp, kind: "ternary", data: { cond, then, els } };
    }
    return cond;
  }
  parseBinary(minPrec) {
    let lhs = this.parseUnary();
    const OPS = {
      "||": ["lor", 1], "&&": ["land", 2], "|": ["or", 3], "^": ["xor", 4], "&": ["and", 5],
      "==": ["eq", 6], "!=": ["ne", 6], "===": ["eq", 6], "!==": ["ne", 6],
      "<": ["lt", 7], ">": ["gt", 7], "<=": ["le", 7], ">=": ["ge", 7],
      "<<": ["shl", 8], ">>": ["shr", 8], ">>>": ["ushr", 8], "+": ["add", 9], "-": ["sub", 9], "*": ["mul", 10],
      "/": ["div", 10], "%": ["mod", 10], "**": ["pow", 11],
    };
    while (true) {
      const t = this.peek();
      if (t.k === "Punct" && (t.p === "=>" || t.p === "->")) {
        const asp = this.sp();
        this.bump();
        const _ = this.parseBinary(1);
        this.vi(asp, "Law1State", "closures/lambdas are reference types — not in the deterministic subset",
          "name the behavior: a helper fn is a first-class citizen");
        break;
      }
      if (t.k === "Punct" && t.p === "??") {
        const asp = this.sp();
        this.bump();
        const _ = this.parseBinary(1);
        this.vi(asp, "FrontSyntax", "`??` — runtime null semantics; LILA state is always concrete",
          "declare the field with a default; the zero row IS the null state");
        break;
      }
      if (t.k !== "Punct" || !OPS[t.p]) break;
      const [op, prec] = OPS[t.p];
      if (prec < minPrec) break;
      this.bump();
      const rhs = this.parseBinary(prec + 1);
      if (op === "pow") {
        if (rhs.kind === "lit" && rhs.data.litKind === "Int") {
          const n = parseInt(rhs.data.text, 10);
          if (n >= 0 && n <= 16) {
            // x ** n -> unrolled left-assoc multiply chain (same desugar the
            // native compiler's powi() expands to)
            let chain = n <= 0 ? litInt(1) : lhs;
            for (let i = 2; i <= n; i++) {
              chain = { span: lhs.span, kind: "binary", data: { op: "mul", lhs: chain, rhs: lhs } };
            }
            if (n === 0) chain = litInt(1);
            lhs = chain;
            continue;
          }
        }
        this.vi(this.sp(), "FrontSyntax", "`**` with a non-literal exponent (or outside 0..16) has no lowering",
          "literal exponents 0..16 unroll into multiplies; expand multiplies otherwise");
        continue;
      }
      // TS `/` is FLOAT division, but `.lila` types two Int literals as an
      // INTEGER division — `22 / 60` would silently become 0 (the v3 bug
      // that zeroed gravity, the boost drain and particle fall). Any
      // Int-literal / Int-literal pair is coerced to fixed literals so the
      // .lila checker sees Fix/Fix -> fixed division, the TS semantics.
      // Same coercion for a ternary of Int literals divided by an Int
      // literal (`(boosting ? -34 : 5) / 60` — the boost drain, also
      // silently zero in v3). Negative literals ride a unary neg wrapper.
      const intLitOf = (e) => {
        if (e && e.kind === "lit" && e.data.litKind === "Int") return { neg: false, n: e.data.text };
        if (e && e.kind === "unary" && e.data.op === "neg" &&
            e.data.expr && e.data.expr.kind === "lit" && e.data.expr.data.litKind === "Int")
          return { neg: true, n: e.data.expr.data.text };
        return null;
      };
      const fixLit = (info, span) =>
        ({ span, kind: "lit", data: { text: (info.neg ? "-" : "") + info.n + ".0", litKind: "Fix" } });
      if (op === "div" && rhs.kind === "lit" && rhs.data.litKind === "Int") {
        let newLhs = lhs, newRhs = rhs, noted = false;
        const l = intLitOf(lhs);
        if (l) {
          newLhs = fixLit(l, lhs.span);
          newRhs = fixLit({ neg: false, n: rhs.data.text }, rhs.span);
          noted = true;
          this.note(lhs.span, "`/ int literals`",
            "fixed-point division — TS `/` is float; the bare Int/Int form would divide as INTEGERS in .lila (v3.1 bugfix: gravity/boost-drain were silently zero)");
        } else if (lhs.kind === "ternary") {
          const tThen = intLitOf(lhs.data.then), tEls = intLitOf(lhs.data.els);
          if (tThen && tEls) {
            newLhs = { ...lhs, data: { ...lhs.data, then: fixLit(tThen, lhs.data.then.span), els: fixLit(tEls, lhs.data.els.span) } };
            newRhs = fixLit({ neg: false, n: rhs.data.text }, rhs.span);
            noted = true;
            this.note(lhs.span, "ternary of int literals / int literal",
              "branches coerced to fixed — the Int/Int form would divide as INTEGERS in .lila (v3.1 bugfix)");
          }
        }
        if (noted) {
          lhs = { span: lhs.span, kind: "binary", data: { op, lhs: newLhs, rhs: newRhs } };
          continue;
        }
      }
      lhs = { span: lhs.span, kind: "binary", data: { op, lhs, rhs } };
    }
    return lhs;
  }
  parseUnary() {
    const sp = this.sp();
    if (this.eatPunct("-")) {
      const e = this.parseUnary();
      return { span: sp, kind: "unary", data: { op: "neg", expr: e } };
    }
    if (this.eatPunct("!")) {
      const e = this.parseUnary();
      return { span: sp, kind: "unary", data: { op: "not", expr: e } };
    }
    if (this.eatPunct("~")) {
      this.vi(sp, "FrontSyntax", "bitwise-NOT is not in the deterministic subset", "use ^ with an explicit mask");
      return this.parseUnary();
    }
    if (this.atPunct("++") || this.atPunct("--")) {
      const p = this.peek().p;
      this.bump();
      const e = this.parseUnary();
      return { span: sp, kind: "unary", data: { op: p === "++" ? "inc" : "dec", expr: e } };
    }
    if (this.atPunct("?.") || this.atPunct("??")) {
      const p = this.peek().p;
      this.bump();
      const _ = this.parseUnary();
      this.vi(sp, "FrontSyntax", `\`${p}\` — runtime null semantics; LILA state is always concrete`,
        "declare the field with a default; the zero row IS the null state");
      return litInt(0);
    }
    return this.parsePostfix();
  }
  parsePostfix() {
    let e = this.parsePrimary();
    while (true) {
      const sp = this.sp();
      if (this.eatPunct(".")) {
        const name = this.expectIdent();
        if (this.atPunct("(")) {
          const stringsOk = e.kind === "ident" && (e.data.name === "Lila" || e.data.name === "lila");
          const args = this.parseCallArgs(stringsOk);
          e = this.convertMethodCall(e, name, args, sp);
        } else if (e.kind === "ident" && this.enumMembers.has(`${e.data.name}.${name}`)) {
          e = identE(this.enumMembers.get(`${e.data.name}.${name}`), sp);
        } else if (e.kind === "ident" && (e.data.name === "Math" || e.data.name === "math") && name === "PI") {
          this.note(sp, "Math.PI", "3.14 (Q24.8 stores 3.140625)");
          e = { span: sp, kind: "lit", data: { text: "3.14", litKind: "Fix" } };
        } else if (e.kind === "ident" && (e.data.name === "Math" || e.data.name === "math") && name === "E") {
          this.note(sp, "Math.E", "2.72 (Q24.8)");
          e = { span: sp, kind: "lit", data: { text: "2.72", litKind: "Fix" } };
        } else if (e.kind === "ident" && e.data.name === "G" && this.isGeomRegistry) {
          // Law 5: G.box / G.cyl / G.wedge / G.pyr → geomRef nodes; the actual
          // mesh slot is registered when the draw() call folds its model matrix
          e = { span: sp, kind: "geomRef", data: { name } };
        } else {
          // ===== v66.1 POOL FIELD ACCESS =====
          // `x.f` where x is a pool: records ARE indices; a bare field
          // read on the pool itself is `x_f[x_n - 1]`? NO — the cart reads
          // fields only through refs (t.f). Route:
          //   t.f, t a pool REF (bound to pool x)  -> x_f[t]   (index node)
          //   x.f directly on the pool var         -> x_f[x_n-1]? Not in
          //     the game code — record access always via a ref.
          let __pooled = false;
          // v66.1: record-const member access C.grass -> inline literal
          if (e.kind === "ident" && this.recordConsts && this.recordConsts.has(`${e.data.name}.${name}`)) {
            const litTxt = this.recordConsts.get(`${e.data.name}.${name}`);
            e = { span: e.span, kind: "lit", data: { text: litTxt, litKind: /^0x/.test(litTxt) ? "Int" : (/\./.test(litTxt) ? "Fix" : "Int") } };
            __pooled = true;
          }
          // v67: A.length (property form, no parens) on a declared arr
          // global -> its CAPACITY literal (ST-riders included — TRAFFIC_COLORS.length
          // inside an index expr was falling to __ST[base].length residue).
          if (e.kind === "ident" && name === "length" && this.arrGlobals.has(e.data.name)) {
            this.note(sp, `${e.data.name}.length`, `capacity ${this.arrGlobals.get(e.data.name).cap} (fixed-size arr global)`);
            e = litInt(this.arrGlobals.get(e.data.name).cap);
            __pooled = true;
          }
          // v66.1: x.length (field form, no parens) on a POOL -> x_n
          if (e.kind === "ident" && this.pools.has(e.data.name) && name === "length") {
            e = identE(this.pools.get(e.data.name).n, e.span);
            __pooled = true;
          }
          if (e.kind === "ident" && this.poolRefs.has(e.data.name)) {
            // t.f with t bound to pool x -> x_f[t]
            const pn = this.poolRefs.get(e.data.name);
            const pool = this.pools.get(pn);
            if (pool) {
              const fld = pool.fields.find(q => q.name === name);
              if (fld) {
                e = { span: e.span, kind: "index", data: { base: identE(fld.arr, e.span), idx: identE(e.data.name, e.span) } };
                __pooled = true;
              }
            }
          }
          if (!__pooled && e.kind === "index" && e.data.base && e.data.base.kind === "ident" && this.pools.has(e.data.base.data.name)) {
            // x[i].f -> x_f[i]
            const pool = this.pools.get(e.data.base.data.name);
            const fld = pool && pool.fields.find(q => q.name === name);
            if (fld) {
              e = { span: e.span, kind: "index", data: { base: identE(fld.arr, e.span), idx: e.data.idx } };
              __pooled = true;
            }
          }
          if (!__pooled) e = { span: e.span, kind: "field", data: { base: e, name } };
        }
      } else if (this.eatPunct("[")) {
        const idx = this.parseExpr();
        this.expectPunct("]");
        // v66.1: local tuple indexing p[0] -> <site>_0 (replaces the node)
        let __tupled = false;
        if (e.kind === "ident" && this.localTuples && this.localTuples.has(e.data.name) && idx && idx.kind === "lit") {
          const tu = this.localTuples.get(e.data.name);
          const q = parseInt(idx.data.text, 10);
          if (Number.isInteger(q) && q >= 0 && q < tu.items.length) {
            e = identE(`${tu.site}_${q}`, e.span);
            __tupled = true;
          }
        }
        // v67 P8c: indexing an __arrLit literal — arr[k] lowers to the
        // k-th item expression (left behind by the P8b inline macro; the
        // chained tuple transforms' elements are plain scalar exprs).
        if (!__tupled && e.kind === "call" && e.data && e.data.name === "__arrLit" && idx && idx.kind === "lit") {
          const q2 = parseInt(idx.data.text, 10);
          const its = e.data.args || [];
          if (Number.isInteger(q2) && q2 >= 0 && q2 < its.length) {
            e = JSON.parse(JSON.stringify(its[q2]));
            __tupled = true;
          }
        }
        if (!__tupled) {
          // v66.1: indexing a POOL yields the record handle = the index
          // itself. Keep the index node (x[i]) so x[i].f can route to the
          // field array; bare x[i] in a value lowers to i (records are indices).
          // v67: indexing a POOL stays an index node (x[i].f routes via the
          // 3891 arm to x_f[i]); bare x[i] resolves at EMIT to the handle
          // (exprText: POOLS_EMIT base -> the index expr itself).
          e = { span: e.span, kind: "index", data: { base: e, idx } };
        }
      } else if (this.atPunct("++") || this.atPunct("--")) {
        this.bump();
        e = { span: sp, kind: "postfix", data: { target: e, op: this.toks[this.pos - 1].p === "++" ? "inc" : "dec" } };
      } else if (this.atPunct("!")) {
        this.bump(); // TS non-null assertion — type-level, strip
      } else if (this.atPunct("?.") || this.atPunct("??")) {
        const p = this.peek().p;
        this.bump();
        const _ = this.parsePostfix();
        this.vi(sp, "FrontSyntax", `\`${p}\` — runtime null semantics; LILA state is always concrete`,
          "declare the field with a default; the zero row IS the null state");
      } else break;
    }
    return e;
  }
  parseCallArgs(stringsOk) {
    this.expectPunct("(");
    const args = [];
    while (!this.atPunct(")")) {
      if (stringsOk && this.atPunct("{")) args.push(this.parseObjectLiteral());
      else if (stringsOk && this.peek().k === "Str") {
        const sp = this.sp();
        const t = this.bump();
        args.push({ span: sp, kind: "atomRef", data: { name: t.s } });
      } else if (this.atPunct("[")) {
        args.push(this.parseArrayLiteral());
      } else if (this.atPunct("(") && this.looksLikeArrow()) {
        // v66.1: a CLOSURE argument — capture as AST (params + body). The
        // callee's specialization (finalize) inlines it per call site.
        args.push(this.parseClosureLiteral());
      } else {
        args.push(this.parseExpr());
      }
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct(")");
    return args;
  }
  looksLikeArrow() {
    // scan ahead from the current '(' for '=>' before the matching ')'
    const start = this.pos;
    const t0 = this.toks[this.pos];
    if (!t0 || t0.k !== "Punct" || t0.p !== "(") return false;
    let depth = 0, i = this.pos;
    while (i < this.toks.length) {
      const t = this.toks[i];
      if (t.k === "Eof") break;
      if (t.k === "Punct") {
        if (t.p === "(" || t.p === "[" || t.p === "{") depth += 1;
        else if (t.p === ")" || t.p === "]" || t.p === "}") { depth -= 1; if (depth === 0) { i += 1; break; } }
        else if (t.p === "=>" && depth === 1) return true;
      }
      i += 1;
    }
    return false;
  }
  parseClosureLiteral() {
    // (a: T, b: T, ...) => { block }  or  => expr  — captured as AST
    const sp = this.sp();
    const params = [];
    this.bump(); // (
    while (!this.atPunct(")")) {
      const pname = this.expectIdent();
      if (this.eatPunct(":")) { const t = this.expectIdent(); if (this.atPunct("<")) this.skipGenerics(); if (this.atPunct("[")) this.skipBrackets(); }
      if (this.eatPunct("=")) this.parseExpr();
      params.push(pname);
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct(")");
    if (this.eatPunct(":")) { const rt = this.expectIdent(); if (this.atPunct("<")) this.skipGenerics(); if (this.atPunct("[")) this.skipBrackets(); }
    this.expectPunct("=>");    // guaranteed by looksLikeArrow
    let body;
    if (this.atPunct("{")) body = this.parseBlock();
    else {
      const e = this.parseExpr();
      body = [{ span: sp, kind: "return", data: { val: e } }];
    }
    return { span: sp, kind: "closure", data: { params, body } };
  }
  parseArrayLiteral() {
    const sp = this.sp();
    this.expectPunct("[");
    const items = [];
    while (!this.atPunct("]")) {
      items.push(this.parseExpr());
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct("]");
    return { span: sp, kind: "call", data: { name: "__arrLit", args: items, rootName: null, recvName: null } };
  }
  parseObjectLiteral() {
    const sp = this.sp();
    this.expectPunct("{");
    const flat = [];
    while (!this.atPunct("}")) {
      const t = this.peek();
      let key;
      if (t.k === "Ident" || t.k === "Str" || t.k === "Int") { this.bump(); key = t.s; }
      else throw new Error(`syntax error at line ${t.line}:${t.col}: object literal key expected, found ${this.tokDesc(t)}`);
      // METHOD member: `name(params): Ret { body }` — reference semantics;
      // consume the whole member and record ONE violation instead of spraying
      if (this.atPunct("(") || this.atPunct("<")) {
        if (this.atPunct("<")) this.skipGenerics();
        this.skipParens();
        // optional return type: `: Ret`
        if (this.eatPunct(":")) {
          this.expectIdent();
          if (this.atPunct("<")) this.skipGenerics();
          if (this.atPunct("[")) this.skipBrackets();
        }
        this.skipBraces();
        this.vi(sp, "Law1State", `object-literal method \`${key}(...)\` — objects with methods are reference types`,
          "port the methods as free helper fns; the calls lower directly");
        if (!this.eatPunct(",")) break;
        continue;
      }
      // computed keys [expr]: skip
      if (this.atPunct("[")) { this.skipBrackets(); this.eatPunct(":"); const _ = this.parseExpr(); continue; }
      // getter/setter members
      if ((key === "get" || key === "set") && this.peek().k === "Ident" && !this.atPunct(":")) {
        const mname = this.bump().s;
        this.skipParens();
        this.skipBraces();
        this.vi(sp, "Law1State", `object-literal accessor \`${mname}\` — accessors are reference semantics`, "use a helper fn");
        if (!this.eatPunct(",")) break;
        continue;
      }
      if (!this.eatPunct(":") && !this.eatPunct("=")) {
        // v66.1: property shorthand { x } == { x: x }
        flat.push(identE(key, sp));
        flat.push(identE(key, sp));
        if (!this.eatPunct(",")) break;
        continue;
      }
      const val = this.parseExpr();
      flat.push(identE(key, sp));
      flat.push(val);
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct("}");
    return { span: sp, kind: "call", data: { name: "__obj", args: flat, rootName: null, recvName: null } };
  }
  parsePrimary() {
    const sp = this.sp();
    const t = this.peek();
    if (t.k === "Int")   { this.bump(); return { span: sp, kind: "lit", data: { text: t.s, litKind: "Int" } }; }
    if (t.k === "Float") {
      this.bump();
      // Q24.8 grid: the .lila checker caps float literals at 2 decimal
      // digits — quantize (deterministically, round-half-up) and note once
      let txt = t.s;
      const m = /^(-?\d+\.(\d+))$/.exec(txt);
      if (m && m[2].length > 2) {
        const q = (Math.round(parseFloat(txt) * 100) / 100).toFixed(2);
        if (!this._qNoted) {
          this._qNoted = true;
          this.note(sp, `float literal ${txt}`, `${q} (Q24.8 stores 2 decimal digits — literals snap to the grid)`);
        }
        txt = q;
      }
      return { span: sp, kind: "lit", data: { text: txt, litKind: "Fix" } };
    }
    if (t.k === "Str") {
      // a string literal becomes a compile-time atom; violations fire only
      // when an atom flows into STATE (parseLet / parseModuleState checks)
      this.bump();
      return { span: sp, kind: "atomRef", data: { name: t.s } };
    }
    if (t.k === "Ident") {
      if (t.s === "new") return this.parseNewExpr(sp);
      return this.parseIdentExpr(t.s, sp);
    }
    if (t.k === "Punct" && t.p === "(") {
      // arrow-function params? scan ahead: if the matching ) is followed by
      // an optional `: Ret` and then `=>`, consume the whole arrow and
      // report the closure (Law 1)
      const close = this.findMatchingTok(this.pos, "(", ")");
      if (close >= 0) {
        let k = close + 1;
        // optional return type: `: Ret` (with generics/arrays)
        if (this.toks[k] && this.toks[k].k === "Punct" && this.toks[k].p === ":" &&
            this.toks[k + 1] && this.toks[k + 1].k === "Ident") {
          k += 2;
          while (this.toks[k] && this.toks[k].k === "Punct" &&
                 (this.toks[k].p === "<" || this.toks[k].p === "[")) {
            if (this.toks[k].p === "<") { while (this.toks[k] && !(this.toks[k].k === "Punct" && this.toks[k].p === ">")) k++; if (this.toks[k]) k++; }
            else { while (this.toks[k] && !(this.toks[k].k === "Punct" && this.toks[k].p === "]")) k++; if (this.toks[k]) k++; }
          }
        }
        if (this.toks[k] && this.toks[k].k === "Punct" && this.toks[k].p === "=>") {
          this.pos = k + 1; // past ) [: Ret] and =>
          if (this.atPunct("{")) this.skipBraces();
          else {
            // expression-bodied arrow: consume exactly ONE expression so the
            // cursor lands on the `,` / `;` that follows (not the next statement)
            try { const _ = this.parseExpr(); } catch (e) { this.skipStmt(); }
          }
          this.vi(sp, "Law1State", "closures/lambdas are reference types — not in the deterministic subset",
            "name the behavior: a helper fn is a first-class citizen");
          return litInt(0);
        }
      }
      this.bump();
      const e = this.parseExpr();
      this.expectPunct(")");
      return e;
    }
    if (t.k === "Punct" && t.p === "{") return this.parseObjectLiteral();
    if (t.k === "Punct" && t.p === "[") return this.parseArrayLiteral();
    throw new Error(`syntax error at line ${t.line}:${t.col}: expected expression, found ${this.tokDesc(t)}`);
  }

  /** index of the token CLOSING the opener at `from` (-1 when unbalanced) */
  findMatchingTok(from, open, close) {
    let depth = 0;
    for (let i = from; i < this.toks.length; i++) {
      const t = this.toks[i];
      if (t.k === "Eof") return -1;
      if (t.k === "Punct" && t.p === open) depth += 1;
      else if (t.k === "Punct" && t.p === close) {
        depth -= 1;
        if (depth === 0) return i;
      }
    }
    return -1;
  }
  parseNewExpr(sp) {
    this.bump();
    const ty = this.expectIdent();
    if (this.eatPunct("<")) this.skipGenerics();
    if (this.atPunct("(")) {
      const args = this.parseCallArgs(false);
      this.vi(sp, "Law3Collections", `\`new ${ty}(...)\` heap-allocates — LILA state is flat, fixed, snapshot-safe`,
        `spawn rows with Lila.spawn(${ty}, { field: value })`);
      return litInt(0);
    }
    let fields = [];
    if (this.atPunct("{")) {
      const obj = this.parseObjectLiteral();
      if (obj.kind === "call" && obj.data.name === "__obj") fields = obj.data.args;
    }
    const tyExpr = identE(ty, sp);
    return { span: sp, kind: "call", data: { name: "__new", args: [tyExpr, ...fields], rootName: null, recvName: null } };
  }
  parseIdentExpr(id, sp) {
    if (id === "true" || id === "false") {
      this.bump();
      return { span: sp, kind: "lit", data: { text: id, litKind: "Bool" } };
    }
    if (id === "null" || id === "undefined") {
      this.bump();
      // v66.1: the zero row IS the null state — note, not a violation
      this.note(sp, `\`${id}\` -> 0`, "the zero row IS the null state (v66.1)");
      return litInt(0);
    }
    if (id === "this") {
      this.bump();
      if (this.methodEntityParam) {
        // bound: an entity param exists — `this` maps to the row handle
        return identE(this.methodEntityParam, sp);
      }
      if (this.methodClass) {
        // unbound INSIDE a class method — the auto-bind pass in
        // parseClassMethod resolves it (or injects `(e: Class)`)
        return identE("this", sp);
      }
      this.vi(sp, "Law1State", "`this` outside a class method has no lowering",
        "class methods lower to helpers with an entity param; `this` becomes that param");
      return litInt(0);
    }
    this.bump();
    if (this.atPunct("(")) {
      const args = this.parseCallArgs(false);
      // v67 P8b: TUPLE-LIFT INLINE MACRO. A lift whose arrow body was an
      // arrLit (rx = (x,y,z) => [x,-z,y]) expands AT THE CALL SITE into an
      // __arrLit with params substituted — chained tuple transforms
      // (w(ry(rx(..)))) collapse into ONE literal; parseLet's tuple path
      // lowers it to per-element globals. The lift fn itself is dead
      // (dropped by P5) — it never emits a call to __arrLit.
      const aliased0 = (this.fnAliases && this.fnAliases.get(id)) || id;
      if (this.__tupleLifts && this.__tupleLifts.has(aliased0)) {
        const tl = this.__tupleLifts.get(aliased0);
        // v67 P8b spread convention: a call passing ONE tuple literal to a
        // multi-param lift (rx([a,b,c]) with params x,y,z) binds element k
        // to param k. Args that are idents bind positionally; a 1-param
        // lift receiving a tuple binds p (the body already indexes p[k]).
        let bindings = null;
        if (args.length === 1 && args[0] && args[0].kind === "call" && args[0].data.name === "__arrLit"
            && (tl.params || []).length > 1) {
          const elems = args[0].data.args || [];
          bindings = (tl.params || []).map((pp, qi) => elems[qi] || { kind: "lit", data: { text: "0", litKind: "Int" } });
        }
        const subst = (item) => {
          const walk2 = (x) => {
            if (!x || typeof x !== "object") return x;
            if (Array.isArray(x)) return x.map(walk2);
            if (x.kind === "ident") {
              const qi = (tl.params || []).findIndex(q => q.name === x.data.name);
              if (qi >= 0) {
                const src = bindings ? bindings[qi] : (args[qi] || { kind: "lit", data: { text: "0", litKind: "Int" } });
                return JSON.parse(JSON.stringify(src));
              }
              return x;
            }
            for (const k of Object.keys(x)) if (k !== "span") x[k] = walk2(x[k]);
            return x;
          };
          return walk2(JSON.parse(JSON.stringify(item)));
        };
        const items = (tl.items || []).map(subst);
        return { span: sp, kind: "call", data: { name: "__arrLit", args: items, rootName: null, recvName: null } };
      }
      // v66.1: lifted local arrow — the alias carries the helper name
      const aliased = aliased0;
      return { span: sp, kind: "call", data: { name: aliased, args, rootName: null, recvName: null } };
    }
    // v67 P1b: a bare ident in ANY position resolves the in-scope lift
    // alias (arg position: drawCarAt(pose) sees the branch's lift).
    if (this.fnAliases && this.fnAliases.has(id)) {
      return identE(this.fnAliases.get(id), sp);
    }
    // v66.1: a bare wide-color const (DUST_A) -> its inline literal
    if (this.recordConsts && this.recordConsts.has(id)) {
      const litTxt = this.recordConsts.get(id);
      return { span: sp, kind: "lit", data: { text: litTxt, litKind: /^0x/.test(litTxt) ? "Int" : (/\./.test(litTxt) ? "Fix" : "Int") } };
    }
    return identE(id, sp);
  }
  convertMethodCall(recv, name, args, sp) {
    const recvName = recv.kind === "ident" ? recv.data.name : null;
    // ===== v66.1 POOL METHODS (JS array semantics, lowered) =====
    if (recvName && this.pools.has(recvName)) {
      const pool = this.pools.get(recvName);
      const n = pool.n;
      if (name === "length") return identE(n, sp);
      if (name === "push") {
        // x.push({...}) -> write fields at index n; n = n + 1.
        // The arg is __obj([key, val...]) — lower to a WRITER node the
        // emit layer expands (statement position) or to n-1 handle (value
        // position; the cart only uses push as a statement).
        const rec = args[0];
        if (rec && rec.kind === "call" && rec.data.name === "__obj") {
          return { span: sp, kind: "poolPush", data: { pool: recvName, rec } };
        }
        // v66.1: push(<call producing the record>) — JS evaluates the arg
        // FIRST (the call writes the fields via its record param), then
        // appends. Statement lowering: the call, then _n++.
        if (rec && rec.kind === "call") {
          return { span: sp, kind: "poolPushCall", data: { pool: recvName, call: rec } };
        }
        return identE(n, sp);
      }
      if (name === "splice") {
        // x.splice(i, 1) -> shift [i+1..n) down; n = n - 1.
        return { span: sp, kind: "poolSplice", data: { pool: recvName, start: args[0], del: args[1] } };
      }
      if (name === "pop") {
        return { span: sp, kind: "poolPop", data: { pool: recvName } };
      }
    }
    // ---- Law 5: M.* matrix library → matOp nodes (folded later) ----
    if (recvName === "M" && this.isMatrixLibrary) {
      return this.lowerMatrixCall(name, args, sp);
    }
    // ---- Law 5: G.* geometry registry → geomRef nodes ----
    if (recvName === "G" && this.isGeomRegistry) {
      // the mesh slot registers when the draw() call folds the model matrix
      return { span: sp, kind: "geomRef", data: { name } };
    }
    // Math.* -> intrinsics. v67: raw pre-rendered text traps free names
    // (nlq*ll inside floor(...)); record them so the P2 capture walk can
    // collect and rename them (raw nodes carry no ident children).
    if (recvName === "Math" || recvName === "math") {
      const m = __lila.mapMathCall(name, args.map(a => __lila.exprText(a)));
      if (m.ok) {
        if (m.note) this.note(sp, `Math.${name}()`, `${m.text}  (${m.note})`);
        return { span: sp, kind: "raw", data: { text: m.text }, __rawArgs: args };
      }
      this.vi(sp, "Law2Numbers", `Math.${name}: ${m.why}`, m.hint);
      return litInt(0);
    }
    if (recvName === "Date" || recvName === "performance") {
      if (name.toLowerCase() === "now") {
        this.note(sp, `${recvName}.now()`, "frame() (the engine's 60Hz counter — deterministic time)");
        return { span: sp, kind: "call", data: { name: "frame", args: [], rootName: null, recvName: null } };
      }
    }
    // Lila.*
    if (recvName === "Lila" || recvName === "lila") return this.convertLilaExprCall(name, args, sp);
    // .length on a declared arr global -> its capacity
    if (name === "length" && recv.kind === "ident" && this.arrGlobals.has(recv.data.name)) {
      return litInt(this.arrGlobals.get(recv.data.name).cap);
    }
    // everything else — host receivers classify as host-surface; unknown
    // objects report Law-1 reference semantics
    const hostRecv = recvName && (__lila.HOST_ROOTS.has(recvName) || recvName === "gl" || recvName === "ctx" || recvName === "canvas" || recvName === "cv" || recvName === "AC" || recvName === "actx");
    if (hostRecv) {
      const replacement = __lila.HOST_ROOTS.has(recvName) ? __lila.HOST_ROOTS.get(recvName)[1] : "the engine owns this surface (Lila.draw / Lila.sfx / Lila.key) — express it in a draw() system";
      return { span: sp, kind: "hostCall", data: { api: `${recvName}.${name}()`, replacement } };
    }
    this.vi(sp, "Law1State", `\`${recvName}.${name}(...)\` — method calls on host objects are reference semantics`,
      "the TS surface calls free functions, Lila.*, and Math.* only");
    return litInt(0);
  }
  // ---- Law 5: 3D lowering helpers ----
  /**
   * Lower an M.* matrix-library call to a matOp AST node.
   * These nodes are folded by foldMatrix() to extract position/yaw/scale.
   *   M.trans(x,y,z) → {kind:"matOp", op:"trans", x,y,z}
   *   M.scale(x,y,z) → {kind:"matOp", op:"scale", x,y,z}
   *   M.rotY(a)      → {kind:"matOp", op:"rotY", a}
   *   M.rotX(a)      → {kind:"matOp", op:"rotX", a}
   *   M.rotZ(a)      → {kind:"matOp", op:"rotZ", a}
   *   M.mul(a,b)     → {kind:"matOp", op:"mul", a,b}
   *   M.lookAt(e,t,u)→ camera extraction (sets this.cam3)
   *   M.persp(...)   → noted (LILA has fixed 90° fov)
   */
  lowerMatrixCall(name, args, sp) {
    const at = (i) => args[i] ? __lila.exprText(args[i]) : "0";
    if (name === "trans" || name === "scale") {
      return { span: sp, kind: "matOp", data: { op: name, x: at(0), y: at(1), z: at(2) } };
    }
    if (name === "rotY" || name === "rotX" || name === "rotZ") {
      return { span: sp, kind: "matOp", data: { op: name, a: at(0) } };
    }
    if (name === "mul") {
      return { span: sp, kind: "matOp", data: { op: "mul", a: args[0] || litInt(0), b: args[1] || litInt(0) } };
    }
    if (name === "lookAt") {
      // M.lookAt([ex,ey,ez], [tx,ty,tz], [ux,uy,uz])
      // LILA draw-space is x-right / y-forward / z-up — authored directly in
      // the source, so NO axis swap happens here (the swap was the WebGL
      // posture; v3 of Law 5 drops it). The camera becomes cam3(x, y, z,
      // yaw, pitch) where yaw/pitch are computed AT COMPILE TIME from the
      // eye/target literals (render3d.zig: yaw 0 faces +y, pitch tilts the
      // view; 4096 ang = 360°). Non-literal poses fall back to yaw 0.
      const eye = args[0], tgt = args[1];
      const isArr = (e) => e && e.kind === "call" && e.data.name === "__arrLit";
      const arrItem = (e, i) => isArr(e) && e.data.args[i] ? __lila.exprText(e.data.args[i]) : "0";
      const ex = arrItem(eye, 0), ey = arrItem(eye, 1), ez = arrItem(eye, 2);
      const tx = arrItem(tgt, 0), ty = arrItem(tgt, 1), tz = arrItem(tgt, 2);
      const num = (s) => /^-?\d+(\.\d+)?$/.test(s) ? parseFloat(s) : null;
      const nEX = num(ex), nEY = num(ey), nEZ = num(ez), nTX = num(tx), nTY = num(ty), nTZ = num(tz);
      let yaw = "0", pitch = "0";
      if ([nEX, nEY, nEZ, nTX, nTY, nTZ].every((v) => v !== null)) {
        const dx = nTX - nEX, dy = nTY - nEY, dz = nTZ - nEZ;
        const ground = Math.hypot(dx, dy) || 1e-6;
        const yawDeg = Math.atan2(dx, dy) * 180 / Math.PI;      // sin=yaw→dx, cos=yaw→dy
        const pitchDeg = Math.atan2(dz, ground) * 180 / Math.PI; // target at screen center
        const toAng = (deg) => String(Math.round(deg * 4096 / 360));
        yaw = toAng(yawDeg);
        pitch = toAng(pitchDeg);
      }
      this.cam3 = { ex, ey, ez, yaw, pitch, span: sp };
      this.note(sp, `M.lookAt(eye, target, up)`,
        `Law 5: cam3(${ex}, ${ey}, ${ez}, ${yaw}, ${pitch}) — eye/target folded at compile time (ang: 4096 = 360°)`);
      return litInt(0);
    }
    if (name === "persp") {
      this.note(sp, `M.persp(fov, asp, near, far)`, `Law 5: LILA has fixed 90° FOV — perspective noted but not lowered`);
      return litInt(0);
    }
    // any other M.* method — return as opaque matOp (can't fold)
    return { span: sp, kind: "matOp", data: { op: "opaque", name } };
  }

  /**
   * Fold a matOp tree to extract { x, y, z, yaw, roll, pitch, sx, sy, sz }.
   * Handles the common pattern: M.mul(M.trans(x,y,z), M.mul(M.rotY(a), M.scale(sx,sy,sz)))
   * v3.1: M.rotZ(a) (roll) and M.rotX(a) (pitch) ride along as pose fields —
   * a LITERAL angle bakes into the mesh soup (registerFoldedMesh); a dynamic
   * angle is reported as not-foldable (draw3d has no runtime roll/pitch).
   */
  foldMatrix(e) {
    if (!e || e.kind !== "matOp") return null;
    const op = e.data.op;
    if (op === "trans") return { x: e.data.x, y: e.data.y, z: e.data.z, yaw: "0", roll: "0", pitch: "0", sx: "1", sy: "1", sz: "1" };
    if (op === "scale") return { x: "0", y: "0", z: "0", yaw: "0", roll: "0", pitch: "0", sx: e.data.x, sy: e.data.y, sz: e.data.z };
    if (op === "rotY") return { x: "0", y: "0", z: "0", yaw: e.data.a, roll: "0", pitch: "0", sx: "1", sy: "1", sz: "1" };
    if (op === "rotZ") return { x: "0", y: "0", z: "0", yaw: "0", roll: e.data.a, pitch: "0", sx: "1", sy: "1", sz: "1" };
    if (op === "rotX") return { x: "0", y: "0", z: "0", yaw: "0", roll: "0", pitch: e.data.a, sx: "1", sy: "1", sz: "1" };
    if (op === "mul") {
      const a = this.foldMatrix(e.data.a);
      const b = this.foldMatrix(e.data.b);
      if (!a && !b) return null;
      if (!a) return b;
      if (!b) return a;
      // combine: a is outer (applied last), b is inner (applied first)
      // For M.mul(M.trans(x,y,z), M.scale(sx,sy,sz)): pos from trans, scale from inner
      // For M.mul(M.trans(x,y,z), M.mul(M.rotY(a), M.scale(...))): pos from trans, yaw from rotY, scale from scale
      // v3.1 pose: roll/pitch merge like yaw — the outer value wins, and a
      // conflicting non-zero pair (both sides set it) means a double
      // rotation draw3d cannot express — refuse the fold
      for (const pose of ["yaw", "roll", "pitch"]) {
        if (a[pose] !== "0" && b[pose] !== "0") return null; // stacked same-axis rotations — opaque
      }
      return {
        x: a.x !== "0" ? a.x : (b.x !== "0" ? b.x : "0"),
        y: a.y !== "0" ? a.y : (b.y !== "0" ? b.y : "0"),
        z: a.z !== "0" ? a.z : (b.z !== "0" ? b.z : "0"),
        yaw: a.yaw !== "0" ? a.yaw : (b.yaw !== "0" ? b.yaw : "0"),
        roll: a.roll !== "0" ? a.roll : (b.roll !== "0" ? b.roll : "0"),
        pitch: a.pitch !== "0" ? a.pitch : (b.pitch !== "0" ? b.pitch : "0"),
        sx: b.sx !== "1" ? b.sx : (a.sx !== "1" ? a.sx : "1"),
        sy: b.sy !== "1" ? b.sy : (a.sy !== "1" ? a.sy : "1"),
        sz: b.sz !== "1" ? b.sz : (a.sz !== "1" ? a.sz : "1"),
      };
    }
    return null;
  }

  /** The unit box mesh data for draw3d: 12 tris × 3 verts × 3 cells = 108 i32 values.
   *  Q24.8 fixed-point, unit cube [-0.5, 0.5]³. Stored as a flat arr global. */
  boxMeshData() {
    const s = "256"; // 0.5 in Q24.8 = 256/512
    const n = "-256";
    // 12 triangles: +X, -X, +Y, -Y, +Z, -Z faces, 2 tris each
    return [
      // +X face
      s, n, n,  s, n, s,  s, s, s,
      s, n, n,  s, s, s,  s, s, n,
      // -X face
      n, n, n,  n, s, n,  n, s, s,
      n, n, n,  n, s, s,  n, n, s,
      // +Y face
      n, s, n,  n, s, s,  s, s, s,
      n, s, n,  s, s, s,  s, s, n,
      // -Y face
      n, n, n,  s, n, n,  s, n, s,
      n, n, n,  s, n, s,  n, n, s,
      // +Z face
      n, n, s,  n, s, s,  s, s, s,
      n, n, s,  s, s, s,  s, n, s,
      // -Z face
      n, n, n,  s, n, n,  s, s, n,
      n, n, n,  s, s, n,  n, s, n,
    ];
  }

  /**
   * Register (or reuse) the baked mesh slot for a folded draw call:
   * one slot per distinct shape+dims(+pose) — `box_180_55_330`,
   * `box_200_340_55_r113` (rolled 113 ang) — later emitted as
   * `mesh <name> from "<name>.obj" scale 1.0;` and compiled to a baked
   * global array (zero init instructions, the v23.2 door).
   * v3.1: a LITERAL M.rotZ/M.rotX angle bakes a posed soup; a dynamic
   * angle downgrades to the un-posed slot with a note (draw3d rotates
   * yaw only at runtime — quantize the pose in the source to literals).
   */
  registerFoldedMesh(geomName, folded, sp) {
    const shape = ["box", "pyr", "wedge", "cyl"].includes(geomName) ? geomName : "box";
    const isNum = (s) => /^-?\d+(\.\d+)?$/.test(String(s).trim());
    let sx = folded.sx, sy = folded.sy, sz = folded.sz;
    if (!(isNum(sx) && isNum(sy) && isNum(sz))) {
      // dynamic dims — fall back to the shape's unit slot (visual approximation)
      sx = shape === "pyr" ? "1.1" : shape === "wedge" ? "3.6" : shape === "cyl" ? "0.42" : "1";
      sy = shape === "pyr" ? "1.1" : shape === "wedge" ? "4.2" : shape === "cyl" ? "0.84" : "1";
      sz = shape === "pyr" ? "1.1" : shape === "wedge" ? "1.15" : shape === "cyl" ? "0.84" : "1";
      this.note(sp, `draw(G.${geomName}, ...) dynamic dims`, `Law 5: folded to the unit ${shape} slot (${sx}x${sy}x${sz}) — per-call scale is not expressible in draw3d`);
    }
    let roll = 0, pitch = 0;
    const poseOf = (raw, what) => {
      const s = String(raw || "0").trim();
      if (s === "0") return 0;
      if (isNum(s)) return parseFloat(s);
      this.note(sp, `draw(G.${geomName}, ...) dynamic ${what}`, `Law 5: dynamic ${what} angle not expressible in draw3d — quantize to literal M.${what === "roll" ? "rotZ" : "rotX"} branches`);
      return 0;
    };
    roll = poseOf(folded.roll, "roll");
    pitch = poseOf(folded.pitch, "pitch");
    const fx = parseFloat(sx), fy = parseFloat(sy), fz = parseFloat(sz);
    const name = __lila.meshName(shape, fx, fy, fz, roll, pitch);
    if (!this.meshes.has(name)) {
      const entry = { name, shape, sx: fx, sy: fy, sz: fz, nVerts: __lila.SHAPE_VERTS[shape] || 36, obj: __lila.meshObjText(shape, fx, fy, fz, roll, pitch) };
      this.meshes.set(name, entry);
      this.note(sp, `mesh slot \`${name}\``, `Law 5: baked ${shape} ${fx}x${fy}x${fz}${roll ? ` roll ${Math.round(roll)}ang` : ""}${pitch ? ` pitch ${Math.round(pitch)}ang` : ""} (${entry.nVerts} verts) — mesh ${name}.obj, zero init cost`);
    }
    return this.meshes.get(name);
  }

  convertLilaExprCall(name, args, sp) {
    const lower = name.toLowerCase();
    if (lower === "key" || lower === "btn" || lower === "keydown" || lower === "pressed") {
      // Lila.btn("fire") / Lila.key("left") → key(#atom) — the .lila input
      // test builtin (both names mean the same edge-free level read)
      const first = args[0];
      let atom = "left";
      if (first && first.kind === "atomRef") atom = first.data.name;
      else this.vi(sp, "FrontSyntax", "the input read takes the key atom string", `Lila.btn("fire") → key(#fire)`);
      if (!this.renderSpec.keys.includes(atom)) this.renderSpec.keys.push(atom);
      return { span: sp, kind: "call", data: { name: "key", args: [{ span: sp, kind: "atomRef", data: { name: atom } }], rootName: "Lila", recvName: "Lila" } };
    }
    // v3.1: the cam3-aware world->screen reads (billboard anchoring, popups
    // pinned to world points — the original's popupAt/w2s pattern):
    //   let sc = Lila.proj3(x, y, z);  // returns Q24.8 px-per-world-unit scale,
    //                                  // stashes screen x/y + ok
    //   Lila.draw("cloud", Lila.projx(), Lila.projy(), 0, sc * W / NATIVE, rgba)
    //   if (Lila.projok()) { ... }     // 1 = the point is in front of cam3
    if (lower === "projx" || lower === "projy" || lower === "projok") {
      return { span: sp, kind: "call", data: { name: lower, args: [], rootName: "Lila", recvName: "Lila" } };
    }
    const passthrough = new Set(["count","rand","ang","anim","saved","savedf","save","sin","cos","abs","min","max","floor","ceil","round","clamp","lerp","dist","atan2","frame","noise1","noise2","camera","sfx","music","music_vol","shake","goto"]);
    return { span: sp, kind: "call", data: { name: lower, args, rootName: "Lila", recvName: "Lila" } };
  }

  // ---------------- Lila.* config statements ----------------
  parseLilaConfigStmt() {
    const sp = this.sp();
    this.bump();
    this.expectPunct(".");
    const name = this.expectIdent();
    this.expectPunct("(");
    const vals = [];
    while (!this.atPunct(")")) {
      vals.push(this.parseVal());
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct(")");
    this.applyConfig(name, vals, sp);
    this.eatPunct(";");
  }

  parseVal() {
    const t = this.peek();
    if (t.k === "Str")   { this.bump(); return t.s; }
    if (t.k === "Int")   { this.bump(); return { _v: "int", text: t.s }; }
    if (t.k === "Float") { this.bump(); return { _v: "float", text: t.s }; }
    if (t.k === "Ident") {
      if (t.s === "true")  { this.bump(); return true; }
      if (t.s === "false") { this.bump(); return false; }
      if (t.s === "null")  { this.bump(); return null; }
      this.bump(); return { _v: "ident", text: t.s };
    }
    if (t.k === "Punct" && t.p === "-") {
      this.bump();
      const n = this.peek();
      if (n.k === "Int")   { this.bump(); return { _v: "int", text: "-" + n.s }; }
      if (n.k === "Float") { this.bump(); return { _v: "float", text: "-" + n.s }; }
      throw new Error(`syntax error at line ${this.peek().line}:${this.peek().col}: expected number after '-'`);
    }
    if (t.k === "Punct" && t.p === "[") {
      this.bump();
      const items = [];
      while (!this.atPunct("]")) {
        items.push(this.parseVal());
        if (!this.eatPunct(",")) break;
      }
      this.expectPunct("]");
      return items;
    }
    if (t.k === "Punct" && t.p === "{") {
      this.bump();
      const o = {};
      while (!this.atPunct("}")) {
        const k = this.peek();
        let key;
        if (k.k === "Ident" || k.k === "Str" || k.k === "Int") { this.bump(); key = k.s; }
        else throw new Error(`syntax error at line ${k.line}:${k.col}: config key expected, found ${this.tokDesc(k)}`);
        this.expectPunct(":");
        o[key] = this.parseVal();
        if (!this.eatPunct(",")) break;
      }
      this.expectPunct("}");
      return o;
    }
    throw new Error(`syntax error at line ${t.line}:${t.col}: expected config value, found ${this.tokDesc(t)}`);
  }

  applyConfig(name, args, sp) {
    const lower = name.toLowerCase();
    switch (lower) {
      case "game": {
        const o = objArg(args[0]);
        this.game = {
          title: o.title || "LILA",
          width: numVal(o.width, 96),
          height: numVal(o.height, 64),
          wrap: !!o.wrap,
          worldW: o.world_w !== undefined ? numVal(o.world_w, 0) : (o.worldW !== undefined ? numVal(o.worldW, 0) : undefined),
          worldH: o.world_h !== undefined ? numVal(o.world_h, 0) : (o.worldH !== undefined ? numVal(o.worldH, 0) : undefined),
          span: sp,
        };
        break;
      }
      case "world": {
        const o = objArg(args[0]);
        this.renderSpec.world = {
          space: typeof o.space === "string" ? o.space : "2D_plane",
          camera: typeof o.camera === "string" ? o.camera : "locked",
          angle: o.angle !== undefined ? numVal(o.angle, 0) : null,
          bounds: Array.isArray(o.bounds) ? o.bounds.map(v => numVal(v, 0)) : null,
          span: sp,
        };
        break;
      }
      case "entities": {
        const o = objArg(args[0]);
        const layers = [];
        for (const [n, v] of Object.entries(o)) {
          if (Array.isArray(v) && v.length >= 2) layers.push({ name: n, class: strVal(v[0], "static_grid"), max_n: numVal(v[1], 0), span: sp });
        }
        this.renderSpec.layers = layers;
        break;
      }
      case "lighting": {
        const o = objArg(args[0]);
        let sun = null;
        if (Array.isArray(o.sun)) {
          const dirParts = [];
          let soft = false;
          for (const v of o.sun) {
            if (typeof v === "string") soft = (v === "soft_penumbra");
            else if (v && v._v === "int") dirParts.push(parseInt(v.text, v.text.startsWith("0x") ? 16 : 10));
            else if (v && v._v === "float") dirParts.push(parseFloat(v.text));
            else if (typeof v === "number") dirParts.push(v);
          }
          sun = [dirParts.join(" "), soft];
        }
        this.renderSpec.lighting = { sun, lamps: numVal(o.lamps, 0), span: sp };
        break;
      }
      case "style": {
        const o = objArg(args[0]);
        this.renderSpec.style = {
          name: typeof o.name === "string" ? o.name : "main",
          cel: Array.isArray(o.light) ? o.light.map(v => numVal(v, 0)) : null,
          sun: Array.isArray(o.sun) ? o.sun.map(v => numVal(v, 0)) : null,
          ramp: null,
          fog: Array.isArray(o.fog) ? [numVal(o.fog[0], 0), numVal(o.fog[1], 0), numVal(o.fog[2], 0)] : null,
          quantize: o.quantize !== undefined ? numVal(o.quantize, 0) : null,
          span: sp,
        };
        break;
      }
      case "render": {
        const o = objArg(args[0]);
        const prims = Array.isArray(o.prims) ? o.prims.map(p => Array.isArray(p) ? [strVal(p[0], ""), strVal(p[1], ""), numVal(p[2], 0)] : ["", "", 0]) : [];
        this.renderSpec.render = {
          prims, style: typeof o.style === "string" ? o.style : null,
          maxPrims: o.maxPrims !== undefined ? numVal(o.maxPrims, 0) : (o.max_prims !== undefined ? numVal(o.max_prims, 0) : null),
          tile: o.tile !== undefined ? numVal(o.tile, 0) : null,
          span: sp,
        };
        break;
      }
      case "global": {
        const o = objArg(args[0]);
        for (const [n, v] of Object.entries(o)) {
          if (Array.isArray(v) && v.length >= 2) {
            const tname = strVal(v[0], "fixed");
            const spec = __lila.resolveType(tname);
            if (spec.kind === "scalar") {
              const defText = (v[1] && v[1]._v) ? v[1].text : String(v[1]);
              if (!this.globalNames.has(n)) {
                this.globalNames.add(n);
                this.globals.push({ name: n, ty: spec.ty, arr: null, def: { text: defText, kind: "Int" }, span: sp });
              }
            } else if (spec.kind === "rejected") {
              this.vi(sp, "Law2Numbers", `global \`${n}\` has type \`${tname}\` — exceeds the 16-bit narrow-int cap`, "use s16/u16/i64/u64/fixed/f32/f64/bool/ang");
            }
          }
        }
        break;
      }
      case "pool": {
        const ty = args[0] && args[0]._v === "ident" ? args[0].text : "Enemy";
        const cap = args[1] && args[1]._v === "int" ? parseInt(args[1].text, 10) : 0;
        let ent = this.entities.find(e => e.name === ty);
        if (!ent) { ent = { name: ty, role: "pool", cap, fields: [], span: sp }; this.entities.push(ent); }
        else { ent.role = "pool"; ent.cap = cap; }
        break;
      }
      case "queue": {
        const nm = args[0] && (args[0]._v === "ident" || typeof args[0] === "string") ? (args[0].text || args[0]) : "q";
        const cap = args[1] && args[1]._v === "int" ? parseInt(args[1].text, 10) : 8;
        this.chans.push({ name: nm, cap, isQueue: true, span: sp });
        break;
      }
      case "stack": {
        const nm = args[0] && (args[0]._v === "ident" || typeof args[0] === "string") ? (args[0].text || args[0]) : "s";
        const cap = args[1] && args[1]._v === "int" ? parseInt(args[1].text, 10) : 8;
        this.chans.push({ name: nm, cap, isQueue: false, span: sp });
        break;
      }
      case "textsource": {
        const a0 = args[0], a1 = args[1];
        if (typeof a0 === "string" && typeof a1 === "string") this.renderSpec.texts.push([a0, a1]);
        break;
      }
      case "animsource": {
        const a0 = args[0];
        if (typeof a0 === "string") {
          const name = a0;
          const keys = [];
          const a1 = args[1];
          if (a1 && typeof a1 === "object" && !Array.isArray(a1) && a1._v === undefined) {
            const sorted = Object.entries(a1).map(([k, v]) => [parseInt(k, 10), numVal(v, 0)]).sort((a, b) => a[0] - b[0]);
            for (const [t, v] of sorted) keys.push([t, v]);
          } else if (Array.isArray(a1)) {
            for (const pair of a1) {
              if (Array.isArray(pair) && pair.length === 2) keys.push([numVal(pair[0], 0), numVal(pair[1], 0)]);
            }
          }
          this.renderSpec.anims.push([name, keys]);
        }
        break;
      }
      case "sprite": {
        const name = typeof args[0] === "string" ? args[0] : null;
        const scale = numVal(args[1], 8);
        const poly = Array.isArray(args[2]) ? args[2].map(v => numVal(v, 0)) : [];
        const fill = args[3];
        const opts = objArg(args[4]);
        const fillHex = (fill && fill._v === "int" && fill.text.startsWith("0x"))
          ? "0x" + fill.text.slice(2).padStart(6, "0").toUpperCase()
          : "0xFFFFFF";
        if (name && poly.length >= 6 && poly.length % 2 === 0) {
          this.renderSpec.sprites.push({
            name, scale, poly, fill: fillHex, add: !!opts.add,
            grad: opts.grad && opts.grad._v === "int" && opts.grad.text.startsWith("0x")
              ? "0x" + opts.grad.text.slice(2).padStart(6, "0").toUpperCase() : null,
            span: sp,
          });
        }
        break;
      }
      case "sfxsource": {
        const a0 = args[0];
        if (typeof a0 === "string") {
          this.renderSpec.sounds.push([
            a0, strVal(args[1], "square"), numVal(args[2], 440),
            numVal(args[3], 0), numVal(args[4], 20), numVal(args[5], 10),
          ]);
        }
        break;
      }
      case "arrglobal": {
        // Lila.arrGlobal("name", cap) — explicit arr declaration
        const nm = typeof args[0] === "string" ? args[0] : "buf";
        // v67 P12: resolve the cap arg — a const-ident (SOUP_CAP) or folded
        // literal; fall back 8 only if neither (never for real soup decls).
        // v67 P12: fold the cap arg — literal, const-ident, or a literal
        // arithmetic tree (3 * 2000). Falls back to 8 only for non-numeric.
        const foldNum = (e) => {
          if (!e) return null;
          if (e.kind === "lit") { const v = parseFloat(e.data.text); return isNaN(v) ? null : v; }
          if (e.kind === "ident") {
            if (this.constValues) { const cv = this.constValues.get(e.data.name); if (typeof cv === "number") return cv; }
            const g = this.globals.find(g2 => g2.name === e.data.name);
            if (g && g.def) { const v = parseFloat(g.def.text); if (!isNaN(v)) return v; }
            const rc = this.recordConsts && this.recordConsts.get(e.data.name);
            if (rc) { const v = parseFloat(rc); if (!isNaN(v)) return v; }
            return null;
          }
          if (e.kind === "binary") {
            const a = foldNum(e.data.lhs), b = foldNum(e.data.rhs);
            if (a === null || b === null) return null;
            switch (e.data.op) { case "add": return a + b; case "sub": return a - b;
              case "mul": return a * b; case "div": return b === 0 ? null : Math.floor(a / b);
              default: return null; }
          }
          if (e.kind === "unary" && e.data && e.data.op === "neg") { const v = foldNum(e.data.inner || e.data.val); return v === null ? null : -v; }
          return null;
        };
        let capN = foldNum(args[1]);
        if (capN === null && /^MESH[012]$/.test(nm)) capN = 6000;
        const cap = capN === null ? 8 : Math.max(3, Math.floor(capN));
        // v67 P11: soup arrs (MESH0..2) hold Q24.8 pseudo-view values —
        // fixed cells, not u16 (guarded writes assign Fixed).
        this.globals.push({ name: nm, ty: "fixed", arr: cap, def: null, span: sp });
        this.arrGlobals.set(nm, { ty: "fixed", cap });
        this.globalNames.add(nm);
        break;
      }
      case "key": {
        const a0 = args[0];
        if (typeof a0 === "string" && !this.renderSpec.keys.includes(a0)) this.renderSpec.keys.push(a0);
        break;
      }
      case "text": {
        // Lila.text("score", "SCORE") — the draw_text atom table
        const a0 = args[0], a1 = args[1];
        if (typeof a0 === "string" && !this.renderSpec.texts.some(([n]) => n === a0)) {
          this.renderSpec.texts.push([a0, typeof a1 === "string" ? a1 : a0.toUpperCase()]);
        }
        break;
      }
      default: break;
    }
  }
}

function numVal(v, fb) {
  if (typeof v === "number") return v;
  if (typeof v === "boolean") return v ? 1 : 0;
  if (v && v._v === "int")   return v.text.startsWith("0x") ? parseInt(v.text, 16) : parseInt(v.text, 10);
  if (v && v._v === "float") return parseFloat(v.text);
  if (typeof v === "string") { const n = Number(v); if (!isNaN(n)) return n; }
  return fb;
}
function strVal(v, fb) {
  if (typeof v === "string") return v;
  if (v && v._v === "ident") return v.text;
  return fb;
}
function objArg(v) {
  if (v && typeof v === "object" && !Array.isArray(v) && v._v === undefined) return v;
  return {};
}

function takeSpawnArgs(args, sp, p) {
  const it = args[Symbol.iterator]();
  const first = it.next().value;
  if (first && first.kind === "ident") {
    const ty = first.data.name;
    const second = it.next().value;
    let fields = [];
    if (second && second.kind === "call" && second.data.name === "__obj") {
      const flat = second.data.args;
      for (let i = 0; i < flat.length; i += 2) {
        const k = flat[i], v = flat[i + 1];
        if (k && k.kind === "ident") fields.push([k.data.name, v]);
      }
    }
    return { ty, fields };
  }
  if (first && first.kind === "call" && first.data.name === "__new") {
    const inner = first.data.args[Symbol.iterator]();
    const tyExpr = inner.next().value;
    const ty = tyExpr && tyExpr.kind === "ident" ? tyExpr.data.name : "";
    const fields = [];
    while (true) {
      const k = inner.next();
      if (k.done) break;
      const v = inner.next();
      if (v.done) break;
      if (k.value.kind === "ident") fields.push([k.value.data.name, v.value]);
    }
    return { ty, fields };
  }
  p.vi(sp, "FrontSyntax", "spawn needs the entity type and a field initializer",
    `TS: Lila.spawn(Orb, { x: 1.0, y: 2.0 })`);
  return { ty: "Enemy", fields: [] };
}


// === scripts/front/parser_cs.mjs ===
// front/parser_cs.mjs — the C# frontend (v2).
//
// A subclass of the TS parser sharing the whole statement/expression core
// (the two languages are lexically identical after the top-level shape);
// the C#-specific layer:
//
//   using X.Y;                          -> skipped (host namespaces)
//   [LilaGame(Title = "...", ...)]      -> Lila.game({...}) config
//   [LilaWorld / LilaLayer / LilaLighting / LilaStyle / LilaRender /
//    LilaText(Name =, Value =) / LilaPool(Capacity =)]
//   namespace N { ... }                 -> TRANSPARENT: items recurse inside
//   public struct S { public fixed x; } -> entity S
//   public class C { scalar fields }    -> entity C (+ methods -> helpers)
//   public static class Sys {           -> globals + fns
//     public static u16 t = 0;
//     public static void Update(ref Enemy e) { ... }
//     public static void Draw() { ... }
//     public static void Init() { ... }
//     public static fixed Helper(fixed a) { ... }
//     public static fixed Prop => a * 2;   (expression-bodied)
//   }
//   foreach (var o in Lila.All<Orb>())  -> for (o: Orb)
//   for (u8 i = 0; i < n; i++)           -> forNum / while
//   Lila.Spawn(new Orb { x = 1.0 })     -> spawn Orb { x: 1.0 }
//   Lila.Key("fire") / Math.Sin(x)      -> key(#fire) / sin(ang(x * k))
//   Console.WriteLine / System.*        -> host-excluded (dropped, recorded)
//   var x = 5; / fixed dx = 1.0;         -> let x = 5; / let dx = 1.0;
//
// Everything else (if/while/switch/do/++/--/Math.*/lambdas/...) shares the
// TS lowering surface — C-family is C-family after the declarations.



function identE(name, sp) { return { span: sp, kind: "ident", data: { name } }; }
__lila.CsParser = class CsParser extends __lila.TsParser {
    constructor(toks) {
    super(toks);
    // C# uses the C# host-root table
    this.hostRoots = __lila.HOST_ROOTS_CS;
    /** `Class.Static` / bare `Static` (inside the class) -> global name */
    this.staticMembers = new Map();
    /** bare `Method()` / `Class.Method()` -> the mangled fn name */
    this.fnAliases = new Map();
    /** declared class names (method-call receivers resolve to helpers) */
    this.classNames = new Set();
  }

  // ---------------- top level ----------------
  parseTop() {
    while (true) {
      const t = this.peek();
      if (t.k === "Eof") return;
      if (t.k === "Punct" && t.p === ";") { this.bump(); continue; }
      const start = this.pos;
      try {
        this.parseTopItem();
      } catch (e) {
        const m = /line (\d+):(\d+): (.*)$/.exec(e.message || "");
        const sp = m ? { line: +m[1], col: +m[2] } : this.sp();
        const msg = m ? m[3] : String(e.message || e);
        this.viol.push({ span: sp, code: "FrontSyntax", msg, hint: "skipped — the rest of the file is still surveyed" });
        this.pos = Math.max(this.pos, start);
        if (this.pos === start) this.bump();
        this.skipStmt();
        this.skipBraces();
      }
    }
  }

  parseTopItem() {
    const t = this.peek();
    if (t.k !== "Ident" && !(t.k === "Punct" && t.p === "[")) {
      throw new Error(`syntax error at line ${t.line}:${t.col}: not in the C# surface: ${this.tokDesc(t)}`);
    }
    const k = t.s;
    if (k === "using") { this.skipStmt(); return; }
    if (t.k === "Punct" && t.p === "[") { this.parseAttributes(); return; }
    if (k === "namespace") { this.parseNamespace(); return; }
    if (["public","private","internal","protected","static","partial","abstract","sealed","readonly","unsafe","ref","partial"].includes(k)) {
      // modifiers — peek what follows
      const save = this.pos;
      while (this.peek().k === "Ident" && ["public","private","internal","protected","static","partial","abstract","sealed","readonly","unsafe","new"].includes(this.peek().s)) this.bump();
      const nxt = this.peek();
      if (nxt.k === "Ident" && (nxt.s === "class" || nxt.s === "struct")) {
        this.pos = save;
        this.parseClassCs(nxt.s === "struct");
        return;
      }
      if (nxt.k === "Ident" && (nxt.s === "void" || isScalarType(nxt.s))) {
        // a method outside a class — unusual; treat as the static-class body
        this.pos = save;
        this.parseCsMethod();
        return;
      }
      this.pos = save;
      this.bump();
      return;
    }
    if (k === "class" || k === "struct") { this.parseClassCs(k === "struct"); return; }
    if (k === "enum") { this.parseEnum(); return; }
    if (k === "Lila" || k === "lila") { this.parseLilaConfigStmt(); return; }
    if (k === "const") {
      // C# const local-at-top: `public const int X = 5;` handled in class; a
      // bare `const` here is rare — skip
      this.skipStmt();
      return;
    }
    throw new Error(`syntax error at line ${t.line}:${t.col}: not in the C# surface: \`${k}\``);
  }

  /** `[Attr(Name = v, ...)] [Attr2(...)] ...` — apply Lila* attrs, ignore host attrs. */
  parseAttributes() {
    const sp = this.sp();
    this.expectPunct("[");
    const attrs = [];
    while (!this.atPunct("]")) {
      // `[assembly: ...]` target prefix
      if (this.peek().k === "Ident" && this.peekAt(1).k === "Punct" && this.peekAt(1).p === ":") {
        this.bump(); this.bump();
      }
      let name = this.expectIdent();
      // qualified: Lila.LilaGame
      while (this.atPunct(".")) { this.bump(); name = this.expectIdent(); }
      const args = [];
      if (this.eatPunct("(")) {
        while (!this.atPunct(")")) {
          let key = null;
          // named args: Name = value  (or positional: just value)
          const save = this.pos;
          const maybeKey = this.ident();
          if (maybeKey !== null && this.atPunct("=") && !this.atPunct("==")) {
            this.bump();
            key = maybeKey;
          } else {
            this.pos = save;
          }
          const v = this.parseVal();
          args.push(key !== null ? [key, v] : v);
          if (!this.eatPunct(",")) break;
        }
        this.expectPunct(")");
      }
      attrs.push([name, args]);
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct("]");
    for (const [name, args] of attrs) this.applyAttr(name, args, sp);
  }

  applyAttr(name, args, sp) {
    const bare = name.replace(/^Lila/, "");
    const get = (k) => {
      for (const a of args) {
        if (Array.isArray(a) && a[0] === k) return a[1];
      }
      return undefined;
    };
    const first = () => args.find(a => !Array.isArray(a));
    switch (bare) {
      case "Game": {
        this.game = {
          title: strV(get("Title")) || "LILA",
          width: numV(get("Width"), 96),
          height: numV(get("Height"), 64),
          wrap: !!get("Wrap"),
          worldW: get("WorldW") !== undefined ? numV(get("WorldW"), 0) : (get("WorldW") !== undefined ? numV(get("WorldW")) : undefined),
          worldH: get("WorldH") !== undefined ? numV(get("WorldH"), 0) : undefined,
          span: sp,
        };
        break;
      }
      case "World": {
        this.renderSpec.world = {
          space: strV(get("Space")) || "2D_plane",
          camera: strV(get("Camera")) || "locked",
          angle: get("Angle") !== undefined ? numV(get("Angle"), 0) : null,
          bounds: Array.isArray(get("Bounds")) ? get("Bounds").map(v => numV(v, 0)) : null,
          span: sp,
        };
        break;
      }
      case "Layer": {
        const o = objV(args);
        for (const [n, v] of Object.entries(o)) {
          if (Array.isArray(v) && v.length >= 2) this.renderSpec.layers.push({ name: n, class: strV(v[0], "static_grid"), max_n: numV(v[1], 0), span: sp });
        }
        break;
      }
      case "Entities": {
        const o = objV(args);
        for (const [n, v] of Object.entries(o)) {
          if (Array.isArray(v) && v.length >= 2) this.renderSpec.layers.push({ name: n, class: strV(v[0], "static_grid"), max_n: numV(v[1], 0), span: sp });
        }
        break;
      }
      case "Lighting": {
        let sun = null;
        const s = get("Sun");
        if (Array.isArray(s)) {
          const dirParts = [];
          let soft = false;
          for (const v of s) {
            if (typeof v === "string") soft = (v === "soft_penumbra");
            else if (v && v._v) dirParts.push(parseFloat(v.text) || parseInt(v.text, 10) || 0);
            else if (typeof v === "number") dirParts.push(v);
          }
          sun = [dirParts.join(" "), soft];
        }
        this.renderSpec.lighting = { sun, lamps: numV(get("Lamps"), 0), span: sp };
        break;
      }
      case "Style": {
        this.renderSpec.style = {
          name: strV(get("Name")) || "main",
          cel: Array.isArray(get("Light")) ? get("Light").map(v => numV(v, 0)) : null,
          sun: Array.isArray(get("Sun")) ? get("Sun").map(v => numV(v, 0)) : null,
          ramp: null,
          fog: Array.isArray(get("Fog")) ? [numV(get("Fog")[0], 0), numV(get("Fog")[1], 0), numV(get("Fog")[2], 0)] : null,
          quantize: get("Quantize") !== undefined ? numV(get("Quantize"), 0) : null,
          span: sp,
        };
        break;
      }
      case "Render": {
        const prims = Array.isArray(get("Prims")) ? get("Prims").map(p => Array.isArray(p) ? [strV(p[0], ""), strV(p[1], ""), numV(p[2], 0)] : ["", "", 0]) : [];
        this.renderSpec.render = {
          prims,
          style: strV(get("Style")),
          maxPrims: get("MaxPrims") !== undefined ? numV(get("MaxPrims"), 0) : (get("MaxPrims") !== undefined ? numV(get("MaxPrims")) : null),
          tile: get("Tile") !== undefined ? numV(get("Tile"), 0) : null,
          span: sp,
        };
        break;
      }
      case "Text": {
        const n = strV(get("Name")), v = strV(get("Value"));
        if (n && v) this.renderSpec.texts.push([n, v]);
        break;
      }
      case "Pool": {
        const cap = numV(get("Capacity"), 0);
        // the capacity applies to the NEXT struct declaration
        this.pendingPoolCap = cap;
        break;
      }
      case "Queue": {
        const nm = strV(get("Name")) || "q";
        this.chans.push({ name: nm, cap: numV(get("Capacity"), 8), isQueue: true, span: sp });
        break;
      }
      case "Stack": {
        const nm = strV(get("Name")) || "s";
        this.chans.push({ name: nm, cap: numV(get("Capacity"), 8), isQueue: false, span: sp });
        break;
      }
      case "Sprite": {
        // [LilaSprite(Name = "car", Scale = 4, Poly = new[]{...}, Fill = 0xFF4B3E)]
        const poly = Array.isArray(get("Poly")) ? get("Poly").map(v => numV(v, 0)) : [];
        const fill = get("Fill");
        this.renderSpec.sprites.push({
          name: strV(get("Name")) || "car",
          scale: numV(get("Scale"), 8),
          poly, fill: fill && fill._v === "int" ? "0x" + fill.text.replace(/^0x/i, "").padStart(6, "0").toUpperCase() : "0xFFFFFF",
          add: !!get("Add"),
          grad: null,
          span: sp,
        });
        break;
      }
      case "Key": {
        const k = strV(first());
        if (k && !this.renderSpec.keys.includes(k)) this.renderSpec.keys.push(k);
        break;
      }
      default:
        // non-Lila attributes are host metadata — ignored
        break;
    }
  }

  /** namespace N { <items> } — TRANSPARENT: the items parse inside. */
  parseNamespace() {
    this.bump(); // namespace
    while (this.peek().k !== "Eof" && !this.atPunct("{")) this.bump();
    this.expectPunct("{");
    while (!this.atPunct("}")) {
      const t = this.peek();
      if (t.k === "Eof") return;
      const start = this.pos;
      try {
        this.parseTopItem();
      } catch (e) {
        const m = /line (\d+):(\d+): (.*)$/.exec(e.message || "");
        this.viol.push({ span: m ? { line: +m[1], col: +m[2] } : this.sp(), code: "FrontSyntax", msg: m ? m[3] : String(e.message || e), hint: "skipped" });
        this.pos = Math.max(this.pos, start);
        if (this.pos === start) this.bump();
        this.skipStmt();
        this.skipBraces();
      }
    }
    this.expectPunct("}");
  }

  /** public struct S { ... } / public class C { ... } */
  parseClassCs(isStruct) {
    const sp = this.sp();
    let isStatic = false;
    while (this.peek().k === "Ident" && ["public","private","internal","protected","static","partial","abstract","sealed","readonly","unsafe","new","ref"].includes(this.peek().s)) {
      if (this.peek().s === "static") isStatic = true;
      this.bump();
    }
    this.bump(); // class/struct
    const name = this.expectIdent();
    if (this.atPunct("<")) this.skipGenerics();
    while (this.peek().k !== "Eof" && !this.atPunct("{") && !this.atPunct(";")) this.bump(); // : Base, IFace
    if (this.atPunct(";")) { this.bump(); return; } // forward decl
    if (this.eatPunct(":")) {
      this.vi(sp, "Law1State", `\`${isStruct ? "struct" : "class"} ${name} : Base\` — inheritance is reference semantics`,
        "flatten the fields into one entity; share behavior via helper fns");
      while (this.peek().k !== "Eof" && !this.atPunct("{")) this.bump();
    }
    this.expectPunct("{");
    const fields = [];
    const hasPendingPool = this.pendingPoolCap !== undefined;
    const poolCap = this.pendingPoolCap;
    this.pendingPoolCap = undefined;
    while (!this.atPunct("}")) {
      const t = this.peek();
      if (t.k === "Eof") throw new Error(`syntax error: unterminated ${isStruct ? "struct" : "class"}`);
      if (t.k === "Punct" && t.p === ";") { this.bump(); continue; }
      this.parseClassMemberCs(name, fields, isStatic);
    }
    this.expectPunct("}");
    this.entityNames.add(name);
    this.classNames.add(name);
    if (isStatic && fields.length > 0) {
      // static class with ONLY static fields -> the fields became globals
      // already in parseClassMemberCs; no entity is emitted
      this.note(sp, `static class ${name}`, "its static fields -> globals; methods -> fns");
    } else {
      this.entities.push({ name, role: hasPendingPool ? "pool" : "entity", cap: hasPendingPool ? poolCap : 0, fields, span: sp });
      this.note(sp, `${isStruct ? "struct" : "class"} ${name} (${fields.length} fields)`, `${hasPendingPool ? "pool" : "entity"} ${name} { ... }`);
    }
  }

  parseClassMemberCs(className, fields, classIsStatic) {
    const sp = this.sp();
    let isStatic = false;
    while (this.peek().k === "Ident" && ["public","private","internal","protected","static","partial","abstract","sealed","readonly","unsafe","new","virtual","override","async","extern","volatile","const"].includes(this.peek().s)) {
      if (this.peek().s === "static") isStatic = true;
      if (this.peek().s === "async") {
        this.vi(sp, "Law4Systems", "`async` — async semantics have no deterministic lowering", "the engine owns the tick");
      }
      if (this.peek().s === "const") isStatic = true; // const implies static
      this.bump();
    }
    // constructor?
    if (this.atKw(className)) {
      this.bump();
      this.skipParens();
      if (this.eatPunct(":") && this.atKw("base")) { this.skipStmt(); } // : base(...)
      this.expectPunct("{");
      while (!this.atPunct("}")) {
        const a = this.peek();
        if (a.k === "Eof") return;
        // this.field = value -> field default
        const save = this.pos;
        if (this.atKw("this")) {
          this.bump(); this.expectPunct(".");
          const fname = this.expectIdent();
          if (this.eatPunct("=")) {
            const lt = this.bump();
            const existing = fields.find(f => f.name === fname);
            if (existing) existing.def = { text: lt.s !== undefined ? lt.s : (lt.p || ""), kind: lt.k };
            this.eatPunct(";");
            this.note(sp, `constructor default this.${fname}`, `field ${fname} default`);
            continue;
          }
          this.pos = save;
        }
        this.skipStmt();
      }
      this.expectPunct("}");
      return;
    }
    // member: Type Name ...  or  void Name(...)
    // detect method vs field: parse Type, parse Name, then ( => method
    const save = this.pos;
    const tyTok = this.peek();
    if (tyTok.k !== "Ident") { this.skipStmt(); this.skipBraces(); return; }
    this.bump();
    if (this.atPunct("<")) this.skipGenerics();
    if (this.atPunct("[")) { this.skipBrackets(); } // arrays
    const mname = this.ident();
    if (mname === null) { this.pos = save; this.skipStmt(); this.skipBraces(); return; }
    if (this.atPunct("(") || this.atPunct("<")) {
      this.pos = save;
      this.parseCsMethod(className, fields, isStatic, classIsStatic);
      return;
    }
    this.pos = save;
    // field or property: Type name [= value] ; | { get; set; } [= value];
    this.parseCsField(className, fields, isStatic, sp);
  }

  parseCsField(className, fields, isStatic, sp) {
    const tyTok = this.peek();
    const tname = tyTok.s;
    this.bump();
    if (this.atPunct("<")) this.skipGenerics();
    let isArr = false;
    if (this.atPunct("[")) { this.skipBrackets(); isArr = true; }
    const fname = this.expectIdent();
    let def = null;
    // property? { get; set; }
    if (this.atPunct("{")) {
      this.skipBraces();
      // auto-property — same as a field
    }
    if (this.eatPunct("=")) {
      const init = this.parseExpr();
      if (init.kind === "lit") def = init.data;
      else if (this.hostDependent(init)) {
        this.vi(sp, "Law2Numbers", `field \`${className}.${fname}\` initializes from a HOST value`, "use a literal default and set it in Init()");
      }
    }
    this.eatPunct(";");
    if (isStatic) {
      if (def) {
        const spec = __lila.resolveType(tname);
        const ty = spec.kind === "scalar" ? spec.ty : (def.litKind === "Fix" ? "fixed" : "u16");
        const gname = `${className}_${fname}`;
        if (!this.globalNames.has(gname)) {
          this.globalNames.add(gname);
          this.globals.push({ name: gname, ty, arr: null, def, span: sp });
        }
        // register BOTH spellings: Class.Member and bare Member-inside-the-class
        this.staticMembers.set(`${className}.${fname}`, gname);
        this.staticMembers.set(`${className}::${fname}`, gname);
        this.note(sp, `static field ${className}.${fname}`, `global { ${gname}: ${ty} }`);
      }
      return;
    }
    const spec = __lila.resolveType(tname);
    if (spec.kind === "scalar") {
      if (spec.widened) this.note(sp, `field \`${fname}\` typed \`${tname}\``, `widened to ${spec.ty}`);
      fields.push({ name: fname, ty: spec.ty, arr: isArr ? 0 : null, def, span: sp });
    } else {
      this.vi(sp, "Law1State", `field \`${className}.${fname}\` has reference type \`${tname}\``,
        "hold scalar fields or a u16 pool index");
      fields.push({ name: fname, ty: "u16", arr: isArr ? 0 : null, def, span: sp });
    }
  }

  parseCsMethod(className, fields, isStatic, classIsStatic) {
    const sp = this.sp();
    while (this.peek().k === "Ident" && ["public","private","internal","protected","static","partial","abstract","sealed","readonly","unsafe","new","virtual","override","async","extern","volatile","const"].includes(this.peek().s)) this.bump();
    // return type
    const retTok = this.peek();
    if (retTok.k !== "Ident") { this.skipStmt(); this.skipBraces(); return; }
    if (retTok.s !== "void") {
      this.bump();
      if (this.atPunct("<")) this.skipGenerics();
      if (this.atPunct("[")) this.skipBrackets();
      const spec = __lila.resolveType(retTok.s);
      if (spec.kind === "entity") {
        this.vi(sp, "Law1State", `method returns reference type \`${retTok.s}\``, "return a scalar or a u16 pool index");
      }
    } else {
      this.bump();
    }
    const name = this.expectIdent();
    if (this.atPunct("<")) this.skipGenerics();
    this.expectPunct("(");
    const params = [];
    while (!this.atPunct(")")) {
      const psp = this.sp();
      let byRef = false;
      while (["ref","in","out","params","this"].includes(this.peek().s) && this.peek().k === "Ident") { byRef = true; this.bump(); }
      const tname = this.expectIdent();
      if (this.atPunct("<")) this.skipGenerics();
      if (this.atPunct("[")) this.skipBrackets();
      const pname = this.expectIdent();
      if (this.atPunct("[")) this.skipBrackets();
      let dflt = null;
      if (this.eatPunct("=")) dflt = this.parseExpr();
      const spec = __lila.resolveType(tname);
      let ty;
      if (spec.kind === "entity") ty = { kind: "entity", name: spec.name };
      else if (spec.kind === "scalar") {
        if (byRef && tname !== "bool") {
          // `ref` on scalars is a C# alias — only entity refs make sense
          this.vi(psp, "FrontSyntax", "`ref`/`in` on a scalar has no aliasing semantics in LILA",
            "scalars pass by value; entities are the mutable row handles");
        }
        ty = { kind: "scalar", ty: spec.ty };
      }
      else ty = { kind: "scalar", ty: "fixed" };
      params.push({ name: pname, ty });
      if (!this.eatPunct(",")) break;
    }
    this.expectPunct(")");
    // expression-bodied: => expr;
    if (this.atPunct("=>")) {
      this.bump();
      const val = this.parseExpr();
      this.expectPunct(";");
      const body = [{ span: sp, kind: "return", data: { val } }];
      this.pushCsFn(className, name, params, body, sp, isStatic);
      return;
    }
    // `this` binds to the first entity param during the body parse
    const entParam = params.find(p => p.ty.kind === "entity") || null;
    this.methodClass = className;
    this.methodEntityParam = entParam ? entParam.name : null;
    const body = this.parseBlock();
    this.methodClass = null;
    this.methodEntityParam = null;
    this.upgradeLocals(body);
    this.pushCsFn(className, name, params, body, sp, isStatic);
  }

  pushCsFn(className, name, params, body, sp, isStatic) {
    const entParam = params.find(p => p.ty.kind === "entity") || null;
    const hostName = className ? `${className}_${name}` : name;
    const lower = name.toLowerCase();
    let kind = "Helper", lilaName = hostName;
    if (lower === "init" || lower === "start") { kind = "Init"; lilaName = "init"; }
    else if (lower === "update") { kind = entParam ? "UpdateEnt" : "Update0"; lilaName = "update"; }
    else if (lower === "draw")   { kind = entParam ? "DrawEnt" : "Draw0"; lilaName = "draw"; }
    this.fns.push({ kind, hostName, lilaName, params, body, span: sp });
    // register the call aliases: bare `Reset()` inside the class and
    // qualified `Sys.Reset()` both resolve to the mangled fn name
    if (lilaName !== name) {
      if (!this.fnAliases.has(name)) this.fnAliases.set(name, lilaName);
      this.fnAliases.set(`${className}.${name}`, lilaName);
      this.fnAliases.set(`${className}::${name}`, lilaName);
    }
    this.note(sp, `method ${className}.${name}()`, `fn ${lilaName}(...)`);
  }

  // ---------------- statement overrides (C# locals + foreach) ----------------
  parseStmt() {
    const sp = this.sp();
    const t = this.peek();
    if (t.k === "Ident") {
      if (t.s === "foreach") return this.parseForeach(sp);
      // typed local: `fixed dx = 1.0;` / `u8 i = 3;` / `var x = e;`
      if (isScalarType(t.s) || t.s === "var") {
        const save = this.pos;
        this.bump();
        if (this.atPunct("<")) this.skipGenerics();
        const name = this.ident();
        if (name !== null && (this.atPunct("=") || this.atPunct(";"))) {
          this.pos = save;
          return [this.parseTypedLocal(sp, t.s === "var" ? null : t.s)];
        }
        this.pos = save;
      }
    }
    return super.parseStmt();
  }

  parseTypedLocal(sp, tname) {
    this.bump(); // type
    if (this.atPunct("<")) this.skipGenerics();
    const name = this.expectIdent();
    let ty = null;
    if (tname) {
      const spec = __lila.resolveType(tname);
      if (spec.kind === "scalar") ty = spec.ty;
    }
    if (!this.eatPunct("=")) {
      this.vi(sp, "declarations without an initializer are not in the deterministic subset", "initialize at the declaration");
      this.skipStmt();
      return { span: sp, kind: "let", data: { name, ty, expr: { span: sp, kind: "lit", data: { text: "0", litKind: "Int" } } } };
    }
    const expr = this.parseExpr();
    this.expectPunct(";");
    if (this.hostDependent(expr)) {
      this.vi(sp, "Law2Numbers", `local \`${name}\` derives from a HOST value`, "use a LILA API call instead");
    }
    return { span: sp, kind: "let", data: { name, ty, expr } };
  }

  /** C#-shaped attribute values: `new[] { a, b }` array initializers,
   *  `new T[] { ... }`, plus everything the TS parseVal handles. */
  parseVal() {
    const t = this.peek();
    // C# array initializer: new[] { ... } / new T[] { ... } / new T[N] { ... }
    if (t.k === "Ident" && t.s === "new") {
      this.bump();
      // optional element type
      if (this.peek().k === "Ident") { this.bump(); if (this.atPunct("[")) this.skipBrackets(); }
      else if (this.atPunct("[")) this.skipBrackets();
      this.expectPunct("{");
      const items = [];
      while (!this.atPunct("}")) {
        items.push(this.parseVal());
        if (!this.eatPunct(",")) break;
      }
      this.expectPunct("}");
      return items;
    }
    return super.parseVal();
  }

  parseForeach(sp) {
    this.bump(); // foreach
    this.expectPunct("(");
    // `foreach (var x in ...)` or `foreach (Type x in ...)`:
    // the FIRST ident is var-or-Type, the SECOND is the loop variable.
    let varName = null;
    const a = this.ident();
    if (a === null) throw new Error(`syntax error at line ${this.peek().line}: foreach needs a loop variable`);
    if (this.atKw("in")) {
      // `foreach (x in ...)` — a was the variable
      varName = a;
      this.bump(); // in
    } else {
      const b = this.ident();
      if (b === null) throw new Error(`syntax error at line ${this.peek().line}: foreach needs a loop variable`);
      varName = b;
      if (!this.eatKw("in")) throw new Error(`syntax error at line ${this.peek().line}: foreach (var x in ...)`);
    }
    if (this.atKw("Lila") || this.atKw("lila")) {
      this.bump();
      this.expectPunct(".");
      const m = this.ident() || "";
      if (m !== "All" && m !== "all") throw new Error(`syntax error: foreach iterates Lila.All<T>()`);
      let ty;
      if (this.eatPunct("<")) {
        ty = this.expectIdent();
        this.expectPunct(">");
        this.expectPunct("(");
        if (!this.atPunct(")")) this.expectIdent();
        this.expectPunct(")");
      } else {
        this.expectPunct("(");
        ty = this.expectIdent();
        this.expectPunct(")");
      }
      this.expectPunct(")");
      const body = this.parseBlock();
      return [{ span: sp, kind: "forEnt", data: { var: varName, ty, body } }];
    }
    // foreach over a declared arr global
    const arrBase = this.peek();
    if (arrBase.k === "Ident" && this.arrGlobals.has(arrBase.s)) {
      const arrName = arrBase.s;
      this.bump();
      this.expectPunct(")");
      const body = this.parseBlock();
      const cap = this.arrGlobals.get(arrName).cap;
      this.note(sp, `foreach over arr global \`${arrName}\``, `for (i: 0..${cap}) with ${varName} = ${arrName}[i]`);
      return [{
        span: sp, kind: "forNum", data: {
          var: varName, from: { span: sp, kind: "lit", data: { text: "0", litKind: "Int" } },
          to: { span: sp, kind: "lit", data: { text: String(cap), litKind: "Int" } },
          body: [
            { span: sp, kind: "let", data: { name: varName, ty: null, expr: { span: sp, kind: "index", data: { base: { span: sp, kind: "ident", data: { name: arrName } }, idx: { span: sp, kind: "ident", data: { name: varName } } } } } },
            ...body,
          ],
        },
      }];
    }
    this.vi(sp, "Law3Collections", `foreach over a non-declared collection has no deterministic lowering`,
      "iterate Lila.All<T>() or a declared arr global");
    this.skipStmt();
    this.skipBraces();
    return [{ span: sp, kind: "comment", data: { text: "foreach excluded" } }];
  }

  parseIdentExpr(id, sp) {
    // bare static member of the enclosing class -> the global
    if (this.methodClass) {
      const viaClass = this.staticMembers.get(`${this.methodClass}.${id}`);
      if (viaClass) {
        this.bump();
        if (this.atPunct("(")) this.skipParens(); // a static call — approximated
        return identE(viaClass, sp);
      }
    }
    return super.parseIdentExpr(id, sp);
  }

  parsePostfix() {
    let e = this.parsePrimary();
    while (true) {
      const sp = this.sp();
      if (this.eatPunct(".")) {
        const name = this.expectIdent();
        // Class.Static -> global (e.g. Drone.Count)
        if (e.kind === "ident" && this.staticMembers.has(`${e.data.name}.${name}`)) {
          e = identE(this.staticMembers.get(`${e.data.name}.${name}`), sp);
          continue;
        }
        if (this.atPunct("(")) {
          const stringsOk = e.kind === "ident" && (e.data.name === "Lila" || e.data.name === "lila");
          const args = this.parseCallArgs(stringsOk);
          e = this.convertMethodCall(e, name, args, sp);
        } else if (e.kind === "ident" && this.enumMembers.has(`${e.data.name}.${name}`)) {
          e = identE(this.enumMembers.get(`${e.data.name}.${name}`), sp);
        } else {
          e = { span: e.span, kind: "field", data: { base: e, name } };
        }
      } else if (this.eatPunct("[")) {
        const idx = this.parseExpr();
        this.expectPunct("]");
        // v66.1: local tuple indexing p[0] -> <site>_0 (replaces the node)
        let __tupled = false;
        if (e.kind === "ident" && this.localTuples && this.localTuples.has(e.data.name) && idx && idx.kind === "lit") {
          const tu = this.localTuples.get(e.data.name);
          const q = parseInt(idx.data.text, 10);
          if (Number.isInteger(q) && q >= 0 && q < tu.items.length) {
            e = identE(`${tu.site}_${q}`, e.span);
            __tupled = true;
          }
        }
        // v67 P8c: indexing an __arrLit literal — arr[k] lowers to the
        // k-th item expression (left behind by the P8b inline macro; the
        // chained tuple transforms' elements are plain scalar exprs).
        if (!__tupled && e.kind === "call" && e.data && e.data.name === "__arrLit" && idx && idx.kind === "lit") {
          const q2 = parseInt(idx.data.text, 10);
          const its = e.data.args || [];
          if (Number.isInteger(q2) && q2 >= 0 && q2 < its.length) {
            e = JSON.parse(JSON.stringify(its[q2]));
            __tupled = true;
          }
        }
        if (!__tupled) {
          // v66.1: indexing a POOL yields the record handle = the index
          // itself. Keep the index node (x[i]) so x[i].f can route to the
          // field array; bare x[i] in a value lowers to i (records are indices).
          // v67: indexing a POOL stays an index node (x[i].f routes via the
          // 3891 arm to x_f[i]); bare x[i] resolves at EMIT to the handle
          // (exprText: POOLS_EMIT base -> the index expr itself).
          e = { span: e.span, kind: "index", data: { base: e, idx } };
        }
      } else if (this.atPunct("++") || this.atPunct("--")) {
        this.bump();
        e = { span: sp, kind: "postfix", data: { target: e, op: this.toks[this.pos - 1].p === "++" ? "inc" : "dec" } };
      } else if (this.atPunct("!")) {
        this.bump();
      } else if (this.atPunct("?.") || this.atPunct("??")) {
        const p = this.peek().p;
        this.bump();
        const _ = this.parsePostfix();
        this.vi(sp, "FrontSyntax", `\`${p}\` — runtime null semantics; LILA state is always concrete`,
          "declare the field with a default; the zero row IS the null state");
      } else break;
    }
    return e;
  }

  // ---------------- C# expression overrides ----------------
  convertMethodCall(recv, name, args, sp) {
    const recvName = recv.kind === "ident" ? recv.data.name : null;
    // Math.* (C# capitalization)
    if (recvName === "Math") {
      const m = __lila.mapMathCall(name, args.map(a => __lila.exprText(a)));
      if (m.ok) {
        if (m.note) this.note(sp, `Math.${name}()`, `${m.text}  (${m.note})`);
        return { span: sp, kind: "raw", data: { text: m.text } };
      }
      this.vi(sp, "Law2Numbers", `Math.${name}: ${m.why}`, m.hint);
      return { span: sp, kind: "lit", data: { text: "0", litKind: "Int" } };
    }
    if (recvName === "DateTime") {
      this.note(sp, "DateTime.Now", "frame() (the engine's 60Hz counter)");
      return { span: sp, kind: "call", data: { name: "frame", args: [], rootName: null, recvName: null } };
    }
    if (recvName === "Console" || recvName === "System" || recvName === "Debug" || recvName === "Trace") {
      const replacement = __lila.HOST_ROOTS_CS.has(recvName) ? __lila.HOST_ROOTS_CS.get(recvName)[1] : "host I/O — dropped from the lowering";
      return { span: sp, kind: "hostCall", data: { api: `${recvName}.${name}()`, replacement } };
    }
    if (recvName === "Lila" || recvName === "lila") return this.convertLilaExprCall(name, args, sp);
    // a method call on a DECLARED CLASS resolves to its helper fn (the
    // fnAliases post-pass rewrites the bare name to the mangled one)
    if (recvName && this.classNames.has(recvName)) {
      return { span: sp, kind: "call", data: { name, args, rootName: null, recvName: null } };
    }
    if (name === "Length" && recv.kind === "ident" && this.arrGlobals.has(recv.data.name)) {
      return { span: sp, kind: "lit", data: { text: String(this.arrGlobals.get(recv.data.name).cap), litKind: "Int" } };
    }
    this.vi(sp, "Law1State", `\`${recvName}.${name}(...)\` — method calls on host objects are reference semantics`,
      "the C# surface calls free functions, Lila.*, and Math.* only");
    return { span: sp, kind: "lit", data: { text: "0", litKind: "Int" } };
  }

  // for CsParser: the C# host roots
  hostCallInfo(e) {
    if (e.kind !== "call") return null;
    const recv = e.data.recvName;
    if (recv && (__lila.HOST_ROOTS_CS.has(recv) || ["console","system"].includes(recv.toLowerCase()))) {
      const [, replacement] = __lila.HOST_ROOTS_CS.get(recv) || ["host I/O", "use a LILA API"];
      return { api: `${recv}.${e.data.name}()`, replacement };
    }
    return super.hostCallInfo(e);
  }
  hostDependent(e) {
    if (e && e.kind === "ident") {
      if (__lila.HOST_ROOTS_CS.has(e.data.name)) return true;
    }
    if (e && e.kind === "call") {
      const recv = e.data.recvName;
      if (recv && __lila.HOST_ROOTS_CS.has(recv)) return true;
    }
    return super.hostDependent(e);
  }
}

function isScalarType(s) {
  return ["fixed","fp","number","float","f32","f64","double","bool","boolean","ang","i64","long","u64","ulong",
          "byte","sbyte","short","ushort","int","uint","u8","u16","s8","s16","u1","u2","u4","s1","s2","s4",
          "u32","i32"].includes(s);
}

function strV(v) {
  if (typeof v === "string") return v;
  if (v && v._v === "ident") return v.text;
  return null;
}
function numV(v, fb = 0) {
  if (typeof v === "number") return v;
  if (typeof v === "boolean") return v ? 1 : 0;
  if (v && v._v === "int")   return v.text.startsWith("0x") ? parseInt(v.text, 16) : parseInt(v.text, 10);
  if (v && v._v === "float") return parseFloat(v.text);
  return fb;
}
function objV(args) {
  const o = {};
  for (const a of args) {
    if (Array.isArray(a) && a.length === 2 && typeof a[0] === "string") o[a[0]] = a[1];
  }
  return o;
}


// === scripts/transpiler.mjs ===
// transpiler.mjs — the Lila TS/C# -> .lila transpiler (v2: it LOWERS).
//
// v1 was a strict subset checker: it rejected everything the 4 mapping
// laws did not literally spell out, and "handling a game" meant producing
// a wall of violations. v2 is a real lowering compiler:
//
//   * module-level state        -> global {}
//   * classes (scalar fields)   -> entity {} (+ methods -> fns, this -> e)
//   * numeric enums             -> globals + E.X -> E_X
//   * switch                    -> if/else-if
//   * any-step for(;;)          -> while + explicit update
//   * do-while                  -> body + while
//   * i++ / i-- statements      -> i = i + 1
//   * x ** n (literal)          -> powi(x, n)
//   * Math.*                    -> the .lila intrinsic set (mathmap.mjs,
//                                 including radians -> ang conversion)
//   * Date.now()/perf.now()     -> frame()
//   * `as` casts, `x!`          -> erased (type-level only)
//   * single quotes, no-$ {} templates -> plain strings
//   * host-effect statements    -> DROPPED from the lowering and REPORTED
//                                  with a suggested Lila replacement
//   * host reads feeding state  -> hard violation with guidance
//
// The 4 mapping laws still hold — they are the ENGINE's contract — but the
// transpiler now does the mechanical lowering work instead of demanding it
// be undone by hand.
//
// Public API:
//   __lila.transpile(path, text)            strict: lowers; fails only on genuine
//                                    law violations (viol[] non-empty)
//   __lila.transpileSurvey(path, text)     tolerant: same lowering + lex-level
//                                    tolerance for truly alien syntax
//   __lila.renderDiag(path, text, d)        diagnostic pretty-printer
//
// CLI: node transpiler.mjs <file.ts|file.cs> [--survey]
__lila.detectLang = function detectLang(path) {
  if (/\.ts$/.test(path)) return "ts";
  if (/\.cs$/.test(path)) return "cs";
  return null;
}

/**
 * FLOAT-UPGRADE PASS for inferred-int globals: a module-level `let x = 0`
 * infers u16, but `x += d.speed / 60` (fixed math) later would fail the
 * .lila checker. Any assignment whose RHS is not provably Int math retypes
 * the global to fixed (Int widens, so the lowered semantics are unchanged).
 */
function upgradeInferredIntGlobals(p) {
  if (!p.inferredIntGlobals || p.inferredIntGlobals.size === 0) return;

  const intGlobals = p.inferredIntGlobals;
  /** Is the expression provably Int (Int literals, int-only ops, int globals)? */
  const exprIsInt = (e) => {
    if (!e) return true;
    switch (e.kind) {
      case "lit": return e.data.litKind === "Int";
      case "ident": return intGlobals.has(e.data.name);
      case "unary": return exprIsInt(e.data.expr);
      case "binary": return exprIsInt(e.data.lhs) && exprIsInt(e.data.rhs);
      // entity fields are fixed-typed (the common case), calls/indices/
      // ternaries/atoms are not provably int — treat as fixed
      default: return false;
    }
  };
  const walkStmts = (stmts, assigned) => {
    for (const s of stmts) {
      if (!s) continue;
      if (s.kind === "assign" && s.data.target && s.data.target.kind === "ident") {
        const n = s.data.target.data.name;
        if (intGlobals.has(n) && !exprIsInt(s.data.expr)) assigned.add(n);
      }
      if (s.kind === "if") { walkStmts(s.data.then, assigned); walkStmts(s.data.els || [], assigned); }
      if (s.kind === "while" || s.kind === "forEnt" || s.kind === "forNum") walkStmts(s.data.body, assigned);
    }
  };
  const assigned = new Set();
  for (const f of p.fns) walkStmts(f.body, assigned);
  if (assigned.size === 0) return;
  for (const g of p.globals) {
    if (assigned.has(g.name)) {
      g.ty = "fixed";
      if (g.def && (g.def.kind === "Int" || g.def.litKind === "Int")) g.def = { text: (parseInt(g.def.text, 10) || 0).toFixed(2), kind: "Fix" };
    }
  }
}

/**
 * FN-ALIAS PASS: class methods lower to mangled fn names
 * (`Sys.Reset()` / bare `Reset()` -> `Sys_Reset`); call sites parsed before
 * the method existed carry the bare name — rewrite them (post-parse).
 */
function rewriteFnAliases(p) {
  if (!p.fnAliases || p.fnAliases.size === 0) return;
  const walkStmts = (stmts) => {
    for (const s of stmts) {
      if (!s) continue;
      if ((s.kind === "call" || s.kind === "spawn") && s.data) {
        // statement-level calls
      }
      if (s.kind === "call" && s.data && p.fnAliases.has(s.data.name)) {
        s.data.name = p.fnAliases.get(s.data.name);
      }
      if (s.kind === "if") { walkStmts(s.data.then); walkStmts(s.data.els || []); }
      if (s.kind === "while" || s.kind === "forEnt" || s.kind === "forNum") walkStmts(s.data.body);
    }
  };
  const walkExpr = (e) => {
    if (!e || typeof e !== "object") return;
    if (Array.isArray(e)) { e.forEach(walkExpr); return; }
    if (e.kind === "call" && e.data && p.fnAliases.has(e.data.name)) {
      e.data.name = p.fnAliases.get(e.data.name);
    }
    for (const k of Object.keys(e)) {
      if (k === "span") continue;
      walkExpr(e[k]);
    }
  };
  for (const f of p.fns) {
    walkStmts(f.body);
    walkExpr(f.body);
  }
}

/**
 * Build the finalized IR: inject arr inits into init(), set defaults.
 */
function finalize(p) {
  // v66.1: record-literal args at record-typed params -> pool writes at
  // <pool>_n + the arg becomes <pool>_n (the record handle). Runs before
  // anything else so later passes see clean index args.
  rewriteRecordArgs(p);
  rewriteTupleArgs(p);
  // v67 P4: specialization BEFORE the staged split — the 9-param emitAt
  // form had the closure at position 0 shifting every real arg left.
  specializeFnParams(p);
  // class-method call aliases resolve first
  rewriteFnAliases(p);
  rewriteStagedCalls(p);
  // the inferred-int float-upgrade pass (before arr-init injection)
  upgradeInferredIntGlobals(p);
  // v66.1: wide (i64/u64) global literals -> init() assigns with suffix
  if (WIDE_INITS.length > 0) {
    let init2 = p.fns.find(f => f.kind === "Init");
    if (!init2) {
      init2 = { kind: "Init", hostName: "init", lilaName: "init", params: [], body: [], span: { line: 0, col: 0 } };
      p.fns.unshift(init2);
    }
    for (const w of WIDE_INITS) {
      const suffix = "i64";
      init2.body.push({ span: SP0, kind: "assign", data: {
        target: identE(w.name, SP0), op: "set",
        expr: { span: SP0, kind: "lit", data: { text: w.text + suffix, litKind: "Int" } } } });
    }
  }
  // arr globals initialized at boot: emit writes into init()
  if (p.arrInits.length > 0 || p.initHoist.length > 0) {
    let init = p.fns.find(f => f.kind === "Init");
    if (!init) {
      init = { kind: "Init", hostName: "init", lilaName: "init", params: [], body: [], span: { line: 0, col: 0 } };
      p.fns.unshift(init);
    }
    const writes = p.arrInits.map(({ name, idx, val }) => ({
      span: init.span, kind: "assign",
      data: {
        target: { span: init.span, kind: "index",
          data: { base: { span: init.span, kind: "ident", data: { name } },
                  idx: { span: init.span, kind: "lit", data: { text: String(idx), litKind: "Int" } } } },
        op: "set",
        expr: { span: init.span, kind: "lit", data: { text: String(val), litKind: "Int" } },
      },
    }));
    // v66.1: module-scope boot statements replay INTO init() — in source
    // order, AFTER the arr-global writes (the cart's initWorld IIFE).
    init.body = [...writes, ...init.body, ...p.initHoist];
  }
  // entities with no fields but declared pool role keep their cap
  return {
    game: p.game,
    arrAliases: p.arrAliases || new Map(),
    globals: p.globals,
    entities: p.entities,
    chans: p.chans,
    fns: p.fns,
    renderSpec: p.renderSpec,
    // Law 5: 3D scene data
    renderMode: p.renderMode || "2d",
    cam3: p.cam3 || null,
    draw3dCalls: p.draw3dCalls || [],
    meshes: p.meshes || new Map(),
  };
}

function makeParser(lang, toks) {
  return lang === "cs" ? new __lila.CsParser(toks) : new __lila.TsParser(toks);
}

function resultFrom(p, path) {
  // Law 5: always expose 3D detection data, even when violations exist
  const scene3d = {
    renderMode: p.renderMode || "2d",
    cam3: p.cam3 || null,
    draw3dCalls: p.draw3dCalls || [],
    meshes: p.meshes ? [...p.meshes.keys()] : [],
    isMatrixLibrary: p.isMatrixLibrary || false,
    isGeomRegistry: p.isGeomRegistry || false,
  };
  if (p.viol.length > 0) {
    return { ok: false, path, violations: p.viol, notes: p.notes, hostExcluded: p.hostExcluded, ir: null, lila: null, scene3d };
  }
  const ir = finalize(p);
  upgradeLocalInits(p);
  const lila = __lila.emitLila(ir).replace(/__ST\[(\d+)\]\[([^\]]+)\]/g, (mm, slot, idx) => `__ST[${slot} + (${idx})]`);
  return { ok: true, path, ir, lila, notes: p.notes, hostExcluded: p.hostExcluded, violations: [], scene3d, meshes: ir.meshes || new Map() };
}

/**
 * Strict transpile: lowers everything it can; reports hard violations.
 * Lex-level errors (truly alien characters) abort with a single diagnostic
 * (the same posture as the native `lilac front`).
 */
__lila.transpile = function transpile(path, text) {
  const lang = __lila.detectLang(path) || "ts";
  let toks;
  try {
    ({ toks } = __lila.tokenize(text));
  } catch (e) {
    const m = /line (\d+):(\d+): (.*)$/.exec(e.message || "");
    const span = m ? { line: +m[1], col: +m[2] } : { line: 0, col: 0 };
    return { ok: false, path, violations: [{ span, code: "FrontSyntax", msg: m ? m[3] : String(e.message), hint: "" }], notes: [], hostExcluded: [], ir: null, lila: null };
  }
  const p = makeParser(lang, toks);
  p.parseTop();
  return resultFrom(p, path);
}

/**
 * Tolerant survey: lex-level violations (interpolated templates) are noted
 * and skipped instead of aborting, so the whole file is lowered/surveyed.
 */
__lila.transpileSurvey = function transpileSurvey(path, text) {
  const lang = __lila.detectLang(path) || "ts";
  const lexNotes = [];
  let toks;
  try {
    ({ toks } = __lila.tokenize(text, {
      tolerant: true,
      report: (msg, line, col) => lexNotes.push({ span: { line, col }, code: "FrontSyntax", msg, hint: "host surface — dropped from the lowering" }),
    }));
  } catch (e) {
    const m = /line (\d+):(\d+): (.*)$/.exec(e.message || "");
    const span = m ? { line: +m[1], col: +m[2] } : { line: 0, col: 0 };
    return { ok: false, path, violations: [{ span, code: "FrontSyntax", msg: m ? m[3] : String(e.message), hint: "" }], notes: [], hostExcluded: [], ir: null, lila: null };
  }
  const p = makeParser(lang, toks);
  p.parseTop();
  p.viol.push(...lexNotes);
  return resultFrom(p, path);
}

/**
 * SUMMARIZE: collapse a wall of individual violations into a small set of
 * actionable categories. A real game (turbo-rush.ts: 603 raw violations)
 * collapses to ~6 categories — each with a count, the canonical message,
 * the top 3 line numbers as examples, and the unified remediation.
 *
 * The shape returned is a public API the live demo renders:
 *   { score, total, lowered, categories: [{ key, label, severity, count,
 *     examples: [{line, msg}], remediation, code }] }
 */
__lila.summarizeViolations = function summarizeViolations(result) {
  const viols = result.violations || [];
  const excluded = result.hostExcluded || [];
  const notes = result.notes || [];
  const total = viols.length + excluded.length;

  // Bucket key derives from (code + a normalized fragment of the message):
  //   Law1State + "field `X` has reference type" -> "law1_field_ref"
  //   Law1State + "module-level `X` has reference type" -> "law1_mod_ref"
  //   FrontSyntax + "type alias `X` to a non-scalar" -> "front_type_alias"
  //   FrontSyntax + "top-level `X` is not in the TS surface" -> "front_toplevel_residue"
  //   Law2Numbers + "module-level `X` initializes from a HOST value" -> "law2_host_init"
  //   Law3Collections + "module-level array" -> "law3_arr_lit"
  //   Law4Systems + "async" -> "law4_async"
  //   hostExcluded + api name -> "host_<api>"
  const keyOf = (v) => {
    if (v.api !== undefined) {
      // hostExcluded entry — bucket by the canonical API name
      const api = String(v.api);
      if (/^gl[._]/.test(api) || api === "gl") return "host_webgl";
      if (/canvas/.test(api)) return "host_canvas";
      if (api === "addEventListener" || api === "removeEventListener") return "host_events";
      if (/^document/.test(api)) return "host_dom";
      if (/setTimeout|setInterval|requestAnimationFrame|cancelAnimationFrame/.test(api)) return "host_timers";
      if (/localStorage|sessionStorage/.test(api)) return "host_storage";
      if (api === "$") return "host_dom_query";
      if (/^menuEl$|^overEl$|^pausedEl$|^hudEl$|^scoreEl$|^coinEl$|^speedEl$|^heartsEl$|^boostBtn$|^hintL$|^hintR$|^popupsEl$|^swBox$|^plateEl$|^nameInput$|^goPlate$|^goTitle$|^finalScore$|^goCoins$|^goTop$|^goDist$|^goBest$|^newBest$|^hudName$|^noglEl$|^muteBtn$|^pauseBtn$|^resumeBtn$|^restartBtn$|^againBtn$|^startBtn$/.test(api)) return "host_dom_refs";
      return "host_other";
    }
    const m = v.msg || "";
    if (v.code === "FrontSyntax") {
      if (/^type alias/.test(m)) return "front_type_alias";
      if (/^top-level/.test(m)) return "front_toplevel_residue";
      if (/recovery residue/.test(m)) return "front_recovery_residue";
      if (/`namespace`|`module` blocks/.test(m)) return "front_namespace";
      if (/not in the TS surface/.test(m)) return "front_toplevel_residue";
      return "front_other";
    }
    if (v.code === "Law1State") {
      if (/^field `/.test(m) && /reference type/.test(m)) return "law1_field_ref";
      if (/^module-level `/.test(m) && /reference type/.test(m)) return "law1_mod_ref";
      if (/^module-level `/.test(m) && /computed/.test(m)) return "law1_mod_computed";
      if (/^module-level `/.test(m) && /HOST value/.test(m)) return "law1_mod_host";
      if (/module-level `.*` statement/.test(m)) return "law1_mod_control_flow";
      if (/string enum/.test(m)) return "law1_string_enum";
      if (/closures|reference semantics/.test(m)) return "law1_closure";
      return "law1_other";
    }
    if (v.code === "Law2Numbers") {
      if (/HOST value/.test(m)) return "law2_host_init";
      return "law2_other";
    }
    if (v.code === "Law3Collections") return "law3_arr";
    if (v.code === "Law4Systems") {
      if (/async/.test(m)) return "law4_async";
      return "law4_other";
    }
    return "other";
  };

  const REMEDIATION = {
    front_type_alias:       "type aliases to non-scalars (Float32Array, number[], [n,n,n], unions) are TYPE-LEVEL only — declare the same shape as an interface of scalar fields, or as a numeric enum for unions of literals",
    front_toplevel_residue: "leftover top-level tokens after a skipped construct — clean up the boundary or wrap the offending expression in a function",
    front_recovery_residue: "skipped-statement leftovers — usually a missing brace or an exotic initializer the parser could not bracket",
    front_namespace:        "namespaces/modules have no flat lowering — flatten into one module per file and qualify names in the identifiers themselves",
    front_other:            "syntax outside the deterministic TS/C# surface — port the construct by hand into the Lila shape (interface of scalar fields / a function / a system)",
    law1_field_ref:         "interface/entity fields of reference type (Geom, Palette, RGB, ...) must be scalars or a u16 pool index — expand RGB to three fixed fields (r,g,b), expand Geom to a u16 mesh index",
    law1_mod_ref:           "module-level state of reference type must move into an entity, a pool, or a u16 index — `const playerPal = palette(...)` becomes an entity PlayerPal row",
    law1_mod_computed:      "module-level computed initializers run in host init order — move the computation into init() and assign the global there",
    law1_mod_host:          "module-level state that initializes from host I/O (document.getElementById, getContext) cannot exist in the cart — port the value as a Lila.* config call (Lila.key / Lila.text / Lila.sprite)",
    law1_mod_control_flow:  "module-level if/for/while/switch runs at host init order — move the logic into init()",
    law1_string_enum:       "string enums have no runtime representation — use a numeric enum or compile-time atoms (Lila.text)",
    law1_closure:           "closures capture by reference — port the captured state into a global and the lambda into a free function",
    law1_other:             "reference-typed state has no LILA row — port as scalars or an entity",
    law2_host_init:         "module-level state that reads host values (Math.random, performance.now) at init time — replace with a Lila intrinsic (rand / frame) read inside a system",
    law2_other:             "numeric law violation — see the per-site hint",
    law3_arr:               "array literals must be all-int and fixed-capacity — initialize inside init() for runtime values, or use a Pool<T> for dynamic collections",
    law4_async:             "async semantics have no deterministic lowering — put per-frame code in a plain function called from update()",
    law4_other:             "system-shape violation — see the per-site hint",
    host_webgl:             "the WebGL/GPU surface is owned by the host browser — express drawing as Lila.sprite / Lila.drawq blocks; geometry data becomes sprite prototypes declared via Lila.sprite(...)",
    host_canvas:            "the canvas surface is owned by the engine — declare it via Lila.game({width, height}) and draw through the engine's vert stream",
    host_events:            "addEventListener / removeEventListener are host input plumbing — declare input via Lila.key(\"name\") and read bits in update(); the host maps arrows/WASD/space automatically",
    host_dom:               "document.* is the DOM — the engine owns presentation; express HUD as Lila.text() overlays and gameplay surfaces via Lila.draw()/Lila.drawq()",
    host_dom_query:         "$() = document.getElementById — port HUD elements as Lila.text() calls driven by globals",
    host_dom_refs:          "module-level DOM element refs (menuEl, hudEl, scoreEl, ...) — the engine owns presentation; port their state as globals and their visuals as Lila.text()/Lila.draw()",
    host_timers:            "setTimeout / setInterval / requestAnimationFrame are non-deterministic host timers — the engine owns the 60Hz tick; use frame() and a u16 countdown global",
    host_storage:           "localStorage / sessionStorage are host I/O — persist via Lila.save(slot, v) / Lila.saved(slot) (slots 0..63, persisted as SRAM)",
    host_other:             "host-surface call site dropped from the lowering — see the per-site replacement hint",
    other:                  "see the per-site hint",
  };

  const SEVERITY = (key) => {
    if (key.startsWith("law1_") || key.startsWith("law2_") || key.startsWith("law3_") || key.startsWith("law4_")) return "hard";
    if (key.startsWith("law5_")) return "lowered";
    if (key.startsWith("host_")) return "excluded";
    return "syntax";
  };

  const buckets = new Map();
  const push = (v) => {
    const key = keyOf(v);
    if (!buckets.has(key)) buckets.set(key, { key, count: 0, examples: [], code: v.code || "hostExcluded", severity: SEVERITY(key) });
    const b = buckets.get(key);
    b.count += 1;
    if (b.examples.length < 3) b.examples.push({ line: v.span ? v.span.line : 0, msg: v.msg || v.api || "", hint: v.hint || v.replacement || "" });
  };
  viols.forEach(push);
  excluded.forEach(push);

  const categories = Array.from(buckets.values()).map(b => ({
    key: b.key,
    label: b.key.replace(/_/g, " "),
    severity: b.severity,
    count: b.count,
    code: b.code,
    examples: b.examples,
    remediation: REMEDIATION[b.key] || "see per-site hints",
  })).sort((a, b) => b.count - a.count);

  // Score: ratio of (auto-lowerings + host exclusions + Law 5 3D lowerings) to total signals.
  // Higher = transpiler did more work automatically; lower = more hard law
  // violations to port by hand.
  const hardCount = categories.filter(c => c.severity === "hard").reduce((n, c) => n + c.count, 0);
  const excludedCount = categories.filter(c => c.severity === "excluded").reduce((n, c) => n + c.count, 0);
  const syntaxCount = categories.filter(c => c.severity === "syntax").reduce((n, c) => n + c.count, 0);
  const law5Count = notes.filter(n => /Law 5/i.test(n.to)).length;
  const loweredCount = notes.length;
  const denom = loweredCount + hardCount + excludedCount + syntaxCount;
  const score = denom === 0 ? 100 : Math.round((loweredCount + excludedCount) / denom * 100);

  return {
    score,
    total,
    lowered: loweredCount,
    hardCount,
    excludedCount,
    syntaxCount,
    law5Count,
    renderMode: result.scene3d ? result.scene3d.renderMode : "2d",
    has3D: result.scene3d ? result.scene3d.renderMode === "3d" : false,
    cam3Detected: result.scene3d ? !!result.scene3d.cam3 : false,
    draw3dCount: result.lila ? (result.lila.match(/draw3d\(/g) || []).length : 0,
    meshesDetected: result.scene3d ? result.scene3d.meshes : [],
    categories,
  };
}

// v66.1: rewrite record-literal args at record-typed params.
// For every call node (in stmt trees) whose callee has param i of record
// type R with a pool, and whose arg i is an __obj literal: emit pool field
// writes at <pool>_n BEFORE the current statement, and pass <pool>_n.
function rewriteRecordArgs(p) {
  const fnBy = new Map();
  for (const f of p.fns) fnBy.set(f.hostName, f);
  const poolOf = (iface) => {
    for (const [pn, pool] of p.pools) if (pool.iface === iface) return pn;
    return null;
  };
  const mk = (name, idx, val) => ({ span: SP0, kind: "assign", data: {
    target: { span: SP0, kind: "index", data: { base: { span: SP0, kind: "ident", data: { name } }, idx: { span: SP0, kind: "ident", data: { name: idx } } } },
    op: "set", expr: val } });
  const idxN = (pool) => ({ span: SP0, kind: "ident", data: { name: pool + "_n" } });
  // walk a stmt list; returns new list with injected writes
  const walkStmts = (stmts) => {
    const out = [];
    for (const st of stmts || []) {
      if (!st || typeof st !== "object") { out.push(st); continue; }
      // find calls in this statement's expression trees
      const injected = [];
      const walkExpr = (e) => {
        if (!e || typeof e !== "object") return e;
        if (Array.isArray(e)) return e.map(walkExpr);
        if (e.kind === "call" && e.data && Array.isArray(e.data.args)) {
          const callee = fnBy.get(e.data.name);
          if (callee) {
            let changed = false;
            e.data.args = e.data.args.map((a, i) => {
              const pp = callee.params[i];
              if (a && a.kind === "call" && a.data && a.data.name === "__obj" && pp && pp.ty && pp.ty.kind === "entity") {
                const pn = poolOf(pp.ty.name);
                if (pn) {
                  const pool = p.pools.get(pn);
                  for (let q = 0; q + 1 < a.data.args.length; q += 2) {
                    const fld = pool.fields.find(f => f.name === a.data.args[q].data.name);
                    if (fld) injected.push(mk(fld.arr, pn + "_n", a.data.args[q + 1]));
                  }
                  changed = true;
                  return idxN(pn);
                }
              }
              return walkExpr(a);
            });
            if (!changed) e.data.args = e.data.args.map(walkExpr);
            return e;
          }
          e.data.args = (e.data.args || []).map(walkExpr);
          return e;
        }
        for (const k of Object.keys(e)) if (k !== "span") e[k] = walkExpr(e[k]);
        return e;
      };
      // walk the statement node itself too (a bare call statement IS a
      // call node), then its data fields
      walkExpr(st);
      if (st.data) for (const k of Object.keys(st.data)) if (k !== "span") st.data[k] = walkExpr(st.data[k]);
      out.push(...injected, st);
      // recurse into child stmt lists
      if (st.data) {
        for (const k of ["body", "then", "els"]) if (Array.isArray(st.data[k])) st.data[k] = walkStmts(st.data[k]);
      }
    }
    return out;
  };
  for (const f of p.fns) f.body = walkStmts(f.body);
  if (p.initHoist && p.initHoist.length) p.initHoist = walkStmts(p.initHoist);
}

// v66.1: staged-arity call sites. A call f(a1..aN) to a staged fn:
// inject <f>__p4 = a4; <f>__p5 = a5; ... before the statement, then the
// call carries only the first 3 args. JS argument-evaluation order (left
// to right) is preserved: stage assignments run before the call enters.
function rewriteStagedCalls(p) {
  const staged = p.stagedFns;
  if (!staged || staged.size === 0) return;
  const mkA = (name, val) => ({ span: SP0, kind: "assign", data: { target: { span: SP0, kind: "ident", data: { name } }, op: "set", expr: val } });
  const walkStmts = (stmts) => {
    const out = [];
    for (const st of stmts || []) {
      if (!st || typeof st !== "object") { out.push(st); continue; }
      const injected = [];
      const walkExpr = (e) => {
        if (!e || typeof e !== "object") return e;
        if (Array.isArray(e)) return e.map(walkExpr);
        if (e.kind === "call" && e.data && Array.isArray(e.data.args)) {
          const info = staged.get(e.data.name);
          if (info && e.data.args.length > 3) {
            for (let q = 3; q < e.data.args.length; q++) {
              const stg = info.staged[q - 3];
              if (stg) injected.push(mkA(stg.global, e.data.args[q]));
            }
            e.data.args = e.data.args.slice(0, 3);
          }
          e.data.args = (e.data.args || []).map(walkExpr);
          return e;
        }
        for (const k of Object.keys(e)) if (k !== "span") e[k] = walkExpr(e[k]);
        return e;
      };
      // the STATEMENT may itself be a call node (a bare `f(...)` stmt).
      // v67 P15b: walkExpr must NOT descend into body/then/els here —
      // nested blocks go through subWalk so their stage assigns stay
      // INSIDE the block (before the block's own `let` decls).
      const walkExprShallow = (e) => {
        if (!e || typeof e !== "object") return e;
        if (Array.isArray(e)) return e.map(walkExprShallow);
        if (e.kind === "call" && e.data && Array.isArray(e.data.args)) {
          const info = staged.get(e.data.name);
          if (info && e.data.args.length > 3) {
            for (let q = 3; q < e.data.args.length; q++) {
              const stg = info.staged[q - 3];
              if (stg) injected.push(mkA(stg.global, e.data.args[q]));
            }
            e.data.args = e.data.args.slice(0, 3);
          }
          e.data.args = (e.data.args || []).map(walkExprShallow);
          return e;
        }
        for (const k of Object.keys(e)) if (k !== "span" && !["body","then","els"].includes(k) && typeof e[k] === "object") e[k] = walkExprShallow(e[k]);
        return e;
      };
      walkExprShallow(st);
      if (st.data) for (const k of Object.keys(st.data)) if (k !== "span" && !["body","then","els"].includes(k)) st.data[k] = walkExprShallow(st.data[k]);
      for (const bk of ["body","then","els"]) if (Array.isArray(st.data && st.data[bk])) {
        const subWalk = (sts2) => {
          const out2 = [];
          for (const st2 of sts2 || []) {
            if (!st2 || typeof st2 !== "object") { out2.push(st2); continue; }
            const inj2 = [];
            const walk2 = (e2) => {
              if (!e2 || typeof e2 !== "object") return e2;
              if (Array.isArray(e2)) return e2.map(walk2);
              if (e2.kind === "call" && e2.data && Array.isArray(e2.data.args)) {
                const info2 = staged.get(e2.data.name);
                if (info2 && e2.data.args.length > 3) {
                  for (let q2 = 3; q2 < e2.data.args.length; q2++) {
                    const stg2 = info2.staged[q2 - 3];
                    if (stg2) inj2.push(mkA(stg2.global, e2.data.args[q2]));
                  }
                  e2.data.args = e2.data.args.slice(0, 3);
                }
                e2.data.args = (e2.data.args || []).map(walk2);
                return e2;
              }
              for (const k of Object.keys(e2)) if (k !== "span") e2[k] = walk2(e2[k]);
              return e2;
            };
            if (st2.data) for (const dk of Object.keys(st2.data)) if (dk !== "span" && !["body","then","els"].includes(dk)) st2.data[dk] = walk2(st2.data[dk]);
            for (const bk2 of ["body","then","els"]) if (Array.isArray(st2.data && st2.data[bk2])) st2.data[bk2] = subWalk(st2.data[bk2]);
            out2.push(...inj2, st2);
          }
          return out2;
        };
        st.data[bk] = subWalk(st.data[bk]);
      }
      out.push(...injected, st);
      if (st.data) for (const k of ["body", "then", "els"]) if (Array.isArray(st.data[k])) st.data[k] = walkStmts(st.data[k]);
    }
    return out;
  };
  for (const f of p.fns) f.body = walkStmts(f.body);
  if (p.initHoist && p.initHoist.length) p.initHoist = walkStmts(p.initHoist);

  // v67 P14: staged fn BODIES read the stage globals (<fn>__<param>), not
  // bare names — rename staged param refs inside their own bodies.
  for (const [hostName, info] of (staged || new Map())) {
    const f = p.fns.find(f2 => f2.hostName === hostName);
    if (!f || !f.body) continue;
    const ren = new Map();
    for (const stg of info.staged || []) ren.set(stg.name, stg.global);
    const walk2 = (n) => {
      if (!n || typeof n !== "object") return n;
      if (Array.isArray(n)) return n.map(walk2);
      if (n.kind === "ident" && ren.has(n.data.name)) return { span: SP0, kind: "ident", data: { name: ren.get(n.data.name) } };
      for (const k of Object.keys(n)) if (k !== "span") n[k] = walk2(n[k]);
      return n;
    };
    for (const st of f.body || []) {
      if (!st || typeof st !== "object") continue;
      if (st.data) for (const dk of Object.keys(st.data)) if (dk !== "span") st.data[dk] = walk2(st.data[dk]);
      // v67 P14b: deep-walk nested blocks (for bodies etc.) so staged
      // param reads at any depth hit the stage globals.
      const deepWalk = (sts) => {
        for (const st2 of sts || []) {
          if (!st2 || typeof st2 !== "object") continue;
          if (st2.data) for (const dk2 of Object.keys(st2.data)) if (dk2 !== "span" && !["body","then","els"].includes(dk2)) st2.data[dk2] = walk2(st2.data[dk2]);
          for (const bk2 of ["body","then","els"]) if (Array.isArray(st2.data && st2.data[bk2])) deepWalk(st2.data[bk2]);
        }
      };
      for (const bk of ["body","then","els"]) if (Array.isArray(st.data && st.data[bk])) deepWalk(st.data[bk]);
    }
  }}

// v66.1: SPECIALIZATION of fn-typed-param callees.
// For every call F(...) where F declares fn params (pose) and the arg at
// that position is a closure (inline 'closure' node, or an ident naming a
// locally-lifted arrow helper): clone F under a fresh name
// <site>_<F>, beta-substitute the closure body at every call to the fn
// param inside (recursively through local-lifted helpers like v that call
// the fn param), and rewrite the site's call to the clone. The closure's
// FREE names (caller locals: cs, sn, bob...) are promoted: the site emits
// <site>__<name> = <name> assignments; the substituted body reads the
// globals. The clone is emitted as a plain .lila fn (staged if >3 params
// via the existing machinery — the CLONE's params come from F's).
function specializeFnParams(p) {
  // v67 P6: DRIVER COMPOSE. The sim harness's frame contract —
  // updateFrame()/drawFrame() called per tick by the TWIN RUNNER — has no
  // engine-side caller, so the P5 dead-drop removed them and their entire
  // call tree (drawWorld, emitFace, camTick, startGame, updateKeys, ...).
  // The ENGINE's per-frame entries are Update0 'update' / Draw0 'draw'.
  // When the source declares updateFrame/drawFrame and has no explicit
  // update/draw of its own, inject entries that call them; the source's
  // own 'update' (the state tick, called FROM updateFrame) stays a Helper.
  {
    const hasEntry = (kind) => p.fns.some(f => f.kind === kind);
    const byHost = (n) => p.fns.find(f => f.hostName === n && f.kind === "Helper");
    const mkCall = (n) => [{ span: SP0, kind: "call", data: { name: n, args: [] } }];
    if (!hasEntry("Update0") && byHost("updateFrame")) {
      p.fns.push({ kind: "Update0", hostName: "update", lilaName: "update", params: [], body: mkCall("updateFrame"), span: SP0 });
      this.note && 0; // (no this here — notes only)
    }
    if (!hasEntry("Draw0") && byHost("drawFrame")) {
      p.fns.push({ kind: "Draw0", hostName: "draw", lilaName: "draw", params: [], body: mkCall("drawFrame"), span: SP0 });
    }
  }
  // v67 P7: BITOP-AWARE PARAM TYPING (fixpoint). `eg1(v) { return (v*255)>>8; }`
  // — the engine's >> needs Int operands; `v: number` defaulted to fixed,
  // so `fixed >> 8` failed the checker. Rule: a param that appears as an
  // operand of a bitwise op (<< >> >>> & | ^), or is passed as an arg to a
  // fn whose corresponding param is already int-typed-by-bitop, becomes u16.
  // Iterates to fixpoint (eg2 -> eg1(eg1(v)) chains).
  {
    const BITOPS = new Set(["shl","shr","ushr","and","or","xor"]);
    const bitopParams = new Map();      // hostName -> Set(paramIdx)
    const recordBitop = (f) => {
      if (bitopParams.has(f.hostName)) return bitopParams.get(f.hostName);
      const hits = new Set();
      const argIs = (node) => {
        if (!node || typeof node !== "object") return;
        if (Array.isArray(node)) { node.forEach(argIs); return; }
        if (node.kind === "binary" && BITOPS.has(node.data && node.data.op)) {
          const collect = (e) => {
            if (!e || typeof e !== "object") return;
            if (Array.isArray(e)) { e.forEach(collect); return; }
            if (e.kind === "binary" && (e.data.op === "mul" || e.data.op === "div")) {
              // v67 P7b: a scaled operand keeps its own type; do not retype
              // params under a mul/div (color ints yes, Q8 factors no).
              return;
            }
            if (e.kind === "ident") {
              const qi = (f.params || []).findIndex(pp => pp.name === e.data.name);
              if (qi >= 0 && (f.params || [])[qi].ty && (f.params || [])[qi].ty.kind !== "fn") hits.add(qi);
            }
            for (const k of Object.keys(e)) if (k !== "span") collect(e[k]);
          };
          collect(node.data.lhs); collect(node.data.rhs);
        }
        for (const k of Object.keys(node)) if (k !== "span") argIs(node[k]);
      };
      const scanStmts = (sts) => {
        for (const st of sts || []) {
          if (!st || typeof st !== "object") continue;
          if (st.data) for (const dk of Object.keys(st.data)) if (dk !== "span") argIs(st.data[dk]);
          if (st.data) for (const bk of ["body","then","els"]) if (Array.isArray(st.data[bk])) scanStmts(st.data[bk]);
        }
      };
      scanStmts(f.body);
      bitopParams.set(f.hostName, hits);
      return hits;
    };
    let pass = 0, changed = true;
    while (changed && pass < 8) {
      changed = false; pass++;
      for (const f of p.fns) {
        if (!f.body || !f.params) continue;
        const hits = recordBitop(f);
        // params passed INTO an int-by-bitop callee position
        const walkCalls = (node) => {
          if (!node || typeof node !== "object") return;
          if (Array.isArray(node)) { node.forEach(walkCalls); return; }
          if (node.kind === "call" && Array.isArray(node.data.args)) {
            const callee = bitopParams.get(node.data.name);
            if (callee) {
              (node.data.args || []).forEach((a, ai) => {
                if (callee.has(ai) && a && a.kind === "ident") {
                  const qi = (f.params || []).findIndex(pp => pp.name === a.data.name);
                  if (qi >= 0 && f.params[qi].ty && f.params[qi].ty.kind === "scalar" && f.params[qi].ty.ty !== "u16") {
                    f.params[qi].ty.ty = "u16";
                    // retarget callers of THIS fn at that position next pass
                    bitopParams.get(f.hostName) && bitopParams.get(f.hostName).add(qi);
                    changed = true;
                  }
                  if (callee.has(ai) && a && a.kind === "ident") {
                    // also: this call's RESULT may feed a bitop elsewhere;
                    // handled next fixpoint pass via recordBitop refresh
                  }
                }
              });
            }
          }
          for (const k of Object.keys(node)) if (k !== "span") walkCalls(node[k]);
        };
        const scan2 = (sts) => {
          for (const st of sts || []) {
            if (!st || typeof st !== "object") continue;
            if (st.data) for (const dk of Object.keys(st.data)) if (dk !== "span") walkCalls(st.data[dk]);
            if (st.data) for (const bk of ["body","then","els"]) if (Array.isArray(st.data[bk])) scan2(st.data[bk]);
          }
        };
        scan2(f.body);
        // direct hits: retype now (params are scalar number -> u16)
        for (const qi of hits) {
          const pp = f.params[qi];
          if (pp && pp.ty && pp.ty.kind === "scalar" && pp.ty.ty !== "u16") { pp.ty.ty = "u16"; changed = true; }
        }
      }
      // refresh: clear cache so recordBitop re-derives with new types
      bitopParams.clear();
    }
  }
  if (!p.fnParamFns || p.fnParamFns.size === 0) return;
  const clone = (x) => JSON.parse(JSON.stringify(x));
  // v67 P3: rename-based specialization. Lifts are self-contained after
  // P2. A call F(closure, scalars...) clones F as <site>_<F> and RENAMES
  // the fn param to the lift's fn name — bare idents AND callees. Owned
  // lifted helpers that call the fn param: single-return -> INLINED at
  // the call site; multi-statement -> CLONED per site as <clone>_<helper>
  // (its capture globals are assigned at the same positions in the cloned
  // caller body, so the helper-clone reads them set-before-use).
  const fnBy = new Map();
  for (const f of p.fns) fnBy.set(f.hostName, f);
  const liftOf = (a) => {
    if (!a || a.kind !== "ident") return null;
    const lf = fnBy.get(a.data.name);
    return (lf && lf.__liftedArrow) ? lf : null;   // direct ONLY — never
    // bare-name first-match (that re-inlined the wrong branch's body).
  };
  const callsParam = (node, fnParam) => {
    let hit = false;
    const w = (e) => {
      if (hit || !e || typeof e !== "object") return;
      if (Array.isArray(e)) { e.forEach(w); return; }
      if (e.kind === "call" && e.data && e.data.name === fnParam) { hit = true; return; }
      if (e.kind === "ident" && e.data.name === fnParam) { hit = true; return; }
      for (const k of Object.keys(e)) if (k !== "span") w(e[k]);
    };
    w(node);
    return hit;
  };
  // inline one single-return owned helper at a call node:
  //   params -> call args; <h>__<cap> capture globals -> the scope idents
  //   the fn param -> the lift name (callee or bare ident).
  const inlineCall = (node, h, fnParam, liftName, scope) => {
    if (!h.body || h.body.length !== 1 || h.body[0].kind !== "return" || !h.body[0].data.val) return null;
    const ex = clone(h.body[0].data.val);
    const pfx = h.hostName + "__";
    const walk = (e) => {
      if (!e || typeof e !== "object") return e;
      if (Array.isArray(e)) return e.map(walk);
      if (e.kind === "ident") {
        const nm = e.data.name;
        const qi = h.params.findIndex(q => q.name === nm);
        if (qi >= 0) return clone((node.data.args || [])[qi]) || litInt(0);
        if (fnParam && nm === fnParam) return identE(liftName, e.span);
        if (nm.startsWith(pfx)) {
          const bare = nm.slice(pfx.length);
          if (scope.has(bare)) return identE(bare, e.span);
        }
        return e;
      }
      for (const k of Object.keys(e)) if (k !== "span") e[k] = walk(e[k]);
      return e;
    };
    return walk(ex);
  };
  const cache = new Map();   // site|callee|closure -> cloneName
  const ENTRYK = new Set(["Init", "Update0", "UpdateEnt", "Draw0", "DrawEnt"]);
  // build a clone of F for (site f, closure) with fnParam -> liftName.
  // Handles owned helpers by inline-or-clone. Returns the clone name.
  const makeClone = (f, F, closure) => {
    const key = f.hostName + "|" + F.hostName + "|" + closure.hostName;
    let cloneName = cache.get(key);
    if (cloneName) return cloneName;
    cloneName = f.hostName + "_" + F.hostName;
    while (fnBy.has(cloneName)) cloneName = cloneName + "x";
    const fnParam = (p.fnParamFns.get(F.hostName) || [])[0];
    const liftName = closure.hostName;
    const scope = new Set((F.params || []).map(q => q.name));
    for (const fp of (p.fnParamFns.get(F.hostName) || [])) scope.add(fp);
    for (const st of (F.body || [])) if (st && st.kind === "let" && st.data && st.data.name) scope.add(st.data.name);
    const owned = p.fns.filter(h => h.__liftedArrow && h.__owner === F.hostName && callsParam(h.body, fnParam));
    const helperClones = new Map();   // original helper name -> clone fn
    // rewrite one node in place (used over the clone body AND the
    // helper-clone bodies — recursion through cloneHelper below).
    const rewrite = (node) => {
      if (!node || typeof node !== "object") return;
      if (Array.isArray(node)) { node.forEach(rewrite); return; }
      if (node.kind === "ident" && fnParam && node.data.name === fnParam) {
        node.data.name = liftName; return;
      }
      if (node.kind === "call" && node.data && Array.isArray(node.data.args)) {
        // owned helper call: inline if single-return, else helper-clone
        if (!node.data.__v67done) {
          const oh = owned.find(h => h.hostName === node.data.name);
          if (oh) {
            const inlined = inlineCall(node, oh, fnParam, liftName, scope);
            if (inlined) { node.kind = inlined.kind; node.data = inlined.data; rewrite(node); return; }
            // multi-statement helper: clone it (recursive; the clone's
            // own body gets the same rewrite, including nested owned)
            let hc = helperClones.get(oh.hostName);
            if (!hc) {
              let hcName = cloneName + "_" + oh.hostName;
              while (fnBy.has(hcName)) hcName = hcName + "x";
              const hcBody = clone(oh.body);
              const hcFn = { kind: "Helper", hostName: hcName, lilaName: hcName, params: clone(oh.params), body: hcBody, span: SP0, __liftedArrow: true, __owner: cloneName };
              p.fns.push(hcFn);
              fnBy.set(hcName, hcFn);
              helperClones.set(oh.hostName, hcFn);
              // rewrite the helper-clone's body with the SAME rules but
              // its own owned set (nested owned helpers of oh — none in
              // practice for the cart) — so: same rewrite closure.
              const savedOwned = owned.slice();
              owned.push.apply(owned, p.fns.filter(h => h.__liftedArrow && h.__owner === oh.hostName && callsParam(h.body, fnParam)));
              for (const hst of hcBody || []) {
                if (!hst || typeof hst !== "object") continue;
                if (hst.data) for (const dk of Object.keys(hst.data)) if (dk !== "span") rewrite(hst.data[dk]);
                if (hst.data) for (const bk of ["body", "then", "els"]) if (Array.isArray(hst.data[bk])) {
                  for (const h2 of hst.data[bk]) {
                    if (!h2 || typeof h2 !== "object") continue;
                    if (h2.data) for (const dk2 of Object.keys(h2.data)) if (dk2 !== "span") rewrite(h2.data[dk2]);
                  }
                }
              }
              owned.length = 0; owned.push.apply(owned, savedOwned);
              hc = hcFn;
            }
            node.data.name = hc.hostName;
          }
        }
        if (fnParam && node.data.name === fnParam) node.data.name = liftName;
        (node.data.args || []).forEach(rewrite);
        return;
      }
      for (const k of Object.keys(node)) {
        if (k === "span") continue;
        if (k === "data" && node.data && typeof node.data === "object") {
          for (const dk of Object.keys(node.data)) if (dk !== "span") rewrite(node.data[dk]);
        } else if (typeof node[k] === "object") rewrite(node[k]);
      }
    };
    const cbody = clone(F.body);
    for (const cst of cbody || []) {
      if (!cst || typeof cst !== "object") continue;
      if (cst.data) for (const dk of Object.keys(cst.data)) if (dk !== "span") rewrite(cst.data[dk]);
      if (cst.data) for (const bk of ["body", "then", "els"]) if (Array.isArray(cst.data[bk])) {
        for (const cst2 of cst.data[bk]) {
          if (!cst2 || typeof cst2 !== "object") continue;
          if (cst2.data) for (const dk2 of Object.keys(cst2.data)) if (dk2 !== "span") rewrite(cst2.data[dk2]);
          for (const bk2 of ["body", "then", "els"]) if (Array.isArray(cst2.data && cst2.data[bk2])) {
            for (const cst3 of cst2.data[bk2]) {
              if (cst3 && typeof cst3 === "object" && cst3.data)
                for (const dk3 of Object.keys(cst3.data)) if (dk3 !== "span") rewrite(cst3.data[dk3]);
            }
          }
        }
      }
    }
    const cparams = (F.params || []).filter(pp => pp.ty && pp.ty.kind !== "fn" && pp.ty.kind !== "tupleArr").map(pp => ({ ...pp }));
    const cfn = { kind: "Helper", hostName: cloneName, lilaName: cloneName, params: cparams, body: cbody, span: SP0 };
    p.fns.push(cfn);
    fnBy.set(cloneName, cfn);
    if (p.stagedFns && p.stagedFns.has(F.hostName)) p.stagedFns.set(cloneName, p.stagedFns.get(F.hostName));
    if (p.tupleParamFns && p.tupleParamFns.has(F.hostName)) p.tupleParamFns.set(cloneName, p.tupleParamFns.get(F.hostName));
    cache.set(key, cloneName);
    return cloneName;
  };
  // live iteration: clones created during the loop are also specialized
  // (their bodies may still contain fn-param callsites, e.g. a drawCarAt
  // clone whose emitAt/drawWheel calls now carry the renamed lift idents).
  for (let fi = 0; fi < p.fns.length; fi++) {
    const f = p.fns[fi];
    if (!f.body) continue;
    const walkExpr = (e) => {
      if (!e || typeof e !== "object") return e;
      if (Array.isArray(e)) return e.map(walkExpr);
      if (e.kind === "call" && e.data && Array.isArray(e.data.args)) {
        const fparams = p.fnParamFns.get(e.data.name);
        if (fparams && e.data.args.length > 0) {
          const closure = liftOf(e.data.args[0]);
          const F = fnBy.get(e.data.name);
          if (closure && F && !ENTRYK.has(f.kind)) {
            const cloneName = makeClone(f, F, closure);
            e.data.name = cloneName;
            e.data.args = e.data.args.slice(1).map(walkExpr);
            return e;
          }
        }
        e.data.args = (e.data.args || []).map(walkExpr);
        return e;
      }
      for (const k of Object.keys(e)) if (k !== "span") e[k] = walkExpr(e[k]);
      return e;
    };
    for (const st of f.body || []) {
      if (!st || typeof st !== "object") continue;
      // v67 P3b: STATEMENT-form call sites (`call emitAt(pose, ...);`) —
      // walkExpr only descends into args; the call node itself is the
      // statement. Apply the same clone rule here.
      if (st.kind === "call" && st.data && Array.isArray(st.data.args) && st.data.args.length > 0) {
        const fparams0 = p.fnParamFns.get(st.data.name);
        if (fparams0) {
          const closure0 = liftOf(st.data.args[0]);
          const F0 = fnBy.get(st.data.name);
          if (closure0 && F0 && !ENTRYK.has(f.kind)) {
            const cloneName0 = makeClone(f, F0, closure0);
            st.data.name = cloneName0;
            st.data.args = st.data.args.slice(1).map(walkExpr);
          } else {
            st.data.args = st.data.args.map(walkExpr);
          }
        } else if (Array.isArray(st.data.args)) {
          st.data.args = st.data.args.map(walkExpr);
        }
      }
      if (st.data) for (const dk of Object.keys(st.data)) if (dk !== "span") st.data[dk] = walkExpr(st.data[dk]);
      if (st.data) for (const bk of ["body", "then", "els"]) if (Array.isArray(st.data[bk])) {
        for (const st2 of st.data[bk]) {
          if (!st2 || typeof st2 !== "object") continue;
          if (st2.data) for (const dk2 of Object.keys(st2.data)) if (dk2 !== "span") st2.data[dk2] = walkExpr(st2.data[dk2]);
        }
      }
    }
  }

  // v67 P8d: POST-SPECIALIZATION TUPLE-LIFT INLINE. P3 renames fn-param
  // calls to the closure lift (pose -> drawWheel_pose); a lift whose body
  // is a single `return __arrLit(...)` is a TUPLE TRANSFORM — inline it at
  // every remaining call site (result indexing routes via P8c-emit).
  {
    const isTupleFn = (f) => f && f.body && f.body.length === 1 && f.body[0].kind === "return"
      && f.body[0].data && f.body[0].data.val && f.body[0].data.val.kind === "call"
      && f.body[0].data.val.data && f.body[0].data.val.data.name === "__arrLit";
    const tupleFns = new Map();
    for (const f of p.fns) if (isTupleFn(f)) tupleFns.set(f.hostName, f);
    const inlineAt = (node, owner) => {
      if (!node || typeof node !== "object") return;
      if (Array.isArray(node)) { node.forEach(x => inlineAt(x, owner)); return; }
      if (node.kind === "call" && node.data && Array.isArray(node.data.args)) {
        for (const a of node.data.args) inlineAt(a, owner);
        const tf = tupleFns.get(node.data.name);
        if (tf && node !== owner) {
          const params = tf.params || [];
          const items = (tf.body[0].data.val.data.args || []).slice();
          const subst = (item) => {
            const w = (x) => {
              if (!x || typeof x !== "object") return x;
              if (Array.isArray(x)) return x.map(w);
              if (x.kind === "ident") {
                const qi = params.findIndex(q => q.name === x.data.name);
                if (qi >= 0) return JSON.parse(JSON.stringify((node.data.args[qi] || { kind: "lit", data: { text: "0", litKind: "Int" } })));
                return x;
              }
              for (const k of Object.keys(x)) if (k !== "span") x[k] = w(x[k]);
              return x;
            };
            return w(JSON.parse(JSON.stringify(item)));
          };
          const expanded = items.map(subst);
          node.kind = "call";
          node.data = { name: "__arrLit", args: expanded, rootName: null, recvName: null };
        }
        return;
      }
      for (const k of Object.keys(node)) if (k !== "span" && typeof node[k] === "object") inlineAt(node[k], owner);
    };
    for (const f of p.fns) {
      if (!f.body) continue;
      for (const st of f.body) inlineAt(st, null);
    }
  }
  // v67 P8f: POST-P3 TUPLE-LIFT LET EXPANSION. In P3 clones the fn-param
  // calls got renamed to the closure lift (pose -> drawTraffic_pose) but
  // their `let a0 = pose(args)` sites were parsed before the lift existed
  // as a name. Expand here: each such let becomes element-global assigns
  // <ownerfn>__<X>_0..2 = <lift>_e<k>(args); X[k] reads those globals;
  // consumer calls with tuple params (setW) get their args staged inline.
  {
    const isBlockLiftCall = (nm) => nm && (p.tupleParamFns || new Map()).size >= 0 && (this && true);
    const lifts = new Map();
    // block-lift table by hostName: element fns <n>_e0..2 exist
    for (const f of p.fns) {
      if (/_e[012]$/.test(f.hostName) && f.__liftedArrow) {
        const base = f.hostName.slice(0, -3);
        if (!lifts.has(base)) {
          const elems = [0,1,2].map(k => p.fns.find(g => g.hostName === base + "_e" + k)).filter(Boolean);
          if (elems.length === 3) lifts.set(base, elems);
        }
      }
    }
    if (lifts.size > 0) {
      for (const f of p.fns) {
        if (!f.body || /_e[012]$/.test(f.hostName)) continue;
        const renameIdx = new Map();   // X -> [g0,g1,g2]
        const newBody = [];
        for (const st of f.body) {
          // let X = lift(args)?
          if (st && st.kind === "let" && st.data && st.data.expr && st.data.expr.kind === "call"
              && lifts.has(st.data.expr.data.name)) {
            const liftName = st.data.expr.data.name;
            const cargs = st.data.expr.data.args || [];
            const gs = [0,1,2].map(k => {
              const gn = f.hostName + "__" + st.data.name + "_" + k;
              // register as a global via p.globals directly
              if (!p.globals.some(g => g.name === gn)) p.globals.push({ name: gn, ty: "fixed", arr: null, def: null, span: SP0, inferred: true });
              return identE(gn, SP0);
            });
            for (let k = 0; k < 3; k++) {
              newBody.push({ span: SP0, kind: "assign", data: {
                target: gs[k], op: "set",
                expr: { span: SP0, kind: "call", data: { name: liftName + "_e" + k, args: cargs.map(a => JSON.parse(JSON.stringify(a))), rootName: null, recvName: null } } } });
            }
            renameIdx.set(st.data.name, gs.map(g => g.data.name));
            (f.__p8fMap = f.__p8fMap || new Map()).set(st.data.name, gs.map(g => g.data.name));
            continue;
          }
          newBody.push(st);
        }
        if (renameIdx.size > 0) {
          f.body = newBody;
          // rewrite X[k] index nodes and tuple-arg calls in the whole body
          const fixNode = (node) => {
            if (!node || typeof node !== "object") return node;
            if (Array.isArray(node)) return node.map(fixNode);
            if (node.kind === "index" && node.data && node.data.base && node.data.base.kind === "ident"
                && renameIdx.has(node.data.base.data.name) && node.data.idx && node.data.idx.kind === "lit") {
              const k = parseInt(node.data.idx.data.text, 10);
              const gs = renameIdx.get(node.data.base.data.name);
              if (k >= 0 && k < 3) return identE(gs[k], SP0);
            }
            if (node.kind === "call" && node.data && Array.isArray(node.data.args)) {
              const tp = (p.tupleParamFns || new Map()).get(node.data.name);
              if (tp) {
                const staged = [];
                const newArgs = [];
                let handled = false;
                node.data.args.forEach((a, ai) => {
                  const spec = tp[ai];
                  if (spec && a && a.kind === "ident" && renameIdx.has(a.data.name)) {
                    const gs = renameIdx.get(a.data.name);
                    for (const el of spec.elems) {
                      // find the element index from the global name suffix _k
                      const kk = parseInt(el.global.split("_").pop(), 10);
                      staged.push({ span: SP0, kind: "assign", data: { target: identE(el.global, SP0), op: "set", expr: identE(gs[kk], SP0) } });
                    }
                    handled = true;
                  } else newArgs.push(fixNode(a));
                });
                if (handled) {
                  node.data.args = newArgs;
                  return { __stagedPre: staged, node };
                }
              }
              node.data.args = node.data.args.map(fixNode);
              return node;
            }
            for (const k of Object.keys(node)) if (k !== "span" && typeof node[k] === "object") node[k] = fixNode(node[k]);
            return node;
          };
          // walk statements, splicing staged assigns before handled calls
          const walkStmts = (sts) => {
            const out = [];
            for (const st2 of sts || []) {
              if (!st2 || typeof st2 !== "object") { out.push(st2); continue; }
              for (const bk of ["body","then","els"]) if (Array.isArray(st2.data && st2.data[bk])) st2.data[bk] = walkStmts(st2.data[bk]);
              if (st2.data) for (const dk of Object.keys(st2.data)) if (dk !== "span" && typeof st2.data[dk] === "object" && !["body","then","els"].includes(dk)) st2.data[dk] = fixNode(st2.data[dk]);
              const r = st2;
              out.push(r);
            }
            return out;
          };
          f.body = walkStmts(f.body);
          // NOTE: stagedPre splicing handled by fixNode returning marker
          // objects is NOT splice-aware here; the tuple-param staging
          // already happened at rewriteTupleArgs (pre-P3) using scopeTuples
          // that missed these — so setW(a0,a1,a2) args stay idents; the
          // element writes above make those idents READ the element
          // globals (a0_0..2 exist as <owner>__a0_0..2). setW's own body
          // reads its staged params setW__a_0.. — which rewriteTupleArgs
          // filled with... the ident a0 (non-tuple) — broken.
        }
      }
    }
  }
  // v67 P8g: FINAL LIFT-CALL SWEEP (flattened v2). Build the _e family
  // for every tuple-transform fn (single-return __arrLit tail, or a tail
  // that calls another transform's _e0 - composition), then rewrite all
  // call sites: RETURN position -> <lift>_e0(args); expression -> __arrLit
  // of _e0/_e1/_e2 calls. Staged callees pass only their REAL params.
  {
    const lifts2 = new Map();
    const isArrLitReturn = (f) => f && f.body && f.body.length > 0 && f.body[f.body.length-1].kind === "return"
      && f.body[f.body.length-1].data && f.body[f.body.length-1].data.val
      && f.body[f.body.length-1].data.val.kind === "call"
      && f.body[f.body.length-1].data.val.data && f.body[f.body.length-1].data.val.data.name === "__arrLit";
    for (const f of p.fns) {
      if (/_e[012]$/.test(f.hostName)) {
        const base2 = f.hostName.slice(0, -3);
        if (!lifts2.has(base2)) {
          const elems = [0,1,2].map(k => p.fns.find(g => g.hostName === base2 + "_e" + k)).filter(Boolean);
          if (elems.length === 3) lifts2.set(base2, elems);
        }
      }
    }
    for (const f of p.fns) {
      if (isArrLitReturn(f) && !lifts2.has(f.hostName)) {
        const items = f.body[f.body.length-1].data.val.data.args || [];
        const base3 = f.body.slice(0, f.body.length - 1);
        const stg = (p.stagedFns && p.stagedFns.get(f.hostName)) || null;
        const realParams = stg ? (f.params||[]).filter(pp => !stg.staged.some(x => x.name === pp.name)) : (f.params||[]);
        const fam = [];
        for (let k = 0; k < Math.min(items.length, 3); k++) {
          const ek = f.hostName + "_e" + k;
          const eb = base3.map(st => JSON.parse(JSON.stringify(st)));
          eb.push({ span: SP0, kind: "return", data: { val: JSON.parse(JSON.stringify(items[k])) } });
          p.fns.push({ kind: "Helper", hostName: ek, lilaName: ek, params: realParams.map(pp=>({...pp})), body: eb, span: SP0 });
          fam.push(ek);
        }
        if (fam.length === 3) lifts2.set(f.hostName, fam);
      }
    }
    
    const mkElemCall = (liftName, args, k) => {
      const stg = (p.stagedFns && p.stagedFns.get(liftName)) || null;
      let use = args;
      if (stg) use = args.slice(0, Math.min(args.length, (stg.real || []).length));
      return { span: SP0, kind: "call",
        data: { name: liftName + "_e" + k, args: use.map(a => JSON.parse(JSON.stringify(a))), rootName: null, recvName: null } };
    };
    const rewriteBody = (sts) => {
      for (const st of sts || []) {
        if (!st || typeof st !== "object") continue;
        if (st.kind === "return" && st.data && st.data.val && st.data.val.kind === "call" && lifts2.has(st.data.val.data.name)) {
          const c = st.data.val;
          st.data.val = mkElemCall(c.data.name, c.data.args || [], 0);
        }
        if (st.data) {
          const fix = (n) => {
            if (!n || typeof n !== "object") return n;
            if (Array.isArray(n)) return n.map(fix);
            if (n.kind === "call" && n.data && Array.isArray(n.data.args)) {
              if (lifts2.has(n.data.name)) {
                const nm = n.data.name;
                const ag = n.data.args || [];
                n.data = { name: "__arrLit", args: [mkElemCall(nm, ag, 0), mkElemCall(nm, ag, 1), mkElemCall(nm, ag, 2)], rootName: null, recvName: null };
                return n;
              }
              n.data.args = n.data.args.map(fix);
              return n;
            }
            for (const k of Object.keys(n)) if (k !== "span" && typeof n[k] === "object") n[k] = fix(n[k]);
            return n;
          };
          for (const dk of Object.keys(st.data)) if (dk !== "span" && !["body","then","els"].includes(dk) && typeof st.data[dk] === "object") st.data[dk] = fix(st.data[dk]);
          for (const bk of ["body","then","els"]) if (Array.isArray(st.data[bk])) rewriteBody(st.data[bk]);
          if (Array.isArray(st.data.body)) rewriteBody(st.data.body);
        }
      }
    };
    for (const f of p.fns) {
      if (!f.body || /_e[012]$/.test(f.hostName)) continue;
      rewriteBody(f.body);
    }
for (const f of p.fns) {
      if (lifts2.has(f.hostName) || !f.body || f.body.length === 0) continue;
      if (/_e[012]$/.test(f.hostName)) continue;   // never re-family element members
      const lastS = f.body[f.body.length - 1];
      if (lastS && lastS.kind === "return" && lastS.data && lastS.data.val && lastS.data.val.kind === "call") {
        const cn = (lastS.data.val.data.name || "");
        const base4 = cn.replace(/_e[012]$/, "");
        if (base4 !== cn && (lifts2.has(base4) || /_e[012]$/.test(cn))) {
          const innerArgs = (lastS.data.val.data.args || []);
          const fam2 = [];
          for (let k = 0; k < 3; k++) {
            const ek = f.hostName + "_e" + k;
            if (p.fns.some(g => g.hostName === ek)) { fam2.push(ek); continue; }
            const eb = f.body.slice(0, f.body.length - 1).map(st => JSON.parse(JSON.stringify(st)));
            const inner = { span: SP0, kind: "call",
              data: { name: base4 + "_e" + k, args: innerArgs.map(a => JSON.parse(JSON.stringify(a))), rootName: null, recvName: null } };
            eb.push({ span: SP0, kind: "return", data: { val: inner } });
            p.fns.push({ kind: "Helper", hostName: ek, lilaName: ek, params: (f.params||[]).map(pp=>({...pp})), body: eb, span: SP0, __liftedArrow: true });
            fam2.push(ek);
          }
          if (fam2.length === 3) lifts2.set(f.hostName, fam2);
        }
      }
    }
  }

  // v67 P8h: LET-ARRLIT STAGING. `let nrm = __arrLit(...)` left by the P8g
  // rewrite becomes element-global staging: fresh globals <fn>__<X>_0..2
  // assigned the 3 items; every X[k] index (and tuple-param call args) in
  // the same fn body reads those globals. Runs recursively through nested
  // blocks (loop bodies hold the nrm/nT/nB sites).
  {
    const mkG = (gn) => { if (!p.globals.some(g => g.name === gn)) p.globals.push({ name: gn, ty: "fixed", arr: null, def: null, span: SP0, inferred: true }); return gn; };
    for (const f of p.fns) {
      if (!f.body || /_e[012]$/.test(f.hostName)) continue;
      let touched = false;
      const stageInBlock = (sts) => {
        const out = [];
        for (const st of sts || []) {
          if (!st || typeof st !== "object") { out.push(st); continue; }
          if (st.kind === "let" && st.data && st.data.expr && st.data.expr.kind === "call"
              && st.data.expr.data && st.data.expr.data.name === "__arrLit"
              && (st.data.expr.data.args || []).length === 3) {
            const site = f.hostName + "__" + st.data.name;
            const gs = [0,1,2].map(q => mkG(site + "_" + q));
            for (let q = 0; q < 3; q++) {
              out.push({ span: SP0, kind: "assign", data: {
                target: identE(gs[q], SP0), op: "set",
                expr: JSON.parse(JSON.stringify(st.data.expr.data.args[q])) } });
            }
            (f.__p8hMap = f.__p8hMap || new Map()).set(st.data.name, gs);
            touched = true;
            continue;
          }
          // v67 P8h2: recurse into nested blocks (loop/if bodies).
          if (st.data) for (const bk of ["body","then","els"]) if (Array.isArray(st.data[bk])) {
            st.data[bk] = stageInBlock(st.data[bk]);
          }
          out.push(st);
        }
        return out;
      };
      f.body = stageInBlock(f.body);
      if (touched) {
        const gsOf = (nm) => (f.__p8hMap && f.__p8hMap.get(nm)) || null;
        const fixNode = (node) => {
          if (!node || typeof node !== "object") return node;
          if (Array.isArray(node)) return node.map(fixNode);
          if (node.kind === "index" && node.data && node.data.base && node.data.base.kind === "ident") {
            const gs = gsOf(node.data.base.data.name);
            if (gs) {
              if (node.data.idx && node.data.idx.kind === "lit") {
                const q = parseInt(node.data.idx.data.text, 10);
                if (q >= 0 && q < 3) return identE(gs[q], SP0);
              }
            }
          }
          if (node.kind === "call" && node.data && Array.isArray(node.data.args)) {
            const tp = (p.tupleParamFns || new Map()).get(node.data.name);
            if (tp) {
              const staged = [];
              const newArgs = [];
              let handled = false;
              node.data.args.forEach((a, ai) => {
                const spec = tp[ai];
                const gs = a && a.kind === "ident" ? gsOf(a.data.name) : null;
                if (spec && gs) {
                  for (const el of spec.elems) {
                    const kk = parseInt(el.global.split("_").pop(), 10);
                    staged.push({ span: SP0, kind: "assign", data: { target: identE(el.global, SP0), op: "set", expr: identE(gs[kk], SP0) } });
                  }
                  handled = true;
                } else newArgs.push(fixNode(a));
              });
              if (handled) { node.data.args = newArgs; node.__p8hStaged = staged; return node; }
            }
            node.data.args = node.data.args.map(fixNode);
            return node;
          }
          for (const k of Object.keys(node)) if (k !== "span" && typeof node[k] === "object") node[k] = fixNode(node[k]);
          return node;
        };
        const spliceStaged = (sts) => {
          const out = [];
          for (const st of sts || []) {
            if (!st || typeof st !== "object") { out.push(st); continue; }
            for (const bk of ["body","then","els"]) if (Array.isArray(st.data && st.data[bk])) st.data[bk] = spliceStaged(st.data[bk]);
            if (st.data) for (const dk of Object.keys(st.data)) if (dk !== "span" && typeof st.data[dk] === "object" && !["body","then","els"].includes(dk)) st.data[dk] = fixNode(st.data[dk]);
            // a call statement with staged preamble: emit staged first
            const prem = st.__p8hStaged;
            if (prem) { out.push(...prem); delete st.__p8hStaged; }
            out.push(st);
          }
          return out;
        };
        f.body = spliceStaged(f.body);
      }
    }
  }
  // v67 P8i: FINAL TUPLE-CALL ARG STAGING. First expand any remaining
  // `let X = <lift-with-family>(args)` lets (the wpose clones got their
  // _e families only in P8G2d, AFTER P8F/P8H ran) into element-global
  // assigns; then tuple-param calls (setW) get their arg idents staged
  // as slot writes before the zero-arg call.
  {
    // P8i-a: late let expansion for every fn whose lift family exists now.
    const lateLifts = new Map();
    for (const g of p.fns) {
      if (/_e[012]$/.test(g.hostName)) {
        const b = g.hostName.slice(0, -3);
        if (!lateLifts.has(b)) {
          const fam = [0,1,2].map(k => p.fns.find(h => h.hostName === b + "_e" + k)).filter(Boolean);
          if (fam.length === 3) lateLifts.set(b, fam);
        }
      }
    }
    const expandLets = (f, sts) => {
      const out = [];
      const localMap = (f.__p8hMap = f.__p8hMap || new Map());
      for (const st of sts) {
        if (!st || typeof st !== "object") { out.push(st); continue; }
        if (st.kind === "let" && st.data && st.data.expr && st.data.expr.kind === "call"
            && lateLifts.has(st.data.expr.data.name)) {
          const cargs = st.data.expr.data.args || [];
          const site = f.hostName + "__" + st.data.name;
          const gs = [0,1,2].map(q => {
            const gn = site + "_" + q;
            if (!p.globals.some(g2 => g2.name === gn)) p.globals.push({ name: gn, ty: "fixed", arr: null, def: null, span: SP0, inferred: true });
            return identE(gn, SP0);
          });
          for (let q = 0; q < 3; q++) {
            const stg = (p.stagedFns && p.stagedFns.get(st.data.expr.data.name)) || null;
            const cut = stg ? Math.min(cargs.length, (stg.real || []).length) : cargs.length;
            const use = cargs.slice(0, cut);
            out.push({ span: SP0, kind: "assign", data: {
              target: gs[q], op: "set",
              expr: { span: SP0, kind: "call", data: { name: st.data.expr.data.name + "_e" + q, args: use.map(a => JSON.parse(JSON.stringify(a))), rootName: null, recvName: null } } } });
          }
          localMap.set(st.data.name, gs.map(g2 => g2.data.name));
          continue;
        }
        // v67 P8i-b: recurse into nested blocks (the wpose lets sit inside
        // the forNum loop body of the drawWheel clone).
        if (st.data) for (const bk of ["body","then","els"]) if (Array.isArray(st.data[bk])) {
          st.data[bk] = expandLets(f, st.data[bk]);
        }
        out.push(st);
      }
      return out;
    };
    for (const f of p.fns) {
      if (!f.body || /_e[012]$/.test(f.hostName)) continue;
      f.body = expandLets(f, f.body);
    }
    for (const f of p.fns) {
      if (!f.body) continue;
      const merged = new Map();
      if (f.__p8hMap) for (const [k, v] of f.__p8hMap) merged.set(k, v);
      if (f.__p8fMap) for (const [k, v] of f.__p8fMap) merged.set(k, v);
      if (f.renameIdxStore) for (const [k, v] of f.renameIdxStore) merged.set(k, v);
      if (merged.size === 0) continue;
      const splice = (sts) => {
        const out = [];
        for (const st of sts || []) {
          if (!st || typeof st !== "object") { out.push(st); continue; }
          for (const bk of ["body","then","els"]) if (Array.isArray(st.data && st.data[bk])) st.data[bk] = splice(st.data[bk]);
          if (st.kind === "call" && st.data && Array.isArray(st.data.args)) {
            const tp = (p.tupleParamFns || new Map()).get(st.data.name);
            if (tp && st.data.args.length > 0) {
              const prem = [];
              const newArgs = [];
              let touched2 = false;
              st.data.args.forEach((a, ai) => {
                const spec = tp[ai];
                const gs = (a && a.kind === "ident") ? merged.get(a.data.name) : null;
                if (spec && gs) {
                  for (const el of spec.elems) {
                    const kk = parseInt(el.global.split("_").pop(), 10);
                    prem.push({ span: SP0, kind: "assign", data: { target: identE(el.global, SP0), op: "set", expr: identE(gs[kk], SP0) } });
                  }
                  touched2 = true;
                } else newArgs.push(a);
              });
              if (touched2) {
                st.data.args = newArgs;
                out.push(...prem, st);
                continue;
              }
            }
          }
          out.push(st);
        }
        return out;
      };
      f.body = splice(f.body);
    }
  }
  // v67 P5: fixpoint dead-drop.
  //   // v67 P17: LOCAL DEMOTION for deep fns (v2, uniform). The VM frame
  // holds 32 local slots; the cart's draw chains need 40+. A fn whose
  // let-count exceeds 24 demotes ALL its lets to page globals
  // <fn>__<name>; BOTH ident refs AND raw-text fragments rewrite.
  {
    const countLets = (sts) => {
      let n = 0;
      for (const st of sts || []) {
        if (!st || typeof st !== "object") continue;
        if (st.kind === "let") n += 1;
        if (st.data) for (const bk of ["body","then","els"]) if (Array.isArray(st.data[bk])) n += countLets(st.data[bk]);
      }
      return n;
    };
    for (const f of p.fns) {
      if (!f.body) continue;
      if (countLets(f.body) <= 24) continue;
      const demoted = new Set();
      const declGlobal = (gn) => {
        if (!p.globals.some(g => g.name === gn)) p.globals.push({ name: gn, ty: "fixed", arr: null, def: null, span: SP0, inferred: true });
        return gn;
      };
      const walkStmts = (sts) => {
        const out = [];
        for (const st of sts || []) {
          if (!st || typeof st !== "object") { out.push(st); continue; }
          if (st.kind === "let" && st.data && st.data.name) {
            const gn = f.hostName + "__" + st.data.name;
            declGlobal(gn);
            demoted.add(st.data.name);
            if (st.data.expr) out.push({ span: SP0, kind: "assign", data: { target: identE(gn, SP0), op: "set", expr: st.data.expr } });
            else out.push(st);
            continue;
          }
          if (st.data) for (const bk of ["body","then","els"]) if (Array.isArray(st.data[bk])) st.data[bk] = walkStmts(st.data[bk]);
          out.push(st);
        }
        return out;
      };
      f.body = walkStmts(f.body);
      if (demoted.size === 0) continue;
      const subOne = (t) => {
        for (const nm of demoted) t = t.replace(new RegExp("\\b" + nm.replace(/[$]/g, "\\$") + "\\b", "g"), f.hostName + "__" + nm);
        return t;
      };
      const fixU = (n) => {
        if (!n || typeof n !== "object") return n;
        if (Array.isArray(n)) return n.map(fixU);
        if (n.kind === "ident" && demoted.has(n.data.name)) return identE(f.hostName + "__" + n.data.name, SP0);
        if (n.kind === "raw" && n.data && typeof n.data.text === "string") { n.data.text = subOne(n.data.text); return n; }
        for (const k of Object.keys(n)) if (k !== "span" && typeof n[k] === "object") n[k] = fixU(n[k]);
        return n;
      };
      const rewriteAll = (sts) => {
        for (const st of sts || []) {
          if (!st || typeof st !== "object") continue;
          if (st.data) for (const dk of Object.keys(st.data)) if (dk !== "span" && typeof st.data[dk] === "object" && !["body","then","els"].includes(dk)) st.data[dk] = fixU(st.data[dk]);
          for (const bk of ["body","then","els"]) if (Array.isArray(st.data && st.data[bk])) rewriteAll(st.data[bk]);
        }
      };
      rewriteAll(f.body);
    }
  }
  // v67 P7r: retype params in bitop operand positions for fns created by
  // P3/P8 (their params were copied pre-P7). Runs on every fn body.
  {
    const BITOPS2 = new Set(["shl","shr","ushr","and","or","xor"]);
    for (const f of p.fns) {
      if (!f.body || !f.params) continue;
      for (const st of f.body || []) {
        const walk = (n) => {
          if (!n || typeof n !== "object") return;
          if (Array.isArray(n)) { n.forEach(walk); return; }
          if (n.kind === "binary" && BITOPS2.has(n.data && n.data.op)) {
            const collect = (e) => {
              if (!e || typeof e !== "object") return;
              if (Array.isArray(e)) { e.forEach(collect); return; }
              if (e.kind === "binary" && (e.data.op === "mul" || e.data.op === "div")) return;
              if (e.kind === "ident") {
                const qi = (f.params || []).findIndex(pp => pp.name === e.data.name);
                if (qi >= 0 && f.params[qi].ty && f.params[qi].ty.kind === "scalar" && f.params[qi].ty.ty !== "u16") {
                  f.params[qi].ty.ty = "u16";
                }
              }
              for (const k of Object.keys(e)) if (k !== "span") collect(e[k]);
            };
            collect(n.data.lhs); collect(n.data.rhs);
          }
          for (const k of Object.keys(n)) if (k !== "span") walk(n[k]);
        };
        walk(st);
      }
    }
  }
  // v67 P5: fixpoint dead-drop.
  // spurious intermediates, dead source fns) never reach the .lila.
  let changed = true;
  while (changed) {
    changed = false;
    const called = new Set();
    const scanCallees = (body) => {
      const w = (e) => {
        if (!e || typeof e !== "object") return;
        if (Array.isArray(e)) { e.forEach(w); return; }
        if (e.kind === "call" && e.data && e.data.name) called.add(e.data.name);
        for (const k of Object.keys(e)) if (k !== "span") w(e[k]);
      };
      if (body) w(body);
    };
    for (const f of p.fns) scanCallees(f.body);
    const keep = p.fns.filter(f => ENTRYK.has(f.kind) || called.has(f.hostName) || ["init", "update", "draw"].includes(f.hostName));
    if (keep.length !== p.fns.length) { p.fns = keep; changed = true; }
  }
}

// v66.1: tuple-param call sites.// v66.1: tuple-param call sites. setW(a0, a1, a2) with a0..a2 the
// caller's local-tuple globals: inject setW__a_k = <site>_k assigns,
// drop the tuple args from the call.
function rewriteTupleArgs(p) {
  if (!p.tupleParamFns || p.tupleParamFns.size === 0) return;
  const mkA = (name, val) => ({ span: SP0, kind: "assign", data: { target: { span: SP0, kind: "ident", data: { name } }, op: "set", expr: val } });
  const walkStmts = (stmts, scopeTuples) => {
    const out = [];
    for (const st of stmts || []) {
      if (!st || typeof st !== "object") { out.push(st); continue; }
      const injected = [];
      const walkExpr = (e) => {
        if (!e || typeof e !== "object") return e;
        if (Array.isArray(e)) return e.map(walkExpr);
        if (e.kind === "call" && e.data && Array.isArray(e.data.args)) {
          const tp = p.tupleParamFns.get(e.data.name);
          if (tp && e.data.args.length > 0) {
            const newArgs = [];
            let ai = 0;
            for (const a of e.data.args) {
              const spec = tp[ai];
              if (spec && a && a.kind === "ident" && scopeTuples && scopeTuples.has(a.data.name)) {
                const site = scopeTuples.get(a.data.name).site;
                for (const el of spec.elems) injected.push(mkA(el.global, identE(`${site}_${el.k}`, SP0)));
              } else {
                newArgs.push(walkExpr(a));
              }
              ai += 1;
            }
            e.data.args = newArgs;
            return e;
          }
          e.data.args = (e.data.args || []).map(walkExpr);
          return e;
        }
        for (const k of Object.keys(e)) if (k !== "span") e[k] = walkExpr(e[k]);
        return e;
      };
      walkExpr(st);
      out.push(...injected, st);
      if (st.data) for (const k of ["body", "then", "els"]) if (Array.isArray(st.data[k])) st.data[k] = walkStmts(st.data[k], scopeTuples);
    }
    return out;
  };
  // per-fn scope tuples: the parser's localTuples entries created IN that
  // fn (site prefixed <fn>_). Reconstruct per fn by site prefix.
  for (const f of p.fns) {
    const st = new Map();
    if (p.localTuples) for (const [nm, tu] of p.localTuples) {
      if (typeof tu.site === "string" && tu.site.startsWith(f.hostName + "_") && !tu.tupleParam) st.set(nm, tu);
    }
    f.body = walkStmts(f.body, st);
  }
  if (p.initHoist && p.initHoist.length) p.initHoist = walkStmts(p.initHoist, new Map());
}

// diagnostic pretty-printer
__lila.renderDiag = function renderDiag(path, text, d) {
  const lines = text ? text.split("\n") : [];
  const src = lines[(d.span.line || 1) - 1] || "";
  const caret = " ".repeat(Math.max(0, (d.span.col || 1) - 1)) + "^";
  return [
    `error[${d.code}] at ${path}:${d.span.line}:${d.span.col}: ${d.msg}`,
    `  | ${src}`,
    `  | ${caret}`,
    d.hint ? `  hint: ${d.hint}` : null,
  ].filter(x => x !== null).join("\n");
}




// Public API surface
global.LilaTranspiler = {
  tokenize: __lila.tokenize,
  transpile: __lila.transpile,
  transpileSurvey: __lila.transpileSurvey,
  summarizeViolations: __lila.summarizeViolations,
  renderDiag: __lila.renderDiag,
  detectLang: __lila.detectLang,
  PUNCTS: __lila.PUNCTS,
};
})(typeof window !== "undefined" ? window : this);
