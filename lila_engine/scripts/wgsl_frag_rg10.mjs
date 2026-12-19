#!/usr/bin/env node
// Slice 4 WGSL RG10 parity evaluator.
//
// Reads the naga-validated fragment WGSL emitted by `lilac glsl`, evaluates
// the generated fs_main body with strict f32 rounding (Math.fround) on the
// fixed 8-sample lattice shared with runtime/src/dom_rg10_probe.zig, and
// writes the eight packed RG10 words (r10 | g10<<10 | b10<<20 | a2<<30) as
// little-endian u32 to the output file.
//
// Usage: node scripts/wgsl_frag_rg10.mjs <fs.wgsl> <out.bin>
import fs from "node:fs";

const F = Math.fround;
const [wgslPath, outPath] = process.argv.slice(2);
if (!wgslPath || !outPath) {
  console.error("usage: node scripts/wgsl_frag_rg10.mjs <fs.wgsl> <out.bin>");
  process.exit(2);
}

// Shared 8-sample lattice (identical constants in dom_rg10_probe.zig).
export const SAMPLES = [
  { n: [F(-0.5), F(-0.5), F(0.5)], p: [F(-0.25), F(0.5), F(0.25)] },
  { n: [F(0.5), F(-0.5), F(0.5)], p: [F(0.25), F(-0.5), F(0.75)] },
  { n: [F(0.5), F(0.5), F(0.5)], p: [F(0.75), F(0.25), F(-0.5)] },
  { n: [F(-0.5), F(0.5), F(0.5)], p: [F(-0.5), F(-0.25), F(0.5)] },
  { n: [F(0.25), F(0.5), F(0.75)], p: [F(0.125), F(0.25), F(0.5)] },
  { n: [F(-0.75), F(0.25), F(0.5)], p: [F(-0.75), F(0.125), F(0.25)] },
  { n: [F(0.5), F(0.75), F(0.25)], p: [F(0.5), F(0.75), F(-0.25)] },
  { n: [F(-0.25), F(0.5), F(0.75)], p: [F(-0.125), F(0.5), F(0.25)] },
];
const TURBO_D = [1.0, 5.0, 10.0, 20.0, 40.0, 60.0, 80.0, 120.0].map(F);
const UNIFORMS = {
  uColor: [F(0.5), F(0.75), F(0.25)],
  uGain: F(0.5),
};
const TURBO_UNIFORMS = {
  uColor: [F(0.8), F(0.35), F(0.25)],
  uLight: [F(0.42), F(0.8), F(0.5)],
  uFogC: [F(0.62), F(0.85), F(0.96)],
  uFog: [F(20.0), F(120.0)],
};

function tokenize(s) {
  const t = [];
  let i = 0;
  while (i < s.length) {
    const ch = s[i];
    if (/\s/.test(ch)) { i++; continue; }
    if (/[0-9.]/.test(ch) && (ch !== "." || /[0-9]/.test(s[i + 1] || ""))) {
      let j = i;
      while (j < s.length && /[0-9]/.test(s[j])) j++;
      if (s[j] === ".") { j++; while (j < s.length && /[0-9]/.test(s[j])) j++; }
      if (s[j] === "e" || s[j] === "E") {
        j++;
        if (s[j] === "+" || s[j] === "-") j++;
        while (j < s.length && /[0-9]/.test(s[j])) j++;
      }
      t.push({ k: "num", v: s.slice(i, j) });
      i = j;
      continue;
    }
    if (/[A-Za-z_]/.test(ch)) {
      let j = i;
      while (j < s.length && /[A-Za-z0-9_]/.test(s[j])) j++;
      t.push({ k: "ident", v: s.slice(i, j) });
      i = j;
      continue;
    }
    t.push({ k: "punct", v: ch });
    i++;
  }
  return t;
}

class P {
  constructor(t) { this.t = t; this.i = 0; }
  peek() { return this.t[this.i]; }
  eat(v) {
    const x = this.peek();
    if (x && x.v === v) { this.i++; return true; }
    return false;
  }
  expect(v) {
    if (!this.eat(v)) throw new Error(`expected '${v}' near '${this.peek()?.v}'`);
  }
  parse() {
    const e = this.add();
    if (this.i !== this.t.length) throw new Error(`trailing token '${this.peek()?.v}'`);
    return e;
  }
  add() {
    let a = this.mul();
    while (this.peek()?.v === "+" || this.peek()?.v === "-") {
      const op = this.t[this.i++].v;
      a = { op, a, b: this.mul() };
    }
    return a;
  }
  mul() {
    let a = this.unary();
    while (this.peek()?.v === "*" || this.peek()?.v === "/") {
      const op = this.t[this.i++].v;
      a = { op, a, b: this.unary() };
    }
    return a;
  }
  unary() {
    if (this.eat("-")) return { op: "neg", a: this.unary() };
    return this.postfix();
  }
  postfix() {
    let a = this.primary();
    while (this.eat(".")) {
      const id = this.peek();
      if (!id || id.k !== "ident") throw new Error("bad member access");
      this.i++;
      a = { op: "member", a, name: id.v };
    }
    return a;
  }
  primary() {
    const x = this.peek();
    if (!x) throw new Error("unexpected end");
    if (x.k === "num") { this.i++; return { op: "num", v: F(parseFloat(x.v)) }; }
    if (x.k === "punct" && x.v === "(") {
      this.i++;
      const e = this.add();
      this.expect(")");
      return e;
    }
    if (x.k === "ident") {
      this.i++;
      // optional template `<f32>`
      if (this.peek()?.v === "<") {
        this.i++;
        const ty = this.peek();
        if (!ty || ty.k !== "ident" || ty.v !== "f32") throw new Error("only <f32> templates supported");
        this.i++;
        this.expect(">");
      }
      if (this.peek()?.v === "(") {
        this.i++;
        const args = [];
        if (!this.eat(")")) {
          for (;;) {
            args.push(this.add());
            if (this.eat(",")) continue;
            this.expect(")");
            break;
          }
        }
        return { op: "call", name: x.v, args };
      }
      return { op: "var", name: x.v };
    }
    throw new Error(`unexpected token '${x.v}'`);
  }
}

const add = (a, b) => F(a + b);
const sub = (a, b) => F(a - b);
const mul = (a, b) => F(a * b);
const div = (a, b) => F(a / b);
const neg = (a) => F(-a);

function isVec(v) { return Array.isArray(v); }
function mapBin(a, b, fn) {
  if (!isVec(a) && !isVec(b)) return fn(a, b);
  const n = isVec(a) ? a.length : b.length;
  const out = [];
  for (let i = 0; i < n; i++) out.push(fn(isVec(a) ? a[i] : a, isVec(b) ? b[i] : b));
  return out;
}
function mapUn(a, fn) {
  if (!isVec(a)) return fn(a);
  return a.map(fn);
}
function splatN(v, n) {
  if (isVec(v)) return v;
  return Array.from({ length: n }, () => v);
}

function evalE(e, env, ctx) {
  switch (e.op) {
    case "num": return e.v;
    case "var": {
      if (e.name === "u") return { uniformHolder: true };
      if (!(e.name in env)) throw new Error(`unknown identifier '${e.name}'`);
      return env[e.name];
    }
    case "neg": return mapUn(evalE(e.a, env, ctx), neg);
    case "member": {
      const base = evalE(e.a, env, ctx);
      if (base && base.uniformHolder) {
        const table = ctx.turbo ? TURBO_UNIFORMS : UNIFORMS;
        if (!(e.name in table)) throw new Error(`unknown uniform '${e.name}'`);
        const u = table[e.name];
        return isVec(u) ? u.slice() : u;
      }
      if (!isVec(base)) throw new Error(`swizzle on scalar .${e.name}`);
      const idx = { x: 0, y: 1, z: 2, w: 3, r: 0, g: 1, b: 2, a: 3 };
      const picks = [...e.name].map((ch) => {
        if (!(ch in idx) || idx[ch] >= base.length) throw new Error(`bad swizzle .${e.name}`);
        return base[idx[ch]];
      });
      return picks.length === 1 ? picks[0] : picks;
    }
    case "call": {
      const args = e.args.map((a) => evalE(a, env, ctx));
      const name = e.name;
      if (/^vec[234]$/.test(name)) {
        const n = parseInt(name.slice(3), 10);
        const flat = [];
        for (const a of args) {
          if (isVec(a)) flat.push(...a); else flat.push(a);
        }
        if (flat.length === 1) return Array.from({ length: n }, () => flat[0]);
        if (flat.length !== n) throw new Error(`${name} construction got ${flat.length} lanes`);
        return flat;
      }
      const unary = (fn) => mapUn(args[0], fn);
      switch (name) {
        case "dot": {
          if (!isVec(args[0]) || !isVec(args[1])) throw new Error("dot needs vectors");
          let s = 0;
          for (let i = 0; i < args[0].length; i++) s = add(s, mul(args[0][i], args[1][i]));
          return s;
        }
        case "normalize": {
          const v = args[0];
          let s = 0;
          for (let i = 0; i < v.length; i++) s = add(s, mul(v[i], v[i]));
          const l = F(Math.sqrt(s));
          return v.map((x) => (l > 0 ? div(x, l) : 0));
        }
        case "max": return mapBin(args[0], args[1], (a, b) => Math.max(a, b));
        case "min": return mapBin(args[0], args[1], (a, b) => Math.min(a, b));
        case "abs": return unary((a) => Math.abs(a));
        case "sqrt": return unary((a) => F(Math.sqrt(Math.max(a, 0))));
        case "floor": return unary((a) => F(Math.floor(a)));
        case "ceil": return unary((a) => F(Math.ceil(a)));
        case "clamp": {
          const n = isVec(args[0]) ? args[0].length : 1;
          const lo = args[1], hi = args[2], x = args[0];
          const get = (v, i) => (isVec(v) ? v[i] : v);
          const out = [];
          for (let i = 0; i < n; i++) out.push(Math.min(Math.max(get(x, i), get(lo, i)), get(hi, i)));
          return isVec(x) || isVec(lo) || isVec(hi) ? out : out[0];
        }
        case "mix": {
          const x = args[0], t = args[2];
          const n = isVec(x) ? x.length : 1;
          const get = (v, i) => (isVec(v) ? v[i] : v);
          const out = [];
          for (let i = 0; i < n; i++) {
            const xi = get(x, i), yi = get(args[1], i), ti = get(t, i);
            out.push(add(mul(xi, sub(1, ti)), mul(yi, ti)));
          }
          return isVec(x) || isVec(args[1]) || isVec(t) ? out : out[0];
        }
        case "sin": return unary((a) => F(Math.sin(a)));
        case "cos": return unary((a) => F(Math.cos(a)));
        case "pow": return mapBin(args[0], args[1], (a, b) => F(Math.pow(a, b)));
        default: throw new Error(`unsupported WGSL call '${name}'`);
      }
    }
    default: return mapBin(evalE(e.a, env, ctx), evalE(e.b, env, ctx), e.op === "+" ? add : e.op === "-" ? sub : e.op === "*" ? mul : div);
  }
}

const src = fs.readFileSync(wgslPath, "utf8");
const turbo = /\bvD\b|u\.uFog\b/.test(src);
const lines = src.split(/\r?\n/);
const fnLine = lines.find((l) => l.includes("@fragment fn fs_main("));
if (!fnLine) { console.error("no @fragment fn fs_main in " + wgslPath); process.exit(2); }
const fnOpen = fnLine.indexOf("fs_main(") + "fs_main(".length;
let fnClose = fnOpen;
{
  let depth = 1;
  while (fnClose < fnLine.length && depth > 0) {
    if (fnLine[fnClose] === "(") depth++;
    else if (fnLine[fnClose] === ")") depth--;
    if (depth > 0) fnClose++;
  }
}
const paramPart = fnLine.slice(fnOpen, fnClose);
const params = [...paramPart.matchAll(/@location\(\d+\)\s+([A-Za-z_]\w*)\s*:/g)].map((m) => m[1]);
const bodyLines = [];
let inFn = false;
for (const l of lines) {
  if (l.includes("@fragment fn fs_main(")) { inFn = true; continue; }
  if (!inFn) continue;
  if (l.trim() === "}") break;
  bodyLines.push(l.trim());
}

const out = Buffer.alloc(8 * 4);
function packRG10(r, g, b) {
  const c = (x) => Math.floor(F(F(Math.min(1, Math.max(0, x)) * 1023) + 0.5));
  return ((c(r) & 1023) | ((c(g) & 1023) << 10) | ((c(b) & 1023) << 20) | (3 << 30)) >>> 0;
}
for (let si = 0; si < 8; si++) {
  const env = {};
  env[params[0]] = SAMPLES[si].n.slice();
  env[params[1]] = turbo ? TURBO_D[si] : SAMPLES[si].p.slice();
  let ret = null;
  for (const l of bodyLines) {
    if (l.startsWith("let ")) {
      const rest = l.slice(4);
      const eq = rest.indexOf("=");
      if (eq < 0) throw new Error("bad let line: " + l);
      const lhs = rest.slice(0, eq).trim();
      const name = lhs.split(":")[0].trim();
      const exprSrc = rest.slice(eq + 1).trim().replace(/;$/, "");
      const ast = new P(tokenize(exprSrc)).parse();
      env[name] = evalE(ast, env, { turbo });
    } else if (l.startsWith("return ")) {
      const exprSrc = l.slice(7).trim().replace(/;$/, "");
      const ast = new P(tokenize(exprSrc)).parse();
      ret = evalE(ast, env, { turbo });
    }
  }
  if (!Array.isArray(ret) || ret.length !== 4) throw new Error("fs_main did not return vec4");
  out.writeUInt32LE(packRG10(ret[0], ret[1], ret[2]), si * 4);
}
fs.writeFileSync(outPath, out);
console.log(`wgsl_rg10: samples=8 first=0x${out.readUInt32LE(0).toString(16).toUpperCase()} out=${outPath}`);
