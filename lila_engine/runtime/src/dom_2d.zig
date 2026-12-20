//! Slice 5: liblila_dom Canvas 2D, WebAudio and Input shims on DOM_OP.
//!
//! All state lives in the hidden __dom_aux[11264] Fixed array (hashed and
//! snapshot-covered). Module-level scratch buffers are rebuilt from the hashed
//! state on every present/render call, so rollback is exact. No libm: rotation
//! uses ffast.sin32/cos32, audio uses integer synthesis + core.SIN_LUT.
//!
//! Canvas 2D: fillRect/strokeRect/fillText/arc/roundRect/linear+radial
//! gradients/colors+alpha/save-restore transforms. Shapes become 2D quads in
//! the hidden aux table and are rasterized directly with inverse affine
//! transforms (2D-quad-only specialization: no meshlet row is packed or
//! written), then presented through the display_epilogue components into the
//! 64x48 __dom_state FB.
//!
//! WebAudio: gain / oscillator / buffer source / destination node graph with
//! start/stop sample timing, mapped onto the audio v2 synthesis contract
//! (opt::audio::synth_reference / audio.zig mixer semantics: same 4096-entry
//! Q15 SIN_LUT, wrapping u32 phase accumulators, phase_step = hz*2^32/44100,
//! integer gain and sample-exact start/stop). Each call to render() produces
//! one 60Hz frame of 735 samples at 44.1 kHz, mixes the graph with integer
//! arithmetic, stores the last frame's PCM in aux, and rolls a 64-bit FNV-1a
//! hash over every produced i16 sample.
//!
//! Input: beginFrame() polls c.ADDR_INPUT once per fixed tick, derives key
//! down/pressed masks and touch phase (1 start, 2 move, 3 end, 0 none) from
//! stored previous state, and requestAnimationFrame()/nowMs() read the fixed
//! 60 Hz tick clock.

const std = @import("std");
const c = @import("core.zig");
const ff = @import("ffast.zig");
const epilogue = @import("display_epilogue.zig");
const hal = @import("lila_hal.zig");

pub const AUX_CAP: u32 = 11264;
pub const MAGIC: f32 = 209.0;
pub const MAGIC2: f32 = 152.0;
pub const VERSION: f32 = 1.0;

// ---- aux layout ----
const HDR: u32 = 0;
const H_CANVAS_FRAME: u32 = 3;
const H_TICK: u32 = 4;
const H_INPUT_CUR: u32 = 5;
const H_INPUT_PREV: u32 = 6;
const H_KEY_DOWN: u32 = 7;
const H_KEY_PRESS: u32 = 8;
const H_TOUCH_PHASE: u32 = 9;
const H_TOUCH_X: u32 = 10;
const H_TOUCH_Y: u32 = 11;
const H_POLLS: u32 = 12;
const H_TOUCH_STARTS: u32 = 13;
const H_TOUCH_MOVES: u32 = 14;
const H_TOUCH_ENDS: u32 = 15;
const H_PREV_TX: u32 = 16;
const H_PREV_TY: u32 = 17;
const H_PREV_TA: u32 = 18;
const H_AUD_LO: u32 = 24;
const H_AUD_HI: u32 = 25;
const H_AUD_SAMPLES: u32 = 26;
const H_AUD_FRAMES: u32 = 27;
const H_AUD_PEAK: u32 = 28;
const H_AUD_LAST: u32 = 29;
const H_CANVAS_QUADS: u32 = 30;
const H_CANVAS_GRADS: u32 = 31;

const CANVAS: u32 = 64;
const C_BG: u32 = 0; // 4 cells
const C_FILL: u32 = 4; // 4 cells
const C_STROKE: u32 = 8; // 4 cells
const C_FILL_PAINT: u32 = 12; // 0 color, 1 gradient
const C_FILL_GRAD: u32 = 13;
const C_MAT_DEPTH: u32 = 14;
const C_GRAD_N: u32 = 15;
const C_MAT: u32 = 16; // current matrix: a,b,c,d,e,f
const C_STACK: u32 = 32; // 16 entries * 6 cells

const QUADS: u32 = 1024;
const Q_CELLS: u32 = 32;
const Q_MAX: u32 = 256;

const GRADS: u32 = 9216;
const G_CELLS: u32 = 32;
const G_MAX: u32 = 8;
const G_KIND: u32 = 0;
const G_COUNT: u32 = 1;
const G_COORD: u32 = 2; // x0,y0,x1,y1,r0,r1
const G_STOPS: u32 = 8; // 4 stops * 6 cells: off,r,g,b,a,pad

const AUDIO: u32 = 9472;
const A_MAGIC: u32 = 0;
const A_FRAMES: u32 = 1;
const A_NEXT: u32 = 2;
const A_NODES: u32 = 3;
const A_SAMPLES: u32 = 4;
const A_HASH_LO: u32 = 5;
const A_HASH_HI: u32 = 6;
const A_PEAK: u32 = 7;
const A_LAST: u32 = 8;
const A_ACTIVE: u32 = 9;
const A_NODES_BASE: u32 = 16; // 16 nodes * 40 cells
const NODE_CELLS: u32 = 40;
const MAX_NODES: u32 = 16;
const N_KIND: u32 = 0; // 1 gain, 2 oscillator, 3 buffer, 4 destination
const N_ALIVE: u32 = 1;
const N_CONN: u32 = 2;
const N_GAIN: u32 = 3;
const N_FREQ: u32 = 4;
const N_WAVE: u32 = 5;
const N_START: u32 = 6;
const N_STOP: u32 = 7;
const N_STARTED: u32 = 8;
const N_STOPPED: u32 = 9;
const N_PHASE: u32 = 10;
const N_ARR: u32 = 11;
const N_TY: u32 = 12;
const N_BUFLEN: u32 = 13;
const N_BUFPOS: u32 = 14;
const N_LOOP: u32 = 15;

const PCM: u32 = 10240;
const PCM_LEN: u32 = 735;

const W: u32 = 64;
const H: u32 = 48;
const STATE_HDR: u32 = 15360;
const STATE_MAGIC: f32 = 208.0;

const FNV_OFFSET: u64 = 14695981039346656037;
const FNV_PRIME: u64 = 1099511628211;

// Host audio sink state. Module-local (OUTSIDE c.mem): never hashed, never
// snapshotted. The hashed aux PCM[735] cell plane is the source of truth;
// these only track when the host has consumed the current frame's slice.
var host_sid: u32 = 0;
var host_active: bool = false;
var pcm_ready: bool = false;
var pcm_pos: u32 = 0;

pub fn reset() void {
    host_sid = 0;
    host_active = false;
    pcm_ready = false;
    pcm_pos = 0;
}

pub fn resetHostAudio() void {
    pcm_ready = false;
    pcm_pos = 0;
}

pub fn audioActive() bool {
    return host_active and host_sid < c.MAX_ARRS;
}

/// Pull the last rendered WebAudio frame into the host mixer/WAV sink.
/// Reading the aux PCM cells does not mutate hashed state; frames with no
/// render() call return silence.
pub fn pullPcm(dst: []i16) u32 {
    if (!audioActive()) return 0;
    var n: u32 = 0;
    while (n < dst.len) : (n += 1) {
        if (pcm_ready and pcm_pos < PCM_LEN) {
            const nf = rdF(host_sid, PCM + pcm_pos);
            const iv: i32 = @intFromFloat(nf * 32768.0);
            dst[n] = @intCast(std.math.clamp(iv, -32768, 32767));
            pcm_pos += 1;
        } else {
            dst[n] = 0;
        }
    }
    return n;
}

inline fn rdb(sid: u32, i: u32) u32 {
    if (i >= AUX_CAP) return 0;
    return c.rd32(c.garrElem(sid, i));
}
inline fn wrd(sid: u32, i: u32, v: u32) void {
    if (i >= AUX_CAP) return;
    c.wr32(c.garrElem(sid, i), v);
}
inline fn rdF(sid: u32, i: u32) f32 {
    return @bitCast(rdb(sid, i));
}
inline fn wrF(sid: u32, i: u32, v: f32) void {
    wrd(sid, i, @bitCast(v));
}
inline fn rdI(sid: u32, i: u32) i32 {
    return @bitCast(rdb(sid, i));
}
inline fn wrI(sid: u32, i: u32, v: i32) void {
    wrd(sid, i, @bitCast(v));
}
inline fn af(raw: i32) f32 {
    return @bitCast(raw);
}
inline fn ai(raw: i32) i32 {
    // truncate toward zero, NaN -> 0 (same convention as ffast.toI32)
    const v = af(raw);
    if (v != v) return 0;
    if (v >= 2147483648.0) return std.math.maxInt(i32);
    if (v < -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(v);
}
inline fn fsin(x: f32) f32 {
    return @bitCast(ff.sin32(@bitCast(x)));
}
inline fn fcos(x: f32) f32 {
    return @bitCast(ff.cos32(@bitCast(x)));
}
inline fn fsqrt(x: f32) f32 {
    return @bitCast(ff.sqrt(@bitCast(x)));
}

fn initState(sid: u32) void {
    if (rdb(sid, HDR + 0) == @as(u32, @bitCast(MAGIC)) and rdb(sid, HDR + 1) == @as(u32, @bitCast(MAGIC2))) return;
    var i: u32 = 0;
    while (i < AUX_CAP) : (i += 1) wrd(sid, i, 0);
    wrF(sid, HDR + 0, MAGIC);
    wrF(sid, HDR + 1, MAGIC2);
    wrF(sid, HDR + 2, VERSION);
    // canvas defaults
    wrF(sid, CANVAS + C_BG + 0, 0.02);
    wrF(sid, CANVAS + C_BG + 1, 0.03);
    wrF(sid, CANVAS + C_BG + 2, 0.05);
    wrF(sid, CANVAS + C_BG + 3, 1.0);
    setPaint(sid, CANVAS + C_FILL, 1.0, 1.0, 1.0, 1.0);
    setPaint(sid, CANVAS + C_STROKE, 1.0, 1.0, 1.0, 1.0);
    wrF(sid, CANVAS + C_FILL_PAINT, 0.0);
    wrF(sid, CANVAS + C_FILL_GRAD, 0.0);
    wrF(sid, CANVAS + C_MAT_DEPTH, 0.0);
    wrF(sid, CANVAS + C_GRAD_N, 0.0);
    setIdentity(sid);
    // audio defaults
    wrF(sid, AUDIO + A_MAGIC, 311.0);
    wrF(sid, AUDIO + A_FRAMES, 0.0);
    wrF(sid, AUDIO + A_NEXT, 1.0);
    wrF(sid, AUDIO + A_NODES, 1.0);
    wrF(sid, AUDIO + A_SAMPLES, 0.0);
    const fo = @as(u32, @truncate(FNV_OFFSET));
    const fh = @as(u32, @truncate(FNV_OFFSET >> 32));
    wrd(sid, AUDIO + A_HASH_LO, fo);
    wrd(sid, AUDIO + A_HASH_HI, fh);
    wrd(sid, HDR + H_AUD_LO, fo);
    wrd(sid, HDR + H_AUD_HI, fh);
    // destination node 0
    const nb = AUDIO + A_NODES_BASE;
    wrF(sid, nb + N_KIND, 4.0);
    wrF(sid, nb + N_ALIVE, 1.0);
    wrF(sid, nb + N_CONN, -1.0);
    wrF(sid, nb + N_GAIN, 1.0);
    wrF(sid, nb + N_STOP, -1.0);
    wrF(sid, nb + N_LOOP, 1.0);
}

inline fn setPaint(sid: u32, base: u32, r: f32, g: f32, b: f32, a: f32) void {
    wrF(sid, CANVAS + base + 0, r);
    wrF(sid, CANVAS + base + 1, g);
    wrF(sid, CANVAS + base + 2, b);
    wrF(sid, CANVAS + base + 3, a);
}

fn setIdentity(sid: u32) void {
    const m = CANVAS + C_MAT;
    wrF(sid, m + 0, 1.0);
    wrF(sid, m + 1, 0.0);
    wrF(sid, m + 2, 0.0);
    wrF(sid, m + 3, 1.0);
    wrF(sid, m + 4, 0.0);
    wrF(sid, m + 5, 0.0);
}

fn getMatrix(sid: u32) [6]f32 {
    const m = CANVAS + C_MAT;
    return .{ rdF(sid, m + 0), rdF(sid, m + 1), rdF(sid, m + 2), rdF(sid, m + 3), rdF(sid, m + 4), rdF(sid, m + 5) };
}

inline fn xf(m: [6]f32, u: f32, v: f32) [2]f32 {
    return .{ m[0] * u + m[2] * v + m[4], m[1] * u + m[3] * v + m[5] };
}

// ---------------------------------------------------------------------------
// Canvas 2D quad emission
// ---------------------------------------------------------------------------
fn emitQuad(sid: u32, kind: f32, m: [6]f32, w: f32, h: f32, rgba: [4]f32, grad_id: f32, p0: f32, p1: f32, p2: f32, p3: f32, gc: [6]f32) void {
    const count: u32 = @intFromFloat(@max(rdF(sid, HDR + H_CANVAS_QUADS), 0.0));
    if (count >= Q_MAX) return;
    const q = QUADS + count * Q_CELLS;
    wrF(sid, q + 0, kind);
    wrF(sid, q + 1, rgba[0]);
    wrF(sid, q + 2, rgba[1]);
    wrF(sid, q + 3, rgba[2]);
    wrF(sid, q + 4, rgba[3]);
    wrF(sid, q + 5, grad_id);
    wrF(sid, q + 6, m[0]);
    wrF(sid, q + 7, m[1]);
    wrF(sid, q + 8, m[2]);
    wrF(sid, q + 9, m[3]);
    wrF(sid, q + 10, m[4]);
    wrF(sid, q + 11, m[5]);
    wrF(sid, q + 12, w);
    wrF(sid, q + 13, h);
    wrF(sid, q + 14, p0);
    wrF(sid, q + 15, p1);
    wrF(sid, q + 16, p2);
    wrF(sid, q + 17, p3);
    wrF(sid, q + 18, gc[0]);
    wrF(sid, q + 19, gc[1]);
    wrF(sid, q + 20, gc[2]);
    wrF(sid, q + 21, gc[3]);
    wrF(sid, q + 22, gc[4]);
    wrF(sid, q + 23, gc[5]);
    wrF(sid, HDR + H_CANVAS_QUADS, @floatFromInt(count + 1));
}

fn curFill(sid: u32) [4]f32 {
    const b = CANVAS + C_FILL;
    return .{ rdF(sid, b + 0), rdF(sid, b + 1), rdF(sid, b + 2), rdF(sid, b + 3) };
}
fn curStroke(sid: u32) [4]f32 {
    const b = CANVAS + C_STROKE;
    return .{ rdF(sid, b + 0), rdF(sid, b + 1), rdF(sid, b + 2), rdF(sid, b + 3) };
}

fn gradCoords(sid: u32, gid: u32, m: [6]f32) [6]f32 {
    if (gid == 0 or gid > G_MAX) return .{ 0, 0, 0, 0, 0, 0 };
    const g = GRADS + (gid - 1) * G_CELLS;
    const kind = rdF(sid, g + G_KIND);
    const x0 = rdF(sid, g + G_COORD + 0);
    const y0 = rdF(sid, g + G_COORD + 1);
    const x1 = rdF(sid, g + G_COORD + 2);
    const y1 = rdF(sid, g + G_COORD + 3);
    const r0 = rdF(sid, g + G_COORD + 4);
    const r1 = rdF(sid, g + G_COORD + 5);
    if (kind == 1.0) {
        const a = xf(m, x0, y0);
        const b = xf(m, x1, y1);
        return .{ a[0], a[1], b[0], b[1], 0.0, 0.0 };
    }
    const a = xf(m, x0, y0);
    const b = xf(m, x1, y1);
    const sx = fsqrt(m[0] * m[0] + m[1] * m[1]);
    const sy = fsqrt(m[2] * m[2] + m[3] * m[3]);
    const s = (sx + sy) * 0.5;
    return .{ a[0], a[1], b[0], b[1], r0 * s, r1 * s };
}

fn emitShape(sid: u32, shape: f32, m: [6]f32, w: f32, h: f32, p0: f32, p1: f32, p2: f32, p3: f32) void {
    const grad_on = rdF(sid, CANVAS + C_FILL_PAINT) != 0.0;
    const gid: u32 = @intFromFloat(@max(rdF(sid, CANVAS + C_FILL_GRAD), 0.0));
    const rgba = curFill(sid);
    var gc: [6]f32 = .{ 0, 0, 0, 0, 0, 0 };
    // kind encodes shape (low bits: 0 rect, 3 disc, 4 roundrect) and paint
    // (+8 linear gradient, +16 radial gradient)
    var k: f32 = shape;
    var use_gid: f32 = 0.0;
    if (grad_on and gid >= 1 and gid <= G_MAX) {
        const gk = rdF(sid, GRADS + (gid - 1) * G_CELLS + G_KIND);
        const gcode: f32 = if (gk == 1.0) 8.0 else 16.0;
        k = shape + gcode;
        use_gid = @floatFromInt(gid);
        gc = gradCoords(sid, gid, getMatrix(sid));
    }
    emitQuad(sid, k, m, w, h, rgba, use_gid, p0, p1, p2, p3, gc);
}

fn emitLocalRect(sid: u32, x: f32, y: f32, w: f32, h: f32, kind: f32, p0: f32, p1: f32, p2: f32, p3: f32) void {
    if (!(w > 0.0 and h > 0.0)) return;
    var m = getMatrix(sid);
    m[4] = m[4] + m[0] * x + m[2] * y;
    m[5] = m[5] + m[1] * x + m[3] * y;
    emitShape(sid, kind, m, w, h, p0, p1, p2, p3);
}

fn emitSolidLocalRect(sid: u32, x: f32, y: f32, w: f32, h: f32, col: [4]f32) void {
    if (!(w > 0.0 and h > 0.0)) return;
    var m = getMatrix(sid);
    m[4] = m[4] + m[0] * x + m[2] * y;
    m[5] = m[5] + m[1] * x + m[3] * y;
    emitQuad(sid, 0.0, m, w, h, col, 0.0, 0, 0, 0, 0, .{ 0, 0, 0, 0, 0, 0 });
}


// ---------------------------------------------------------------------------
// Canvas 2D rasterize + present
// ---------------------------------------------------------------------------
var fb_rgb: [W * H * 3]f32 = undefined;

const Stop = struct { off: f32, r: f32, g: f32, b: f32, a: f32 };

fn gradSample(sid: u32, gid: u32, x: f32, y: f32, fallback: [4]f32) [4]f32 {
    if (gid == 0 or gid > G_MAX) return fallback;
    const g = GRADS + (gid - 1) * G_CELLS;
    const kind = rdF(sid, g + G_KIND);
    var t: f32 = 0.0;
    if (kind == 1.0) {
        const gx0 = rdF(sid, g + G_COORD + 0);
        const gy0 = rdF(sid, g + G_COORD + 1);
        const gx1 = rdF(sid, g + G_COORD + 2);
        const gy1 = rdF(sid, g + G_COORD + 3);
        const dx = gx1 - gx0;
        const dy = gy1 - gy0;
        const den = dx * dx + dy * dy;
        if (den > 1.0e-12) t = ((x - gx0) * dx + (y - gy0) * dy) / den;
    } else {
        const cx = rdF(sid, g + G_COORD + 2);
        const cy = rdF(sid, g + G_COORD + 3);
        const r0 = rdF(sid, g + G_COORD + 4);
        const r1 = rdF(sid, g + G_COORD + 5);
        const dx = x - cx;
        const dy = y - cy;
        const d = fsqrt(dx * dx + dy * dy);
        const den = r1 - r0;
        if (den > 1.0e-6) t = (d - r0) / den;
    }
    t = std.math.clamp(t, 0.0, 1.0);
    const n: u32 = @intFromFloat(std.math.clamp(rdF(sid, g + G_COUNT), 0.0, 4.0));
    if (n == 0) return fallback;
    const sb = g + G_STOPS;
    if (n == 1) return .{ rdF(sid, sb + 1), rdF(sid, sb + 2), rdF(sid, sb + 3), rdF(sid, sb + 4) };
    var prev = Stop{ .off = rdF(sid, sb + 0), .r = rdF(sid, sb + 1), .g = rdF(sid, sb + 2), .b = rdF(sid, sb + 3), .a = rdF(sid, sb + 4) };
    if (t <= prev.off) return .{ prev.r, prev.g, prev.b, prev.a };
    var i: u32 = 1;
    while (i < n) : (i += 1) {
        const o = sb + i * 6;
        const cur = Stop{ .off = rdF(sid, o + 0), .r = rdF(sid, o + 1), .g = rdF(sid, o + 2), .b = rdF(sid, o + 3), .a = rdF(sid, o + 4) };
        if (t <= cur.off or i == n - 1) {
            const span = cur.off - prev.off;
            const k = if (span > 1.0e-6) std.math.clamp((t - prev.off) / span, 0.0, 1.0) else 1.0;
            return .{
                prev.r + (cur.r - prev.r) * k,
                prev.g + (cur.g - prev.g) * k,
                prev.b + (cur.b - prev.b) * k,
                prev.a + (cur.a - prev.a) * k,
            };
        }
        prev = cur;
    }
    return .{ prev.r, prev.g, prev.b, prev.a };
}

/// Slice 2b: OutArena-backed quad rasterizer shared with the UI controls.
/// Same inverse-affine shape/alpha law as presentCanvas, writing straight
/// into the caller's 64x48 RGB f32 plane (never touches c.mem).
pub fn paintQuad(fb: []f32, kind: f32, col: [4]f32, m: [6]f32, w: f32, h: f32, p0: f32) void {
    @setFloatMode(.strict);
    if (!(w > 0.0 and h > 0.0)) return;
    if (fb.len < @as(usize, W) * H * 3) return;
    const det = m[0] * m[3] - m[1] * m[2];
    if (!(det > 1.0e-12 or det < -1.0e-12)) return;
    const corners = [4][2]f32{
        .{ m[4], m[5] },
        .{ m[0] * w + m[4], m[1] * w + m[5] },
        .{ m[0] * w + m[2] * h + m[4], m[1] * w + m[3] * h + m[5] },
        .{ m[2] * h + m[4], m[3] * h + m[5] },
    };
    var minx = corners[0][0];
    var maxx = corners[0][0];
    var miny = corners[0][1];
    var maxy = corners[0][1];
    var ci: usize = 1;
    while (ci < 4) : (ci += 1) {
        minx = @min(minx, corners[ci][0]);
        maxx = @max(maxx, corners[ci][0]);
        miny = @min(miny, corners[ci][1]);
        maxy = @max(maxy, corners[ci][1]);
    }
    const x0: i32 = @intFromFloat(@floor(std.math.clamp(minx, 0.0, @as(f32, @floatFromInt(W)))));
    const x1: i32 = @intFromFloat(@ceil(std.math.clamp(maxx, 0.0, @as(f32, @floatFromInt(W)))));
    const y0: i32 = @intFromFloat(@floor(std.math.clamp(miny, 0.0, @as(f32, @floatFromInt(H)))));
    const y1: i32 = @intFromFloat(@ceil(std.math.clamp(maxy, 0.0, @as(f32, @floatFromInt(H)))));
    const inv = 1.0 / det;
    const shape = kind - @floor(kind / 8.0) * 8.0;
    var py: i32 = y0;
    while (py < y1) : (py += 1) {
        const sy = @as(f32, @floatFromInt(py)) + 0.5;
        var px: i32 = x0;
        while (px < x1) : (px += 1) {
            const sx = @as(f32, @floatFromInt(px)) + 0.5;
            const dx = sx - m[4];
            const dy = sy - m[5];
            const u = (m[3] * dx - m[2] * dy) * inv;
            const v = (-m[1] * dx + m[0] * dy) * inv;
            var inside = false;
            if (shape == 3.0) {
                const du = u - w * 0.5;
                const dv = v - h * 0.5;
                inside = (du * du + dv * dv) <= p0 * p0;
            } else if (shape == 4.0) {
                if (u >= 0.0 and u <= w and v >= 0.0 and v <= h) {
                    const rr = std.math.clamp(p0, 0.0, @min(w, h) * 0.5);
                    inside = true;
                    if (rr > 0.0) {
                        const qx = if (u < rr) rr - u else if (u > w - rr) u - (w - rr) else 0.0;
                        const qy = if (v < rr) rr - v else if (v > h - rr) v - (h - rr) else 0.0;
                        if (qx > 0.0 and qy > 0.0 and (qx * qx + qy * qy) > rr * rr) inside = false;
                    }
                }
            } else {
                inside = u >= 0.0 and u <= w and v >= 0.0 and v <= h;
            }
            if (!inside) continue;
            const a = std.math.clamp(col[3], 0.0, 1.0);
            const idx = (@as(usize, @intCast(py)) * W + @as(usize, @intCast(px))) * 3;
            fb[idx + 0] = col[0] * a + fb[idx + 0] * (1.0 - a);
            fb[idx + 1] = col[1] * a + fb[idx + 1] * (1.0 - a);
            fb[idx + 2] = col[2] * a + fb[idx + 2] * (1.0 - a);
        }
    }
}

fn presentCanvas(sid: u32, dom_sid: u32) void {
    @setFloatMode(.strict);
    const npix = W * H;
    const bgb = CANVAS + C_BG;
    const bg = [4]f32{ rdF(sid, bgb + 0), rdF(sid, bgb + 1), rdF(sid, bgb + 2), rdF(sid, bgb + 3) };
    const bgsc = [3]f32{ bg[0] * bg[3], bg[1] * bg[3], bg[2] * bg[3] };
    var p: u32 = 0;
    while (p < npix) : (p += 1) {
        fb_rgb[p * 3 + 0] = bgsc[0];
        fb_rgb[p * 3 + 1] = bgsc[1];
        fb_rgb[p * 3 + 2] = bgsc[2];
    }
    const nq: u32 = @intFromFloat(std.math.clamp(rdF(sid, HDR + H_CANVAS_QUADS), 0.0, @as(f32, @floatFromInt(Q_MAX))));
    // 2D-quad-only specialization: the canvas path rasterizes the affine
    // corners directly. The old write-only meshlet.Row10 pack/unpack into
    // OutArena.stream had no reader (its bound/center check was dead), so
    // the meshlet path is dropped from this 2D kernel.
    var qi: u32 = 0;
    while (qi < nq) : (qi += 1) {
        const q = QUADS + qi * Q_CELLS;
        const kind = rdF(sid, q + 0);
        const col = [4]f32{ rdF(sid, q + 1), rdF(sid, q + 2), rdF(sid, q + 3), rdF(sid, q + 4) };
        const gid: u32 = @intFromFloat(@max(rdF(sid, q + 5), 0.0));
        const m = [6]f32{ rdF(sid, q + 6), rdF(sid, q + 7), rdF(sid, q + 8), rdF(sid, q + 9), rdF(sid, q + 10), rdF(sid, q + 11) };
        const w = rdF(sid, q + 12);
        const h = rdF(sid, q + 13);
        const p0 = rdF(sid, q + 14);
        if (!(w > 0.0 and h > 0.0)) continue;
        const det = m[0] * m[3] - m[1] * m[2];
        if (!(det > 1.0e-12 or det < -1.0e-12)) continue;
        // 2D quad corners through the affine transform (the only reader is
        // the direct rasterizer below; no meshlet row is written).
        const corners = [4][3]f32{
            .{ m[4], m[5], 0.0 },
            .{ m[0] * w + m[4], m[1] * w + m[5], 0.0 },
            .{ m[0] * w + m[2] * h + m[4], m[1] * w + m[3] * h + m[5], 0.0 },
            .{ m[2] * h + m[4], m[3] * h + m[5], 0.0 },
        };
        // screen AABB from actual corners
        var minx: f32 = corners[0][0];
        var maxx: f32 = corners[0][0];
        var miny: f32 = corners[0][1];
        var maxy: f32 = corners[0][1];
        var ci: usize = 1;
        while (ci < 4) : (ci += 1) {
            minx = @min(minx, corners[ci][0]);
            maxx = @max(maxx, corners[ci][0]);
            miny = @min(miny, corners[ci][1]);
            maxy = @max(maxy, corners[ci][1]);
        }
        const x0: i32 = @intFromFloat(@floor(std.math.clamp(minx, 0.0, @as(f32, @floatFromInt(W)))));
        const x1: i32 = @intFromFloat(@ceil(std.math.clamp(maxx, 0.0, @as(f32, @floatFromInt(W)))));
        const y0: i32 = @intFromFloat(@floor(std.math.clamp(miny, 0.0, @as(f32, @floatFromInt(H)))));
        const y1: i32 = @intFromFloat(@ceil(std.math.clamp(maxy, 0.0, @as(f32, @floatFromInt(H)))));
        const inv = 1.0 / det;
        var py: i32 = y0;
        while (py < y1) : (py += 1) {
            const sy = @as(f32, @floatFromInt(py)) + 0.5;
            var px: i32 = x0;
            while (px < x1) : (px += 1) {
                const sx = @as(f32, @floatFromInt(px)) + 0.5;
                const dx = sx - m[4];
                const dy = sy - m[5];
                const u = (m[3] * dx - m[2] * dy) * inv;
                const v = (-m[1] * dx + m[0] * dy) * inv;
                var inside = false;
                const shape = kind - @floor(kind / 8.0) * 8.0;
                const paint = @floor(kind / 8.0);
                if (shape == 3.0) { // disc
                    const du = u - w * 0.5;
                    const dv = v - h * 0.5;
                    inside = (du * du + dv * dv) <= p0 * p0;
                } else if (shape == 4.0) { // roundRect
                    if (u >= 0.0 and u <= w and v >= 0.0 and v <= h) {
                        const rr = std.math.clamp(p0, 0.0, @min(w, h) * 0.5);
                        inside = true;
                        if (rr > 0.0) {
                            const qx = if (u < rr) rr - u else if (u > w - rr) u - (w - rr) else 0.0;
                            const qy = if (v < rr) rr - v else if (v > h - rr) v - (h - rr) else 0.0;
                            if (qx > 0.0 and qy > 0.0 and (qx * qx + qy * qy) > rr * rr) inside = false;
                        }
                    }
                } else { // solid / linear / radial rect
                    inside = u >= 0.0 and u <= w and v >= 0.0 and v <= h;
                }
                if (!inside) continue;
                var src = col;
                if (paint == 1.0 or paint == 2.0) src = gradSample(sid, gid, sx, sy, col);
                const a = std.math.clamp(src[3], 0.0, 1.0);
                const idx = (@as(u32, @intCast(py)) * W + @as(u32, @intCast(px))) * 3;
                fb_rgb[idx + 0] = src[0] * a + fb_rgb[idx + 0] * (1.0 - a);
                fb_rgb[idx + 1] = src[1] * a + fb_rgb[idx + 1] * (1.0 - a);
                fb_rgb[idx + 2] = src[2] * a + fb_rgb[idx + 2] * (1.0 - a);
            }
        }
    }
    // present through display_epilogue components (not epilogue.pixelCtx: its
    // preexisting /255 scaling bug is recorded in WORKLOG for Slice 7 audit)
    if (dom_sid >= c.MAX_ARRS) return;
    const hmagic: f32 = @bitCast(c.rd32(c.garrElem(dom_sid, STATE_HDR + 0)));
    if (hmagic != STATE_MAGIC) {
        c.wr32(c.garrElem(dom_sid, STATE_HDR + 0), @bitCast(STATE_MAGIC));
        c.wr32(c.garrElem(dom_sid, STATE_HDR + 1), @bitCast(@as(f32, @floatFromInt(W))));
        c.wr32(c.garrElem(dom_sid, STATE_HDR + 2), @bitCast(@as(f32, @floatFromInt(H))));
        c.wr32(c.garrElem(dom_sid, STATE_HDR + 16), @bitCast(@as(f32, 0.0)));
    }
    var st = epilogue.Style{};
    st.exposure = 1.0;
    st.saturation = 1.0;
    st.contrast = 1.0;
    st.vignette = 0.0;
    st.dither = false;
    st.single_pass = false;
    var y: u32 = 0;
    while (y < H) : (y += 1) {
        var x: u32 = 0;
        while (x < W) : (x += 1) {
            const i = y * W + x;
            const rr = epilogue.tonemap(fb_rgb[i * 3 + 0] * st.exposure);
            const gg = epilogue.tonemap(fb_rgb[i * 3 + 1] * st.exposure);
            const bb = epilogue.tonemap(fb_rgb[i * 3 + 2] * st.exposure);
            const g = epilogue.gradeCtx(rr, gg, bb, x, y, epilogue.Ctx.init(W, H), &st);
            const qr = epilogue.clamp01(g[0]);
            const qg = epilogue.clamp01(g[1]);
            const qb = epilogue.clamp01(g[2]);
            c.wr32(c.garrElem(dom_sid, i * 4 + 0), @bitCast(@as(f32, @floatFromInt(epilogue.quantize(epilogue.transfer(qr))))));
            c.wr32(c.garrElem(dom_sid, i * 4 + 1), @bitCast(@as(f32, @floatFromInt(epilogue.quantize(epilogue.transfer(qg))))));
            c.wr32(c.garrElem(dom_sid, i * 4 + 2), @bitCast(@as(f32, @floatFromInt(epilogue.quantize(epilogue.transfer(qb))))));
            c.wr32(c.garrElem(dom_sid, i * 4 + 3), @bitCast(@as(f32, 255.0)));
        }
    }
    const old_f: f32 = @bitCast(c.rd32(c.garrElem(dom_sid, STATE_HDR + 16)));
    c.wr32(c.garrElem(dom_sid, STATE_HDR + 16), @bitCast(old_f + 1.0));
    wrF(sid, HDR + H_CANVAS_FRAME, rdF(sid, HDR + H_CANVAS_FRAME) + 1.0);
}

// ---------------------------------------------------------------------------
// WebAudio node graph
// ---------------------------------------------------------------------------
fn nodeBase(id: u32) u32 {
    return AUDIO + A_NODES_BASE + id * NODE_CELLS;
}

fn createNode(sid: u32, kind: u32) i32 {
    const next: i32 = @intFromFloat(std.math.clamp(rdF(sid, AUDIO + A_NEXT), 0.0, @as(f32, @floatFromInt(MAX_NODES))));
    if (next <= 0 or next >= @as(i32, @intCast(MAX_NODES))) return 0;
    const id: u32 = @intCast(next);
    const nb = nodeBase(id);
    wrF(sid, nb + N_KIND, @floatFromInt(kind));
    wrF(sid, nb + N_ALIVE, 1.0);
    wrF(sid, nb + N_CONN, -1.0);
    wrF(sid, nb + N_GAIN, 1.0);
    wrF(sid, nb + N_FREQ, 440.0);
    wrF(sid, nb + N_WAVE, 0.0);
    wrF(sid, nb + N_START, 0.0);
    wrF(sid, nb + N_STOP, -1.0);
    wrF(sid, nb + N_STARTED, 0.0);
    wrF(sid, nb + N_STOPPED, 0.0);
    wrI(sid, nb + N_PHASE, 0);
    wrF(sid, nb + N_ARR, 0.0);
    wrF(sid, nb + N_TY, 0.0);
    wrF(sid, nb + N_BUFLEN, 0.0);
    wrI(sid, nb + N_BUFPOS, 0);
    wrF(sid, nb + N_LOOP, 1.0);
    wrF(sid, AUDIO + A_NEXT, @floatFromInt(next + 1));
    wrF(sid, AUDIO + A_NODES, @floatFromInt(next + 1));
    return next;
}

fn validNode(id: i32) bool {
    return id >= 0 and id < @as(i32, @intCast(MAX_NODES));
}

fn srcSample(sid: u32, arr_id: u32, code: u32, pos: u32) i32 {
    _ = sid;
    if (arr_id >= c.MAX_ARRS or pos >= @as(u32, c.arr_cap[arr_id])) return 0;
    const raw = c.rd32(c.garrElem(arr_id, pos));
    const vf: f32 = switch (code) {
        0 => @bitCast(raw),
        1 => @as(f32, @bitCast(ff.fromFix(@bitCast(raw)))),
        else => @as(f32, @bitCast(ff.fromI32(@bitCast(raw)))),
    };
    const cl = std.math.clamp(vf, -1.0, 1.0);
    return @intFromFloat(cl * 32767.0);
}

fn renderAudio(sid: u32) void {
    @setFloatMode(.strict);
    const NMAX: usize = MAX_NODES;
    const nmax: usize = NMAX;
    var kind: [nmax]u32 = undefined;
    var conn: [nmax]i32 = undefined;
    var gain_q: [nmax]i32 = undefined;
    var started: [nmax]bool = undefined;
    var stopped: [nmax]bool = undefined;
    var start_s: [nmax]i64 = undefined;
    var stop_s: [nmax]i64 = undefined;
    var active: [nmax]bool = undefined;
    var phase: [nmax]u32 = undefined;
    var step: [nmax]u32 = undefined;
    var wave: [nmax]u32 = undefined;
    var arr: [nmax]u32 = undefined;
    var ty: [nmax]u32 = undefined;
    var buflen: [nmax]u32 = undefined;
    var bufpos: [nmax]u32 = undefined;
    var loop: [nmax]bool = undefined;
    var i: u32 = 0;
    while (i < nmax) : (i += 1) {
        const nb = nodeBase(i);
        kind[i] = @intFromFloat(std.math.clamp(rdF(sid, nb + N_KIND), 0.0, 4.0));
        conn[i] = ai(@bitCast(rdF(sid, nb + N_CONN)));
        const g = std.math.clamp(rdF(sid, nb + N_GAIN), -8.0, 8.0);
        gain_q[i] = @intFromFloat(g * 256.0);
        started[i] = rdF(sid, nb + N_STARTED) != 0.0;
        stopped[i] = rdF(sid, nb + N_STOPPED) != 0.0;
        start_s[i] = @intFromFloat(std.math.clamp(rdF(sid, nb + N_START), -1.0e9, 1.0e9));
        stop_s[i] = @intFromFloat(std.math.clamp(rdF(sid, nb + N_STOP), -1.0e9, 1.0e9));
        phase[i] = @bitCast(rdI(sid, nb + N_PHASE));
        const fq = std.math.clamp(rdF(sid, nb + N_FREQ), 0.0, 20000.0);
        const sf = fq * (4294967296.0 / 44100.0);
        step[i] = if (sf >= 4294967040.0) std.math.maxInt(u32) else if (sf <= 0.0) 0 else @intFromFloat(sf);
        wave[i] = @intFromFloat(std.math.clamp(rdF(sid, nb + N_WAVE), 0.0, 3.0));
        arr[i] = @intFromFloat(std.math.clamp(rdF(sid, nb + N_ARR), 0.0, 63.0));
        ty[i] = @intFromFloat(std.math.clamp(rdF(sid, nb + N_TY), 0.0, 3.0));
        buflen[i] = @intFromFloat(std.math.clamp(rdF(sid, nb + N_BUFLEN), 0.0, 4096.0));
        bufpos[i] = @bitCast(rdI(sid, nb + N_BUFPOS));
        loop[i] = rdF(sid, nb + N_LOOP) != 0.0;
    }
    // Kahn topological order over the connection graph (stable node-id order)
    var indeg: [nmax]u32 = [_]u32{0} ** nmax;
    var order: [nmax]u32 = undefined;
    var onum: u32 = 0;
    var used: [nmax]bool = [_]bool{false} ** nmax;
    i = 0;
    while (i < nmax) : (i += 1) {
        if (conn[i] >= 0 and conn[i] < @as(i32, @intCast(nmax))) indeg[@intCast(conn[i])] += 1;
    }
    var guard: u32 = 0;
    while (guard < nmax) : (guard += 1) {
        var found: ?u32 = null;
        var j: u32 = 0;
        while (j < nmax) : (j += 1) {
            if (!used[j] and indeg[j] == 0) { found = j; break; }
        }
        const u = found orelse break;
        used[u] = true;
        order[onum] = u;
        onum += 1;
        const d = conn[u];
        if (d >= 0 and d < @as(i32, @intCast(nmax))) {
            if (indeg[@intCast(d)] > 0) indeg[@intCast(d)] -= 1;
        }
    }
    const total: i64 = @intFromFloat(@max(rdF(sid, AUDIO + A_SAMPLES), 0.0));
    var hash: u64 = (@as(u64, rdb(sid, AUDIO + A_HASH_HI)) << 32) | @as(u64, rdb(sid, AUDIO + A_HASH_LO));
    var peak: f32 = rdF(sid, AUDIO + A_PEAK);
    var last: f32 = rdF(sid, AUDIO + A_LAST);
    var s: u32 = 0;
    while (s < PCM_LEN) : (s += 1) {
        const gsample = total + @as(i64, s);
        var val: [nmax]i32 = [_]i32{0} ** nmax;
        // active flags + source outputs
        i = 0;
        while (i < nmax) : (i += 1) {
            active[i] = kind[i] != 0 and kind[i] != 4 and started[i] and !stopped[i] and gsample >= start_s[i] and (stop_s[i] < 0 or gsample < stop_s[i]);
            if (!active[i]) continue;
            if (kind[i] == 2) { // oscillator
                const idx: u32 = phase[i] >> 20;
                val[i] = switch (wave[i]) {
                    0 => @as(i32, c.SIN_LUT[idx]),
                    1 => if ((phase[i] & 0x80000000) != 0) -30000 else 30000,
                    2 => @as(i32, @intCast((phase[i] >> 16))) - 32768,
                    else => blk: {
                        const t: i32 = @intCast(phase[i] >> 16);
                        break :blk if (t < 32768) (t * 2 - 32768) else (98304 - t * 2);
                    },
                };
                phase[i] +%= step[i];
            } else if (kind[i] == 3) { // buffer source
                if (buflen[i] == 0) {
                    active[i] = false;
                } else {
                    const p = bufpos[i] % buflen[i];
                    val[i] = srcSample(sid, arr[i], ty[i], p);
                    bufpos[i] += 1;
                    if (bufpos[i] >= buflen[i]) {
                        if (loop[i]) {
                            bufpos[i] %= buflen[i];
                        } else {
                            stopped[i] = true;
                            active[i] = false;
                        }
                    }
                }
            } else if (kind[i] == 1) {
                val[i] = 0;
            }
        }
        // propagate along topo order; each node's gain scales its outgoing edge
        var oi: u32 = 0;
        while (oi < onum) : (oi += 1) {
            const u = order[oi];
            if (kind[u] == 4) continue; // destination sums incoming, no outgoing
            const d = conn[u];
            if (d < 0 or d >= @as(i32, @intCast(nmax))) continue;
            const sampled = (val[u] * gain_q[u]) >> 8;
            val[@intCast(d)] += sampled;
        }
        var out: i32 = 0;
        if (kind[0] == 4) out = (val[0] * gain_q[0]) >> 8;
        out = std.math.clamp(out, -32768, 32767);
        const out16: i16 = @intCast(out);
        hash ^= @as(u64, @as(u16, @bitCast(out16)));
        hash *%= FNV_PRIME;
        const nf: f32 = @as(f32, @floatFromInt(out)) / 32768.0;
        wrF(sid, PCM + s, nf);
        last = nf;
        const av: f32 = if (nf < 0.0) -nf else nf;
        if (av > peak) peak = av;
    }
    // write back node state once per frame
    i = 0;
    while (i < nmax) : (i += 1) {
        const nb = nodeBase(i);
        wrI(sid, nb + N_PHASE, @bitCast(phase[i]));
        wrI(sid, nb + N_BUFPOS, @bitCast(bufpos[i]));
        if (stopped[i] != (rdF(sid, nb + N_STOPPED) != 0.0)) wrF(sid, nb + N_STOPPED, if (stopped[i]) 1.0 else 0.0);
    }
    wrd(sid, AUDIO + A_HASH_LO, @truncate(hash));
    wrd(sid, AUDIO + A_HASH_HI, @truncate(hash >> 32));
    wrd(sid, HDR + H_AUD_LO, @truncate(hash));
    wrd(sid, HDR + H_AUD_HI, @truncate(hash >> 32));
    wrF(sid, AUDIO + A_PEAK, peak);
    wrF(sid, AUDIO + A_LAST, last);
    wrF(sid, AUDIO + A_SAMPLES, @floatFromInt(total + PCM_LEN));
    wrF(sid, AUDIO + A_FRAMES, rdF(sid, AUDIO + A_FRAMES) + 1.0);
    wrF(sid, HDR + H_AUD_SAMPLES, rdF(sid, HDR + H_AUD_SAMPLES) + @as(f32, @floatFromInt(PCM_LEN)));
    wrF(sid, HDR + H_AUD_FRAMES, rdF(sid, HDR + H_AUD_FRAMES) + 1.0);
    wrF(sid, HDR + H_AUD_PEAK, peak);
    wrF(sid, HDR + H_AUD_LAST, last);
    pcm_ready = true;
    pcm_pos = 0;
}

// ---------------------------------------------------------------------------
// Input + frame clock
// ---------------------------------------------------------------------------
fn beginFrame(sid: u32) void {
    const cur = c.rd32(c.ADDR_INPUT);
    const prev = rdb(sid, HDR + H_INPUT_PREV);
    const down: u32 = hal.inputDown(cur);
    const pressed: u32 = hal.inputPressed(cur, prev);
    wrd(sid, HDR + H_INPUT_CUR, cur);
    wrd(sid, HDR + H_INPUT_PREV, cur);
    wrd(sid, HDR + H_KEY_DOWN, down);
    wrd(sid, HDR + H_KEY_PRESS, pressed);
    const cur_active = ((cur >> 16) & 1) != 0;
    const prev_active = rdF(sid, HDR + H_PREV_TA) != 0.0;
    const tx: f32 = @as(f32, @floatFromInt((cur >> 17) & 127)) * 0.5;
    const ty: f32 = @as(f32, @floatFromInt((cur >> 24) & 127)) * 0.375;
    const prev_x = rdF(sid, HDR + H_PREV_TX);
    const prev_y = rdF(sid, HDR + H_PREV_TY);
    var phase: f32 = 0.0;
    if (cur_active and !prev_active) {
        phase = 1.0;
        wrF(sid, HDR + H_TOUCH_STARTS, rdF(sid, HDR + H_TOUCH_STARTS) + 1.0);
    } else if (cur_active and prev_active and (tx != prev_x or ty != prev_y)) {
        phase = 2.0;
        wrF(sid, HDR + H_TOUCH_MOVES, rdF(sid, HDR + H_TOUCH_MOVES) + 1.0);
    } else if (!cur_active and prev_active) {
        phase = 3.0;
        wrF(sid, HDR + H_TOUCH_ENDS, rdF(sid, HDR + H_TOUCH_ENDS) + 1.0);
    }
    wrF(sid, HDR + H_TOUCH_PHASE, phase);
    wrF(sid, HDR + H_TOUCH_X, tx);
    wrF(sid, HDR + H_TOUCH_Y, ty);
    wrF(sid, HDR + H_PREV_TX, tx);
    wrF(sid, HDR + H_PREV_TY, ty);
    wrF(sid, HDR + H_PREV_TA, if (cur_active) 1.0 else 0.0);
    wrF(sid, HDR + H_POLLS, rdF(sid, HDR + H_POLLS) + 1.0);
    wrF(sid, HDR + H_TICK, rdF(sid, HDR + H_TICK) + 1.0);
}

// ---------------------------------------------------------------------------
// Selector table (base 26) and dispatch
// ---------------------------------------------------------------------------
pub fn argCount(sel: u8) usize {
    return switch (sel) {
        26, 27, 28, 29, 30, 34 => 4,
        31 => 3,
        32, 33 => 5,
        35, 36 => 6,
        37 => 1,
        38, 39, 43, 44, 45, 46, 54, 55, 56, 59, 60, 61, 62, 63, 64 => 0,
        40, 41, 47, 48, 49, 51, 52, 53 => 2,
        42 => 1,
        50 => 1,
        57, 58 => 1,
        else => 0,
    };
}

pub fn returnsInt(sel: u8) bool {
    return switch (sel) {
        34, 35, 44, 45, 46, 54, 57, 58, 59, 60, 63 => true,
        else => false,
    };
}

pub fn returnsFloat(sel: u8) bool {
    return sel == 61 or sel == 62 or sel == 64;
}

pub fn exec(sel: u8, sid: u32, cc: u8, args: []const i32) i32 {
    @setFloatMode(.strict);
    initState(sid);
    host_sid = sid;
    host_active = true;
    switch (sel) {
        26 => { // clear(r,g,b,a)
            setPaint(sid, C_BG, af(args[0]), af(args[1]), af(args[2]), af(args[3]));
            wrF(sid, HDR + H_CANVAS_QUADS, 0.0);
            return 0;
        },
        27 => { // setFill(r,g,b,a)
            setPaint(sid, C_FILL, af(args[0]), af(args[1]), af(args[2]), af(args[3]));
            wrF(sid, CANVAS + C_FILL_PAINT, 0.0);
            return 0;
        },
        28 => { // setStroke(r,g,b,a)
            setPaint(sid, C_STROKE, af(args[0]), af(args[1]), af(args[2]), af(args[3]));
            return 0;
        },
        29 => { // fillRect(x,y,w,h)
            emitLocalRect(sid, af(args[0]), af(args[1]), af(args[2]), af(args[3]), 0.0, 0, 0, 0, 0);
            return 0;
        },
        30 => { // strokeRect(x,y,w,h)
            const x = af(args[0]);
            const y = af(args[1]);
            const w = af(args[2]);
            const h = af(args[3]);
            const t: f32 = 1.0;
            if (w > 0.0 and h > 0.0) {
                const col = curStroke(sid);
                emitSolidLocalRect(sid, x, y, w, t, col);
                emitSolidLocalRect(sid, x, y + h - t, w, t, col);
                emitSolidLocalRect(sid, x, y + t, t, @max(h - 2.0 * t, 0.0), col);
                emitSolidLocalRect(sid, x + w - t, y + t, t, @max(h - 2.0 * t, 0.0), col);
            }
            return 0;
        },
        31 => { // fillText(x,y,prog_base) with cc=__dom_prog id
            const x0 = af(args[0]);
            const y0 = af(args[1]);
            const base = ai(args[2]);
            if (base < 0) return 0;
            const len: i32 = @intFromFloat(@round(progBase(sid, cc, @intCast(base))));
            const n: u32 = @intCast(std.math.clamp(len, 0, 64));
            const col = curFill(sid);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                const cw = progBase(sid, cc, @intCast(base + 1 + @as(i32, @intCast(k))));
                const ch_i: i32 = @intFromFloat(@round(cw));
                if (ch_i < 32 or ch_i > 126) continue;
                const glyph = hal.glyphRows(@intCast(ch_i)) orelse continue;
                var row: u32 = 0;
                while (row < 7) : (row += 1) {
                    var colm: u32 = 0;
                    while (colm < 5) : (colm += 1) {
                        if (((glyph[row] >> @intCast(4 - colm)) & 1) == 0) continue;
                        const px = x0 + @as(f32, @floatFromInt(k)) * 12.0 + @as(f32, @floatFromInt(colm)) * 2.0;
                        const py = y0 + @as(f32, @floatFromInt(row)) * 2.0;
                        emitSolidLocalRect(sid, px, py, 2.0, 2.0, col);
                    }
                }
            }
            return 0;
        },
        32 => { // arc(x,y,r,start,end)
            const x = af(args[0]);
            const y = af(args[1]);
            const r = af(args[2]);
            if (r > 0.0) emitLocalRect(sid, x - r, y - r, r * 2.0, r * 2.0, 3.0, r, af(args[3]), af(args[4]), 0);
            return 0;
        },
        33 => { // roundRect(x,y,w,h,r)
            emitLocalRect(sid, af(args[0]), af(args[1]), af(args[2]), af(args[3]), 4.0, af(args[4]), 0, 0, 0);
            return 0;
        },
        34 => { // createLinearGradient(x0,y0,x1,y1) -> id
            const n: i32 = @intFromFloat(std.math.clamp(rdF(sid, CANVAS + C_GRAD_N), 0.0, @as(f32, @floatFromInt(G_MAX))));
            if (n >= @as(i32, @intCast(G_MAX))) return 0;
            const id: u32 = @intCast(n + 1);
            const g = GRADS + @as(u32, @intCast(n)) * G_CELLS;
            wrF(sid, g + G_KIND, 1.0);
            wrF(sid, g + G_COUNT, 0.0);
            wrF(sid, g + G_COORD + 0, af(args[0]));
            wrF(sid, g + G_COORD + 1, af(args[1]));
            wrF(sid, g + G_COORD + 2, af(args[2]));
            wrF(sid, g + G_COORD + 3, af(args[3]));
            wrF(sid, g + G_COORD + 4, 0.0);
            wrF(sid, g + G_COORD + 5, 0.0);
            wrF(sid, CANVAS + C_GRAD_N, @floatFromInt(n + 1));
            wrF(sid, HDR + H_CANVAS_GRADS, @floatFromInt(n + 1));
            return @intCast(id);
        },
        35 => { // createRadialGradient(x0,y0,r0,x1,y1,r1) -> id
            const n: i32 = @intFromFloat(std.math.clamp(rdF(sid, CANVAS + C_GRAD_N), 0.0, @as(f32, @floatFromInt(G_MAX))));
            if (n >= @as(i32, @intCast(G_MAX))) return 0;
            const id: u32 = @intCast(n + 1);
            const g = GRADS + @as(u32, @intCast(n)) * G_CELLS;
            wrF(sid, g + G_KIND, 2.0);
            wrF(sid, g + G_COUNT, 0.0);
            wrF(sid, g + G_COORD + 0, af(args[0]));
            wrF(sid, g + G_COORD + 1, af(args[1]));
            wrF(sid, g + G_COORD + 2, af(args[2]));
            wrF(sid, g + G_COORD + 3, af(args[3]));
            wrF(sid, g + G_COORD + 4, af(args[4]));
            wrF(sid, g + G_COORD + 5, af(args[5]));
            wrF(sid, CANVAS + C_GRAD_N, @floatFromInt(n + 1));
            wrF(sid, HDR + H_CANVAS_GRADS, @floatFromInt(n + 1));
            return @intCast(id);
        },
        36 => { // addColorStop(grad, off, r,g,b,a)
            const gid = ai(args[0]);
            if (gid < 1 or gid > @as(i32, @intCast(G_MAX))) return 0;
            const g = GRADS + @as(u32, @intCast(gid - 1)) * G_CELLS;
            const cnt: u32 = @intFromFloat(std.math.clamp(rdF(sid, g + G_COUNT), 0.0, 4.0));
            if (cnt >= 4) return 0;
            const off = std.math.clamp(af(args[1]), 0.0, 1.0);
            const nr = af(args[2]);
            const ng = af(args[3]);
            const nb = af(args[4]);
            const na = af(args[5]);
            // insertion in offset order (stable for equal offsets)
            var at: u32 = cnt;
            while (at > 0) : (at -= 1) {
                const po = rdF(sid, g + G_STOPS + (at - 1) * 6 + 0);
                if (po <= off) break;
                var f: u32 = 0;
                while (f < 6) : (f += 1) {
                    wrF(sid, g + G_STOPS + at * 6 + f, rdF(sid, g + G_STOPS + (at - 1) * 6 + f));
                }
            }
            const dst = g + G_STOPS + at * 6;
            wrF(sid, dst + 0, off);
            wrF(sid, dst + 1, nr);
            wrF(sid, dst + 2, ng);
            wrF(sid, dst + 3, nb);
            wrF(sid, dst + 4, na);
            wrF(sid, dst + 5, 0.0);
            wrF(sid, g + G_COUNT, @floatFromInt(cnt + 1));
            return 0;
        },
        37 => { // setFillGradient(grad)
            wrF(sid, CANVAS + C_FILL_PAINT, 1.0);
            wrF(sid, CANVAS + C_FILL_GRAD, @floatFromInt(@max(ai(args[0]), 0)));
            return 0;
        },
        38 => { // save
            const depth: u32 = @intFromFloat(std.math.clamp(rdF(sid, CANVAS + C_MAT_DEPTH), 0.0, 16.0));
            if (depth < 16) {
                const src = CANVAS + C_MAT;
                const dst = CANVAS + C_STACK + depth * 6;
                var f: u32 = 0;
                while (f < 6) : (f += 1) wrF(sid, dst + f, rdF(sid, src + f));
                wrF(sid, CANVAS + C_MAT_DEPTH, @floatFromInt(depth + 1));
            }
            return 0;
        },
        39 => { // restore
            const depth: u32 = @intFromFloat(std.math.clamp(rdF(sid, CANVAS + C_MAT_DEPTH), 0.0, 16.0));
            if (depth > 0) {
                const src = CANVAS + C_STACK + (depth - 1) * 6;
                const dst = CANVAS + C_MAT;
                var f: u32 = 0;
                while (f < 6) : (f += 1) wrF(sid, dst + f, rdF(sid, src + f));
                wrF(sid, CANVAS + C_MAT_DEPTH, @floatFromInt(depth - 1));
            }
            return 0;
        },
        40 => { // translate(tx,ty)
            var m = getMatrix(sid);
            const tx = af(args[0]);
            const ty = af(args[1]);
            m[4] = m[4] + m[0] * tx + m[2] * ty;
            m[5] = m[5] + m[1] * tx + m[3] * ty;
            storeMatrix(sid, m);
            return 0;
        },
        41 => { // scale(sx,sy)
            var m = getMatrix(sid);
            const sx = af(args[0]);
            const sy = af(args[1]);
            m[0] *= sx;
            m[1] *= sx;
            m[2] *= sy;
            m[3] *= sy;
            storeMatrix(sid, m);
            return 0;
        },
        42 => { // rotate(rad)
            var m = getMatrix(sid);
            const a = af(args[0]);
            const cs = fcos(a);
            const sn = fsin(a);
            const na = m[0] * cs + m[2] * sn;
            const nb = m[1] * cs + m[3] * sn;
            const nc = m[0] * (-sn) + m[2] * cs;
            const nd = m[1] * (-sn) + m[3] * cs;
            m[0] = na;
            m[1] = nb;
            m[2] = nc;
            m[3] = nd;
            storeMatrix(sid, m);
            return 0;
        },
        43 => { // present() with cc=__dom_state id
            presentCanvas(sid, cc);
            return 0;
        },
        44 => return createNode(sid, 1), // createGain
        45 => return createNode(sid, 2), // createOscillator
        46 => return createNode(sid, 3), // createBufferSource
        47 => { // setGain(node, v)
            const id = ai(args[0]);
            if (validNode(id)) wrF(sid, nodeBase(@intCast(id)) + N_GAIN, af(args[1]));
            return 0;
        },
        48 => { // setFrequency(node, hz)
            const id = ai(args[0]);
            if (validNode(id)) wrF(sid, nodeBase(@intCast(id)) + N_FREQ, af(args[1]));
            return 0;
        },
        49 => { // setWaveform(node, kind)
            const id = ai(args[0]);
            if (validNode(id)) wrF(sid, nodeBase(@intCast(id)) + N_WAVE, @floatFromInt(ai(args[1])));
            return 0;
        },
        50 => { // setBuffer(node) with cc = arr_id | typecode<<6
            const id = ai(args[0]);
            if (!validNode(id)) return 0;
            const arr_id: u32 = cc & 63;
            const code: u32 = (cc >> 6) & 3;
            if (arr_id >= c.MAX_ARRS) return 0;
            const cap = @as(u32, c.arr_cap[arr_id]);
            const nb = nodeBase(@intCast(id));
            wrF(sid, nb + N_ARR, @floatFromInt(arr_id));
            wrF(sid, nb + N_TY, @floatFromInt(code));
            wrF(sid, nb + N_BUFLEN, @floatFromInt(cap));
            wrI(sid, nb + N_BUFPOS, 0);
            return 0;
        },
        51 => { // connect(src, dst)
            const src = ai(args[0]);
            const dst = ai(args[1]);
            if (validNode(src) and validNode(dst)) wrF(sid, nodeBase(@intCast(src)) + N_CONN, @floatFromInt(dst));
            return 0;
        },
        52 => { // start(node, whenSec)
            const id = ai(args[0]);
            if (!validNode(id)) return 0;
            const nb = nodeBase(@intCast(id));
            const total: f32 = @floatFromInt(@as(i64, @intFromFloat(@max(rdF(sid, AUDIO + A_SAMPLES), 0.0))));
            const when = @max(af(args[1]), 0.0);
            const delay_f = when * 44100.0;
            const delay: i64 = @intFromFloat(std.math.clamp(delay_f, 0.0, 1.0e9));
            const base: i64 = @intFromFloat(total);
            wrF(sid, nb + N_START, @floatFromInt(base + delay));
            wrF(sid, nb + N_STARTED, 1.0);
            wrF(sid, nb + N_STOPPED, 0.0);
            return 0;
        },
        53 => { // stop(node, whenSec)
            const id = ai(args[0]);
            if (!validNode(id)) return 0;
            const nb = nodeBase(@intCast(id));
            const total: i64 = @intFromFloat(@max(rdF(sid, AUDIO + A_SAMPLES), 0.0));
            const when = @max(af(args[1]), 0.0);
            const delay: i64 = @intFromFloat(std.math.clamp(when * 44100.0, 0.0, 1.0e9));
            wrF(sid, nb + N_STOP, @floatFromInt(total + delay));
            return 0;
        },
        54 => return 0, // destination() -> node 0
        55 => { // render()
            renderAudio(sid);
            return 0;
        },
        56 => { // beginFrame()
            beginFrame(sid);
            return 0;
        },
        57 => { // keyDown(code)
            const code: u32 = @intCast(std.math.clamp(ai(args[0]), 0, 15));
            return @intCast((rdb(sid, HDR + H_KEY_DOWN) >> @intCast(code)) & 1);
        },
        58 => { // keyPressed(code)
            const code: u32 = @intCast(std.math.clamp(ai(args[0]), 0, 15));
            return @intCast((rdb(sid, HDR + H_KEY_PRESS) >> @intCast(code)) & 1);
        },
        59 => { // touchActive() -> int
            return @intCast((rdb(sid, HDR + H_INPUT_CUR) >> 16) & 1);
        },
        60 => { // touchPhase() -> int
            return @intFromFloat(std.math.clamp(rdF(sid, HDR + H_TOUCH_PHASE), 0.0, 3.0));
        },
        61 => return @bitCast(rdF(sid, HDR + H_TOUCH_X)), // touchX() -> f32 bits
        62 => return @bitCast(rdF(sid, HDR + H_TOUCH_Y)), // touchY() -> f32 bits
        63 => { // requestAnimationFrame() -> tick
            return @intFromFloat(std.math.clamp(rdF(sid, HDR + H_TICK), 0.0, 2147483520.0));
        },
        64 => { // nowMs() -> f32 bits
            const tick = rdF(sid, HDR + H_TICK);
            const ms = tick * (1000.0 / 60.0);
            return @bitCast(ms);
        },
        else => return 0,
    }
}

fn storeMatrix(sid: u32, m: [6]f32) void {
    const b = CANVAS + C_MAT;
    wrF(sid, b + 0, m[0]);
    wrF(sid, b + 1, m[1]);
    wrF(sid, b + 2, m[2]);
    wrF(sid, b + 3, m[3]);
    wrF(sid, b + 4, m[4]);
    wrF(sid, b + 5, m[5]);
}

fn progBase(_: u32, id: u8, idx: u32) f32 {
    const arr_id: u32 = id;
    if (arr_id >= c.MAX_ARRS or idx >= @as(u32, c.arr_cap[arr_id])) return 0;
    const raw = c.rd32(c.garrElem(arr_id, idx));
    return @as(f32, @bitCast(ff.fromFix(@bitCast(raw))));
}

// ---------------------------------------------------------------------------
// Read-only probe (runner --probe; no hashed writes)
// ---------------------------------------------------------------------------
pub const Probe = struct {
    audio_hash: u64,
    canvas_frame: u32,
    quads: u32,
    grad_n: u32,
    audio_samples: i64,
    audio_peak: f32,
    polls: u32,
    tick: u32,
    touch_starts: u32,
    touch_moves: u32,
    touch_ends: u32,
    key_down: u32,
    key_press: u32,
    touch_phase: u32,
    touch_x: f32,
    touch_y: f32,
};

fn toU32(v: f32) u32 {
    if (!(v > 0.0)) return 0;
    if (v >= 2147483648.0) return std.math.maxInt(u32);
    return @intFromFloat(v);
}

pub fn probe(sid: u32) Probe {
    const lo: u64 = rdb(sid, HDR + H_AUD_LO);
    const hi: u64 = rdb(sid, HDR + H_AUD_HI);
    return .{
        .audio_hash = (hi << 32) | lo,
        .canvas_frame = toU32(rdF(sid, HDR + H_CANVAS_FRAME)),
        .quads = toU32(rdF(sid, HDR + H_CANVAS_QUADS)),
        .grad_n = toU32(rdF(sid, HDR + H_CANVAS_GRADS)),
        .audio_samples = @intFromFloat(@max(rdF(sid, HDR + H_AUD_SAMPLES), 0.0)),
        .audio_peak = rdF(sid, HDR + H_AUD_PEAK),
        .polls = toU32(rdF(sid, HDR + H_POLLS)),
        .tick = toU32(rdF(sid, HDR + H_TICK)),
        .touch_starts = toU32(rdF(sid, HDR + H_TOUCH_STARTS)),
        .touch_moves = toU32(rdF(sid, HDR + H_TOUCH_MOVES)),
        .touch_ends = toU32(rdF(sid, HDR + H_TOUCH_ENDS)),
        .key_down = rdb(sid, HDR + H_KEY_DOWN),
        .key_press = rdb(sid, HDR + H_KEY_PRESS),
        .touch_phase = toU32(rdF(sid, HDR + H_TOUCH_PHASE)),
        .touch_x = rdF(sid, HDR + H_TOUCH_X),
        .touch_y = rdF(sid, HDR + H_TOUCH_Y),
    };
}
