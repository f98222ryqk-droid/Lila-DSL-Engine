// pgx_pipeline_check.mjs — replicate the editor's PGX data pipeline with
// REAL bytes (the gate pack + the C-probe sprite rows) and compare every
// quad + run against probe_web_pgx_calc's model. Isolates JS geometry
// from GL state (the flush machinery).
import fs from 'fs';

// ---- the editor's parseForgepack, verbatim (data-only) ----
function parseForgepack(bytes) {
  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const n = dv.getUint32(4, true);
  let off = 8 + n * 12;
  const dir = [];
  for (let i = 0; i < n; i++) {
    const s = 8 + i * 12;
    const tag = String.fromCharCode(bytes[s], bytes[s + 1], bytes[s + 2], bytes[s + 3]);
    const idx = dv.getUint32(s + 4, true), len = dv.getUint32(s + 8, true);
    dir.push({ tag, idx, len, off });
    off += len;
  }
  const sec = (tag, idx) => dir.find(d => d.tag === tag && d.idx === idx);
  const pgx = new Map();
  const pgxs = sec('PGXS', 0xFFFFFFFF);
  if (pgxs && pgxs.len >= 2) {
    const cnt = dv.getUint16(pgxs.off, true);
    for (let r = 0; r < cnt; r++) {
      const o = pgxs.off + 2 + r * 4;
      const spr = dv.getUint16(o, true), tex = dv.getUint16(o + 2, true);
      const p1 = sec('PGX1', tex);
      const w = dv.getUint16(p1.off, true), h = dv.getUint16(p1.off + 2, true);
      const palLen = dv.getUint16(p1.off + 4, true);
      const pal = [];
      for (let k = 0; k < palLen; k++) {
        const o2 = p1.off + 6 + k * 4;
        pal.push([bytes[o2], bytes[o2 + 1], bytes[o2 + 2], bytes[o2 + 3]]);
      }
      const q = p1.off + 6 + palLen * 4;
      const n2 = dv.getUint16(q, true);
      const rl = [];
      for (let k = 0; k < n2; k++) {
        const o2 = q + 2 + k * 9;
        rl.push([dv.getUint16(o2, true), dv.getUint16(o2 + 2, true),
                 dv.getUint16(o2 + 4, true), dv.getUint16(o2 + 6, true), bytes[o2 + 8]]);
      }
      pgx.set(spr, { w, h, pal, rects: rl });
    }
  }
  return pgx;
}

// ---- the editor's transform helpers, verbatim ----
const SIN_LUT_JS = (() => {
  const t = new Int32Array(4096);
  for (let i = 0; i < 4096; i++) {
    const deg = i * (360.0 / 4096.0);
    t[i] = Math.trunc(Math.sin(deg * Math.PI / 180.0) * 32767.0);
  }
  return t;
})();
const sinA = (ang) => SIN_LUT_JS[ang & 0xFFF] >> 7;
const cosA = (ang) => SIN_LUT_JS[(ang + 1024) & 0xFFF] >> 7;
const rustRound = (v) => v < 0 ? Math.ceil(v - 0.5) : Math.floor(v + 0.5);
const chanMulJs = (x, y) => Math.min((x * y) >> 8, 255);

// ---- the C probe's declared rows (sprite 2 = half) ----
const HALF_SV = { bx0: -4, by0: -4, bw: 8, bh: 8, tok0: 0 };
const SHIP_SV = { bx0: -8, by0: -8, bw: 16, bh: 16, tok0: 0 };

function buildQuads(g, sv, cx, cy, scl, rot, tint) {
  const B = BigInt.asIntN;
  const co = BigInt(cosA(rot)), sn = BigInt(sinA(rot)), sc8 = BigInt(scl);
  const bxB = BigInt(cx * 256), byB = BigInt(cy * 256);
  const m256 = (a, b) => (a * b) >> 8n;
  const T = (px, py) => {
    const pxq = BigInt(px) * 256n, pyq = BigInt(py) * 256n;
    let rx = B(32, m256(co, pxq) - m256(sn, pyq));
    let ry = B(32, m256(sn, pxq) + m256(co, pyq));
    rx = B(32, m256(rx, sc8));
    ry = B(32, m256(ry, sc8));
    return [Number(B(16, B(32, bxB + rx) >> 8n)), Number(B(16, B(32, byB + ry) >> 8n))];
  };
  const mapx = (v) => rustRound(sv.bx0 + v / g.w * sv.bw);
  const mapy = (v) => rustRound(sv.by0 + v / g.h * sv.bh);
  const out = [];
  for (const r of g.rects) {
    const lx0 = mapx(r[0]), ly0 = mapy(r[1]);
    const lx1 = mapx(r[0] + r[2]), ly1 = mapy(r[1] + r[3]);
    const q = [[lx0, ly0], [lx1, ly0], [lx1, ly1], [lx0, ly0], [lx1, ly1], [lx0, ly1]];
    const pts = q.map(([x, y]) => T(x, y));
    out.push({ rect: r, lx: [lx0, lx1], pts });
  }
  return out;
}

const pack = new Uint8Array(fs.readFileSync('/tmp/webpgx/game.forgepack'));
const pgx = parseForgepack(pack);
console.log('pgx sprites:', [...pgx.keys()]);

const half = pgx.get(2);
console.log('\nhalf rects:', JSON.stringify(half.rects));
for (const qd of buildQuads(half, HALF_SV, 60, 80, 256, 0, 0xFFFFFFFF)) {
  console.log(`  rect ${JSON.stringify(qd.rect)} local x[${qd.lx}] -> screen x[${qd.pts[0][0]},${qd.pts[2][0]}] y[${qd.pts[0][1]},${qd.pts[2][1]}]`);
}

const ship = pgx.get(1);
console.log('\nship1 rect spans (expect hull-top [92,103]x[112,119], notch [103,108]x[112,116]):');
for (const qd of buildQuads(ship, SHIP_SV, 100, 120, 256, 0, 0xFFFFFFFF)) {
  console.log(`  rect ${JSON.stringify(qd.rect)} -> screen x[${qd.pts[0][0]},${qd.pts[2][0]}] y[${qd.pts[0][1]},${qd.pts[2][1]}]`);
}
