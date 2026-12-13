//! MOSAIC — the LILA engine's graphics layer, named v66. GPU-only by
//! doctrine: the engine PRODUCES the draw data, Mosaic GPU hosts (WebGL
//! in the browser, wgpu native, the Unity/Unreal bridges) RENDER it —
//! the minimum target is integrated graphics, and the retired CPU
//! rasterizer is gone. This file: the 2D vertex-stream producer.
//!
//! LILA render stream (manual section 4):
//! - 14-byte quantized vertices: i16 pos (screen px), u16 uv, u32 rgba, u16 token
//! - draws transform sprite verts CPU-side in Q24.8, quantize to i16 pixels
//! - token: bit0 additive blend, bits1-2 pattern (0 flat, 2 noise)
//! - comptime 4x5 vector font for draw_text / draw_num

const std = @import("std");
const c = @import("core.zig");
const drawlist = @import("drawlist.zig");
const layout = @import("layout.zig");

/// v93 slice 2: the stream base and capacity come from the OutArena table.
/// `current.stream.base` holds the legacy base, so the bytes are identical.
pub inline fn streamBase() u32 {
    return layout.addr(.stream);
}
pub inline fn streamCap() u32 {
    return c.MAX_VERTS;
}

// ---- v93 slice 2c: the vertex OVERFLOW goes to the OutArena STREAM ----
// The legacy window (`MAX_VERTS` verts inside c.mem) is written byte for
// byte as before, so every cart that fits it is unchanged. Vertex n past
// the window lives in `out_arena`'s STREAM section, and ONE accessor
// (`vertBytes`) reads either. The count word in c.mem still carries the
// TRUE total, so `streams: verts=` reports the real number.
const out_arena = @import("out_arena.zig");

/// Vertices the overflow section can hold at the current reservation.
/// 0 until something reserves the section (the runner reserves it at boot).
pub fn overflowCap() u32 {
    return @intCast(out_arena.reservedBytes(.stream) / 14);
}

/// Reserve the overflow section. Called once at boot by the runner: 8 MiB
/// of address space costs nothing until a frame writes past the window.
pub fn reserveOverflow() void {
    out_arena.reserve(.stream, out_arena.CAP_BYTES) catch {
        c.stream_drop_total +%= 0; // a failed reserve leaves the cap at 0
    };
}

/// The 14 bytes of vertex `i`: the legacy window first, the OutArena
/// overflow second. Null when `i` is not a live vertex.
pub fn vertBytes(i: u32) ?*const [14]u8 {
    const n = c.rd32(streamBase());
    if (i >= n) return null;
    if (i < streamCap()) {
        const p: *const [14]u8 = @ptrCast(c.mem[streamBase() + 4 + i * 14 ..][0..14]);
        return p;
    }
    const off: usize = @as(usize, i - streamCap()) * 14;
    const p = out_arena.ptr(.stream, off) catch return null;
    return @ptrCast(p);
}

/// v93 slice 8 (alpha blend): the SAME 14 bytes as `vertBytes`, but writable.
/// Null when `i` is not a live vertex. Writes through c.mem's tracker so the
/// hash bookkeeping stays correct.
pub fn vertRaw(i: u32) ?[*]u8 {
    const n = c.rd32(streamBase());
    if (i >= n) return null;
    if (i < streamCap()) {
        const base = streamBase() + 4 + i * 14;
        c.markRange(base, 14);
        return c.mem[base..].ptr;
    }
    const off: usize = @as(usize, i - streamCap()) * 14;
    const p = out_arena.ptr(.stream, off) catch return null;
    return p;
}

pub fn streamReset() void {
    c.wr32(streamBase(), 0);
    drawlist.reset(); // v27: the instance capture is a per-frame sibling of the stream
}

pub fn streamCount() u32 {
    return c.rd32(streamBase());
}

pub inline fn appendVert(x: i32, y: i32, u: u32, v: u32, rgba: u32, tok: u32) void {
    const n = c.rd32(streamBase());
    if (n < streamCap()) {
        writeVertAt(streamBase() + 4 + n * 14, x, y, u, v, rgba, tok);
        c.wr32(streamBase(), n + 1);
        return;
    }
    // past the window: the OutArena STREAM section (never c.mem, never hashed)
    if (!overflowVert(n, x, y, u, v, rgba, tok)) return;
    c.wr32(streamBase(), n + 1);
}

/// Write vertex `n` (>= the window) into the overflow section. False when
/// the section is full or unreserved — the caller counts ONE drop.
inline fn overflowVert(n: u32, x: i32, y: i32, u: u32, v: u32, rgba: u32, tok: u32) bool {
    var buf: [14]u8 = undefined;
    packVert(&buf, x, y, u, v, rgba, tok);
    const off: usize = @as(usize, n - streamCap()) * 14;
    out_arena.put(.stream, off, &buf) catch {
        c.stream_drop_total +%= 1;
        return false;
    };
    return true;
}

// v67 STREAM WRITE PATH — same bytes, fewer stores. A 14-byte vert was six
// accessor writes (4x u16 + u32 + u16), each carrying its own markRange; it
// is now TWO aligned-in-the-abstract u64/u32/u16 packs + ONE markRange over
// the whole 14B span (markRange's page-straddle loop marks the identical
// page set the six per-field calls marked — the union is the span). The
// little-endian field order is unchanged bit for bit, so the hashed stream
// is byte-identical (pinned by bench_mosaic's oracle hashes + the movies).
inline fn packVert(dst: *[14]u8, x: i32, y: i32, u: u32, v: u32, rgba: u32, tok: u32) void {
    const xyuv: u64 = @as(u64, @as(u16, @truncate(@as(u32, @bitCast(x))))) |
        (@as(u64, @as(u16, @truncate(@as(u32, @bitCast(y))))) << 16) |
        (@as(u64, @as(u16, @truncate(u))) << 32) |
        (@as(u64, @as(u16, @truncate(v))) << 48);
    std.mem.writeInt(u64, dst[0..8], xyuv, .little);
    std.mem.writeInt(u32, dst[8..12], rgba, .little);
    std.mem.writeInt(u16, dst[12..14], @as(u16, @truncate(tok)), .little);
}

inline fn writeVertAt(base: u32, x: i32, y: i32, u: u32, v: u32, rgba: u32, tok: u32) void {
    var buf: [14]u8 = undefined;
    packVert(&buf, x, y, u, v, rgba, tok);
    @memcpy(c.mem[base..][0..14], &buf);
    c.markRange(base, 14);
}

/// v67 BATCHED STREAM CURSOR — the count word was read and rewritten for
/// EVERY vertex (2 of ~8 memory ops per vert were pure cursor traffic).
/// A batch reads the count once, walks a local cursor with the SAME
/// per-vertex budget check and drop accounting, and syncs the count word
/// back at close. Byte-identical by construction: the count word's final
/// value and every vert's bytes are the same as the per-vertex form, and
/// `close` skips the write entirely when nothing was appended (no dirty
/// page the old path wouldn't have marked). The batch owns its window:
/// between begin() and close() NOTHING ELSE may read or write the stream
/// (true for every call site — the draw fns append and close before any
/// streamCount() reader, incl. draw3dit's capture check).
pub const StreamBatch = struct {
    n: u32,

    pub inline fn begin() StreamBatch {
        return .{ .n = c.rd32(streamBase()) };
    }

    pub inline fn vert(b: *StreamBatch, x: i32, y: i32, u: u32, v: u32, rgba: u32, tok: u32) void {
        if (b.n < streamCap()) {
            writeVertAt(streamBase() + 4 + b.n * 14, x, y, u, v, rgba, tok);
            b.n += 1;
            return;
        }
        // v93 slice 2c: past the window the vertex rides the OutArena
        if (!overflowVert(b.n, x, y, u, v, rgba, tok)) return;
        b.n += 1;
    }

    pub inline fn close(b: *StreamBatch) void {
        if (b.n != c.rd32(streamBase())) c.wr32(streamBase(), b.n);
    }
};

inline fn mul256(a: i32, b: i32) i32 {
    // (a*b)>>8 in i64
    return @intCast((@as(i64, a) * @as(i64, b)) >> 8);
}

inline fn chanMul(x: u32, y: u32) u32 {
    return @min((x * y) >> 8, 255);
}

inline fn modColor(va: u32, ca: u32) u32 {
    // per-channel va*ca>>8 (white modulate = identity)
    return (chanMul((va >> 24) & 0xFF, (ca >> 24) & 0xFF) << 24) |
        (chanMul((va >> 16) & 0xFF, (ca >> 16) & 0xFF) << 16) |
        (chanMul((va >> 8) & 0xFF, (ca >> 8) & 0xFF) << 8) |
        chanMul(va & 0xFF, ca & 0xFF);
}

/// draw(#sprite, x, y, rot, scale, rgba) — VM stack args.
/// v7: x/y are WORLD coords; the viewport offset (camera) is subtracted
/// here, so the vertex stream stays screen-space and every Mosaic GPU
/// host (WebGL, wgpu, Unity, Unreal) is camera-agnostic. Camera 0 = v1
/// behavior.
pub fn drawSprite(spr: u32, x: i32, y: i32, rot: i32, scale: i32, rgba: u32) void {
    if (spr >= c.n_sprites) return;
    const base = c.ADDR_SPRITES + spr * c.SPRITE_STRIDE;
    const nv = c.rd16(base);
    const s = c.sinA(rot);
    const co = c.cosA(rot);
    const so = shakeOffset(); // world layer only — HUD text + starfield stay put
    const cam = c.camPx(); // world-space camera center -> screen pixels
    // v27: capture the draw as ONE 20-byte instance for GPU hosts — but
    // only when the WHOLE draw fits the vert budget (an instance claiming
    // a draw the oracle dropped would lie about the frame's content) and
    // the sprite actually has geometry (nv == 0 is not a draw). Camera +
    // shake are baked into screen-space Q24.8 here, per draw, so a
    // mid-frame camera() change is handled the way the stream itself
    // handles it. The i64 bake + i32 truncate keeps the wrap semantics
    // bit-safe (the stream keeps only the low 16 bits of sx; the mod-2^24
    // wrap residue cannot reach them — proven in drawlist.zig's header).
    const cap_ok = nv > 0 and (streamCount() + nv <= streamCap() + overflowCap());
    var sbatch = StreamBatch.begin();
    var i: u32 = 0;
    while (i < nv) : (i += 1) {
        const vd = base + 2 + i * 14;
        const px: i32 = @as(i16, @bitCast(c.rd16(vd)));
        const py: i32 = @as(i16, @bitCast(c.rd16(vd + 2)));
        const u: u32 = c.rd16(vd + 4);
        const v: u32 = c.rd16(vd + 6);
        const vrgba = c.rd32(vd + 8);
        const tok = c.rd16(vd + 12);
        // rotate (screen convention: rot 0 = up, clockwise) + scale
        const pxq = px *% 256;
        const pyq = py *% 256;
        var rx = mul256(co, pxq) -% mul256(s, pyq);
        var ry = mul256(s, pxq) +% mul256(co, pyq);
        rx = mul256(rx, scale);
        ry = mul256(ry, scale);
        const sx = ((x +% rx) >> 8) -% cam.x +% so.dx;
        const sy = ((y +% ry) >> 8) -% cam.y +% so.dy;
        sbatch.vert(sx, sy, u, v, modColor(vrgba, rgba), tok);
    }
    sbatch.close();
    if (cap_ok) {
        const cx8: i64 = (@as(i64, cam.x) - @as(i64, so.dx)) << 8;
        const cy8: i64 = (@as(i64, cam.y) - @as(i64, so.dy)) << 8;
        const bx: i32 = @truncate(@as(i64, x) -% cx8);
        const by: i32 = @truncate(@as(i64, y) -% cy8);
        _ = drawlist.append(bx, by, scale, rgba, @intCast(spr), rot);
    }
}

// ---------------- screen shake (world layer) ----------------

/// deterministic 32-bit hash — consumes no rand state (game stays reproducible)
inline fn h32(x: u32) u32 {
    var v = x;
    v ^= v >> 16; v *%= 0x7feb352d;
    v ^= v >> 15; v *%= 0x846ca68b;
    v ^= v >> 16;
    return v;
}

pub fn shakeOffset() struct { dx: i32, dy: i32 } {
    const amp = c.rd32(c.ADDR_SHAKE) & 0xFF;
    if (amp == 0) return .{ .dx = 0, .dy = 0 };
    const f = c.rd32(c.ADDR_FRAME);
    const span: u32 = 2 * amp + 1;
    const dx: i32 = @intCast(h32(f *% 0x9E3779B1) % span);
    const dy: i32 = @intCast(h32(f *% 0x85EBCA6B +% 1) % span);
    return .{ .dx = dx - @as(i32, @intCast(amp)), .dy = dy - @as(i32, @intCast(amp)) };
}

// ---------------- engine starfield layer (background) ----------------
// Three parallax layers, hashed positions, drifting down at Q24.8 speeds,
// additive blend, per-star twinkle. Zero game code — pure engine service.
// v7: each layer also scrolls AGAINST the camera at a per-layer depth
// factor (far 1/8, mid 1/4, near 1/2) — the free parallax proof that the
// world moves. Camera 0 reproduces the v1 starfield exactly.

const StarLayer = struct { n: u32, speed: u32, col: u32, alpha: u32, size: i32, par: u5 };

const STAR_LAYERS = [_]StarLayer{
    .{ .n = 26, .speed = 64, .col = 0x3A4A5E, .alpha = 0x90, .size = 2, .par = 3 }, // far: cam/8
    .{ .n = 20, .speed = 128, .col = 0x5E7891, .alpha = 0xA8, .size = 2, .par = 2 }, // mid: cam/4
    .{ .n = 14, .speed = 256, .col = 0x9DB8D9, .alpha = 0xC0, .size = 3, .par = 1 }, // near: cam/2
};

pub fn emitStarfield() void {
    const f = c.rd32(c.ADDR_FRAME);
    const w: u32 = if (c.game_w > 0) c.game_w else 512;
    const h: u32 = if (c.game_h > 0) c.game_h else 512;
    // camera Q24.8 (clamped >= 0 by OP_CAMERA; mask defensively to unsigned)
    const camx: u32 = c.rd32(c.ADDR_CAM_X) & 0x7FFFFFFF;
    const camy: u32 = c.rd32(c.ADDR_CAM_Y) & 0x7FFFFFFF;
    var layer: u32 = 0;
    var sbs = StreamBatch.begin();
    while (layer < STAR_LAYERS.len) : (layer += 1) {
        const L = STAR_LAYERS[layer];
        // Q24.8 scroll offset -> integer px, wrapped
        const off: u32 = ((f *% L.speed) >> 8) % h;
        // parallax: layer-depth fraction of the camera, in screen px
        const parx: u32 = (camx >> L.par) >> 8;
        const pary: u32 = (camy >> L.par) >> 8;
        var i: u32 = 0;
        while (i < L.n) : (i += 1) {
            const hx = h32(i *% 0x9E37 +% layer *% 0x85EB +% 0x2545);
            const hy = h32(hx ^ 0x1234);
            // stars keep their downward ambient drift (+off) and scroll
            // opposite the camera (-parallax); camera 0 = the v1 field
            const x: i32 = @intCast((hx % w + w - parx % w) % w);
            const y: i32 = @intCast((hy % h + off + h - pary % h) % h);
            // twinkle: brightness 0.55..1.0, phase-hashed per star & slow time
            const tw = h32(i ^ (f >> 4) *% 0x2722 +% layer);
            const b: u32 = 140 + (tw % 116); // 140..255 -> Q8 brightness
            var col = L.col;
            // ~1/16 stars are warm-tinted for variety
            if ((hx >> 8) & 15 == 0) col = 0xD9B08C;
            const r = chanMul((col >> 16) & 0xFF, b);
            const g = chanMul((col >> 8) & 0xFF, b);
            const bch = chanMul(col & 0xFF, b);
            const rgba = (r << 24) | (g << 16) | (bch << 8) | L.alpha;
            const sz = L.size;
            // one quad (2 tris), additive token bit0
            sbs.vert(x, y, 0, 0, rgba, 1);
            sbs.vert(x + sz, y, 0, 0, rgba, 1);
            sbs.vert(x + sz, y + sz, 0, 0, rgba, 1);
            sbs.vert(x, y, 0, 0, rgba, 1);
            sbs.vert(x + sz, y + sz, 0, 0, rgba, 1);
            sbs.vert(x, y + sz, 0, 0, rgba, 1);
        }
    }
    sbs.close();
}

// ---------------- comptime 4x5 font (each glyph 20 bits) ----------------

const Glyph = struct { ch: u8, bits: u32 };

const GLYPHS = [_]Glyph{
    .{ .ch = 'A', .bits = 0b0110_1001_1111_1001_1001 },
    .{ .ch = 'B', .bits = 0b1110_1001_1110_1001_1110 },
    .{ .ch = 'C', .bits = 0b0111_1000_1000_1000_0111 },
    .{ .ch = 'D', .bits = 0b1110_1001_1001_1001_1110 },
    .{ .ch = 'E', .bits = 0b1111_1000_1110_1000_1111 },
    .{ .ch = 'F', .bits = 0b1111_1000_1110_1000_1000 },
    .{ .ch = 'G', .bits = 0b0111_1000_1011_1001_0111 },
    .{ .ch = 'H', .bits = 0b1001_1001_1111_1001_1001 },
    .{ .ch = 'I', .bits = 0b1110_0100_0100_0100_1110 },
    .{ .ch = 'J', .bits = 0b0011_0001_0001_1001_0110 },
    .{ .ch = 'K', .bits = 0b1001_1010_1100_1010_1001 },
    .{ .ch = 'L', .bits = 0b1000_1000_1000_1000_1111 },
    .{ .ch = 'M', .bits = 0b1001_1111_1111_1001_1001 },
    .{ .ch = 'N', .bits = 0b1001_1101_1011_1001_1001 },
    .{ .ch = 'O', .bits = 0b0110_1001_1001_1001_0110 },
    .{ .ch = 'P', .bits = 0b1110_1001_1110_1000_1000 },
    .{ .ch = 'Q', .bits = 0b0110_1001_1001_1010_0101 },
    .{ .ch = 'R', .bits = 0b1110_1001_1110_1010_1001 },
    .{ .ch = 'S', .bits = 0b0111_1000_0110_0001_1110 },
    .{ .ch = 'T', .bits = 0b1110_0100_0100_0100_0100 },
    .{ .ch = 'U', .bits = 0b1001_1001_1001_1001_0110 },
    .{ .ch = 'V', .bits = 0b1001_1001_1001_0110_0110 },
    .{ .ch = 'W', .bits = 0b1001_1001_1111_1111_1001 },
    .{ .ch = 'X', .bits = 0b1001_1001_0110_1001_1001 },
    .{ .ch = 'Y', .bits = 0b1001_1001_0110_0100_0100 },
    .{ .ch = 'Z', .bits = 0b1111_0001_0110_1000_1111 },
    .{ .ch = '0', .bits = 0b0110_1001_1011_1001_0110 },
    .{ .ch = '1', .bits = 0b0100_1100_0100_0100_1110 },
    .{ .ch = '2', .bits = 0b1110_0001_0110_1000_1111 },
    .{ .ch = '3', .bits = 0b1110_0001_0110_0001_1110 },
    .{ .ch = '4', .bits = 0b1001_1001_1111_0001_0001 },
    .{ .ch = '5', .bits = 0b1111_1000_1110_0001_1110 },
    .{ .ch = '6', .bits = 0b0111_1000_1110_1001_0110 },
    .{ .ch = '7', .bits = 0b1111_0001_0010_0100_0100 },
    .{ .ch = '8', .bits = 0b0110_1001_0110_1001_0110 },
    .{ .ch = '9', .bits = 0b0110_1001_0111_0001_1110 },
    .{ .ch = ':', .bits = 0b0000_0100_0000_0100_0000 },
    .{ .ch = '.', .bits = 0b0000_0000_0000_0000_0100 },
    .{ .ch = '!', .bits = 0b0100_0100_0100_0000_0100 },
    .{ .ch = '-', .bits = 0b0000_0000_1110_0000_0000 },
    .{ .ch = '/', .bits = 0b0001_0010_0100_1000_0000 },
};

fn glyphOf(ch: u8) u32 {
    if (ch == ' ') return 0;
    // v67: comptime direct-map index over printable ASCII — the old path
    // linear-scanned the 41-entry table per glyph per char per frame.
    // Same domain, same answers: bytes outside the table (and anything
    // >= 0x80) return 0 exactly as before.
    if (ch < 0x20 or ch > 0x7E) return 0;
    const gi = GLYPH_IX[ch - 0x20];
    return if (gi == 0xFF) 0 else GLYPHS[gi].bits;
}

const GLYPH_IX: [95]u8 = blk: {
    var ix: [95]u8 = [_]u8{0xFF} ** 95;
    for (GLYPHS, 0..) |g, k| {
        if (g.ch >= 0x20 and g.ch <= 0x7E) ix[g.ch - 0x20] = @intCast(k);
    }
    break :blk ix;
};

const FONT_PX: i32 = 2; // screen pixels per font pixel
const CHAR_ADV: i32 = 10; // 4*2 + 2 spacing

/// Emit one font pixel as a 2x2 quad (2 triangles) at screen pos.
inline fn fontQuad(sb: *StreamBatch, gx: i32, gy: i32, rgba: u32) void {
    const x0 = gx;
    const y0 = gy;
    const x1 = gx + FONT_PX;
    const y1 = gy + FONT_PX;
    // two triangles: (x0,y0)(x1,y0)(x1,y1) and (x0,y0)(x1,y1)(x0,y1)
    sb.vert(x0, y0, 0, 0, rgba, 0);
    sb.vert(x1, y0, 0, 0, rgba, 0);
    sb.vert(x1, y1, 0, 0, rgba, 0);
    sb.vert(x0, y0, 0, 0, rgba, 0);
    sb.vert(x1, y1, 0, 0, rgba, 0);
    sb.vert(x0, y1, 0, 0, rgba, 0);
}

fn drawString(s: []const u8, x: i32, y: i32, rgba: u32) void {
    var cx = x;
    var sb = StreamBatch.begin();
    for (s) |ch| {
        const bits = glyphOf(ch);
        if (bits != 0) {
            var row: u32 = 0;
            while (row < 5) : (row += 1) {
                var col: u32 = 0;
                while (col < 4) : (col += 1) {
                    const bit = (bits >> @intCast((4 - row) * 4 + (3 - col))) & 1;
                    if (bit != 0) {
                        fontQuad(&sb, cx + @as(i32, @intCast(col)) * FONT_PX, y + @as(i32, @intCast(row)) * FONT_PX, rgba);
                    }
                }
            }
        }
        cx += CHAR_ADV;
    }
    sb.close();
}

pub fn drawText(text_atom: u32, x: i32, y: i32, rgba: u32) void {
    if (text_atom >= c.n_texts) return;
    // v56 LOCALE RESOLUTION — the one draw site (the interpreter VM, both
    // AOT backends through the lila_draw_text extern, and the wasm twin
    // all land HERE — single source, zero backend changes). Locale 0, or
    // a handle the active locale does not override, rides ADDR_TEXTS
    // (locale 0 IS the texts section — the default AND the fallback law);
    // an override rides the module-side loc plane (never hashed — locale
    // is presentation, not simulation: the switch itself cannot move a
    // state hash, only the different string this draw now emits into the
    // legitimately-hashed vertex stream can). The narrow law is FROZEN:
    // the locale-0 path below is byte-identical to the pre-v56 code.
    if (c.loc_active != 0) {
        const row = &c.loc_texts[c.loc_active][text_atom];
        if (row[0] != 0) {
            drawString(row[1 .. 1 + row[0]], x >> 8, y >> 8, rgba);
            return;
        }
    }
    const base = c.ADDR_TEXTS + text_atom * c.TEXT_STRIDE;
    const n = c.mem[base];
    drawString(c.mem[base + 1 .. base + 1 + n], x >> 8, y >> 8, rgba);
}

pub fn drawNum(val: i32, x: i32, y: i32, rgba: u32) void {
    var buf: [16]u8 = undefined;
    const neg = val < 0;
    var v: u32 = if (neg) @as(u32, @intCast(-(val + 1))) + 1 else @as(u32, @intCast(val)); // INT_MIN safe
    var i: usize = buf.len;
    if (v == 0) {
        i -= 1;
        buf[i] = '0';
    }
    while (v != 0) {
        i -= 1;
        buf[i] = @intCast('0' + @as(u8, @intCast(v % 10)));
        v /= 10;
    }
    if (neg) {
        if (i > 0) {
            i -= 1;
            buf[i] = '-';
        }
    }
    drawString(buf[i..], x >> 8, y >> 8, rgba);
}

/// v21: zero-padded integer draw — the arcade scoreboard form
/// (`draw_numz(score, 6, x, y, rgba)` renders 000042). Odometer rule: values
/// with more digits than requested show their LOWEST `digits` digits; the
/// sign, when present, rides in front (never displacing digits).
pub fn drawNumZ(val: i32, digits: u32, x: i32, y: i32, rgba: u32) void {
    var buf: [24]u8 = undefined;
    const neg = val < 0;
    var v: u32 = if (neg) @as(u32, @intCast(-(val + 1))) + 1 else @as(u32, @intCast(val)); // INT_MIN safe
    const nd: u32 = @min(digits, 18);
    var i: usize = buf.len;
    var emitted: u32 = 0;
    while (v != 0 or emitted < nd) {
        if (i == 0) break; // defensive: buf exhausted
        i -= 1;
        buf[i] = @intCast('0' + @as(u8, @intCast(v % 10)));
        v /= 10;
        emitted += 1;
    }
    if (neg and i > 0) {
        i -= 1;
        buf[i] = '-';
    }
    drawString(buf[i..], x >> 8, y >> 8, rgba);
}
