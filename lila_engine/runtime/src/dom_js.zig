//! Slice 6 — liblila_dom browser-JS runtime helper (DOM_OP selector 65).
//! General opaque-value JS runtime: heap arena in the hashed pool plane,
//! DOM/CSS overlay, deterministic browser shims, WebGL delegated to dom_gl.
const std = @import("std");
const c = @import("core.zig");
const ff = @import("ffast.zig");
const engine_config = @import("engine_config.zig");
const math_kernels = if (engine_config.FASTMATH) @import("math_kernels.zig") else struct {};
const gl = @import("dom_gl.zig");
const font = @import("font5x7.zig");
const layout = @import("layout.zig");
const sgrid = @import("spatial_grid.zig");
const astar_core = @import("astar_core.zig");

pub const BASE: u32 = c.ADDR_POOLPLANE;
pub const CELLS: u32 = c.POOLPLANE_BYTES / 4;
const MAGIC: u32 = 0x4A534236; // "JS6"
const HEAP_START: u32 = 8192;
const MAX_STRS: u32 = 4096;
const ARGC_BASE: u32 = 96;
const MAX_ARGC: u32 = 64;
const STRTAB: u32 = 160;
const MAX_SHC: u32 = 16;
const SHREG: u32 = STRTAB + MAX_STRS;
const MAX_CSS: u32 = 256;
const CSSREG: u32 = SHREG + MAX_SHC * 3;
const MAX_DOM: u32 = 256;
const DOMTAB: u32 = CSSREG + MAX_CSS * 2;

// header cells
const H_MAGIC = 0;
const H_BUMP = 1;
const H_TICK = 2;
const H_RNG = 3;
const H_ERR = 4;
const H_ERRMSG = 5;
const H_ARGC = 6;
const H_CUR_CB = 8;
const H_CUR_THIS = 9;
const H_CUR_ARGC = 10;
const H_PREV_IN = 11;
const H_NOW = 12;
const H_GLOBALS = 13;
const H_STORAGE = 14;
const H_ROOT = 15;
const H_CSSN = 16;
const H_STRN = 17;
const H_SHN = 18;
const H_RAFC = 19;
const H_RAFN = 20;
const H_TIMERS = 21;
const H_EVENTS = 22;
const H_DOMN = 23;
const H_IF_DOC = 24;
const H_IF_MATH = 25;
const H_IF_JSON = 26;
const H_IF_CONSOLE = 27;
const H_IF_PERF = 28;
const H_IF_NAV = 29;
const H_IF_DATASET = 30;
const H_DOM_ROOT = 31;
const H_ROSID = 32;
const H_EMPTY = 33;

// value tags
const T_MASK: u32 = 0xFFE00000;
const HEAP_TAG: u32 = 0x7FC00000;
const BUILTIN_TAG: u32 = 0x7FE00000;
pub const V_UNDEF: u32 = 0x7FC00001;
pub const V_NULL: u32 = 0x7FC00002;
pub const V_TRUE: u32 = 0x7FC00003;
pub const V_FALSE: u32 = 0x7FC00004;
const V_NAN: u32 = 0x7FC00000;

const K_OBJ: u32 = 1;
const K_ARR: u32 = 2;
const K_STR: u32 = 3;
const K_TYPED: u32 = 4;
const K_CLOSURE: u32 = 5;
const K_ENV: u32 = 6;
const K_SET: u32 = 7;
const K_MAP: u32 = 8;
const K_DOM: u32 = 9;
const K_STYLE: u32 = 10;
const K_IFACE: u32 = 11;
const K_INT: u32 = 12;
const K_REGEXP: u32 = 13;

inline fn rd(i: u32) u32 { if (i >= CELLS) return 0; return c.rd32(BASE + i * 4); }
inline fn wr(i: u32, v: u32) void { if (i < CELLS) c.wr32(BASE + i * 4, v); }
inline fn fb(x: f32) u32 { return @bitCast(x); }
inline fn bf(x: u32) f32 { return @bitCast(x); }
fn setErr(code: u32, msg: u32) void {
    if (rd(H_ERR) == 0) { wr(H_ERR, code); wr(H_ERRMSG, msg); }
}
pub fn errorCode() u32 { return rd(H_ERR); }
pub fn debugInfo(k: u32) u32 {
    ensureInit();
    return switch (k) {
        0 => rd(H_TICK),
        1 => arrLen(rd(H_RAFN)),
        2 => arrLen(rd(H_EVENTS)),
        3 => rd(H_CUR_CB),
        4 => rd(H_GLOBALS),
        5 => rd(H_RAFC),
        6 => rd(H_ARGC),
        7 => arrLen(rd(H_TIMERS)),
        8 => @truncate(dbg_calls),
        9 => dbg_last_op,
        10 => rd(H_MAGIC),
        11 => dbg_hist[41],
        12 => dbg_hist[97],
        13 => dbg_hist[106],
        14 => dbg_hist[108],
        15 => dbg_hist[97] + dbg_hist[108],
        16 => dbg_hist[203],
        17 => dbg_hist[260],
        18 => dbg_hist[9],
        19 => dbg_hist[101],
        20 => dbg_hist[126],
        32...63 => dbg_ring[(dbg_ring_n -% (64 - @as(u32, @intCast(k)))) & 31],
        64...511 => dbg_hist[@as(u32, @intCast(k))],
        else => 0,
    };
}

fn allocCells(n: u32) u32 {
    const b = rd(H_BUMP);
    const lim = @min(CELLS, @as(u32, 0x1FFF00));
    if (b < HEAP_START or b + n >= lim - 8) { setErr(2, 0); return 0; }
    wr(H_BUMP, b + n);
    var i: u32 = 0;
    while (i < n) : (i += 1) wr(b + i, 0);
    return b;
}
// ---- E9c: runtime input-read trace (discovery only; outside hashed state) ----
var trace_on: bool = false;
var trace_len: usize = 0;
var trace_buf: [65536]u8 = undefined;
pub fn traceEnable(on: bool) void { trace_on = on; if (on) trace_len = 0; }
pub fn traceReset() void { trace_len = 0; }
pub fn tracePtr() [*]const u8 { return trace_buf[0..trace_len].ptr; }
pub fn traceLen() usize { return trace_len; }
fn tracePut(s: []const u8) void {
    if (!trace_on or trace_len >= trace_buf.len) return;
    const n = @min(s.len, trace_buf.len - trace_len);
    @memcpy(trace_buf[trace_len..trace_len + n], s[0..n]);
    trace_len += n;
    if (trace_len < trace_buf.len) { trace_buf[trace_len] = '\n'; trace_len += 1; }
}
fn traceParts(p0: []const u8, p1: []const u8, p2: []const u8, p3: []const u8, p4: []const u8) void {
    if (!trace_on) return;
    var line: [192]u8 = undefined;
    var n: usize = 0;
    const parts = [5][]const u8{ p0, p1, p2, p3, p4 };
    for (parts) |p| {
        if (n + p.len + 2 >= line.len) break;
        if (n > 0) { line[n] = '|'; n += 1; }
        @memcpy(line[n..n + p.len], p);
        n += p.len;
    }
    tracePut(line[0..n]);
}
fn traceValStr(v: u32, buf: []u8) []const u8 {
    if (v == V_UNDEF) return "undefined";
    if (v == V_NULL) return "null";
    if (v == V_TRUE) return "true";
    if (v == V_FALSE) return "false";
    return toBuf(v, buf);
}
fn traceEventRead(key_h: u32, val: u32, ev_h: u32) void {
    if (!trace_on) return;
    var kb: [32]u8 = undefined;
    const kname = toBuf(key_h, &kb);
    if (!(std.mem.eql(u8, kname, "key") or std.mem.eql(u8, kname, "code") or
          std.mem.eql(u8, kname, "clientX") or std.mem.eql(u8, kname, "clientY") or
          std.mem.eql(u8, kname, "pointerId") or std.mem.eql(u8, kname, "pointerType") or
          std.mem.eql(u8, kname, "button"))) return;
    var tb: [64]u8 = undefined;
    const evtype = toBuf(getPropC(ev_h, "type"), &tb);
    var vb: [96]u8 = undefined;
    const vs = traceValStr(val, &vb);
    traceParts("READ", kname, evtype, vs, "");
}
fn traceTarget(h: u32) []const u8 {
    if (kindOf(h) == K_DOM) {
        const idh = domId(h);
        if (idh != V_UNDEF) {
            const buf = &trace_id_buf;
            return toBuf(idh, buf);
        }
        return "dom";
    }
    if (h == rd(H_GLOBALS)) return "window";
    return "target";
}
var trace_id_buf: [64]u8 = undefined;

fn mkHandle(idx: u32) u32 { return HEAP_TAG | idx; }
fn isHeap(v: u32) bool {
    if ((v & T_MASK) != HEAP_TAG) return false;
    const i = v & 0x1FFFFF;
    return i >= 16 and i < CELLS;
}
fn hIdx(v: u32) u32 { return v & 0x1FFFFF; }
fn kindOf(v: u32) u32 { if (!isHeap(v)) return 0; return rd(hIdx(v)); }
fn allocRec(kind: u32, n: u32) u32 {
    const idx = allocCells(n + 1);
    if (idx == 0) return V_NULL;
    wr(idx, kind);
    return mkHandle(idx);
}
inline fn field(v: u32, k: u32) u32 { return rd(hIdx(v) + k); }
inline fn setField(v: u32, k: u32, x: u32) void { wr(hIdx(v) + k, x); }

fn isBuiltin(v: u32) bool { return (v & T_MASK) == BUILTIN_TAG; }
fn biId(v: u32) u32 { return v & 0xFFFFF; }
fn mkB(id: u32) u32 { return BUILTIN_TAG | id; }

fn ensureInit() void {
    if (rd(H_MAGIC) == MAGIC) return;
    var i: u32 = 0;
    while (i < 96) : (i += 1) wr(i, 0);
    wr(H_MAGIC, MAGIC);
    wr(H_BUMP, HEAP_START);
    wr(H_RNG, 0x1234567);
    wr_globals_init();
    wr(H_EMPTY, newStrBytes(""));
    if (GLREAL_ON and clk_origin_set) wr(H_NOW, fb(clk_origin_f32));
}
fn wr_globals_init() void {
    const g = newPlain();
    wr(H_GLOBALS, g);
    const st = newPlain();
    wr(H_STORAGE, st);
    setPropC(st, "getItem", mkB(@intFromEnum(B.ld_get)));
    setPropC(st, "setItem", mkB(@intFromEnum(B.ld_set)));
    setPropC(st, "removeItem", mkB(@intFromEnum(B.ld_remove)));
    setPropC(st, "clear", mkB(@intFromEnum(B.ld_clear)));
    setPropC(g, "localStorage", st);
    setPropC(g, "window", g);
    setPropC(g, "globalThis", g);
    setPropC(g, "self", g);
    const doc = newPlain();
    wr(H_IF_DOC, doc);
    initDoc(doc);
    setPropC(g, "document", doc);
    const m = newPlain();
    wr(H_IF_MATH, m);
    initMath(m);
    setPropC(g, "Math", m);
    const j = newPlain();
    wr(H_IF_JSON, j);
    setPropC(j, "parse", mkB(@intFromEnum(B.json_parse)));
    setPropC(j, "stringify", mkB(@intFromEnum(B.json_stringify)));
    setPropC(g, "JSON", j);
    const con = newPlain();
    wr(H_IF_CONSOLE, con);
    setPropC(con, "log", mkB(@intFromEnum(B.console_noop)));
    setPropC(con, "warn", mkB(@intFromEnum(B.console_noop)));
    setPropC(con, "error", mkB(@intFromEnum(B.console_noop)));
    setPropC(g, "console", con);
    const perf = newPlain();
    wr(H_IF_PERF, perf);
    setPropC(perf, "now", mkB(@intFromEnum(B.perf_now)));
    setPropC(g, "performance", perf);
    const nav = newPlain();
    wr(H_IF_NAV, nav);
    setPropC(nav, "userAgent", newStrBytes("LILA/6"));
    setPropC(g, "navigator", nav);
    setPropC(g, "undefined", V_UNDEF);
    setPropC(g, "null", V_NULL);
    setPropC(g, "NaN", fb(std.math.nan(f32)));
    setPropC(g, "Infinity", fb(std.math.inf(f32)));
    setPropC(g, "innerWidth", fb(if (GLREAL_ON and live_view_on) live_w else 512.0));
    setPropC(g, "innerHeight", fb(if (GLREAL_ON and live_view_on) live_h else 384.0));
    setPropC(g, "devicePixelRatio", fb(if (GLREAL_ON and live_view_on) live_dpr else 1.0));
    setPropC(g, "parseInt", mkB(@intFromEnum(B.parseInt)));
    setPropC(g, "parseFloat", mkB(@intFromEnum(B.parseFloat)));
    setPropC(g, "isFinite", mkB(@intFromEnum(B.isFinite)));
    setPropC(g, "isNaN", mkB(@intFromEnum(B.isNaN)));
    setPropC(g, "requestAnimationFrame", mkB(@intFromEnum(B.raf)));
    setPropC(g, "setTimeout", mkB(@intFromEnum(B.setTimeout)));
    setPropC(g, "clearTimeout", mkB(@intFromEnum(B.clearTimeout)));
    setPropC(g, "addEventListener", mkB(@intFromEnum(B.global_add_listener)));
    setPropC(g, "removeEventListener", mkB(@intFromEnum(B.global_rm_listener)));
    setPropC(g, "String", mkB(@intFromEnum(B.string_fn)));
    setPropC(g, "Number", mkB(@intFromEnum(B.number_fn)));
    setPropC(g, "Boolean", mkB(@intFromEnum(B.boolean_fn)));
    setPropC(g, "Array", mkB(@intFromEnum(B.array_fn)));
    setPropC(g, "Object", mkB(@intFromEnum(B.object_fn)));
    setPropC(g, "RegExp", mkB(@intFromEnum(B.regexp_fn)));
    setPropC(g, "Set", mkB(@intFromEnum(B.set_fn)));
    setPropC(g, "Map", mkB(@intFromEnum(B.map_fn)));
    setPropC(g, "Float32Array", mkB(@intFromEnum(B.f32_fn)));
    setPropC(g, "Uint32Array", mkB(@intFromEnum(B.u32_fn)));
    setPropC(g, "Uint16Array", mkB(@intFromEnum(B.u16_fn)));
    setPropC(g, "Uint8Array", mkB(@intFromEnum(B.u8_fn)));
    setPropC(g, "AudioContext", mkB(@intFromEnum(B.audio_fn)));
    setPropC(g, "webkitAudioContext", mkB(@intFromEnum(B.audio_fn)));
    setPropC(g, "clearRect", mkB(@intFromEnum(B.noop)));
    wr(H_RAFC, newArray());
    wr(H_RAFN, newArray());
    wr(H_TIMERS, newArray());
    wr(H_EVENTS, newArray());
    wr(H_DOM_ROOT, V_NULL);
    wr(H_IF_DATASET, newPlain());
    // apply host storage seeds
    var k: u32 = 0;
    while (k < pending_seed_n) : (k += 1) {
        const kh = newStrBytes(pending_seed_k[k][0..pending_seed_len[k * 2]]);
        const vh = newStrBytes(pending_seed_v[k][0..pending_seed_len[k * 2 + 1]]);
        setProp(st, kh, vh);
    }
}
var pending_seed_k: [8][64]u8 = undefined;
var pending_seed_v: [8][64]u8 = undefined;
var pending_seed_len: [16]u8 = [_]u8{0} ** 16;
var pending_seed_n: u32 = 0;
pub fn resetSession() void {
    // A fresh cartridge starts with an empty browser session: host storage
    // seeds queued for the previous load must not leak into this one.
    pending_seed_n = 0;
    dbg_present = 0;
    dbg_calls = 0;
    dbg_last_strid = 0;
    dbg_render_budget = 0;
    gl.traceReset();
    if (GLREAL_ON) audioResetAll();
}

pub fn seedStorage(key: []const u8, val: []const u8) void {
    if (rd(H_MAGIC) == MAGIC) {
        const st = rd(H_STORAGE);
        setPropRaw(st, newStrBytes(key), newStrBytes(val));
        return;
    }
    if (pending_seed_n >= 8) return;
    const n = pending_seed_n;
    const kl = @min(key.len, 64);
    const vl = @min(val.len, 64);
    @memcpy(pending_seed_k[n][0..kl], key[0..kl]);
    @memcpy(pending_seed_v[n][0..vl], val[0..vl]);
    pending_seed_len[n * 2] = @intCast(kl);
    pending_seed_len[n * 2 + 1] = @intCast(vl);
    pending_seed_n += 1;
}

fn newPlain() u32 {
    const h = allocRec(K_OBJ, 2);
    setField(h, 1, 0); // first prop
    setField(h, 2, 0);
    return h;
}
fn newArrayCap(cap_in: u32) u32 {
    const cap = if (cap_in < 4) 4 else cap_in;
    const data = allocCells(cap);
    const h = allocRec(K_ARR, 4);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, 0); // len
    setField(h, 2, cap);
    setField(h, 3, data);
    return h;
}
fn newArray() u32 { return newArrayCap(8); }

// ---- strings ----
fn newStrBytes(bytes: []const u8) u32 {
    const nw: u32 = @intCast((bytes.len + 3) / 4);
    const idx = allocCells(@intCast(2 + nw));
    if (idx == 0) return V_NULL;
    wr(idx, K_STR);
    wr(idx + 1, @intCast(bytes.len));
    var i: u32 = 0;
    while (i < nw) : (i += 1) {
        var w: u32 = 0;
        var j: usize = 0;
        const base: usize = @as(usize, i) * 4;
        while (j < 4 and base + j < bytes.len) : (j += 1) w |= @as(u32, bytes[base + j]) << @intCast(j * 8);
        wr(idx + 2 + i, w);
    }
    return mkHandle(idx);
}
fn strLen(h: u32) u32 { return rd(hIdx(h) + 1); }
fn strByte(h: u32, i: u32) u8 {
    if (i >= strLen(h)) return 0;
    const w = rd(hIdx(h) + 2 + i / 4);
    return @intCast((w >> @intCast((i % 4) * 8)) & 0xFF);
}
fn strBytesEq(a: u32, b: []const u8) bool {
    if (kindOf(a) != K_STR) return false;
    const l = strLen(a);
    if (l != b.len) return false;
    var i: usize = 0;
    while (i < b.len) : (i += 1) if (strByte(a, @intCast(i)) != b[i]) return false;
    return true;
}
fn strEq(a: u32, b: u32) bool {
    if (kindOf(a) != K_STR or kindOf(b) != K_STR) return false;
    const l = strLen(a);
    if (l != strLen(b)) return false;
    var i: u32 = 0;
    while (i < l) : (i += 1) if (strByte(a, i) != strByte(b, i)) return false;
    return true;
}
fn keyIs(k: u32, s: []const u8) bool { return strBytesEq(k, s); }
fn toBuf(v: u32, buf: []u8) []const u8 {
    if (kindOf(v) == K_STR) {
        const n = @min(strLen(v), @as(u32, @intCast(buf.len)));
        var i: u32 = 0;
        while (i < n) : (i += 1) buf[i] = strByte(v, i);
        return buf[0..n];
    }
    if (v == V_UNDEF) { const s = "undefined"; @memcpy(buf[0..s.len], s); return buf[0..s.len]; }
    if (v == V_NULL) { const s = "null"; @memcpy(buf[0..s.len], s); return buf[0..s.len]; }
    if (v == V_TRUE) { const s = "true"; @memcpy(buf[0..s.len], s); return buf[0..s.len]; }
    if (v == V_FALSE) { const s = "false"; @memcpy(buf[0..s.len], s); return buf[0..s.len]; }
    if (kindOf(v) == K_INT) {
        const x = int64Of(v);
        return std.fmt.bufPrint(buf, "{d}", .{x}) catch "";
    }
    const f = numOf(v);
    if (f == @floor(f) and @abs(f) < 1.0e15) {
        const iv: i64 = @intFromFloat(f);
        return std.fmt.bufPrint(buf, "{d}", .{iv}) catch "";
    }
    return std.fmt.bufPrint(buf, "{d}", .{f}) catch "";
}
fn newStrFromVal(v: u32) u32 {
    if (kindOf(v) == K_STR) return v;
    var buf: [64]u8 = undefined;
    const s = toBuf(v, &buf);
    return newStrBytes(s);
}
fn strEqVal(v: u32, s: []const u8) bool {
    var buf: [64]u8 = undefined;
    const b = toBuf(v, &buf);
    return std.mem.eql(u8, b, s);
}
fn newStrConcat(a: u32, b: u32) u32 {
    const la = strLen(a);
    const lb = strLen(b);
    const idx = allocCells(2 + (la + lb + 3) / 4);
    if (idx == 0) return V_NULL;
    wr(idx, K_STR);
    wr(idx + 1, la + lb);
    var i: u32 = 0;
    while (i < la) : (i += 1) {
        const wi = idx + 2 + i / 4;
        wr(wi, rd(wi) | (@as(u32, strByte(a, i)) << @intCast((i % 4) * 8)));
    }
    i = 0;
    while (i < lb) : (i += 1) {
        const pos = la + i;
        const wi = idx + 2 + pos / 4;
        wr(wi, rd(wi) | (@as(u32, strByte(b, i)) << @intCast((pos % 4) * 8)));
    }
    return mkHandle(idx);
}
fn staticStr(id: u32) u32 {
    if (id == 0 or id >= MAX_STRS) return V_UNDEF;
    return rd(STRTAB + id);
}
fn staticStrI(v: i64) u32 {
    if (v <= 0 or v >= MAX_STRS) return V_UNDEF;
    return rd(STRTAB + @as(u32, @intCast(v)));
}
fn staticStrBytes(id: u32) u32 { return staticStr(id); }
fn internStatic(id: u32, bytes: []const u8) void {
    if (id == 0 or id >= MAX_STRS) return;
    const h = newStrBytes(bytes);
    wr(STRTAB + id, h);
    if (id >= rd(H_STRN)) wr(H_STRN, id + 1);
}

// ---- numbers / ints ----
fn int64Of(v: u32) i64 {
    const idx = hIdx(v);
    return @bitCast((@as(u64, rd(idx + 2)) << 32) | @as(u64, rd(idx + 1)));
}
fn mkInt64(x: i64) u32 {
    if (x > -16777216 and x < 16777216) {
        const f: f32 = @floatFromInt(x);
        const back: i64 = @intFromFloat(f);
        if (back == x) return fb(f);
    }
    const idx = allocCells(3);
    if (idx == 0) return fb(@floatFromInt(x));
    wr(idx, K_INT);
    const u: u64 = @bitCast(x);
    wr(idx + 1, @truncate(u));
    wr(idx + 2, @truncate(u >> 32));
    return mkHandle(idx);
}
fn numOf(v: u32) f32 {
    if (v == V_UNDEF) return std.math.nan(f32);
    if (v == V_NULL) return 0;
    if (v == V_TRUE) return 1;
    if (v == V_FALSE) return 0;
    if (kindOf(v) == K_INT) return @floatFromInt(int64Of(v));
    if (kindOf(v) == K_STR) {
        var buf: [64]u8 = undefined;
        const s = toBuf(v, &buf);
        if (s.len == 0) return 0;
        var i: usize = 0;
        while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) : (i += 1) {}
        var neg = false;
        if (i < s.len and (s[i] == '-' or s[i] == '+')) { neg = s[i] == '-'; i += 1; }
        if (i + 1 < s.len and s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
            i += 2;
            var hacc: f64 = 0; var hsaw = false;
            while (i < s.len) : (i += 1) {
                const ch = s[i];
                var d: i64 = -1;
                if (ch >= '0' and ch <= '9') d = ch - '0' else if (ch >= 'a' and ch <= 'f') d = ch - 'a' + 10 else if (ch >= 'A' and ch <= 'F') d = ch - 'A' + 10;
                if (d < 0) break;
                hacc = hacc * 16 + @as(f64, @floatFromInt(d)); hsaw = true;
            }
            if (!hsaw) return std.math.nan(f32);
            return @floatCast(@as(f64, if (neg) -hacc else hacc));
        }
        var acc: f64 = 0;
        var saw = false;
        var frac: f64 = 0;
        var scale: f64 = 1;
        var infrac = false;
        while (i < s.len) : (i += 1) {
            const ch = s[i];
            if (ch >= '0' and ch <= '9') {
                saw = true;
                if (infrac) { frac = frac * 10 + @as(f64, @floatFromInt(ch - '0')); scale *= 10; }
                else acc = acc * 10 + @as(f64, @floatFromInt(ch - '0'));
            } else if (ch == '.' and !infrac) { infrac = true; } else break;
        }
        if (!saw) return std.math.nan(f32);
        var r = acc + frac / scale;
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            i += 1; var eneg = false;
            if (i < s.len and (s[i] == '-' or s[i] == '+')) { eneg = s[i] == '-'; i += 1; }
            var exp: u32 = 0; var esaw = false;
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) { exp = exp * 10 + (s[i] - '0'); esaw = true; if (exp > 300) exp = 300; }
            if (esaw) { var k: u32 = 0; while (k < exp) : (k += 1) { if (eneg) r /= 10.0 else r *= 10.0; } }
        }
        return @floatCast(@as(f64, if (neg) -r else r));
    }
    if (v == V_NAN) return std.math.nan(f32);
    return bf(v);
}
fn truthy(v: u32) bool {
    if (v == V_UNDEF or v == V_NULL or v == V_FALSE) return false;
    if (v == V_TRUE) return true;
    // Builtin function values (window.AudioContext, ...) are JS functions,
    // so they are truthy; without this `const Ctor = window.AudioContext || ...;
    // if (!Ctor) return;` returns early and audio never starts.
    if (isBuiltin(v)) return true;
    if (kindOf(v) == K_INT) return int64Of(v) != 0;
    if (kindOf(v) == K_STR) return strLen(v) != 0;
    if (isHeap(v)) return true;
    const f = bf(v);
    return f != 0 and f == f;
}
fn toI32(v: u32) i32 {
    if (kindOf(v) == K_INT) return @truncate(int64Of(v));
    const f = numOf(v);
    if (f != f or f == 0) return 0;
    const t = std.math.trunc(@as(f64, f));
    const m = @mod(t, 4294967296.0);
    const u: u32 = @intFromFloat(m);
    return @bitCast(u);
}
fn toU32(v: u32) u32 { return @bitCast(toI32(v)); }
fn toI64(v: u32) i64 {
    if (kindOf(v) == K_INT) return int64Of(v);
    const f = numOf(v);
    if (f != f) return 0;
    const t = std.math.trunc(@as(f64, f));
    if (t >= 9.0e18) return std.math.maxInt(i64);
    if (t <= -9.0e18) return std.math.minInt(i64);
    return @intFromFloat(t);
}

// ---- props ----
fn findProp(head: u32, key_h: u32) u32 {
    var p = head;
    var guard: u32 = 0;
    while (p != 0 and guard < 4096) : (guard += 1) {
        if (strEq(rd(p + 1), key_h)) return p;
        p = rd(p);
    }
    return 0;
}
fn setPropRaw(h: u32, key_h: u32, val: u32) void {
    const idx = hIdx(h);
    const kind = rd(idx);
    if (kind == K_ARR or kind == K_TYPED or kind == K_OBJ or kind == K_CLOSURE) {
        const slot: u32 = if (kind == K_ARR) 4 else if (kind == K_TYPED) 4 else 2;
        var head = rd(idx + slot);
        const found = findProp(head, key_h);
        if (found != 0) { wr(found + 2, val); return; }
        const p = allocCells(3);
        if (p == 0) return;
        wr(p, head);
        wr(p + 1, key_h);
        wr(p + 2, val);
        wr(idx + slot, p);
        _ = &head;
        return;
    }
    if (kind == K_STYLE) {
        const head = rd(idx + 2);
        const found = findProp(head, key_h);
        if (found != 0) { wr(found + 2, val); return; }
        const p = allocCells(3);
        if (p == 0) return;
        wr(p, head); wr(p + 1, key_h); wr(p + 2, val);
        wr(idx + 2, p);
        return;
    }
    if (kind == K_DOM) {
        const head = rd(idx + 5);
        const found = findProp(head, key_h);
        if (found != 0) { wr(found + 2, val); return; }
        const p = allocCells(3);
        if (p == 0) return;
        wr(p, head); wr(p + 1, key_h); wr(p + 2, val);
        wr(idx + 5, p);
        return;
    }
}
fn setPropC(h: u32, name: []const u8, val: u32) void {
    setPropName(h, name, val);
}
fn getPropHead(head: u32, key_h: u32) ?u32 {
    var p = head;
    var guard: u32 = 0;
    while (p != 0 and guard < 4096) : (guard += 1) {
        if (strEq(rd(p + 1), key_h)) return rd(p + 2);
        p = rd(p);
    }
    return null;
}
fn findPropName(head: u32, name: []const u8) u32 {
    var p = head;
    var guard: u32 = 0;
    while (p != 0 and guard < 4096) : (guard += 1) {
        if (strBytesEq(rd(p + 1), name)) return p;
        p = rd(p);
    }
    return 0;
}
fn getPropName(head: u32, name: []const u8) ?u32 {
    const p = findPropName(head, name);
    if (p == 0) return null;
    return rd(p + 2);
}
fn setPropName(h: u32, name: []const u8, val: u32) void {
    const idx = hIdx(h);
    const kind = rd(idx);
    const slot: u32 = if (kind == K_ARR or kind == K_TYPED) 4 else if (kind == K_OBJ or kind == K_CLOSURE) 2 else if (kind == K_STYLE) 2 else if (kind == K_DOM) 5 else return;
    var head = rd(idx + slot);
    const found = findPropName(head, name);
    if (found != 0) { wr(found + 2, val); return; }
    const p = allocCells(3);
    if (p == 0) return;
    wr(p, head);
    wr(p + 1, newStrBytes(name));
    wr(p + 2, val);
    wr(idx + slot, p);
    head = p;
    _ = &head;
}
fn propHead(h: u32) u32 {
    const idx = hIdx(h);
    return switch (rd(idx)) {
        K_ARR, K_TYPED => rd(idx + 4),
        K_OBJ, K_CLOSURE => rd(idx + 2),
        K_STYLE => rd(idx + 2),
        K_DOM => rd(idx + 5),
        else => 0,
    };
}
fn getPropC(h: u32, name: []const u8) u32 {
    if (getPropName(propHead(h), name)) |v| return v;
    return V_UNDEF;
}
fn getProp(h: u32, key_h: u32) u32 {
    if (!isHeap(h)) {
        if (isBuiltin(h)) {
            const bid = biId(h);
            if (bid == @intFromEnum(B.object_fn)) {
                if (keyIs(key_h, "assign")) return mkB(@intFromEnum(B.obj_assign));
                if (keyIs(key_h, "keys")) return mkB(@intFromEnum(B.obj_keys));
                if (keyIs(key_h, "values")) return mkB(@intFromEnum(B.obj_values));
                if (keyIs(key_h, "entries")) return mkB(@intFromEnum(B.obj_entries));
                if (keyIs(key_h, "freeze") or keyIs(key_h, "seal")) return mkB(@intFromEnum(B.noop));
                if (keyIs(key_h, "create")) return mkB(@intFromEnum(B.object_fn));
                return V_UNDEF;
            }
            if (bid == @intFromEnum(B.array_fn)) {
                if (keyIs(key_h, "isArray")) return mkB(@intFromEnum(B.arr_isArray));
                if (keyIs(key_h, "from")) return mkB(@intFromEnum(B.arr_from));
                return V_UNDEF;
            }
            if (bid == @intFromEnum(B.string_fn)) {
                if (keyIs(key_h, "fromCharCode")) return mkB(@intFromEnum(B.string_fromCharCode));
                return V_UNDEF;
            }
            if (bid == @intFromEnum(B.number_fn)) {
                if (keyIs(key_h, "isFinite")) return mkB(@intFromEnum(B.number_isFinite));
                if (keyIs(key_h, "isNaN")) return mkB(@intFromEnum(B.number_isNaN));
                return V_UNDEF;
            }
            return V_UNDEF;
        }
        if (keyIs(key_h, "toFixed")) return mkB(@intFromEnum(B.number_toFixed));
        if (keyIs(key_h, "toString")) return mkB(@intFromEnum(B.number_toString));
        if (keyIs(key_h, "valueOf")) return mkB(@intFromEnum(B.number_toString));
        if (keyIs(key_h, "isFinite")) return mkB(@intFromEnum(B.number_isFinite));
        if (keyIs(key_h, "isNaN")) return mkB(@intFromEnum(B.number_isNaN));
        return V_UNDEF;
    }
    const idx = hIdx(h);
    const k = rd(idx);
    if (k == K_OBJ) {
        if (getPropHead(rd(idx + 2), key_h)) |v| {
            if (trace_on and getPropName(rd(idx + 2), "__lila_ev") != null) traceEventRead(key_h, v, h);
            return v;
        }
        if (h == rd(H_GLOBALS)) return globalExtra(key_h);
        if (h == rd(H_IF_MATH)) {
            // Slice 4: new standard Math builtins resolve lazily so existing
            // programs keep their exact startup heap layout and state hashes.
            if (keyIs(key_h, "imul")) return mkB(@intFromEnum(B.math_imul));
            if (keyIs(key_h, "clz32")) return mkB(@intFromEnum(B.math_clz32));
            if (keyIs(key_h, "fround")) return mkB(@intFromEnum(B.math_fround));
            if (keyIs(key_h, "trunc")) return mkB(@intFromEnum(B.math_trunc));
        }
        return V_UNDEF;
    }
    if (k == K_STR) {
        if (keyIs(key_h, "length")) return fb(@floatFromInt(strLen(h)));
        return builtinForString(key_h);
    }
    if (k == K_ARR) {
        if (keyIs(key_h, "length")) return fb(@floatFromInt(rd(idx + 1)));
        if (getPropHead(rd(idx + 4), key_h)) |v| return v;
        return builtinForArray(key_h);
    }
    if (k == K_TYPED) {
        if (keyIs(key_h, "length")) return fb(@floatFromInt(rd(idx + 2)));
        if (getPropHead(rd(idx + 4), key_h)) |v| return v;
        return builtinForTyped(key_h);
    }
    if (k == K_SET) {
        if (keyIs(key_h, "size")) return fb(@floatFromInt(rd(idx + 1)));
        return builtinForSet(key_h);
    }
    if (k == K_MAP) {
        if (keyIs(key_h, "size")) return fb(@floatFromInt(rd(idx + 1)));
        return builtinForMap(key_h);
    }
    if (k == K_DOM) return getPropDom(h, key_h);
    if (k == K_STYLE) {
        if (getPropHead(rd(idx + 2), key_h)) |v| return v;
        return builtinForStyle(key_h);
    }
    if (k == K_IFACE) {
        const t = rd(idx + 1);
        if (t == 1) return builtinForClassList(key_h);
        return V_UNDEF;
    }
    if (k == K_REGEXP) {
        if (keyIs(key_h, "source")) return rd(idx + 1);
        if (keyIs(key_h, "flags")) return rd(idx + 2);
        if (keyIs(key_h, "global")) return if (strBytesEq(rd(idx + 2), "g")) V_TRUE else V_FALSE;
        if (keyIs(key_h, "test")) return mkB(@intFromEnum(B.re_test));
        if (keyIs(key_h, "exec")) return mkB(@intFromEnum(B.re_exec));
        return V_UNDEF;
    }
    if (k == K_CLOSURE) {
        if (keyIs(key_h, "length")) return fb(0);
        return V_UNDEF;
    }
    return V_UNDEF;
}
fn setProp(h: u32, key_h: u32, val: u32) void {
    if (!isHeap(h)) return;
    if (GLREAL_ON) audioOnSetProp(h, key_h, val);
    const idx = hIdx(h);
    const k = rd(idx);
    if (k == K_DOM) {
        if (keyIs(key_h, "textContent") or keyIs(key_h, "innerText")) { domSetText(h, val); return; }
        if (keyIs(key_h, "innerHTML")) {
            if (strBytesEq(val, "")) {
                const ch = rd(idx + 4);
                if (kindOf(ch) == K_ARR) setField(ch, 1, 0);
                setField(h, 6, newStrBytes(""));
            } else setField(h, 6, newStrFromVal(val));
            return;
        }
        if (keyIs(key_h, "className")) {
            setPropRaw(h, key_h, newStrFromVal(val));
            return;
        }
    }
    if (k == K_ARR and keyIs(key_h, "length")) {
        const n: u32 = @intCast(@max(0, toI32(val)));
        const cap = rd(idx + 2);
        if (n > cap) {
            const nd = allocCells(n + 4);
            if (nd == 0) return;
            const od = rd(idx + 3);
            var i: u32 = 0;
            while (i < rd(idx + 1)) : (i += 1) wr(nd + i, rd(od + i));
            setField(h, 3, nd);
            setField(h, 2, n + 4);
        }
        setField(h, 1, n);
        return;
    }
    setPropRaw(h, key_h, val);
}
fn globalExtra(key_h: u32) u32 {
    if (keyIs(key_h, "window") or keyIs(key_h, "globalThis") or keyIs(key_h, "self")) return rd(H_GLOBALS);
    if (keyIs(key_h, "document")) return rd(H_IF_DOC);
    if (keyIs(key_h, "innerWidth")) return fb(512.0);
    if (keyIs(key_h, "innerHeight")) return fb(384.0);
    if (keyIs(key_h, "devicePixelRatio")) return fb(1.0);
    // Slice 5: liblila_sim resolves lazily so carts that never use it keep the
    // exact startup heap layout and golden state hashes. The cached property
    // lives in the heap, so snapshots restore it with the rest of the state.
    if (keyIs(key_h, "liblila_sim")) {
        const g = rd(H_GLOBALS);
        const simo = newPlain();
        setPropC(simo, "gridCircle", mkB(@intFromEnum(B.sim_grid_circle)));
        setPropC(simo, "gridBox", mkB(@intFromEnum(B.sim_grid_box)));
        setPropC(simo, "astar", mkB(@intFromEnum(B.sim_astar)));
        setPropC(g, "liblila_sim", simo);
        return simo;
    }
    return V_UNDEF;
}

const B = enum(u32) {
    noop = 1, console_noop, math_abs, math_floor, math_ceil, math_round, math_min, math_max,
    math_sin, math_cos, math_tan, math_sqrt, math_hypot, math_exp, math_log, math_pow,
    math_atan2, math_sign, math_random, parseInt, parseFloat, isFinite, isNaN, raf, setTimeout,
    clearTimeout, global_add_listener, global_rm_listener, string_fn, number_fn, boolean_fn,
    array_fn, object_fn, regexp_fn, set_fn, map_fn, f32_fn, u32_fn, u16_fn, u8_fn, audio_fn,
    ld_get, ld_set, ld_remove, ld_clear, json_parse, json_stringify, perf_now,
    doc_get_by_id, doc_create, doc_query_all, doc_query, doc_create_text, doc_add_listener,
    doc_rm_listener, envelope, point, roundrect, fill, stroke, fillRect, strokeRect, fillText,
    beginPath, arc, clearRect2, save, restore, translate, scale, rotate, createLinearGradient,
    createRadialGradient, addColorStop, measureText,
    el_append_child, el_append, el_remove, el_prepend, el_add_listener, el_rm_listener, el_click,
    el_focus, el_select, el_get_context, el_closest, el_query, el_query_all, el_contains,
    el_set_attr, el_get_attr, el_remove_child, el_insert_before,
    cl_add, cl_remove, cl_toggle, cl_contains, cl_replace,
    st_set_property, st_get_property, st_remove_property,
    str_charAt, str_charCodeAt, str_slice, str_substring, str_substr, str_indexOf, str_lastIndexOf,
    str_includes, str_startsWith, str_endsWith, str_toLowerCase, str_toUpperCase, str_trim,
    str_trimStart, str_trimEnd, str_split, str_replace, str_replaceAll, str_concat, str_padStart,
    str_padEnd, str_repeat, str_at, str_toString, str_match,
    arr_push, arr_pop, arr_shift, arr_unshift, arr_slice, arr_splice, arr_indexOf, arr_lastIndexOf,
    arr_includes, arr_join, arr_map, arr_filter, arr_forEach, arr_some, arr_every, arr_find,
    arr_findIndex, arr_reverse, arr_sort, arr_concat, arr_fill, arr_at, arr_values, arr_reduce,
    arr_from, arr_isArray,
    ta_set, ta_subarray, ta_fill, ta_slice,
    set_add, set_has, set_delete, set_clear, set_forEach, set_values, set_keys, set_entries,
    map_set, map_get, map_has, map_delete, map_clear, map_forEach, map_values, map_keys, map_entries,
    ev_prevent, ev_stop,
    gl_create_shader, gl_shader_source, gl_compile_shader, gl_get_shader_param, gl_get_shader_log,
    gl_create_program, gl_attach_shader, gl_link_program, gl_get_program_param, gl_get_program_log,
    gl_use_program, gl_get_attrib_loc, gl_get_uniform_loc, gl_enable_attrib, gl_vertex_attrib,
    gl_create_buffer, gl_bind_buffer, gl_buffer_data, gl_uniform_mat4, gl_uniform3f, gl_uniform3fv,
    gl_uniform4fv, gl_uniform2f, gl_uniform1f, gl_uniform1i, gl_clear_color, gl_clear, gl_enable,
    gl_disable, gl_viewport, gl_draw_elements, gl_draw_arrays, gl_present,
    au_create_gain, au_create_osc, au_create_biquad, au_create_bufsrc, au_create_buffer, au_resume,
    au_close, au_connect, au_disconnect, au_start, au_stop, au_set_value, au_linear_ramp,
    au_exp_ramp, au_set_target, au_get_channel,
    obj_keys, obj_values, obj_assign, obj_entries, object_toString, array_from,
    re_test, re_exec, number_isFinite, number_isNaN, number_toFixed, number_toString, string_fromCharCode,
    math_imul, math_clz32, math_fround, math_trunc,
    sim_grid_circle, sim_grid_box, sim_astar,
};

fn builtinForString(k: u32) u32 {
    const map = .{
        .{ "charAt", B.str_charAt }, .{ "charCodeAt", B.str_charCodeAt }, .{ "slice", B.str_slice },
        .{ "substring", B.str_substring }, .{ "substr", B.str_substr }, .{ "indexOf", B.str_indexOf },
        .{ "lastIndexOf", B.str_lastIndexOf }, .{ "includes", B.str_includes }, .{ "startsWith", B.str_startsWith },
        .{ "endsWith", B.str_endsWith }, .{ "toLowerCase", B.str_toLowerCase }, .{ "toUpperCase", B.str_toUpperCase },
        .{ "trim", B.str_trim }, .{ "trimStart", B.str_trimStart }, .{ "trimEnd", B.str_trimEnd },
        .{ "split", B.str_split }, .{ "replace", B.str_replace }, .{ "replaceAll", B.str_replaceAll },
        .{ "concat", B.str_concat }, .{ "padStart", B.str_padStart }, .{ "padEnd", B.str_padEnd },
        .{ "repeat", B.str_repeat }, .{ "at", B.str_at }, .{ "toString", B.str_toString },
        .{ "valueOf", B.str_toString }, .{ "match", B.str_match },
    };
    inline for (map) |e| if (keyIs(k, e[0])) return mkB(@intFromEnum(e[1]));
    return V_UNDEF;
}
fn builtinForArray(k: u32) u32 {
    const map = .{
        .{ "push", B.arr_push }, .{ "pop", B.arr_pop }, .{ "shift", B.arr_shift },
        .{ "unshift", B.arr_unshift }, .{ "slice", B.arr_slice }, .{ "splice", B.arr_splice },
        .{ "indexOf", B.arr_indexOf }, .{ "lastIndexOf", B.arr_lastIndexOf }, .{ "includes", B.arr_includes },
        .{ "join", B.arr_join }, .{ "map", B.arr_map }, .{ "filter", B.arr_filter },
        .{ "forEach", B.arr_forEach }, .{ "some", B.arr_some }, .{ "every", B.arr_every },
        .{ "find", B.arr_find }, .{ "findIndex", B.arr_findIndex }, .{ "reverse", B.arr_reverse },
        .{ "sort", B.arr_sort }, .{ "concat", B.arr_concat }, .{ "fill", B.arr_fill },
        .{ "at", B.arr_at }, .{ "values", B.arr_values }, .{ "reduce", B.arr_reduce },
        .{ "toString", B.str_toString },
    };
    inline for (map) |e| if (keyIs(k, e[0])) return mkB(@intFromEnum(e[1]));
    if (keyIs(k, "forEach")) return mkB(@intFromEnum(B.arr_forEach));
    return V_UNDEF;
}
fn builtinForTyped(k: u32) u32 {
    if (keyIs(k, "set")) return mkB(@intFromEnum(B.ta_set));
    if (keyIs(k, "subarray")) return mkB(@intFromEnum(B.ta_subarray));
    if (keyIs(k, "fill")) return mkB(@intFromEnum(B.ta_fill));
    if (keyIs(k, "slice")) return mkB(@intFromEnum(B.ta_slice));
    if (keyIs(k, "join")) return mkB(@intFromEnum(B.arr_join));
    if (keyIs(k, "forEach")) return mkB(@intFromEnum(B.arr_forEach));
    return V_UNDEF;
}
fn builtinForSet(k: u32) u32 {
    const map = .{ .{ "add", B.set_add }, .{ "has", B.set_has }, .{ "delete", B.set_delete }, .{ "clear", B.set_clear }, .{ "forEach", B.set_forEach }, .{ "values", B.set_values }, .{ "keys", B.set_keys }, .{ "entries", B.set_entries } };
    inline for (map) |e| if (keyIs(k, e[0])) return mkB(@intFromEnum(e[1]));
    return V_UNDEF;
}
fn builtinForMap(k: u32) u32 {
    const map = .{ .{ "set", B.map_set }, .{ "get", B.map_get }, .{ "has", B.map_has }, .{ "delete", B.map_delete }, .{ "clear", B.map_clear }, .{ "forEach", B.map_forEach }, .{ "values", B.map_values }, .{ "keys", B.map_keys }, .{ "entries", B.map_entries } };
    inline for (map) |e| if (keyIs(k, e[0])) return mkB(@intFromEnum(e[1]));
    return V_UNDEF;
}
fn builtinForStyle(k: u32) u32 {
    if (keyIs(k, "setProperty")) return mkB(@intFromEnum(B.st_set_property));
    if (keyIs(k, "getPropertyValue")) return mkB(@intFromEnum(B.st_get_property));
    if (keyIs(k, "removeProperty")) return mkB(@intFromEnum(B.st_remove_property));
    return V_UNDEF;
}
fn builtinForClassList(k: u32) u32 {
    if (keyIs(k, "add")) return mkB(@intFromEnum(B.cl_add));
    if (keyIs(k, "remove")) return mkB(@intFromEnum(B.cl_remove));
    if (keyIs(k, "toggle")) return mkB(@intFromEnum(B.cl_toggle));
    if (keyIs(k, "contains")) return mkB(@intFromEnum(B.cl_contains));
    if (keyIs(k, "replace")) return mkB(@intFromEnum(B.cl_replace));
    return V_UNDEF;
}

// ---- arrays / typed / set / map ----
fn arrLen(a: u32) u32 { if (kindOf(a) != K_ARR) return 0; return field(a, 1); }
fn arrGet(a: u32, i: u32) u32 {
    if (kindOf(a) != K_ARR) return V_UNDEF;
    if (i >= field(a, 1)) return V_UNDEF;
    return rd(field(a, 3) + i);
}
fn arrSet(a: u32, i: u32, v: u32) void {
    if (kindOf(a) != K_ARR) return;
    const len = field(a, 1);
    if (i >= field(a, 2)) {
        var cap = field(a, 2);
        while (cap <= i) cap = cap * 2 + 4;
        const nd = allocCells(cap);
        if (nd == 0) return;
        const od = field(a, 3);
        var k: u32 = 0;
        while (k < len) : (k += 1) wr(nd + k, rd(od + k));
        setField(a, 3, nd);
        setField(a, 2, cap);
    }
    wr(field(a, 3) + i, v);
    if (i >= len) setField(a, 1, i + 1);
}
fn arrPush(a: u32, v: u32) u32 {
    const len = field(a, 1);
    arrSet(a, len, v);
    return fb(@floatFromInt(field(a, 1)));
}
fn newEnv(n: u32) u32 {
    const h = allocRec(K_ENV, 1 + n);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, n);
    return h;
}
fn envGet(h: u32, i: u32) u32 {
    if (kindOf(h) != K_ENV or i >= field(h, 1)) return V_UNDEF;
    return field(h, 2 + i);
}
fn envSet(h: u32, i: u32, v: u32) void {
    if (kindOf(h) != K_ENV or i >= field(h, 1)) return;
    setField(h, 2 + i, v);
}
fn newSet() u32 {
    const data = allocCells(8);
    const h = allocRec(K_SET, 4);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, 0); setField(h, 2, 8); setField(h, 3, data); setField(h, 4, 0);
    return h;
}
fn setHas(s: u32, v: u32) bool {
    const n = field(s, 1);
    var i: u32 = 0;
    while (i < n) : (i += 1) if (valEq(rd(field(s, 3) + i), v, true)) return true;
    return false;
}
fn setAdd(s: u32, v: u32) u32 {
    if (setHas(s, v)) return s;
    const n = field(s, 1);
    const cap = field(s, 2);
    if (n >= cap) {
        const nd = allocCells(cap * 2 + 4);
        if (nd == 0) return s;
        var i: u32 = 0;
        while (i < n) : (i += 1) wr(nd + i, rd(field(s, 3) + i));
        setField(s, 3, nd); setField(s, 2, cap * 2 + 4);
    }
    wr(field(s, 3) + n, v); setField(s, 1, n + 1);
    return s;
}
fn newMap() u32 {
    const data = allocCells(16);
    const h = allocRec(K_MAP, 4);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, 0); setField(h, 2, 8); setField(h, 3, data); setField(h, 4, 0);
    return h;
}
fn mapFind(m: u32, k: u32) i32 {
    const n = field(m, 1);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (valEq(rd(field(m, 3) + i * 2), k, true)) return @intCast(i);
    }
    return -1;
}
fn mapSet(m: u32, k: u32, v: u32) u32 {
    const fnd = mapFind(m, k);
    if (fnd >= 0) { wr(field(m, 3) + @as(u32, @intCast(fnd)) * 2 + 1, v); return m; }
    const n = field(m, 1);
    const cap = field(m, 2);
    if (n >= cap) {
        const nd = allocCells(cap * 4 + 16);
        if (nd == 0) return m;
        var i: u32 = 0;
        while (i < n * 2) : (i += 1) wr(nd + i, rd(field(m, 3) + i));
        setField(m, 3, nd); setField(m, 2, cap * 2 + 8);
    }
    const base = field(m, 3) + n * 2;
    wr(base, k); wr(base + 1, v); setField(m, 1, n + 1);
    return m;
}
fn newTyped(tkind: u32, len: u32) u32 {
    const data = allocCells(len + 4);
    const h = allocRec(K_TYPED, 4);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, tkind); setField(h, 2, len); setField(h, 3, data); setField(h, 4, 0);
    return h;
}
fn typedGet(h: u32, i: u32) u32 {
    if (kindOf(h) != K_TYPED) return V_UNDEF;
    if (i >= field(h, 2)) return V_UNDEF;
    const tk = field(h, 1);
    const raw = rd(field(h, 3) + i);
    return switch (tk) {
        0 => fb(@as(f32, @bitCast(raw))),
        1 => mkInt64(raw),
        2 => mkInt64(raw & 0xFFFF),
        else => mkInt64(raw & 0xFF),
    };
}
fn typedSet(h: u32, i: u32, v: u32) void {
    if (kindOf(h) != K_TYPED) return;
    if (i >= field(h, 2)) return;
    const tk = field(h, 1);
    const d = field(h, 3);
    switch (tk) {
        0 => wr(d + i, fb(numOf(v))),
        1 => wr(d + i, toU32(v)),
        2 => wr(d + i, toU32(v) & 0xFFFF),
        else => wr(d + i, toU32(v) & 0xFF),
    }
}
fn valEq(a: u32, b: u32, strict: bool) bool {
    if (a == b) {
        if (a == V_NAN) return false;
        if (a == V_UNDEF or a == V_NULL or a == V_TRUE or a == V_FALSE) return true;
        if (!isHeap(a)) return !(bf(a) != bf(a));
        return true;
    }
    if (kindOf(a) == K_INT or kindOf(b) == K_INT) return toI64(a) == toI64(b);
    const ak = kindOf(a); const bk = kindOf(b);
    if (strict) {
        if (ak == K_STR and bk == K_STR) return strEq(a, b);
        if (ak == K_STR or bk == K_STR) return false;
        if (isHeap(a) or isHeap(b)) return false;
        if (a == V_NAN or b == V_NAN) return false;
        return bf(a) == bf(b);
    }
    if ((a == V_UNDEF or a == V_NULL) and (b == V_UNDEF or b == V_NULL)) return true;
    if (ak == K_STR and bk == K_STR) return strEq(a, b);
    if ((ak == K_STR or bk == K_STR) and (ak == K_OBJ or ak == K_ARR or bk == K_OBJ or bk == K_ARR)) return false;
    const an = numOf(a); const bn = numOf(b);
    return an == bn and !(an != an);
}

fn initMath(m: u32) void {
    setPropC(m, "PI", fb(std.math.pi));
    setPropC(m, "SQRT1_2", fb(std.math.sqrt1_2));
    setPropC(m, "SQRT2", fb(std.math.sqrt2));
    setPropC(m, "E", fb(std.math.e));
    const map = .{
        .{ "abs", B.math_abs }, .{ "floor", B.math_floor }, .{ "ceil", B.math_ceil },
        .{ "round", B.math_round }, .{ "min", B.math_min }, .{ "max", B.math_max },
        .{ "sin", B.math_sin }, .{ "cos", B.math_cos }, .{ "tan", B.math_tan },
        .{ "sqrt", B.math_sqrt }, .{ "hypot", B.math_hypot }, .{ "exp", B.math_exp },
        .{ "log", B.math_log }, .{ "pow", B.math_pow }, .{ "atan2", B.math_atan2 },
        .{ "sign", B.math_sign }, .{ "random", B.math_random },
    };
    inline for (map) |e| setPropC(m, e[0], mkB(@intFromEnum(e[1])));
}
fn initDoc(doc: u32) void {
    setPropC(doc, "getElementById", mkB(@intFromEnum(B.doc_get_by_id)));
    setPropC(doc, "createElement", mkB(@intFromEnum(B.doc_create)));
    setPropC(doc, "createTextNode", mkB(@intFromEnum(B.doc_create_text)));
    setPropC(doc, "querySelectorAll", mkB(@intFromEnum(B.doc_query_all)));
    setPropC(doc, "querySelector", mkB(@intFromEnum(B.doc_query)));
    setPropC(doc, "addEventListener", mkB(@intFromEnum(B.doc_add_listener)));
    setPropC(doc, "removeEventListener", mkB(@intFromEnum(B.doc_rm_listener)));
    setPropC(doc, "execCommand", mkB(@intFromEnum(B.noop)));
    setPropC(doc, "hidden", V_FALSE);
    setPropC(doc, "body", newPlain());
}

// ---- DOM elements ----
fn newDom(tag_h: u32, id_h: u32) u32 {
    const child = newArray();
    const h = allocRec(K_DOM, 10);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, tag_h);
    setField(h, 2, id_h);
    setField(h, 3, V_NULL); // parent
    setField(h, 4, child);
    setField(h, 5, 0); // props
    setField(h, 6, newStrBytes("")); // text
    setField(h, 7, newStyleObject(h)); // style
    setField(h, 8, newIface(1, h)); // classList
    setField(h, 9, newArray()); // listeners pairs
    return h;
}
fn newStyleObject(owner: u32) u32 {
    const h = allocRec(K_STYLE, 2);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, owner);
    setField(h, 2, 0);
    return h;
}
fn newIface(iface_type: u32, owner: u32) u32 {
    const h = allocRec(K_IFACE, 2);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, iface_type);
    setField(h, 2, owner);
    return h;
}
fn domTagname(h: u32) u32 {
    if (kindOf(h) != K_DOM) return newStrBytes("div");
    return field(h, 1);
}
fn domId(h: u32) u32 {
    if (kindOf(h) != K_DOM) return V_UNDEF;
    const idh = field(h, 2);
    if (idh != V_UNDEF and kindOf(idh) == K_STR) return idh;
    return V_UNDEF;
}
fn domSetText(h: u32, v: u32) void {
    if (kindOf(h) != K_DOM) return;
    setField(h, 6, newStrFromVal(v));
}
fn domText(h: u32) u32 {
    if (kindOf(h) != K_DOM) return rd(H_EMPTY);
    const t = field(h, 6);
    if (kindOf(t) == K_STR) return t;
    return rd(H_EMPTY);
}
fn domClass(h: u32) u32 {
    if (kindOf(h) != K_DOM) return rd(H_EMPTY);
    if (getPropName(rd(hIdx(h) + 5), "className")) |v| return if (kindOf(v) == K_STR) v else rd(H_EMPTY);
    return rd(H_EMPTY);
}
fn domHasClass(h: u32, cls: []const u8) bool {
    if (kindOf(h) != K_DOM) return false;
    const cv = getPropName(rd(hIdx(h) + 5), "className") orelse return false;
    var buf: [256]u8 = undefined;
    const cs = toBuf(cv, &buf);
    const n = cs.len;
    var i: usize = 0;
    while (i < n) {
        while (i < n and cs[i] == ' ') : (i += 1) {}
        const st = i;
        while (i < n and cs[i] != ' ') : (i += 1) {}
        if (i - st == cls.len and std.mem.eql(u8, cs[st..i], cls)) return true;
    }
    return false;
}
/// General DOM readout helpers for hosts (read-only, no heap allocation, no
/// effect on the hashed state): textContent of the element with this id, and
/// the count of elements whose class list has `cls` and not `excl`.
fn domFindIdBytes(id: []const u8) u32 {
    const n = rd(H_DOMN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const kh = rd(DOMTAB + i * 2);
        if (kindOf(kh) != K_STR) continue;
        var buf: [96]u8 = undefined;
        const s = toBuf(kh, &buf);
        if (s.len == id.len and std.mem.eql(u8, s, id)) return rd(DOMTAB + i * 2 + 1);
    }
    return 0;
}
pub fn domTextById(id: []const u8, dst: []u8) i32 {
    const h = domFindIdBytes(id);
    if (h == 0) return -1;
    var buf: [1024]u8 = undefined;
    const s = toBuf(domText(h), &buf);
    if (s.len > dst.len) return -2;
    if (s.len > 0) @memcpy(dst[0..s.len], s);
    return @intCast(s.len);
}
fn domFindSelTree(h: u32, sel: []const u8) u32 {
    if (kindOf(h) != K_DOM) return 0;
    if (matchSelectorPart(h, sel)) return h;
    const ch = field(h, 4);
    const n = arrLen(ch);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const f = domFindSelTree(arrGet(ch, i), sel);
        if (f != 0) return f;
    }
    return 0;
}
fn domTreeText(h: u32, dst: []u8, n: *usize) void {
    if (kindOf(h) != K_DOM) return;
    const t = domText(h);
    if (kindOf(t) == K_STR) {
        var buf: [1024]u8 = undefined;
        const s = toBuf(t, &buf);
        const m = @min(s.len, if (dst.len > n.*) dst.len - n.* else 0);
        if (m > 0) { @memcpy(dst[n.* .. n.* + m], s[0..m]); n.* += m; }
    }
    const ch = field(h, 4);
    const cn = arrLen(ch);
    var i: u32 = 0;
    while (i < cn) : (i += 1) domTreeText(arrGet(ch, i), dst, n);
}
/// Recursive textContent of the first element matching a simple/descendant
/// selector, read from the program's own DOM tree. Read-only and allocation-free.
pub fn domTextSelector(sel: []const u8, dst: []u8) i32 {
    const n = rd(H_DOMN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const h = rd(DOMTAB + i * 2 + 1);
        if (kindOf(h) == K_DOM and field(h, 3) == V_NULL) {
            const f = domFindSelTree(h, sel);
            if (f != 0) {
                var out_n: usize = 0;
                domTreeText(f, dst, &out_n);
                return @intCast(out_n);
            }
        }
    }
    return -1;
}
fn domClassCountTree(h: u32, cls: []const u8, excl: []const u8, cnt: *i32) void {
    if (kindOf(h) != K_DOM) return;
    if (domHasClass(h, cls) and (excl.len == 0 or !domHasClass(h, excl))) cnt.* += 1;
    const ch = field(h, 4);
    const n = arrLen(ch);
    var i: u32 = 0;
    while (i < n) : (i += 1) domClassCountTree(arrGet(ch, i), cls, excl, cnt);
}
pub fn domClassCount(cls: []const u8, excl: []const u8) i32 {
    // Walk the DOM tree from every id-registered root so dynamic children
    // (created by createElement/appendChild) are counted too.
    const n = rd(H_DOMN);
    var i: u32 = 0;
    var cnt: i32 = 0;
    while (i < n) : (i += 1) {
        const h = rd(DOMTAB + i * 2 + 1);
        if (kindOf(h) == K_DOM and field(h, 3) == V_NULL) domClassCountTree(h, cls, excl, &cnt);
    }
    return cnt;
}
fn domAddClass(h: u32, cls: []const u8, on: bool) void {
    if (domHasClass(h, cls) == on) return;
    const cs = domClass(h);
    var buf: [512]u8 = undefined;
    const s = toBuf(cs, &buf);
    var out: [512]u8 = undefined;
    var n: usize = 0;
    if (on) {
        @memcpy(out[0..s.len], s);
        n = s.len;
        if (n > 0) { out[n] = ' '; n += 1; }
        @memcpy(out[n .. n + cls.len], cls);
        n += cls.len;
    } else {
        var i: usize = 0;
        while (i < s.len) {
            while (i < s.len and s[i] == ' ') : (i += 1) {}
            const st = i;
            while (i < s.len and s[i] != ' ') : (i += 1) {}
            const tok = s[st..i];
            if (tok.len == 0 or std.mem.eql(u8, tok, cls)) continue;
            if (n > 0) { out[n] = ' '; n += 1; }
            @memcpy(out[n .. n + tok.len], tok);
            n += tok.len;
        }
    }
    setPropC(h, "className", newStrBytes(out[0..n]));
}
fn getPropDom(h: u32, key_h: u32) u32 {
    const idx = hIdx(h);
    if (keyIs(key_h, "textContent") or keyIs(key_h, "innerText") or keyIs(key_h, "innerHTML")) return domText(h);
    if (keyIs(key_h, "className")) return domClass(h);
    if (keyIs(key_h, "classList")) return rd(idx + 8);
    if (keyIs(key_h, "style")) return rd(idx + 7);
    if (keyIs(key_h, "children")) return rd(idx + 4);
    if (keyIs(key_h, "parentNode") or keyIs(key_h, "parentElement")) return rd(idx + 3);
    if (keyIs(key_h, "id")) return field(h, 2);
    if (keyIs(key_h, "tagName")) return field(h, 1);
    if (keyIs(key_h, "offsetWidth") or keyIs(key_h, "clientWidth")) return fb(512.0);
    if (keyIs(key_h, "offsetHeight") or keyIs(key_h, "clientHeight")) return fb(384.0);
    if (keyIs(key_h, "dataset")) {
        if (getPropHead(rd(idx + 5), newStrBytes("__dataset"))) |v| return v;
        const ds = newPlain();
        setPropRaw(h, newStrBytes("__dataset"), ds);
        return ds;
    }
    if (getPropHead(rd(idx + 5), key_h)) |v| return v;
    const methods = .{
        .{ "appendChild", B.el_append_child }, .{ "append", B.el_append }, .{ "remove", B.el_remove },
        .{ "prepend", B.el_prepend }, .{ "addEventListener", B.el_add_listener },
        .{ "removeEventListener", B.el_rm_listener }, .{ "click", B.el_click }, .{ "focus", B.el_focus },
        .{ "select", B.el_select }, .{ "getContext", B.el_get_context }, .{ "closest", B.el_closest },
        .{ "querySelector", B.el_query }, .{ "querySelectorAll", B.el_query_all }, .{ "contains", B.el_contains },
        .{ "setAttribute", B.el_set_attr }, .{ "getAttribute", B.el_get_attr }, .{ "removeChild", B.el_remove_child },
        .{ "insertBefore", B.el_insert_before },
    };
    inline for (methods) |e| if (keyIs(key_h, e[0])) return mkB(@intFromEnum(e[1]));
    if (keyIs(key_h, "value")) {
        const v = getPropHead(rd(idx + 5), key_h);
        if (v) |x| return x;
        return newStrBytes("");
    }
    return V_UNDEF;
}
fn domAppend(parent: u32, child: u32) void {
    if (kindOf(parent) != K_DOM or kindOf(child) != K_DOM) return;
    if (parent == child) return;
    // A DOM node has one parent: detach from an old parent first, and refuse
    // an append that would put an ancestor under its descendant (cycle).
    var cur: u32 = parent;
    var guard: u32 = 0;
    while (kindOf(cur) == K_DOM and guard < 1024) : (guard += 1) {
        if (cur == child) return;
        cur = field(cur, 3);
    }
    const oldp = field(child, 3);
    if (kindOf(oldp) == K_DOM) {
        const och = field(oldp, 4);
        const on = arrLen(och);
        var i: u32 = 0; var w: u32 = 0;
        while (i < on) : (i += 1) {
            const v = arrGet(och, i);
            if (v != child) { arrSet(och, w, v); w += 1; }
        }
        setField(och, 1, w);
    }
    const ch = field(parent, 4);
    _ = arrPush(ch, child);
    setField(child, 3, parent);
}
var dbg_render_budget: u32 = 0;
fn domRemove(h: u32) void {
    if (kindOf(h) != K_DOM) return;
    const p = field(h, 3);
    if (kindOf(p) == K_DOM) {
        const ch = field(p, 4);
        const n = arrLen(ch);
        var i: u32 = 0;
        var w: u32 = 0;
        while (i < n) : (i += 1) {
            const v = arrGet(ch, i);
            if (v != h) { arrSet(ch, w, v); w += 1; }
        }
        setField(ch, 1, w);
    }
    setField(h, 3, V_NULL);
}
fn domFindById(id_h: u32) u32 {
    const n = rd(H_DOMN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (strEq(rd(DOMTAB + i * 2), id_h)) return rd(DOMTAB + i * 2 + 1);
    }
    return V_NULL;
}
fn domRegisterId(id_h: u32, h: u32) void {
    const old = domFindById(id_h);
    if (old != V_NULL) {
        setField(old, 2, id_h);
        const n = rd(H_DOMN);
        var i: u32 = 0;
        while (i < n) : (i += 1) if (strEq(rd(DOMTAB + i * 2), id_h)) { wr(DOMTAB + i * 2 + 1, h); return; };
    }
    const n = rd(H_DOMN);
    if (n >= MAX_DOM) return;
    wr(DOMTAB + n * 2, id_h);
    wr(DOMTAB + n * 2 + 1, h);
    wr(H_DOMN, n + 1);
}
fn domAdd(id_id: u32, tag_id: u32, cls_id: u32, parent_id: u32) u32 {
    const tag = staticStr(tag_id);
    const idh = staticStr(id_id);
    const h = newDom(if (kindOf(tag) == K_STR) tag else newStrBytes("div"), if (kindOf(idh) == K_STR) idh else V_UNDEF);
    if (kindOf(staticStr(cls_id)) == K_STR) setPropC(h, "className", staticStr(cls_id));
    if (parent_id != 0) {
        const ph = domFindById(staticStr(parent_id));
        if (ph != V_NULL) domAppend(ph, h);
    }
    if (id_id != 0) domRegisterId(staticStr(id_id), h);
    return h;
}
fn parseStyleDecl(h: u32, decl: []const u8) void {
    const st = field(h, 7);
    var i: usize = 0;
    while (i < decl.len) {
        var j = i;
        while (j < decl.len and decl[j] != ';') : (j += 1) {}
        const part = decl[i..j];
        if (std.mem.indexOfScalar(u8, part, ':')) |colon| {
            const name = std.mem.trim(u8, part[0..colon], " \t\r\n");
            const val = std.mem.trim(u8, part[colon + 1 ..], " \t\r\n");
            if (name.len > 0 and val.len > 0) {
                const kh = newStrBytes(name);
                const vh = newStrBytes(val);
                setPropRaw(st, kh, vh);
            }
        }
        i = j + 1;
    }
}
fn setStyleCss(h: u32, css: []const u8) void {
    parseStyleDecl(h, css);
}

fn fsin(x: f32) f32 { return @bitCast(ff.sin32(@bitCast(x))); }
fn fcos(x: f32) f32 { return @bitCast(ff.cos32(@bitCast(x))); }
fn fexp(x: f32) f32 { return @bitCast(ff.exp32(@bitCast(x))); }
fn fpow(x: f32, y: f32) f32 { return @bitCast(ff.pow32(@bitCast(x), @bitCast(y))); }

// E10.4b: opt-in runtime switch. In a build with FASTMATH=false the helpers
// compile straight to the current path and no math_kernels code is linked.
// In an opt-in build the switch defaults off; the host calls
// lila_fastmath_set_mask before lila_init. Mask bits follow the stats rows:
// 1 sin, 2 cos, 4 tan, 8 atan2, 16 exp, 32 log. lila_fastmath_set(1) keeps
// its original meaning: all six kernels on. Other Math operations stay current.
pub const FASTMATH_ON: bool = engine_config.FASTMATH;
pub const FM_ALL: u8 = 0x3F;
var fastmath_mask: u8 = 0;
var fastmath_trace_on: bool = false;
// Row order: sin, cos, tan, atan2, exp, log. Columns (10 u32 per row):
// [calls, bit_diff_calls, numeric_diff_calls, sign_flip_calls,
//  max_same_sign_ulp, max_ulp_at_a, max_ulp_at_b,
//  max_abs_bits, max_abs_at_a, max_abs_at_b].
var fm_stats = [_]u32{0} ** 60;
pub fn fastmathSet(on: bool) void { fastmath_mask = if (on) FM_ALL else 0; }
pub fn fastmathGet() bool { return fastmath_mask != 0; }
pub fn fastmathSetMask(mask: u32) u8 { fastmath_mask = @intCast(mask & FM_ALL); return fastmath_mask; }
pub fn fastmathGetMask() u32 { return fastmath_mask; }
pub fn fastmathTraceSet(on: bool) void { fastmath_trace_on = on; }
pub fn fastmathStatsReset() void { fm_stats = [_]u32{0} ** 60; }
pub fn fastmathStatsPtr() [*]u32 { return &fm_stats; }
pub fn fastmathStatsN() u32 { return fm_stats.len; }
inline fn useFastMath(bit: u8) bool {
    if (comptime !engine_config.FASTMATH) return false;
    return (fastmath_mask & bit) != 0;
}
inline fn fmAbsBits(b: u32) u32 { return b & 0x7FFF_FFFF; }
inline fn fmOrdered(bits: u32) i64 {
    const mag: i64 = @intCast(bits & 0x7FFF_FFFF);
    return if ((bits & 0x8000_0000) != 0) -mag else mag;
}
inline fn fmUlpDiff(a: u32, b: u32) u32 {
    if (a == b) return 0;
    if (fmAbsBits(a) > 0x7F80_0000 and fmAbsBits(b) > 0x7F80_0000) return 0;
    const ka = fmOrdered(a);
    const kb = fmOrdered(b);
    const diff: i64 = if (ka > kb) ka - kb else kb - ka;
    const d: u64 = @intCast(diff);
    return if (d > 0xFFFF_FFFF) 0xFFFF_FFFF else @intCast(d);
}
inline fn fmNote(idx: usize, old: f32, new: f32, a: f32, b: f32) void {
    if (comptime !engine_config.FASTMATH) return;
    if (!fastmath_trace_on) return;
    const row = idx * 10;
    fm_stats[row] +%= 1;
    const ob: u32 = @bitCast(old);
    const nb: u32 = @bitCast(new);
    if (ob != nb) fm_stats[row + 1] +%= 1;
    const ad: f32 = @abs(new - old);
    if (ad == ad and ad > 0) {
        fm_stats[row + 2] +%= 1;
        const both_zero = fmAbsBits(ob) == 0 and fmAbsBits(nb) == 0;
        const opp_sign = ((ob ^ nb) & 0x8000_0000) != 0;
        if (opp_sign and !both_zero) {
            fm_stats[row + 3] +%= 1;
        } else {
            const u = fmUlpDiff(ob, nb);
            if (u > fm_stats[row + 4]) {
                fm_stats[row + 4] = u;
                fm_stats[row + 5] = @bitCast(a);
                fm_stats[row + 6] = @bitCast(b);
            }
        }
        const ab: u32 = @bitCast(ad);
        if (ab > fm_stats[row + 7]) {
            fm_stats[row + 7] = ab;
            fm_stats[row + 8] = @bitCast(a);
            fm_stats[row + 9] = @bitCast(b);
        }
    }
}
inline fn fsinPath(x: f32) f32 {
    if (useFastMath(1)) {
        const r = math_kernels.sin(x);
        if (comptime engine_config.FASTMATH) { if (fastmath_trace_on) fmNote(0, fsin(x), r, x, 0); }
        return r;
    }
    return fsin(x);
}
inline fn fcosPath(x: f32) f32 {
    if (useFastMath(2)) {
        const r = math_kernels.cos(x);
        if (comptime engine_config.FASTMATH) { if (fastmath_trace_on) fmNote(1, fcos(x), r, x, 0); }
        return r;
    }
    return fcos(x);
}
inline fn ftanPath(x: f32) f32 {
    if (useFastMath(4)) {
        const r = math_kernels.tan(x);
        if (comptime engine_config.FASTMATH) { if (fastmath_trace_on) fmNote(2, fsin(x) / fcos(x), r, x, 0); }
        return r;
    }
    return fsin(x) / fcos(x);
}
inline fn fexpPath(x: f32) f32 {
    if (useFastMath(16)) {
        const r = math_kernels.exp(x);
        if (comptime engine_config.FASTMATH) { if (fastmath_trace_on) fmNote(4, fexp(x), r, x, 0); }
        return r;
    }
    return fexp(x);
}
inline fn flogPath(x: f32) f32 {
    if (useFastMath(32)) {
        const r = math_kernels.log(x);
        if (comptime engine_config.FASTMATH) { if (fastmath_trace_on) fmNote(5, @log(x), r, x, 0); }
        return r;
    }
    return @log(x);
}
inline fn fatan2Path(y: f32, x: f32) f32 {
    if (useFastMath(8)) {
        const r = math_kernels.atan2(y, x);
        if (comptime engine_config.FASTMATH) { if (fastmath_trace_on) fmNote(3, std.math.atan2(y, x), r, y, x); }
        return r;
    }
    return std.math.atan2(y, x);
}
fn ftrunc(x: f32) f32 { return @floatFromInt(@as(i64, @intFromFloat(x))); }
fn pushArg(v: u32) void {
    const n = rd(H_ARGC);
    if (n < MAX_ARGC) { wr(ARGC_BASE + n, v); wr(H_ARGC, n + 1); }
}
fn argAt(argc: u32, idx: u32) u32 {
    const top = rd(H_ARGC);
    if (argc > top or idx >= argc) return V_UNDEF;
    return rd(ARGC_BASE + top - argc + idx);
}
fn dropArgs(n: u32) void {
    const top = rd(H_ARGC);
    wr(H_ARGC, if (n >= top) 0 else top - n);
}
fn callWith(cb: u32, thisv: u32, argc: u32, argv: []const u32) u32 {
    // used by internal builtins (Array.map etc): push args manually, call a builtin
    _ = cb; _ = thisv; _ = argc; _ = argv;
    return V_UNDEF;
}
fn valToStrTmp(v: u32, buf: []u8) []const u8 {
    if (kindOf(v) == K_STR) {
        const n = @min(strLen(v), @as(u32, @intCast(buf.len)));
        var i: u32 = 0;
        while (i < n) : (i += 1) buf[i] = strByte(v, i);
        return buf[0..n];
    }
    return toBuf(v, buf);
}
fn parseF32Str(s: []const u8) f32 {
    const str = std.mem.trim(u8, s, " \t\r\n");
    if (str.len == 0) return std.math.nan(f32);
    var i: usize = 0;
    var neg = false;
    if (str[i] == '-' or str[i] == '+') { neg = str[i] == '-'; i += 1; }
    var acc: f64 = 0; var saw = false;
    while (i < str.len and str[i] >= '0' and str[i] <= '9') : (i += 1) { acc = acc * 10 + @as(f64, @floatFromInt(str[i] - '0')); saw = true; }
    if (i < str.len and str[i] == '.') {
        i += 1;
        var sc: f64 = 0.1;
        while (i < str.len and str[i] >= '0' and str[i] <= '9') : (i += 1) { acc += @as(f64, @floatFromInt(str[i] - '0')) * sc; sc *= 0.1; saw = true; }
    }
    if (!saw) return std.math.nan(f32);
    if (i < str.len and (str[i] == 'e' or str[i] == 'E')) {
        i += 1; var eneg = false;
        if (i < str.len and (str[i] == '-' or str[i] == '+')) { eneg = str[i] == '-'; i += 1; }
        var exp: u32 = 0; var esaw = false;
        while (i < str.len and str[i] >= '0' and str[i] <= '9') : (i += 1) { exp = exp * 10 + (str[i] - '0'); esaw = true; if (exp > 300) exp = 300; }
        if (esaw) { var k: u32 = 0; while (k < exp) : (k += 1) { if (eneg) acc /= 10.0 else acc *= 10.0; } }
    }
    return @floatCast(if (neg) -acc else acc);
}
fn numToRadixStr(v: u32, base: u32) u32 {
    if (kindOf(v) == K_STR) return v;
    var f = numOf(v);
    if (f != f) return newStrBytes("NaN");
    if (f == 0) return newStrBytes("0");
    const tab = "0123456789abcdefghijklmnopqrstuvwxyz";
    var buf: [96]u8 = undefined;
    var n: usize = 0;
    var neg = false;
    if (f < 0) { neg = true; f = -f; }
    if (f >= 9.0e18) return newStrFromVal(v);
    const wholef = @floor(f);
    const frac = f - wholef;
    var whole: u64 = @intFromFloat(wholef);
    const b64: u64 = base;
    var digits: [72]u8 = undefined;
    var dn: usize = 0;
    if (whole == 0) { digits[dn] = '0'; dn += 1; }
    while (whole > 0) : (whole /= b64) {
        const d: usize = @intCast(whole % b64);
        digits[dn] = tab[d]; dn += 1;
    }
    if (neg) { buf[n] = '-'; n += 1; }
    var k: usize = dn;
    while (k > 0) : (k -= 1) { if (n < buf.len) { buf[n] = digits[k - 1]; n += 1; } }
    if (frac > 0) {
        if (n < buf.len) { buf[n] = '.'; n += 1; }
        var fr = frac;
        var count: usize = 0;
        while (fr > 0 and count < 8 and n < buf.len) : (count += 1) {
            fr *= @as(f32, @floatFromInt(base));
            const d: usize = @intFromFloat(@floor(fr));
            if (d >= base) break;
            buf[n] = tab[d]; n += 1;
            fr -= @floor(fr);
        }
    }
    return newStrBytes(buf[0..n]);
}
fn parseIntStr(v: u32, radix_in: i32) f32 {
    var buf: [128]u8 = undefined;
    const s = valToStrTmp(v, &buf);
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) : (i += 1) {}
    var neg = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) { neg = s[i] == '-'; i += 1; }
    if (radix_in != 0 and (radix_in < 2 or radix_in > 36)) return std.math.nan(f32);
    var radix: u32 = if (radix_in == 0) 10 else @intCast(radix_in);
    if (radix_in == 0 and i + 1 < s.len and s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X')) { radix = 16; i += 2; }
    else if (radix == 16 and i + 1 < s.len and s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X')) { i += 2; }
    var acc: i64 = 0; var saw = false;
    while (i < s.len) : (i += 1) {
        const ch = s[i];
        var d: i64 = -1;
        if (ch >= '0' and ch <= '9') d = ch - '0' else if (ch >= 'a' and ch <= 'z') d = ch - 'a' + 10 else if (ch >= 'A' and ch <= 'Z') d = ch - 'A' + 10;
        if (d < 0 or d >= @as(i64, @intCast(radix))) break;
        acc = acc * @as(i64, @intCast(radix)) + d; saw = true;
    }
    if (!saw) return std.math.nan(f32);
    return @as(f32, @floatFromInt(if (neg) -acc else acc));
}

fn biMath(id: B, argc: u32) u32 {
    switch (id) {
        .math_abs => return fb(@abs(numOf(argAt(argc, 0)))),
        .math_floor => return fb(@floor(numOf(argAt(argc, 0)))),
        .math_ceil => return fb(@ceil(numOf(argAt(argc, 0)))),
        .math_round => return fb(@floor(numOf(argAt(argc, 0)) + 0.5)),
        .math_sin => return fb(fsinPath(numOf(argAt(argc, 0)))),
        .math_cos => return fb(fcosPath(numOf(argAt(argc, 0)))),
        .math_tan => return fb(ftanPath(numOf(argAt(argc, 0)))),
        .math_sqrt => return fb(@sqrt(numOf(argAt(argc, 0)))),
        .math_exp => return fb(fexpPath(numOf(argAt(argc, 0)))),
        .math_log => return fb(flogPath(numOf(argAt(argc, 0)))),
        .math_pow => return fb(fpow(numOf(argAt(argc, 0)), numOf(argAt(argc, 1)))),
        .math_atan2 => return fb(fatan2Path(numOf(argAt(argc, 0)), numOf(argAt(argc, 1)))),
        .math_sign => {
            const a0 = numOf(argAt(argc, 0));
            return fb(if (a0 > 0) 1 else if (a0 < 0) -1 else a0);
        },
        .math_random => {
            var x = rd(H_RNG);
            x ^= x << 13; x ^= x >> 17; x ^= x << 5;
            k_rand_sync(x);
            const rr = fb(@as(f32, @floatFromInt(x & 0xFFFFFF)) / 16777216.0);
            return rr;
        },
        .math_min => {
            var m = std.math.inf(f32);
            var i: u32 = 0;
            while (i < argc) : (i += 1) { const v = numOf(argAt(argc, i)); if (v != v) return fb(v); if (v < m) m = v; }
            return fb(m);
        },
        .math_max => {
            var m = -std.math.inf(f32);
            var i: u32 = 0;
            while (i < argc) : (i += 1) { const v = numOf(argAt(argc, i)); if (v != v) return fb(v); if (v > m) m = v; }
            return fb(m);
        },
        .math_hypot => {
            var s: f32 = 0;
            var i: u32 = 0;
            while (i < argc) : (i += 1) { const v = numOf(argAt(argc, i)); s += v * v; }
            return fb(@sqrt(s));
        },
        .math_trunc => return fb(@trunc(numOf(argAt(argc, 0)))),
        .math_fround => return fb(numOf(argAt(argc, 0))),
        .math_imul => {
            const ua = toU32(argAt(argc, 0));
            const ub = toU32(argAt(argc, 1));
            const p: i32 = @bitCast(ua *% ub);
            return mkInt64(p);
        },
        .math_clz32 => {
            const u = toU32(argAt(argc, 0));
            return mkInt64(@as(i64, @intCast(@clz(u))));
        },
        else => return V_UNDEF,
    }
}
fn k_rand_sync(x: u32) void { wr(H_RNG, x); }

fn biDoc(id: B, argc: u32) u32 {
    const doc = rd(H_IF_DOC);
    switch (id) {
        .doc_get_by_id => {
            const idh = newStrFromVal(argAt(argc, 0));
            const found = domFindById(idh);
            if (found != V_NULL) return found;
            const h = newDom(newStrBytes("div"), idh);
            domRegisterId(idh, h);
            if (strBytesEq(idh, "c")) { setPropC(h, "width", fb(512.0)); setPropC(h, "height", fb(384.0)); }
            return h;
        },
        .doc_create => {
            const tag = newStrFromVal(argAt(argc, 0));
            const h = newDom(tag, V_UNDEF);
            return h;
        },
        .doc_create_text => {
            const h = newDom(newStrBytes("#text"), V_UNDEF);
            domSetText(h, argAt(argc, 0));
            return h;
        },
        .doc_query_all => {
            const res = newArray();
            const sel = newStrFromVal(argAt(argc, 0));
            collectQuery(res, sel, false);
            return res;
        },
        .doc_query => {
            const sel = newStrFromVal(argAt(argc, 0));
            const res = newArray();
            collectQuery(res, sel, false);
            return if (arrLen(res) > 0) arrGet(res, 0) else V_NULL;
        },
        .doc_add_listener => return addListener(rd(H_GLOBALS), argc),
        .doc_rm_listener => return removeListener(rd(H_GLOBALS), argc),
        .global_add_listener => return addListener(rd(H_GLOBALS), argc),
        .global_rm_listener => return removeListener(rd(H_GLOBALS), argc),
        else => {
            _ = doc;
            return V_UNDEF;
        },
    }
}
fn collectQuery(res: u32, sel: u32, _: bool) void {
    // '.class', '#id', 'tag' — walk DOM tree roots so dynamic children count
    const n = rd(H_DOMN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const h = rd(DOMTAB + i * 2 + 1);
        if (kindOf(h) == K_DOM and field(h, 3) == V_NULL) collectQueryTree(res, h, sel);
    }
}
fn collectQueryTree(res: u32, h: u32, sel: u32) void {
    if (kindOf(h) != K_DOM) return;
    if (matchSimpleSelector(h, sel)) { _ = arrPush(res, h); }
    const ch = field(h, 4);
    const n = arrLen(ch);
    var i: u32 = 0;
    while (i < n) : (i += 1) collectQueryTree(res, arrGet(ch, i), sel);
}
fn matchSimpleSelector(h: u32, sel: u32) bool {
    if (kindOf(h) != K_DOM) return false;
    var buf: [128]u8 = undefined;
    const s = valToStrTmp(sel, &buf);
    if (s.len == 0) return false;
    if (s[0] == '.') {
        var cb: [64]u8 = undefined;
        @memcpy(cb[0 .. @min(63, s.len - 1)], s[1 .. @min(64, s.len)]);
        return domHasClass(h, cb[0 .. @min(63, s.len - 1)]);
    }
    if (s[0] == '#') {
        const idh = domId(h);
        if (idh == V_UNDEF) return false;
        var ab: [64]u8 = undefined;
        const aid = toBuf(idh, &ab);
        return std.mem.eql(u8, aid, s[1..]);
    }
    var tb: [32]u8 = undefined;
    const tag = toBuf(field(h, 1), &tb);
    return std.ascii.eqlIgnoreCase(tag, s);
}

fn addListener(h: u32, argc: u32) u32 {
    const typ = newStrFromVal(argAt(argc, 0));
    const fnv = argAt(argc, 1);
    if (trace_on) {
        var tb: [40]u8 = undefined;
        traceParts("LISTEN", toBuf(typ, &tb), traceTarget(h), "", "");
    }
    if (kindOf(h) == K_DOM) {
        const la = field(h, 9);
        _ = arrPush(la, typ); _ = arrPush(la, fnv);
    } else {
        // global listeners stored on globals hidden prop
        var arr: u32 = V_UNDEF;
        if (getPropName(rd(hIdx(h) + 2), "__listeners")) |x| arr = x else { arr = newArray(); setPropName(h, "__listeners", arr); }
        _ = arrPush(arr, typ); _ = arrPush(arr, fnv);
    }
    return V_UNDEF;
}
fn removeListener(h: u32, argc: u32) u32 {
    const typ = newStrFromVal(argAt(argc, 0));
    const fnv = argAt(argc, 1);
    var arr: u32 = V_UNDEF;
    if (kindOf(h) == K_DOM) arr = field(h, 9) else {
        if (getPropName(rd(hIdx(h) + 2), "__listeners")) |x| arr = x;
    }
    if (kindOf(arr) != K_ARR) return V_UNDEF;
    const n = arrLen(arr);
    var i: u32 = 0; var w: u32 = 0;
    while (i + 1 < n) : (i += 2) {
        if (strEq(arrGet(arr, i), typ) and arrGet(arr, i + 1) == fnv) continue;
        arrSet(arr, w, arrGet(arr, i)); arrSet(arr, w + 1, arrGet(arr, i + 1)); w += 2;
    }
    setField(arr, 1, w);
    return V_UNDEF;
}

fn biEl(h: u32, id: B, argc: u32) u32 {
    switch (id) {
        .el_append_child, .el_append, .el_prepend => {
            var i: u32 = 0;
            while (i < argc) : (i += 1) { const ch = argAt(argc, i); if (kindOf(ch) == K_DOM) domAppend(h, ch); }
            return argAt(argc, 0);
        },
        .el_remove => { domRemove(h); return V_UNDEF; },
        .el_add_listener => return addListener(h, argc),
        .el_rm_listener => return removeListener(h, argc),
        .el_click => {
            if (kindOf(h) == K_DOM) {
                const la = field(h, 9);
                dispatchOn(h, la, "click", mkEvent("click", h));
            }
            return V_UNDEF;
        },
        .el_focus, .el_select => return V_UNDEF,
        .el_get_context => {
            const kind = newStrFromVal(argAt(argc, 0));
            if (strBytesEq(kind, "webgl") or strBytesEq(kind, "experimental-webgl")) {
                const kh = newStrBytes("__glctx");
                if (getPropHead(rd(hIdx(h) + 5), kh)) |v| return v;
                const ctx = makeGLContext();
                setPropRaw(h, kh, ctx);
                return ctx;
            }
            if (strBytesEq(kind, "2d")) {
                const kh = newStrBytes("__ctx2d");
                if (getPropHead(rd(hIdx(h) + 5), kh)) |v| return v;
                const ctx = newPlain();
                setPropC(ctx, "fillRect", mkB(@intFromEnum(B.fillRect)));
                setPropC(ctx, "strokeRect", mkB(@intFromEnum(B.strokeRect)));
                setPropC(ctx, "fillText", mkB(@intFromEnum(B.fillText)));
                setPropC(ctx, "clearRect", mkB(@intFromEnum(B.clearRect2)));
                setPropC(ctx, "beginPath", mkB(@intFromEnum(B.beginPath)));
                setPropC(ctx, "arc", mkB(@intFromEnum(B.arc)));
                setPropC(ctx, "fill", mkB(@intFromEnum(B.fill)));
                setPropC(ctx, "stroke", mkB(@intFromEnum(B.stroke)));
                setPropC(ctx, "save", mkB(@intFromEnum(B.save)));
                setPropC(ctx, "restore", mkB(@intFromEnum(B.restore)));
                setPropC(ctx, "translate", mkB(@intFromEnum(B.translate)));
                setPropC(ctx, "scale", mkB(@intFromEnum(B.scale)));
                setPropC(ctx, "rotate", mkB(@intFromEnum(B.rotate)));
                setPropRaw(h, kh, ctx);
                return ctx;
            }
            return V_NULL;
        },
        .el_closest => {
            var key_h = newStrFromVal(argAt(argc, 0));
            var cur = h;
            var guard: u32 = 0;
            while (kindOf(cur) == K_DOM and guard < 64) : (guard += 1) {
                if (matchSimpleSelector(cur, key_h)) return cur;
                cur = field(cur, 3);
            }
            _ = &key_h;
            return V_NULL;
        },
        .el_query => { const sel = newStrFromVal(argAt(argc, 0)); return queryInside(h, sel, true); },
        .el_query_all => {
            const sel = newStrFromVal(argAt(argc, 0));
            const res = newArray();
            queryInner(res, h, sel);
            return res;
        },
        .el_contains => {
            var cur = argAt(argc, 0);
            var guard: u32 = 0;
            while (kindOf(cur) == K_DOM and guard < 64) : (guard += 1) {
                if (cur == h) return V_TRUE;
                cur = field(cur, 3);
            }
            return V_FALSE;
        },
        .el_set_attr => {
            const name = newStrFromVal(argAt(argc, 0));
            setProp(h, name, newStrFromVal(argAt(argc, 1)));
            if (strBytesEq(name, "id")) { setField(h, 2, newStrFromVal(argAt(argc, 1))); domRegisterId(field(h, 2), h); }
            return V_UNDEF;
        },
        .el_get_attr => return getProp(h, newStrFromVal(argAt(argc, 0))),
        .el_remove_child => { const c0 = argAt(argc, 0); if (kindOf(c0) == K_DOM) domRemove(c0); return c0; },
        .el_insert_before => {
            const nw = argAt(argc, 0);
            if (kindOf(nw) == K_DOM and kindOf(h) == K_DOM) domAppend(h, nw);
            return nw;
        },
        else => return V_UNDEF,
    }
}
fn queryInner(res: u32, h: u32, sel: u32) void {
    if (kindOf(h) != K_DOM) return;
    const ch = field(h, 4);
    const n = arrLen(ch);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const c0 = arrGet(ch, i);
        if (matchSimpleSelector(c0, sel)) { _ = arrPush(res, c0); }
        queryInner(res, c0, sel);
    }
}
fn queryInside(h: u32, sel: u32, first: bool) u32 {
    const res = newArray();
    queryInner(res, h, sel);
    if (first and arrLen(res) > 0) return arrGet(res, 0);
    return V_NULL;
}
fn biClassList(iface: u32, id: B, argc: u32) u32 {
    const el = if (kindOf(iface) == K_DOM) iface else field(iface, 2);
    var b0: [128]u8 = undefined;
    const s0 = valToStrTmp(argAt(argc, 0), &b0);
    switch (id) {
        .cl_add => { var i: u32 = 0; while (i < argc) : (i += 1) { var b: [128]u8 = undefined; domAddClass(el, valToStrTmp(argAt(argc, i), &b), true); } return V_UNDEF; },
        .cl_remove => { var i: u32 = 0; while (i < argc) : (i += 1) { var b: [128]u8 = undefined; domAddClass(el, valToStrTmp(argAt(argc, i), &b), false); } return V_UNDEF; },
        .cl_toggle => {
            const has = domHasClass(el, s0);
            const want = if (argc >= 2) truthy(argAt(argc, 1)) else !has;
            domAddClass(el, s0, want);
            return if (want) V_TRUE else V_FALSE;
        },
        .cl_contains => return if (domHasClass(el, s0)) V_TRUE else V_FALSE,
        .cl_replace => {
            var b1: [128]u8 = undefined;
            const s1 = valToStrTmp(argAt(argc, 1), &b1);
            if (domHasClass(el, s0)) { domAddClass(el, s0, false); domAddClass(el, s1, true); return V_TRUE; }
            return V_FALSE;
        },
        else => return V_UNDEF,
    }
}
fn biStyle(h: u32, id: B, argc: u32) u32 {
    var nb: [128]u8 = undefined;
    const name = valToStrTmp(argAt(argc, 0), &nb);
    const kh = newStrBytes(name);
    switch (id) {
        .st_set_property => {
            var vb: [256]u8 = undefined;
            const val = valToStrTmp(argAt(argc, 1), &vb);
            setPropRaw(h, kh, newStrBytes(val));
            return V_UNDEF;
        },
        .st_get_property => {
            if (getPropHead(rd(hIdx(h) + 2), kh)) |v| return v;
            return newStrBytes("");
        },
        .st_remove_property => return V_UNDEF,
        else => return V_UNDEF,
    }
}

fn callBuiltinValue(fnv: u32, thisv: u32, argc: u32) u32 {
    if (!isBuiltin(fnv)) {
        setErr(3, 0); return V_UNDEF;
    }
    return callBuiltin(@enumFromInt(biId(fnv)), thisv, argc);
}


// ---- general small regex engine (RegExp subset used by shims/pages) ----
const ReNode = struct {
    kind: u8 = 0, // 0 empty,1 atom,2 any,3 class,4 esc,5 bol,6 eol,7 seq,8 alt,9 star,10 opt
    a: i32 = -1,
    b: i32 = -1,
    lit: u8 = 0,
    cls: u16 = 0,
    cls_len: u16 = 0,
};
const ReAst = struct {
    nodes: [160]ReNode = undefined,
    n: usize = 0,
    pat: []const u8 = "",
    pi: usize = 0,
    ci: bool = false,
};
fn reNew(ast: *ReAst, nd: ReNode) i32 {
    if (ast.n >= ast.nodes.len) return -1;
    ast.nodes[ast.n] = nd;
    const id: i32 = @intCast(ast.n);
    ast.n += 1;
    return id;
}
fn reParseAtom(ast: *ReAst) i32 {
    if (ast.pi >= ast.pat.len) return reNew(ast, .{ .kind = 0 });
    const ch = ast.pat[ast.pi];
    if (ch == '(') {
        ast.pi += 1;
        if (ast.pi + 1 < ast.pat.len and ast.pat[ast.pi] == '?' and ast.pat[ast.pi + 1] == ':') ast.pi += 2;
        const inner = reParseAlt(ast);
        if (ast.pi < ast.pat.len and ast.pat[ast.pi] == ')') ast.pi += 1;
        return inner;
    }
    if (ch == '[') {
        const st = ast.pi + 1;
        ast.pi += 1;
        if (ast.pi < ast.pat.len and ast.pat[ast.pi] == '^') ast.pi += 1;
        if (ast.pi < ast.pat.len and ast.pat[ast.pi] == ']') ast.pi += 1;
        while (ast.pi < ast.pat.len and ast.pat[ast.pi] != ']') {
            if (ast.pat[ast.pi] == '\\' and ast.pi + 1 < ast.pat.len) ast.pi += 2
            else ast.pi += 1;
        }
        const en = ast.pi;
        if (ast.pi < ast.pat.len) ast.pi += 1;
        return reNew(ast, .{ .kind = 3, .cls = @intCast(st), .cls_len = @intCast(en - st) });
    }
    ast.pi += 1;
    if (ch == '.') return reNew(ast, .{ .kind = 2 });
    if (ch == '^') return reNew(ast, .{ .kind = 5 });
    if (ch == '$') return reNew(ast, .{ .kind = 6 });
    if (ch == '\\') {
        if (ast.pi >= ast.pat.len) return reNew(ast, .{ .kind = 1, .lit = '\\' });
        const e = ast.pat[ast.pi];
        ast.pi += 1;
        if (e == 's' or e == 'S' or e == 'd' or e == 'D' or e == 'w' or e == 'W') return reNew(ast, .{ .kind = 4, .lit = e });
        const lit: u8 = if (e == 'n') '\n' else if (e == 'r') '\r' else if (e == 't') '\t' else e;
        return reNew(ast, .{ .kind = 1, .lit = lit });
    }
    return reNew(ast, .{ .kind = 1, .lit = ch });
}
fn reParseSeq(ast: *ReAst) i32 {
    var acc: i32 = -1;
    while (ast.pi < ast.pat.len) {
        const ch = ast.pat[ast.pi];
        if (ch == ')' or ch == '|') break;
        var atom = reParseAtom(ast);
        while (ast.pi < ast.pat.len) {
            const q = ast.pat[ast.pi];
            if (q == '*') {
                ast.pi += 1;
                atom = reNew(ast, .{ .kind = 9, .a = atom });
            } else if (q == '?') {
                ast.pi += 1;
                atom = reNew(ast, .{ .kind = 10, .a = atom });
            } else if (q == '+') {
                ast.pi += 1;
                const star = reNew(ast, .{ .kind = 9, .a = atom });
                atom = reNew(ast, .{ .kind = 7, .a = atom, .b = star });
            } else break;
            if (ast.pi < ast.pat.len and ast.pat[ast.pi] == '?') ast.pi += 1;
        }
        if (acc < 0) acc = atom
        else acc = reNew(ast, .{ .kind = 7, .a = acc, .b = atom });
    }
    if (acc < 0) return reNew(ast, .{ .kind = 0 });
    return acc;
}
fn reParseAlt(ast: *ReAst) i32 {
    var left = reParseSeq(ast);
    while (ast.pi < ast.pat.len and ast.pat[ast.pi] == '|') {
        ast.pi += 1;
        const right = reParseSeq(ast);
        left = reNew(ast, .{ .kind = 8, .a = left, .b = right });
    }
    return left;
}
fn reParse(pattern: []const u8, flags: []const u8) ?ReAst {
    var ast = ReAst{};
    ast.pat = pattern;
    ast.ci = std.mem.indexOfScalar(u8, flags, 'i') != null;
    _ = reParseAlt(&ast);
    if (ast.n == 0) return null;
    return ast;
}
fn reChEq(a: u8, b: u8, ci: bool) bool {
    if (a == b) return true;
    if (!ci) return false;
    const al = if (a >= 'A' and a <= 'Z') a + 32 else a;
    const bl = if (b >= 'A' and b <= 'Z') b + 32 else b;
    return al == bl;
}
fn reEscMatch(code: u8, ch: u8) bool {
    const isd = ch >= '0' and ch <= '9';
    const isw = isd or (ch >= 'A' and ch <= 'Z') or (ch >= 'a' and ch <= 'z') or ch == '_';
    const iss = ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 11 or ch == 12;
    return switch (code) {
        's' => iss,
        'S' => !iss,
        'd' => isd,
        'D' => !isd,
        'w' => isw,
        'W' => !isw,
        else => false,
    };
}
fn reClassMatch(cls: []const u8, ch: u8, ci: bool) bool {
    var neg = false;
    var i: usize = 0;
    if (cls.len > 0 and cls[0] == '^') { neg = true; i = 1; }
    var hit = false;
    while (i < cls.len) {
        const ch0 = cls[i];
        if (ch0 == '\\' and i + 1 < cls.len) {
            const e = cls[i + 1];
            if (e == 's' or e == 'S' or e == 'd' or e == 'D' or e == 'w' or e == 'W') {
                if (reEscMatch(e, ch)) hit = true;
            } else {
                const lit: u8 = if (e == 'n') '\n' else if (e == 'r') '\r' else if (e == 't') '\t' else e;
                if (reChEq(lit, ch, ci)) hit = true;
            }
            i += 2;
            continue;
        }
        if (i + 2 < cls.len and cls[i + 1] == '-') {
            const lo = cls[i];
            const hi = cls[i + 2];
            const cl = if (ci and ch >= 'A' and ch <= 'Z') ch + 32 else ch;
            const l2 = if (ci and lo >= 'A' and lo <= 'Z') lo + 32 else lo;
            const h2 = if (ci and hi >= 'A' and hi <= 'Z') hi + 32 else hi;
            if (cl >= l2 and cl <= h2) hit = true;
            i += 3;
            continue;
        }
        if (reChEq(ch0, ch, ci)) hit = true;
        i += 1;
    }
    return if (neg) !hit else hit;
}
fn reContains(arr: []const usize, n: usize, v: usize) bool {
    var i: usize = 0;
    while (i < n) : (i += 1) if (arr[i] == v) return true;
    return false;
}
fn reEnds(ast: *const ReAst, ni: i32, s: []const u8, pos: usize, out: *[128]usize, depth: u8) usize {
    if (ni < 0 or depth > 32) return 0;
    const nd = ast.nodes[@intCast(ni)];
    switch (nd.kind) {
        0 => { out[0] = pos; return 1; },
        1 => {
            if (pos >= s.len) return 0;
            if (!reChEq(nd.lit, s[pos], ast.ci)) return 0;
            out[0] = pos + 1; return 1;
        },
        2 => {
            if (pos >= s.len or s[pos] == '\n') return 0;
            out[0] = pos + 1; return 1;
        },
        3 => {
            if (pos >= s.len) return 0;
            const sl = ast.pat[nd.cls .. nd.cls + nd.cls_len];
            if (!reClassMatch(sl, s[pos], ast.ci)) return 0;
            out[0] = pos + 1; return 1;
        },
        4 => {
            if (pos >= s.len) return 0;
            if (!reEscMatch(nd.lit, s[pos])) return 0;
            out[0] = pos + 1; return 1;
        },
        5 => { if (pos != 0) return 0; out[0] = pos; return 1; },
        6 => { if (pos != s.len) return 0; out[0] = pos; return 1; },
        7 => {
            var ta: [128]usize = undefined;
            const na = reEnds(ast, nd.a, s, pos, &ta, depth + 1);
            var no: usize = 0;
            var ia: usize = 0;
            while (ia < na) : (ia += 1) {
                var tb: [128]usize = undefined;
                const nb = reEnds(ast, nd.b, s, ta[ia], &tb, depth + 1);
                var ib: usize = 0;
                while (ib < nb) : (ib += 1) {
                    if (no < out.len and !reContains(out[0..no], no, tb[ib])) { out[no] = tb[ib]; no += 1; }
                }
            }
            return no;
        },
        8 => {
            var ta: [128]usize = undefined;
            const na = reEnds(ast, nd.a, s, pos, &ta, depth + 1);
            var no: usize = 0;
            var i: usize = 0;
            while (i < na) : (i += 1) if (no < out.len and !reContains(out[0..no], no, ta[i])) { out[no] = ta[i]; no += 1; };
            var tb: [128]usize = undefined;
            const nb = reEnds(ast, nd.b, s, pos, &tb, depth + 1);
            i = 0;
            while (i < nb) : (i += 1) if (no < out.len and !reContains(out[0..no], no, tb[i])) { out[no] = tb[i]; no += 1; };
            return no;
        },
        9 => {
            var all: [128]usize = undefined;
            var nall: usize = 0;
            all[0] = pos; nall = 1;
            var cur: [128]usize = undefined;
            cur[0] = pos;
            var ncur: usize = 1;
            var iter: usize = 0;
            while (iter < 64 and ncur > 0) : (iter += 1) {
                var nxt: [128]usize = undefined;
                var nnxt: usize = 0;
                var ic: usize = 0;
                while (ic < ncur) : (ic += 1) {
                    var te: [128]usize = undefined;
                    const ne = reEnds(ast, nd.a, s, cur[ic], &te, depth + 1);
                    var ie: usize = 0;
                    while (ie < ne) : (ie += 1) {
                        const e = te[ie];
                        if (e == cur[ic]) continue;
                        if (!reContains(all[0..nall], nall, e)) {
                            if (nall < all.len) { all[nall] = e; nall += 1; }
                            if (nnxt < nxt.len) { nxt[nnxt] = e; nnxt += 1; }
                        }
                    }
                }
                @memcpy(cur[0..nnxt], nxt[0..nnxt]);
                ncur = nnxt;
            }
            @memcpy(out[0..nall], all[0..nall]);
            return nall;
        },
        10 => {
            out[0] = pos;
            var no: usize = 1;
            var te: [128]usize = undefined;
            const ne = reEnds(ast, nd.a, s, pos, &te, depth + 1);
            var i: usize = 0;
            while (i < ne) : (i += 1) if (no < out.len and !reContains(out[0..no], no, te[i])) { out[no] = te[i]; no += 1; };
            return no;
        },
        else => return 0,
    }
}
const ReMatch = struct { start: usize, end: usize };
fn reFindFrom(ast: *const ReAst, s: []const u8, from: usize) ?ReMatch {
    var st: usize = from;
    while (st <= s.len) : (st += 1) {
        var ends: [128]usize = undefined;
        const ne = reEnds(ast, @intCast(ast.n - 1), s, st, &ends, 0);
        if (ne > 0) {
            var mx = ends[0];
            var i: usize = 1;
            while (i < ne) : (i += 1) if (ends[i] > mx) { mx = ends[i]; };
            return .{ .start = st, .end = mx };
        }
    }
    return null;
}


// ---- general JSON stringify/parse helpers ----
fn jsonPut(out: *[2048]u8, n: *usize, bytes: []const u8) void {
    if (n.* + bytes.len > out.len) return;
    @memcpy(out[n.* .. n.* + bytes.len], bytes);
    n.* += bytes.len;
}
fn jsonStr(v: u32, out: *[2048]u8, n: *usize, depth: u8) void {
    if (depth > 16) { jsonPut(out, n, "null"); return; }
    if (v == V_NULL or v == V_UNDEF) { jsonPut(out, n, "null"); return; }
    if (v == V_TRUE) { jsonPut(out, n, "true"); return; }
    if (v == V_FALSE) { jsonPut(out, n, "false"); return; }
    const k = kindOf(v);
    if (k == K_STR) {
        var sb: [1024]u8 = undefined;
        const src = toBuf(v, &sb);
        jsonPut(out, n, "\"");
        for (src) |ch| {
            if (ch == '"') jsonPut(out, n, "\\\"")
            else if (ch == '\\') jsonPut(out, n, "\\\\")
            else if (ch == '\n') jsonPut(out, n, "\\n")
            else if (ch == '\r') jsonPut(out, n, "\\r")
            else if (ch == '\t') jsonPut(out, n, "\\t")
            else if (ch < 32) {
                var ub: [8]u8 = undefined;
                const us = std.fmt.bufPrint(&ub, "\\u{x:0>4}", .{ch}) catch "";
                jsonPut(out, n, us);
            } else { const one = [1]u8{ch}; jsonPut(out, n, one[0..1]); }
        }
        jsonPut(out, n, "\"");
        return;
    }
    if (k == 0) {
        const f = numOf(v);
        if (f != f) { jsonPut(out, n, "null"); return; }
        var nb: [48]u8 = undefined;
        const ns = std.fmt.bufPrint(&nb, "{d}", .{f}) catch "0";
        jsonPut(out, n, ns);
        return;
    }
    if (k == K_ARR) {
        jsonPut(out, n, "[");
        const len = arrLen(v);
        var i: u32 = 0;
        while (i < len) : (i += 1) {
            if (i > 0) jsonPut(out, n, ",");
            jsonStr(arrGet(v, i), out, n, depth + 1);
        }
        jsonPut(out, n, "]");
        return;
    }
    if (k == K_OBJ) {
        jsonPut(out, n, "{");
        var pr = rd(hIdx(v) + 2);
        var guard: u32 = 0;
        var first = true;
        while (pr != 0 and guard < 256) : (guard += 1) {
            const kv = rd(pr + 1);
            if (!first) jsonPut(out, n, ",");
            first = false;
            jsonStr(kv, out, n, depth + 1);
            jsonPut(out, n, ":");
            jsonStr(rd(pr + 2), out, n, depth + 1);
            pr = rd(pr);
        }
        jsonPut(out, n, "}");
        return;
    }
    jsonPut(out, n, "null");
}
const JsonP = struct { s: []const u8, i: usize = 0 };
fn jSkip(p: *JsonP) void {
    while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t' or p.s[p.i] == '\n' or p.s[p.i] == '\r')) : (p.i += 1) {}
}
fn jHex(ch: u8) u32 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    return 0;
}
fn jParseString(p: *JsonP) u32 {
    if (p.i >= p.s.len or p.s[p.i] != '"') return V_UNDEF;
    p.i += 1;
    var buf: [1024]u8 = undefined;
    var n: usize = 0;
    while (p.i < p.s.len) {
        const ch = p.s[p.i];
        p.i += 1;
        if (ch == '"') return newStrBytes(buf[0..n]);
        if (ch == '\\' and p.i < p.s.len) {
            const e = p.s[p.i];
            p.i += 1;
            var out_ch: u8 = e;
            if (e == 'n') out_ch = '\n'
            else if (e == 'r') out_ch = '\r'
            else if (e == 't') out_ch = '\t'
            else if (e == 'b') out_ch = 8
            else if (e == 'f') out_ch = 12
            else if (e == 'u') {
                if (p.i + 4 <= p.s.len) {
                    var cp: u32 = 0;
                    var k: usize = 0;
                    while (k < 4) : (k += 1) cp = (cp << 4) | jHex(p.s[p.i + k]);
                    p.i += 4;
                    if (cp < 0x80) {
                        if (n < buf.len) { buf[n] = @intCast(cp); n += 1; }
                    } else if (cp < 0x800) {
                        if (n + 2 <= buf.len) {
                            buf[n] = @intCast(0xC0 | (cp >> 6)); n += 1;
                            buf[n] = @intCast(0x80 | (cp & 0x3F)); n += 1;
                        }
                    } else {
                        if (n + 3 <= buf.len) {
                            buf[n] = @intCast(0xE0 | (cp >> 12)); n += 1;
                            buf[n] = @intCast(0x80 | ((cp >> 6) & 0x3F)); n += 1;
                            buf[n] = @intCast(0x80 | (cp & 0x3F)); n += 1;
                        }
                    }
                    continue;
                }
                out_ch = 'u';
            }
            if (n < buf.len) { buf[n] = out_ch; n += 1; }
            continue;
        }
        if (n < buf.len) { buf[n] = ch; n += 1; }
    }
    return newStrBytes(buf[0..n]);
}
fn jParseValue(p: *JsonP, depth: u8) u32 {
    if (depth > 16) return V_NULL;
    jSkip(p);
    if (p.i >= p.s.len) return V_NULL;
    const ch = p.s[p.i];
    if (ch == '{') {
        p.i += 1;
        const o = newPlain();
        jSkip(p);
        if (p.i < p.s.len and p.s[p.i] == '}') { p.i += 1; return o; }
        while (p.i < p.s.len) {
            jSkip(p);
            const key = jParseString(p);
            if (key == V_UNDEF) return o;
            jSkip(p);
            if (p.i < p.s.len and p.s[p.i] == ':') p.i += 1;
            const val = jParseValue(p, depth + 1);
            setPropRaw(o, key, val);
            jSkip(p);
            if (p.i < p.s.len and p.s[p.i] == ',') { p.i += 1; continue; }
            if (p.i < p.s.len and p.s[p.i] == '}') { p.i += 1; break; }
            break;
        }
        return o;
    }
    if (ch == '[') {
        p.i += 1;
        const a = newArray();
        jSkip(p);
        if (p.i < p.s.len and p.s[p.i] == ']') { p.i += 1; return a; }
        while (p.i < p.s.len) {
            const val = jParseValue(p, depth + 1);
            _ = arrPush(a, val);
            jSkip(p);
            if (p.i < p.s.len and p.s[p.i] == ',') { p.i += 1; continue; }
            if (p.i < p.s.len and p.s[p.i] == ']') { p.i += 1; break; }
            break;
        }
        return a;
    }
    if (ch == '"') return jParseString(p);
    if (p.i + 4 <= p.s.len and std.mem.eql(u8, p.s[p.i .. p.i + 4], "true")) { p.i += 4; return V_TRUE; }
    if (p.i + 5 <= p.s.len and std.mem.eql(u8, p.s[p.i .. p.i + 5], "false")) { p.i += 5; return V_FALSE; }
    if (p.i + 4 <= p.s.len and std.mem.eql(u8, p.s[p.i .. p.i + 4], "null")) { p.i += 4; return V_NULL; }
    const st = p.i;
    while (p.i < p.s.len and (p.s[p.i] == '-' or p.s[p.i] == '+' or p.s[p.i] == '.' or (p.s[p.i] >= '0' and p.s[p.i] <= '9') or p.s[p.i] == 'e' or p.s[p.i] == 'E')) : (p.i += 1) {}
    if (p.i == st) { p.i += 1; return V_NULL; }
    const f = std.fmt.parseFloat(f32, p.s[st..p.i]) catch 0;
    return fb(f);
}
fn jsonParse(src: []const u8) u32 {
    var p = JsonP{ .s = src };
    return jParseValue(&p, 0);
}

fn biStr(s: u32, id: B, argc: u32) u32 {
    const a0 = argAt(argc, 0);
    const a1 = argAt(argc, 1);
    const n: i32 = @intCast(strLen(s));
    switch (id) {
        .str_toString => return s,
        .str_charAt => {
            const i = toI32(a0);
            if (i < 0 or i >= n) return newStrBytes("");
            var b = [1]u8{strByte(s, @intCast(i))};
            return newStrBytes(b[0..1]);
        },
        .str_charCodeAt => {
            const i = toI32(a0);
            if (i < 0 or i >= n) return fb(std.math.nan(f32));
            return fb(@floatFromInt(strByte(s, @intCast(i))));
        },
        .str_slice => {
            var st = toI32(a0); var en = if (argc >= 2) toI32(a1) else n;
            if (st < 0) st += n; if (en < 0) en += n;
            if (st < 0) st = 0; if (en > n) en = n;
            if (en <= st) return newStrBytes("");
            var buf: [512]u8 = undefined;
            const len = @min(@as(usize, @intCast(en - st)), buf.len);
            var i: usize = 0;
            while (i < len) : (i += 1) buf[i] = strByte(s, @intCast(st + @as(i32, @intCast(i))));
            return newStrBytes(buf[0..len]);
        },
        .str_substring => {
            var st = toI32(a0); var en = if (argc >= 2) toI32(a1) else n;
            if (st > en) { const t = st; st = en; en = t; }
            if (st < 0) st = 0; if (en > n) en = n;
            if (en <= st) return newStrBytes("");
            return biStr(s, .str_slice, argc);
        },
        .str_substr => {
            var st = toI32(a0); if (st < 0) st += n; if (st < 0) st = 0;
            var len = if (argc >= 2) toI32(a1) else n - st;
            if (len < 0) len = 0; if (st + len > n) len = n - st;
            var buf: [512]u8 = undefined;
            const ln = @min(@as(usize, @intCast(len)), buf.len);
            var i: usize = 0;
            while (i < ln) : (i += 1) buf[i] = strByte(s, @intCast(st + @as(i32, @intCast(i))));
            return newStrBytes(buf[0..ln]);
        },
        .str_indexOf => {
            var sb: [128]u8 = undefined;
            const needle = valToStrTmp(a0, &sb);
            var start: i32 = if (argc >= 2) toI32(a1) else 0;
            if (start < 0) start = 0;
            if (needle.len == 0) return fb(@floatFromInt(@min(start, n)));
            var i: i32 = start;
            while (i + @as(i32, @intCast(needle.len)) <= n) : (i += 1) {
                var ok = true;
                var j: usize = 0;
                while (j < needle.len) : (j += 1) if (strByte(s, @intCast(i + @as(i32, @intCast(j)))) != needle[j]) { ok = false; break; };
                if (ok) return fb(@floatFromInt(i));
            }
            return fb(-1);
        },
        .str_includes => {
            const r = biStr(s, .str_indexOf, argc);
            return if (numOf(r) >= 0) V_TRUE else V_FALSE;
        },
        .str_startsWith => {
            var sb: [128]u8 = undefined;
            const p = valToStrTmp(a0, &sb);
            if (p.len > strLen(s)) return V_FALSE;
            var i: usize = 0;
            while (i < p.len) : (i += 1) if (strByte(s, @intCast(i)) != p[i]) return V_FALSE;
            return V_TRUE;
        },
        .str_endsWith => {
            var sb: [128]u8 = undefined;
            const p = valToStrTmp(a0, &sb);
            if (p.len > strLen(s)) return V_FALSE;
            const off = strLen(s) - @as(u32, @intCast(p.len));
            var i: usize = 0;
            while (i < p.len) : (i += 1) if (strByte(s, off + @as(u32, @intCast(i))) != p[i]) return V_FALSE;
            return V_TRUE;
        },
        .str_toLowerCase, .str_toUpperCase, .str_trim, .str_trimStart, .str_trimEnd => {
            var buf: [512]u8 = undefined;
            const src = toBuf(s, &buf);
            var st: usize = 0; var en: usize = src.len;
            if (id == .str_trim or id == .str_trimStart) { while (st < en and (src[st] == ' ' or src[st] == '\t' or src[st] == '\n' or src[st] == '\r')) : (st += 1) {} }
            if (id == .str_trim or id == .str_trimEnd) { while (en > st and (src[en - 1] == ' ' or src[en - 1] == '\t' or src[en - 1] == '\n' or src[en - 1] == '\r')) : (en -= 1) {} }
            var out: [512]u8 = undefined;
            var i: usize = st;
            while (i < en) : (i += 1) {
                var ch = src[i];
                if (id == .str_toLowerCase and ch >= 'A' and ch <= 'Z') ch += 32;
                if (id == .str_toUpperCase and ch >= 'a' and ch <= 'z') ch -= 32;
                out[i - st] = ch;
            }
            return newStrBytes(out[0 .. en - st]);
        },
        .str_split => {
            const res = newArray();
            var buf: [512]u8 = undefined;
            const src = toBuf(s, &buf);
            if (kindOf(a0) == K_REGEXP) {
                var pb: [128]u8 = undefined;
                var fb2: [16]u8 = undefined;
                const pat = toBuf(rd(hIdx(a0) + 1), &pb);
                const flg = toBuf(field(a0, 2), &fb2);
                const ast = reParse(pat, flg) orelse return res;
                var st: usize = 0;
                var from: usize = 0;
                while (from <= src.len) {
                    const m = reFindFrom(&ast, src, from) orelse break;
                    if (m.end == m.start and m.start == src.len) break;
                    _ = arrPush(res, newStrBytes(src[st..m.start]));
                    st = m.end;
                    from = if (m.end > m.start) m.end else m.end + 1;
                }
                _ = arrPush(res, newStrBytes(src[st..]));
                return res;
            }
            var sb: [64]u8 = undefined;
            const sep = valToStrTmp(a0, &sb);
            if (sep.len == 0) {
                var i: usize = 0;
                while (i < src.len) : (i += 1) { _ = arrPush(res, newStrBytes(src[i .. i + 1])); }
                return res;
            }
            var st: usize = 0;
            while (st <= src.len) {
                if (std.mem.indexOfPos(u8, src, st, sep)) |pos| {
                    _ = arrPush(res, newStrBytes(src[st..pos]));
                    st = pos + sep.len;
                } else { _ = arrPush(res, newStrBytes(src[st..])); break; }
            }
            return res;
        },
        .str_concat => {
            var out = s;
            var i: u32 = 0;
            while (i < argc) : (i += 1) out = newStrConcat(out, newStrFromVal(argAt(argc, i)));
            return out;
        },
        .str_repeat => {
            var buf: [512]u8 = undefined;
            const src = toBuf(s, &buf);
            const times = @max(0, toI32(a0));
            var out: [512]u8 = undefined;
            var nout: usize = 0;
            var t: i32 = 0;
            while (t < times and nout + src.len <= out.len) : (t += 1) { @memcpy(out[nout .. nout + src.len], src); nout += src.len; }
            return newStrBytes(out[0..nout]);
        },
        .str_at => {
            var i = toI32(a0);
            if (i < 0) i += n;
            if (i < 0 or i >= n) return V_UNDEF;
            const b = [1]u8{strByte(s, @intCast(i))};
            return newStrBytes(b[0..1]);
        },
        .str_replace, .str_replaceAll => {
            var sb: [64]u8 = undefined;
            var rb: [64]u8 = undefined;
            var srcb: [512]u8 = undefined;
            const src = toBuf(s, &srcb);
            const search_v = a0;
            const rep = valToStrTmp(a1, &rb);
            var out: [512]u8 = undefined;
            var nout: usize = 0;
            if (kindOf(search_v) == K_REGEXP) {
                var pb: [128]u8 = undefined;
                var fb2: [16]u8 = undefined;
                const pat = toBuf(rd(hIdx(search_v) + 1), &pb);
                const flg = toBuf(field(search_v, 2), &fb2);
                const ast = reParse(pat, flg) orelse return s;
                const global = id == .str_replaceAll or std.mem.indexOfScalar(u8, flg, 'g') != null;
                var pos: usize = 0;
                var from: usize = 0;
                while (from <= src.len) {
                    const m = reFindFrom(&ast, src, from) orelse break;
                    const seg = src[pos..m.start];
                    if (nout + seg.len <= out.len) { @memcpy(out[nout .. nout + seg.len], seg); nout += seg.len; }
                    if (nout + rep.len <= out.len) { @memcpy(out[nout .. nout + rep.len], rep); nout += rep.len; }
                    pos = m.end;
                    if (!global) break;
                    if (m.end == m.start) {
                        if (m.end >= src.len) break;
                        if (nout < out.len) { out[nout] = src[m.end]; nout += 1; }
                        pos = m.end + 1;
                        from = m.end + 1;
                    } else from = m.end;
                }
                const rest = src[pos..];
                if (nout + rest.len <= out.len) { @memcpy(out[nout .. nout + rest.len], rest); nout += rest.len; }
                return newStrBytes(out[0..nout]);
            }
            const search = valToStrTmp(search_v, &sb);
            if (search.len == 0) return s;
            var pos: usize = 0;
            while (pos <= src.len) {
                if (std.mem.indexOfPos(u8, src, pos, search)) |at| {
                    const seg = src[pos..at];
                    if (nout + seg.len <= out.len) { @memcpy(out[nout .. nout + seg.len], seg); nout += seg.len; }
                    if (nout + rep.len <= out.len) { @memcpy(out[nout .. nout + rep.len], rep); nout += rep.len; }
                    pos = at + search.len;
                    if (id == .str_replace) {
                        const rest = src[pos..];
                        if (nout + rest.len <= out.len) { @memcpy(out[nout .. nout + rest.len], rest); nout += rest.len; }
                        pos = src.len + 1;
                        break;
                    }
                } else {
                    const rest = src[pos..];
                    if (nout + rest.len <= out.len) { @memcpy(out[nout .. nout + rest.len], rest); nout += rest.len; }
                    break;
                }
            }
            return newStrBytes(out[0..nout]);
        },
        .str_padStart, .str_padEnd => {
            const target = @max(0, toI32(a0));
            var pb: [16]u8 = undefined;
            const pad = if (argc >= 2) valToStrTmp(a1, &pb) else " ";
            const cur = strLen(s);
            if (@as(i32, @intCast(cur)) >= target or pad.len == 0) return s;
            var out: [256]u8 = undefined;
            const need: usize = @intCast(@as(i32, @intCast(target)) - @as(i32, @intCast(cur)));
            const fill_len = @min(need, out.len - cur);
            var i: usize = 0;
            while (i < fill_len) : (i += 1) out[i] = pad[i % pad.len];
            var sb: [64]u8 = undefined;
            const sv = toBuf(s, &sb);
            if (id == .str_padStart) { @memcpy(out[fill_len .. fill_len + sv.len], sv); }
            else { @memcpy(out[0..sv.len], sv); var j: usize = 0; while (j < fill_len) : (j += 1) out[sv.len + j] = pad[j % pad.len]; }
            return newStrBytes(out[0 .. sv.len + fill_len]);
        },
        .str_match => {
            var sb: [512]u8 = undefined;
            const src = toBuf(s, &sb);
            if (kindOf(a0) == K_REGEXP) {
                var rb: [128]u8 = undefined;
                var fb2: [16]u8 = undefined;
                const pat = toBuf(rd(hIdx(a0) + 1), &rb);
                const flg = toBuf(field(a0, 2), &fb2);
                const ast = reParse(pat, flg) orelse return V_NULL;
                const global = std.mem.indexOfScalar(u8, flg, 'g') != null;
                const res = newArray();
                var from: usize = 0;
                var any = false;
                while (from <= src.len) {
                    const m = reFindFrom(&ast, src, from) orelse break;
                    any = true;
                    _ = arrPush(res, newStrBytes(src[m.start..m.end]));
                    if (!global) break;
                    from = if (m.end > m.start) m.end else m.end + 1;
                }
                return if (any) res else V_NULL;
            }
            var rb: [64]u8 = undefined;
            const pat = valToStrTmp(a0, &rb);
            if (std.mem.indexOf(u8, src, pat) != null) {
                const res = newArray();
                _ = arrPush(res, newStrBytes(pat));
                return res;
            }
            return V_NULL;
        },
        else => return V_UNDEF,
    }
}

fn biArr(a: u32, id: B, argc: u32) u32 {
    const n = arrLen(a);
    const a0 = argAt(argc, 0);
    switch (id) {
        .arr_push => { var i: u32 = 0; while (i < argc) : (i += 1) _ = arrPush(a, argAt(argc, i)); return fb(@floatFromInt(arrLen(a))); },
        .arr_pop => {
            if (n == 0) return V_UNDEF;
            const v = arrGet(a, n - 1); setField(a, 1, n - 1); return v;
        },
        .arr_shift => {
            if (n == 0) return V_UNDEF;
            const v = arrGet(a, 0);
            var i: u32 = 1; while (i < n) : (i += 1) arrSet(a, i - 1, arrGet(a, i));
            setField(a, 1, n - 1); return v;
        },
        .arr_unshift => {
            var k: u32 = argc; while (k > 0) : (k -= 1) {
                const v = argAt(argc, k - 1);
                const cap = field(a, 2);
                if (n + 1 > cap) { const nd = allocCells(cap * 2 + 4); if (nd == 0) return V_NULL; var i: u32 = 0; while (i < n) : (i += 1) wr(nd + i + 1, rd(field(a, 3) + i)); setField(a, 3, nd); setField(a, 2, cap * 2 + 4); }
                else { var i: u32 = n; while (i > 0) : (i -= 1) wr(field(a, 3) + i, rd(field(a, 3) + i - 1)); }
                wr(field(a, 3), v); setField(a, 1, arrLen(a) + 1);
            }
            return fb(@floatFromInt(arrLen(a)));
        },
        .arr_slice => {
            var st = toI32(a0); var en = if (argc >= 2) toI32(argAt(argc, 1)) else @as(i32, @intCast(n));
            const ni: i32 = @intCast(n);
            if (st < 0) st += ni; if (en < 0) en += ni;
            if (st < 0) st = 0; if (en > ni) en = ni;
            const res = newArrayCap(@max(@as(u32, 4), @as(u32, @intCast(@max(0, en - st)))));
            var i = st;
            while (i < en) : (i += 1) _ = arrPush(res, arrGet(a, @intCast(i)));
            return res;
        },
        .arr_splice => {
            const st0 = toI32(a0); const st: u32 = @intCast(@min(@max(0, if (st0 < 0) st0 + @as(i32, @intCast(n)) else st0), @as(i32, @intCast(n))));
            const del: u32 = if (argc >= 2) @intCast(@min(@max(0, toI32(argAt(argc, 1))), @as(i32, @intCast(n - st)))) else n - st;
            const rem = newArray();
            var i: u32 = st; while (i < st + del) : (i += 1) _ = arrPush(rem, arrGet(a, i));
            const ins = if (argc > 2) argc - 2 else 0;
            const newlen = n - del + ins;
            const cap = field(a, 2);
            var nd = field(a, 3);
            if (newlen > cap) { nd = allocCells(newlen + 8); if (nd == 0) return rem; const od = field(a, 3); var k: u32 = 0; while (k < st) : (k += 1) wr(nd + k, rd(od + k)); setField(a, 3, nd); setField(a, 2, newlen + 8); }
            if (ins < del) {
                // Removal: shift the tail down in ascending order so each
                // source cell is read before an earlier write can overwrite it.
                var j: u32 = st;
                while (j + del < n) : (j += 1) wr(nd + j + ins, rd(nd + j + del));
            } else if (ins > del) {
                // Insertion: shift the tail up in descending order.
                var k: u32 = n;
                while (k > st + del) : (k -= 1) wr(nd + k - 1 - del + ins, rd(nd + k - 1));
            }
            var k: u32 = 0; while (k < ins) : (k += 1) wr(nd + st + k, argAt(argc, k + 2));
            setField(a, 1, newlen);
            return rem;
        },
        .arr_indexOf, .arr_lastIndexOf => {
            if (id == .arr_indexOf) {
                var i: u32 = if (argc >= 2) @intCast(@max(0, toI32(argAt(argc, 1)))) else 0;
                while (i < n) : (i += 1) if (valEq(arrGet(a, i), a0, true)) return fb(@floatFromInt(i));
            } else {
                var i: i32 = if (argc >= 2) toI32(argAt(argc, 1)) else @as(i32, @intCast(n)) - 1;
                if (i >= @as(i32, @intCast(n))) i = @as(i32, @intCast(n)) - 1;
                while (i >= 0) : (i -= 1) if (valEq(arrGet(a, @intCast(i)), a0, true)) return fb(@floatFromInt(i));
            }
            return fb(-1);
        },
        .arr_includes => {
            const r = biArr(a, .arr_indexOf, argc);
            return if (numOf(r) >= 0) V_TRUE else V_FALSE;
        },
        .arr_join => {
            var sb: [16]u8 = undefined;
            const sep = if (argc >= 1 and a0 != V_UNDEF) valToStrTmp(a0, &sb) else ",";
            var out: [1024]u8 = undefined;
            var len: usize = 0;
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                var eb: [64]u8 = undefined;
                const es = valToStrTmp(arrGet(a, i), &eb);
                if (len + es.len + sep.len <= out.len) { @memcpy(out[len .. len + es.len], es); len += es.len; }
                if (i + 1 < n and len + sep.len <= out.len) { @memcpy(out[len .. len + sep.len], sep); len += sep.len; }
            }
            return newStrBytes(out[0..len]);
        },
        .arr_forEach, .arr_map, .arr_filter, .arr_some, .arr_every, .arr_find, .arr_findIndex, .arr_reduce => {
            if (!isBuiltin(a0)) { setErr(3, 0); return V_UNDEF; }
            const res = if (id == .arr_map or id == .arr_filter) newArray() else V_UNDEF;
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                pushArg(arrGet(a, i)); pushArg(fb(@floatFromInt(i))); pushArg(a);
                const r = callBuiltinValue(a0, V_UNDEF, 3);
                dropArgs(3);
                switch (id) {
                    .arr_forEach => {},
                    .arr_map => _ = arrPush(res, r),
                    .arr_filter => if (truthy(r)) { _ = arrPush(res, arrGet(a, i)); },
                    .arr_some => if (truthy(r)) return V_TRUE,
                    .arr_every => if (!truthy(r)) return V_FALSE,
                    .arr_find => if (truthy(r)) return arrGet(a, i),
                    .arr_findIndex => if (truthy(r)) return fb(@floatFromInt(i)),
                    else => {},
                }
            }
            return switch (id) {
                .arr_forEach => V_UNDEF, .arr_map, .arr_filter => res,
                .arr_some => V_FALSE, .arr_every => V_TRUE, .arr_find => V_UNDEF, .arr_findIndex => fb(-1), else => V_UNDEF,
            };
        },
        .arr_reverse => {
            var i: u32 = 0;
            while (i < n / 2) : (i += 1) { const x = arrGet(a, i); arrSet(a, i, arrGet(a, n - 1 - i)); arrSet(a, n - 1 - i, x); }
            return a;
        },
        .arr_sort => {
            var i: u32 = 1;
            while (i < n) : (i += 1) {
                const x = arrGet(a, i); var j = i;
                while (j > 0) : (j -= 1) {
                    var b0: [64]u8 = undefined; var b1: [64]u8 = undefined;
                    const s0 = valToStrTmp(arrGet(a, j - 1), &b0);
                    const s1 = valToStrTmp(x, &b1);
                    const cmp: i32 = if (argc >= 1 and isBuiltin(a0)) blk: { pushArg(arrGet(a, j - 1)); pushArg(x); const r = callBuiltinValue(a0, V_UNDEF, 2); dropArgs(2); break :blk toI32(r); } else if (std.mem.order(u8, s0, s1) == .gt) 1 else -1;
                    if (cmp <= 0) break;
                    arrSet(a, j, arrGet(a, j - 1));
                }
                arrSet(a, j, x);
            }
            return a;
        },
        .arr_concat => {
            const res = newArray();
            var i: u32 = 0; while (i < n) : (i += 1) _ = arrPush(res, arrGet(a, i));
            var k: u32 = 0; while (k < argc) : (k += 1) {
                const v = argAt(argc, k);
                if (kindOf(v) == K_ARR) { var j: u32 = 0; while (j < arrLen(v)) : (j += 1) _ = arrPush(res, arrGet(v, j)); }
                else _ = arrPush(res, v);
            }
            return res;
        },
        .arr_fill => {
            var i: u32 = 0; while (i < n) : (i += 1) arrSet(a, i, a0); return a;
        },
        .arr_at => {
            var i = toI32(a0); if (i < 0) i += @as(i32, @intCast(n));
            if (i < 0 or i >= @as(i32, @intCast(n))) return V_UNDEF;
            return arrGet(a, @intCast(i));
        },
        .arr_values => {
            const res = newArray(); var i: u32 = 0; while (i < n) : (i += 1) _ = arrPush(res, arrGet(a, i)); return res;
        },
        else => return V_UNDEF,
    }
}

fn biTyped(h: u32, id: B, argc: u32) u32 {
    const n = field(h, 2);
    const a0 = argAt(argc, 0);
    switch (id) {
        .ta_set => {
            if (kindOf(a0) == K_TYPED or kindOf(a0) == K_ARR) {
                const off: u32 = if (argc >= 2) @intCast(@max(0, toI32(argAt(argc, 1)))) else 0;
                const srcn: u32 = if (kindOf(a0) == K_TYPED) field(a0, 2) else arrLen(a0);
                var i: u32 = 0;
                while (i < srcn and off + i < n) : (i += 1) {
                    const v = if (kindOf(a0) == K_TYPED) typedGet(a0, i) else arrGet(a0, i);
                    typedSet(h, off + i, v);
                }
            }
            return V_UNDEF;
        },
        .ta_fill => { var i: u32 = 0; while (i < n) : (i += 1) typedSet(h, i, a0); return h; },
        .ta_slice => {
            const res = newTyped(field(h, 1), n);
            var i: u32 = 0; while (i < n) : (i += 1) typedSet(res, i, typedGet(h, i));
            return res;
        },
        .ta_subarray => return h,
        else => return V_UNDEF,
    }
}
fn biSet(s: u32, id: B, argc: u32) u32 {
    const a0 = argAt(argc, 0);
    switch (id) {
        .set_add => { _ = setAdd(s, a0); return s; },
        .set_has => return if (setHas(s, a0)) V_TRUE else V_FALSE,
        .set_delete => {
            const n = field(s, 1);
            var i: u32 = 0; var w: u32 = 0; var found = false;
            while (i < n) : (i += 1) {
                const v = rd(field(s, 3) + i);
                if (valEq(v, a0, true)) { found = true; continue; }
                wr(field(s, 3) + w, v); w += 1;
            }
            setField(s, 1, w);
            return if (found) V_TRUE else V_FALSE;
        },
        .set_clear => { setField(s, 1, 0); return V_UNDEF; },
        .set_values, .set_keys => {
            const res = newArray();
            var i: u32 = 0; while (i < field(s, 1)) : (i += 1) _ = arrPush(res, rd(field(s, 3) + i));
            return res;
        },
        .set_entries => {
            const res = newArray();
            var i: u32 = 0; while (i < field(s, 1)) : (i += 1) { const pair = newArray(); _ = arrPush(pair, rd(field(s, 3) + i)); _ = arrPush(pair, rd(field(s, 3) + i)); _ = arrPush(res, pair); }
            return res;
        },
        .set_forEach => {
            if (!isBuiltin(a0)) { setErr(3, 0); return V_UNDEF; }
            var i: u32 = 0;
            while (i < field(s, 1)) : (i += 1) {
                const v = rd(field(s, 3) + i);
                pushArg(v); pushArg(v); pushArg(s);
                _ = callBuiltinValue(a0, V_UNDEF, 3);
                dropArgs(3);
            }
            return V_UNDEF;
        },
        else => return V_UNDEF,
    }
}
fn biMap(m: u32, id: B, argc: u32) u32 {
    const a0 = argAt(argc, 0);
    switch (id) {
        .map_set => { _ = mapSet(m, a0, argAt(argc, 1)); return m; },
        .map_get => { const i = mapFind(m, a0); if (i < 0) return V_UNDEF; return rd(field(m, 3) + @as(u32, @intCast(i)) * 2 + 1); },
        .map_has => return if (mapFind(m, a0) >= 0) V_TRUE else V_FALSE,
        .map_delete => {
            const n = field(m, 1);
            var i: u32 = 0; var w: u32 = 0; var found = false;
            while (i < n) : (i += 1) {
                const k = rd(field(m, 3) + i * 2);
                if (valEq(k, a0, true)) { found = true; continue; }
                wr(field(m, 3) + w * 2, k); wr(field(m, 3) + w * 2 + 1, rd(field(m, 3) + i * 2 + 1)); w += 1;
            }
            setField(m, 1, w);
            return if (found) V_TRUE else V_FALSE;
        },
        .map_clear => { setField(m, 1, 0); return V_UNDEF; },
        .map_values => {
            const res = newArray(); var i: u32 = 0; while (i < field(m, 1)) : (i += 1) _ = arrPush(res, rd(field(m, 3) + i * 2 + 1)); return res;
        },
        .map_keys => {
            const res = newArray(); var i: u32 = 0; while (i < field(m, 1)) : (i += 1) _ = arrPush(res, rd(field(m, 3) + i * 2)); return res;
        },
        .map_entries => {
            const res = newArray(); var i: u32 = 0; while (i < field(m, 1)) : (i += 1) { const pair = newArray(); _ = arrPush(pair, rd(field(m, 3) + i * 2)); _ = arrPush(pair, rd(field(m, 3) + i * 2 + 1)); _ = arrPush(res, pair); } return res;
        },
        .map_forEach => {
            if (!isBuiltin(a0)) { setErr(3, 0); return V_UNDEF; }
            var i: u32 = 0;
            while (i < field(m, 1)) : (i += 1) {
                pushArg(rd(field(m, 3) + i * 2 + 1)); pushArg(rd(field(m, 3) + i * 2)); pushArg(m);
                _ = callBuiltinValue(a0, V_UNDEF, 3); dropArgs(3);
            }
            return V_UNDEF;
        },
        else => return V_UNDEF,
    }
}

// ---- events / work queue ----
fn mkEvent(typ: []const u8, target: u32) u32 {
    const e = newPlain();
    setPropC(e, "__lila_ev", V_TRUE);
    setPropC(e, "type", newStrBytes(typ));
    setPropC(e, "target", target);
    setPropC(e, "currentTarget", target);
    setPropC(e, "repeat", V_FALSE);
    setPropC(e, "key", newStrBytes(""));
    setPropC(e, "pointerId", fb(1.0));
    setPropC(e, "clientX", fb(0.0));
    setPropC(e, "clientY", fb(0.0));
    setPropC(e, "preventDefault", mkB(@intFromEnum(B.ev_prevent)));
    setPropC(e, "stopPropagation", mkB(@intFromEnum(B.ev_stop)));
    return e;
}
fn pushWork(cb: u32, thisv: u32, argc: u32, argv: []const u32) void {
    const item = newPlain();
    setPropC(item, "cb", cb);
    setPropC(item, "this", thisv);
    const a = newArrayCap(@max(4, argc));
    var i: u32 = 0;
    while (i < argc) : (i += 1) _ = arrPush(a, argv[i]);
    setPropC(item, "args", a);
    _ = arrPush(rd(H_EVENTS), item);
}
fn dispatchOn(h: u32, la: u32, typ: []const u8, ev: u32) void {
    if (kindOf(la) != K_ARR) return;
    const n = arrLen(la);
    var i: u32 = 0;
    while (i + 1 < n) : (i += 2) {
        if (strBytesEq(arrGet(la, i), typ)) {
            const argv = [1]u32{ev};
            pushWork(arrGet(la, i + 1), h, 1, &argv);
        }
    }
}
fn keyNameForBit(bit: u5) []const u8 {
    return switch (bit) {
        0 => "ArrowLeft", 1 => "ArrowRight", 2 => "ArrowUp", 3 => "ArrowDown",
        4 => " ", 5 => "w", 6 => "a", 7 => "b", 8 => "Enter", 9 => "Escape",
        else => "",
    };
}
var raf_now_acc: f64 = 0;
var last_emit_now: f64 = -1;
fn frameBegin() void {
    const tick = rd(H_TICK) + 1;
    wr(H_TICK, tick);
    var now64: f64 = 0;
    if (GLREAL_ON and clk_has_next) {
        // Slice E5: host-fed exact per-tick timestamp (cart compare clock API).
        now64 = clk_next_ms;
        clk_has_next = false;
        raf_now_acc = now64;
    } else {
        if (tick == 1) raf_now_acc = if (GLREAL_ON and clk_origin_set) @as(f64, @floatCast(clk_origin_f32)) else 0;
        raf_now_acc += 1000.0 / 60.0;
        now64 = raf_now_acc;
    }
    if (last_emit_now >= 0 and now64 <= last_emit_now + 1e-6) {
        now64 = last_emit_now + 1000.0 / 60.0;
        raf_now_acc = now64;
    }
    last_emit_now = now64;
    const hi: f32 = @floatCast(now64);
    const r1: f64 = now64 - @as(f64, hi);
    const mid: f32 = @floatCast(r1);
    const r2: f64 = r1 - @as(f64, mid);
    const lo: f32 = @floatCast(r2);
    const now: f32 = hi;
    wr(H_NOW, fb(now));
    const cur_in = c.rd32(c.ADDR_INPUT);
    if (tick == 1) wr(H_RNG, 0x9E3779B9 ^ cur_in);
    const prev_in = rd(H_PREV_IN);
    const diff = cur_in ^ prev_in;
    const g = rd(H_GLOBALS);
    var la: u32 = V_UNDEF;
    if (getPropName(rd(hIdx(g) + 2), "__listeners")) |x| la = x;
    var bit: u5 = 0;
    while (bit < 10) : (bit += 1) {
        const mask: u32 = @as(u32, 1) << bit;
        if ((diff & mask) != 0) {
            const down = (cur_in & mask) != 0;
            const ev = mkEvent(if (down) "keydown" else "keyup", V_UNDEF);
            setPropC(ev, "key", newStrBytes(keyNameForBit(bit)));
            if (kindOf(la) == K_ARR) {
                const n = arrLen(la);
                var i: u32 = 0;
                while (i + 1 < n) : (i += 2) {
                    if (strBytesEq(arrGet(la, i), if (down) "keydown" else "keyup")) {
                        const argv = [1]u32{ev};
                        if (trace_on) {
                            var bb: [8]u8 = undefined;
                            const bs = std.fmt.bufPrint(&bb, "{d}", .{bit}) catch "?";
                            traceParts("KEYD", bs, if (down) "down" else "up", keyNameForBit(bit), "");
                        }
                        pushWork(arrGet(la, i + 1), g, 1, &argv);
                    }
                }
            }
        }
    }
    wr(H_PREV_IN, cur_in);
    // snapshot rAF next -> current, enqueue callbacks with timestamp
    const raf_c = rd(H_RAFC); const raf_n = rd(H_RAFN);
    const rn = arrLen(raf_n);
    var i: u32 = 0;
    while (i < rn) : (i += 1) {
        const fnv = arrGet(raf_n, i);
        const argv = [3]u32{fb(hi), fb(mid), fb(lo)};
        pushWork(fnv, V_UNDEF, 3, &argv);
    }
    setField(raf_n, 1, 0);
    _ = raf_c;
}
fn pumpReady() bool {
    const q = rd(H_EVENTS);
    if (arrLen(q) > 0) {
        const item = arrGet(q, 0);
        // shift
        const n = arrLen(q);
        var i: u32 = 1; while (i < n) : (i += 1) arrSet(q, i - 1, arrGet(q, i));
        setField(q, 1, n - 1);
        const cb = getPropC(item, "cb");
        const thisv = getPropC(item, "this");
        const args = getPropC(item, "args");
        wr(H_CUR_CB, cb); wr(H_CUR_THIS, thisv);
        if (trace_on) traceParts("PUMPCB", traceTarget(cb), traceTarget(thisv), "", "");
        const argc = arrLen(args);
        wr(H_CUR_ARGC, fb(@floatFromInt(argc)));
        wr(H_ARGC, 0);
        var k: u32 = 0; while (k < argc) : (k += 1) pushArg(arrGet(args, k));
        return true;
    }
    // due timers
    const timers = rd(H_TIMERS);
    const tn = arrLen(timers);
    const tick = rd(H_TICK);
    var ii: u32 = 0;
    while (ii < tn) : (ii += 1) {
        const it = arrGet(timers, ii);
        if (getPropC(it, "done") == V_TRUE) continue;
        const due = toU32(getPropC(it, "due"));
        if (due <= tick) {
            setPropC(it, "done", V_TRUE);
            const fnv = getPropC(it, "cb");
            wr(H_CUR_CB, fnv); wr(H_CUR_THIS, V_UNDEF); wr(H_CUR_ARGC, fb(0.0)); wr(H_ARGC, 0);
            return true;
        }
    }
    return false;
}
fn frameEnd() void {
    gl.present();
    compositeOverlay();
    dbg_present +%= 1;
    const top = c.ADDR_POOLPLANE + rd(H_BUMP) * 4 + 64;
    layout.setSimUsed(@min(top, c.MEM_SIZE));
}

// ---- GL context ----
fn makeGLContext() u32 {
    const ctx = newPlain();
    const methods = .{
        .{ "createShader", B.gl_create_shader }, .{ "shaderSource", B.gl_shader_source }, .{ "compileShader", B.gl_compile_shader },
        .{ "getShaderParameter", B.gl_get_shader_param }, .{ "getShaderInfoLog", B.gl_get_shader_log },
        .{ "createProgram", B.gl_create_program }, .{ "attachShader", B.gl_attach_shader }, .{ "linkProgram", B.gl_link_program },
        .{ "getProgramParameter", B.gl_get_program_param }, .{ "getProgramInfoLog", B.gl_get_program_log },
        .{ "useProgram", B.gl_use_program }, .{ "getAttribLocation", B.gl_get_attrib_loc }, .{ "getUniformLocation", B.gl_get_uniform_loc },
        .{ "enableVertexAttribArray", B.gl_enable_attrib }, .{ "vertexAttribPointer", B.gl_vertex_attrib },
        .{ "createBuffer", B.gl_create_buffer }, .{ "bindBuffer", B.gl_bind_buffer }, .{ "bufferData", B.gl_buffer_data },
        .{ "uniformMatrix4fv", B.gl_uniform_mat4 }, .{ "uniform3f", B.gl_uniform3f }, .{ "uniform3fv", B.gl_uniform3fv },
        .{ "uniform4fv", B.gl_uniform4fv }, .{ "uniform2f", B.gl_uniform2f }, .{ "uniform1f", B.gl_uniform1f }, .{ "uniform1i", B.gl_uniform1i },
        .{ "clearColor", B.gl_clear_color }, .{ "clear", B.gl_clear }, .{ "enable", B.gl_enable }, .{ "disable", B.gl_disable },
        .{ "viewport", B.gl_viewport }, .{ "drawElements", B.gl_draw_elements }, .{ "drawArrays", B.gl_draw_arrays },
        .{ "present", B.gl_present },
    };
    inline for (methods) |e| setPropC(ctx, e[0], mkB(@intFromEnum(e[1])));
    setPropC(ctx, "ARRAY_BUFFER", fb(34962.0)); setPropC(ctx, "ELEMENT_ARRAY_BUFFER", fb(34963.0));
    setPropC(ctx, "STATIC_DRAW", fb(35044.0)); setPropC(ctx, "DYNAMIC_DRAW", fb(35048.0));
    setPropC(ctx, "FLOAT", fb(5126.0)); setPropC(ctx, "UNSIGNED_SHORT", fb(5123.0)); setPropC(ctx, "UNSIGNED_BYTE", fb(5121.0));
    setPropC(ctx, "UNSIGNED_INT", fb(5125.0)); setPropC(ctx, "TRIANGLES", fb(4.0)); setPropC(ctx, "TRIANGLE_STRIP", fb(5.0));
    setPropC(ctx, "LINK_STATUS", fb(35714.0)); setPropC(ctx, "COMPILE_STATUS", fb(35713.0));
    setPropC(ctx, "DEPTH_TEST", fb(2929.0)); setPropC(ctx, "CULL_FACE", fb(2884.0)); setPropC(ctx, "BLEND", fb(3042.0));
    setPropC(ctx, "DEPTH_BUFFER_BIT", fb(256.0)); setPropC(ctx, "COLOR_BUFFER_BIT", fb(16384.0));
    setPropC(ctx, "VERTEX_SHADER", fb(35633.0)); setPropC(ctx, "FRAGMENT_SHADER", fb(35632.0));
    return ctx;
}

fn roWord(i: u32) u32 {
    const sid = rd(H_ROSID) & 0xFF;
    if (sid >= c.MAX_ARRS or i >= @as(u32, c.arr_cap[sid])) return 0;
    if (sid >= c.n_arrs) return 0;
    return c.rd32(c.garrElem(sid, i));
}
fn roBytes(off: u32, len: u32, out: []u8) usize {
    const n = @min(len, @as(u32, @intCast(out.len)));
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const w = roWord(off + i / 4);
        out[i] = @intCast((w >> @intCast((i % 4) * 8)) & 0xFF);
    }
    return n;
}
fn roStrBytes(off: u32, len: u32, out: []u8) usize {
    if (len == 0) return 0;
    const w0 = roWord(off);
    // tolerate Q24.8 per-cell byte packing as well as packed raw bytes
    if ((w0 & 0xFF) == 0 and ((w0 >> 8) & 0xFF) != 0) {
        const n = @min(len, @as(u32, @intCast(out.len)));
        var i: u32 = 0;
        while (i < n) : (i += 1) out[i] = @intCast((roWord(off + i) >> 8) & 0xFF);
        return n;
    }
    return roBytes(off, len, out);
}
fn readF32Array(v: u32, out: []f32) usize {
    if (kindOf(v) == K_TYPED and field(v, 1) == 0) {
        const n = @min(field(v, 2), @as(u32, @intCast(out.len)));
        var i: u32 = 0; while (i < n) : (i += 1) out[i] = @bitCast(rd(field(v, 3) + i));
        return n;
    }
    if (kindOf(v) == K_ARR) {
        const n = @min(arrLen(v), @as(u32, @intCast(out.len)));
        var i: u32 = 0; while (i < n) : (i += 1) out[i] = numOf(arrGet(v, i));
        return n;
    }
    return 0;
}
fn readU16Array(v: u32, out: []u16) usize {
    if (kindOf(v) == K_TYPED) {
        const tk = field(v, 1);
        const n = @min(field(v, 2), @as(u32, @intCast(out.len)));
        var i: u32 = 0; while (i < n) : (i += 1) out[i] = @intCast(toU32(typedGet(v, i)) & 0xFFFF);
        _ = tk;
        return n;
    }
    if (kindOf(v) == K_ARR) {
        const n = @min(arrLen(v), @as(u32, @intCast(out.len)));
        var i: u32 = 0; while (i < n) : (i += 1) out[i] = @intCast(toU32(arrGet(v, i)) & 0xFFFF);
        return n;
    }
    return 0;
}
// ---- Slice D: real-context bridge (DOMJS_GLREAL build) ----
// Same call boundary as the software raster: when the DOMJS_GLREAL build is
// loaded and the host enables real mode, every WebGL call is forwarded to the
// host JS bridge `env.lila_gl_bridge`, which issues it on a real WebGL context.
// Handles and uniform-slot numbers come from the software path so the runtime
// and the host agree on ids; rendering returns come from the real driver when
// they can differ (compile/link status, logs, attrib locations).
pub const GLREAL_ON: bool = engine_config.DOMJS_GLREAL;
extern "env" fn lila_gl_bridge(op: u32, a: u32, b: u32, c0: u32, d: u32, e: u32, f: u32) u32;
var gl_real_on: bool = false;
pub fn glRealSet(on: i32) callconv(.c) void { gl_real_on = on != 0; }
fn glReal() bool { return GLREAL_ON and gl_real_on; }

// ---- Slice E5: compare-host clock and event API (DOMJS_GLREAL build) ----
// The compiled cart reads performance.now() once at script start (`let last =
// performance.now()`). That builtin is an f32 cell (H_NOW), so the initial
// origin must be exactly representable in f32; clockSetOrigin rejects any
// other value instead of silently rounding it. Every later frame timestamp is
// fed as an exact f64 by the host before lila_frame and split into the same
// hi/mid/lo f32 limbs the E1 clock bridge already reconstructs in f64, so no
// f32 truncation of the per-tick timestamp happens. With no host clock calls
// the old fixed 60 Hz accumulation from 0 is unchanged (the default wasm
// build has GLREAL_ON = false and compiles this code out).
var clk_origin_set: bool = false;
var clk_origin_f32: f32 = 0;
var clk_next_ms: f64 = 0;
var clk_has_next: bool = false;
pub fn clockSetOrigin(origin_ms: f64) i32 {
    if (!GLREAL_ON) return -2;
    const f: f32 = @floatCast(origin_ms);
    if (@as(f64, @floatCast(f)) != origin_ms) return -1;
    clk_origin_set = true;
    clk_origin_f32 = f;
    clk_has_next = false;
    if (rd(H_MAGIC) == MAGIC) wr(H_NOW, fb(f));
    return 0;
}
pub fn clockSetNext(now_ms: f64) void {
    if (!GLREAL_ON) return;
    clk_next_ms = now_ms;
    clk_has_next = true;
}
/// Dispatch a DOM click on the element with this id (buttons/listeners the
/// original page reads: startBtn, pauseBtn, resumeBtn, ...). Returns 1 when
/// dispatched, 0 when no element has that id, -2 when the API is not built in.
pub fn hostClick(id: []const u8) i32 {
    if (!GLREAL_ON) return -2;
    if (!isActive()) return 0;
    const h = domFindIdBytes(id);
    if (h == 0 or kindOf(h) != K_DOM) return 0;
    const ev = mkEvent("click", h);
    if (trace_on) traceParts("CLICK", traceTarget(h), "dispatch", "", "");
    dispatchOn(h, field(h, 9), "click", ev);
    return 1;
}
/// Dispatch a pointer event the way the original page listens for it:
/// pointerdown/pointermove go to the element listeners of `target_id` (canvas
/// "c" or button "boostBtn"); pointerup/pointercancel go to the global window
/// listeners (the original registers those on window). clientX/clientY are
/// logical 512x384 page pixels, pointerId is the touch/mouse pointer id.
/// mouse/touch event names are accepted and dispatched to matching listeners
/// only if a cart registers any (Turbo Rush registers only pointer events).
pub fn hostPointer(typ: []const u8, target_id: []const u8, x: f32, y: f32, pid: i32, ptype: []const u8) i32 {
    if (!GLREAL_ON) return -2;
    if (!isActive()) return 0;
    const g = rd(H_GLOBALS);
    const global_ev = std.mem.eql(u8, typ, "pointerup") or std.mem.eql(u8, typ, "pointercancel") or
        std.mem.eql(u8, typ, "mouseup") or std.mem.eql(u8, typ, "touchend") or std.mem.eql(u8, typ, "touchcancel");
    const target_h = if (target_id.len > 0) domFindIdBytes(target_id) else 0;
    const canvas_h = domFindIdBytes("c");
    const ev_target = if (target_h != 0 and kindOf(target_h) == K_DOM) target_h else if (canvas_h != 0 and kindOf(canvas_h) == K_DOM) canvas_h else g;
    const ev = mkEvent(typ, ev_target);
    if (trace_on) traceParts("POINTER", typ, traceTarget(target_h), if (global_ev) "window" else traceTarget(target_h), "");
    setPropC(ev, "clientX", fb(x));
    setPropC(ev, "clientY", fb(y));
    setPropC(ev, "pointerId", fb(@floatFromInt(pid)));
    setPropC(ev, "pointerType", newStrBytes(ptype));
    if (global_ev) {
        var la: u32 = V_UNDEF;
        if (getPropName(rd(hIdx(g) + 2), "__listeners")) |a| la = a;
        dispatchOn(g, la, typ, ev);
        return 1;
    }
    if (target_h == 0 or kindOf(target_h) != K_DOM) return 0;
    dispatchOn(target_h, field(target_h, 9), typ, ev);
    return 1;
}

// ---- Slice A11: generic live host bridge (DOMJS_GLREAL build only) ----
// Viewport override: lets a live host give the cart the real window size and
// devicePixelRatio, and queues the cart's own `resize` listeners on change.
// Everything here is read-only with respect to the hashed engine heap except
// for the host-driven setters and event dispatches themselves.
var live_view_on: bool = false;
var live_w: f32 = 512.0;
var live_h: f32 = 384.0;
var live_dpr: f32 = 1.0;
pub fn liveViewportSet(w: f32, h: f32, dpr: f32) i32 {
    if (!GLREAL_ON) return -2;
    if (!(w > 0.0) or !(h > 0.0) or !(dpr > 0.0)) return -1;
    live_view_on = true;
    live_w = w;
    live_h = h;
    live_dpr = dpr;
    if (isActive()) {
        const g = rd(H_GLOBALS);
        setPropC(g, "innerWidth", fb(w));
        setPropC(g, "innerHeight", fb(h));
        setPropC(g, "devicePixelRatio", fb(dpr));
        const ev = mkEvent("resize", g);
        if (getPropName(rd(hIdx(g) + 2), "__listeners")) |la| dispatchOn(g, la, "resize", ev);
    }
    return 0;
}

// DOM-style bubbling: element listeners from target up to the root, then the
// window/global listeners. The event keeps its real `target`; `currentTarget`
// changes per listener run, like a browser event.
fn dispatchBubble(target_h: u32, typ: []const u8, ev: u32) i32 {
    if (kindOf(target_h) != K_DOM) return 0;
    var cur = target_h;
    var guard: u32 = 0;
    while (kindOf(cur) == K_DOM and guard < 64) : (guard += 1) {
        setPropC(ev, "currentTarget", cur);
        dispatchOn(cur, field(cur, 9), typ, ev);
        cur = field(cur, 3);
    }
    const g = rd(H_GLOBALS);
    setPropC(ev, "currentTarget", g);
    if (getPropName(rd(hIdx(g) + 2), "__listeners")) |la| dispatchOn(g, la, typ, ev);
    return 1;
}
pub fn hostClickHandle(h: u32) i32 {
    if (!GLREAL_ON) return -2;
    if (!isActive()) return 0;
    if (kindOf(h) != K_DOM) return 0;
    const ev = mkEvent("click", h);
    if (trace_on) traceParts("CLICK", traceTarget(h), "handle", "", "");
    return dispatchBubble(h, "click", ev);
}
pub fn hostPointerHandle(typ: []const u8, target_h: u32, x: f32, y: f32, pid: i32, ptype: []const u8) i32 {
    if (!GLREAL_ON) return -2;
    if (!isActive()) return 0;
    if (kindOf(target_h) != K_DOM) return 0;
    const ev = mkEvent(typ, target_h);
    setPropC(ev, "clientX", fb(x));
    setPropC(ev, "clientY", fb(y));
    setPropC(ev, "pointerId", fb(@floatFromInt(pid)));
    setPropC(ev, "pointerType", newStrBytes(ptype));
    if (trace_on) traceParts("POINTER", typ, traceTarget(target_h), "handle", "");
    return dispatchBubble(target_h, typ, ev);
}
pub fn hostSetValue(h: u32, s: []const u8) i32 {
    if (!GLREAL_ON) return -2;
    if (!isActive()) return 0;
    if (kindOf(h) != K_DOM) return 0;
    setPropC(h, "value", newStrBytes(s));
    return 1;
}

// Audio graph bridge: the runtime keeps its deterministic virtual AudioContext
// objects, and (only when a live host enables it) also records every graph
// operation into a static log outside the heap. The host drains the log after
// each frame and mirrors the graph onto a real window.AudioContext. No wasm
// imports and no heap state change, so deterministic modes stay identical.
const AudioEv = extern struct {
    op: u32 = 0,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,
    d: u32 = 0,
    e: u32 = 0,
    f: u32 = 0,
    g: u32 = 0,
};
const AUDIO_LOG_N: usize = 4096;
var audio_ev_buf: [AUDIO_LOG_N]AudioEv = undefined;
var audio_ev_n: usize = 0;
var audio_live_on: bool = false;
const AMAP_N: usize = 2048;
var anode_k: [AMAP_N]u32 = [_]u32{0} ** AMAP_N;
var anode_v1: [AMAP_N]u32 = [_]u32{0} ** AMAP_N;
var anode_v2: [AMAP_N]u32 = [_]u32{0} ** AMAP_N;
var aparam_k: [AMAP_N]u32 = [_]u32{0} ** AMAP_N;
var aparam_v1: [AMAP_N]u32 = [_]u32{0} ** AMAP_N;
var aparam_v2: [AMAP_N]u32 = [_]u32{0} ** AMAP_N;
fn amapPut(keys: *[AMAP_N]u32, v1s: *[AMAP_N]u32, v2s: *[AMAP_N]u32, h: u32, v1: u32, v2: u32) void {
    if (h == 0) return;
    var i: usize = @as(usize, (h *% 2654435761) & (AMAP_N - 1));
    var g: u32 = 0;
    while (g < AMAP_N) : (g += 1) {
        if (keys[i] == 0 or keys[i] == h) {
            keys[i] = h;
            v1s[i] = v1;
            v2s[i] = v2;
            return;
        }
        i = (i + 1) & (AMAP_N - 1);
    }
}
fn amapGet(keys: *const [AMAP_N]u32, v1s: *const [AMAP_N]u32, v2s: *const [AMAP_N]u32, h: u32, o1: *u32, o2: *u32) bool {
    if (h == 0) return false;
    var i: usize = @as(usize, (h *% 2654435761) & (AMAP_N - 1));
    var g: u32 = 0;
    while (g < AMAP_N) : (g += 1) {
        if (keys[i] == 0) return false;
        if (keys[i] == h) {
            o1.* = v1s[i];
            o2.* = v2s[i];
            return true;
        }
        i = (i + 1) & (AMAP_N - 1);
    }
    return false;
}
fn audioEmit(op: u32, a: u32, b: u32, c0: u32, d: u32, e: u32) void {
    if (!GLREAL_ON or !audio_live_on) return;
    if (audio_ev_n >= audio_ev_buf.len) return;
    audio_ev_buf[audio_ev_n] = .{ .op = op, .a = a, .b = b, .c = c0, .d = d, .e = e, .f = 0, .g = 0 };
    audio_ev_n += 1;
}
fn audioResetAll() void {
    audio_ev_n = 0;
    audio_live_on = false;
    var i: usize = 0;
    while (i < AMAP_N) : (i += 1) {
        anode_k[i] = 0; anode_v1[i] = 0; anode_v2[i] = 0;
        aparam_k[i] = 0; aparam_v1[i] = 0; aparam_v2[i] = 0;
    }
}
pub fn audioEnable(on: i32) void {
    if (!GLREAL_ON) return;
    audio_live_on = on != 0;
    if (audio_live_on) audio_ev_n = 0;
}
pub fn audioLogPtr() i32 { return @intCast(@intFromPtr(&audio_ev_buf)); }
pub fn audioLogCount() i32 { return @intCast(audio_ev_n); }
pub fn audioLogClear() void { audio_ev_n = 0; }
fn audioRegisterNode(h: u32, kind: u32, extra1: u32, extra2: u32) void {
    if (!GLREAL_ON) return;
    amapPut(&anode_k, &anode_v1, &anode_v2, h, kind, 0);
    audioEmit(2, h, kind, extra1, extra2, 0);
}
fn audioRegisterParam(h: u32, owner: u32, code: u32) void {
    if (!GLREAL_ON) return;
    amapPut(&aparam_k, &aparam_v1, &aparam_v2, h, owner, code);
    audioEmit(3, h, owner, code, 0, 0);
}
fn audioRegisterCtx(ctx: u32, dest: u32) void {
    if (!GLREAL_ON) return;
    amapPut(&anode_k, &anode_v1, &anode_v2, dest, 9, 0);
    audioEmit(1, ctx, 0, 0, 0, 0);
    audioEmit(2, dest, 9, 0, 0, 0);
}
fn audioTypeCode(kind: u32, s: []const u8) u32 {
    if (kind == 2) {
        if (std.mem.eql(u8, s, "sine")) return 1;
        if (std.mem.eql(u8, s, "square")) return 2;
        if (std.mem.eql(u8, s, "sawtooth")) return 3;
        if (std.mem.eql(u8, s, "triangle")) return 4;
        return 0;
    }
    if (kind == 3) {
        if (std.mem.eql(u8, s, "lowpass")) return 1;
        if (std.mem.eql(u8, s, "highpass")) return 2;
        if (std.mem.eql(u8, s, "bandpass")) return 3;
        if (std.mem.eql(u8, s, "lowshelf")) return 4;
        if (std.mem.eql(u8, s, "highshelf")) return 5;
        if (std.mem.eql(u8, s, "peaking")) return 6;
        if (std.mem.eql(u8, s, "notch")) return 7;
        if (std.mem.eql(u8, s, "allpass")) return 8;
        return 0;
    }
    return 0;
}
fn audioOnSetProp(h: u32, key_h: u32, val: u32) void {
    if (!GLREAL_ON or !audio_live_on) return;
    var o1: u32 = 0;
    var o2: u32 = 0;
    if (amapGet(&aparam_k, &aparam_v1, &aparam_v2, h, &o1, &o2)) {
        if (keyIs(key_h, "value")) audioEmit(8, h, fb(numOf(val)), 0, 0, 0);
        return;
    }
    if (amapGet(&anode_k, &anode_v1, &anode_v2, h, &o1, &o2)) {
        const kind = o1;
        if (keyIs(key_h, "type")) {
            if (kind == 2 or kind == 3) {
                var tb: [32]u8 = undefined;
                const s = toBuf(val, &tb);
                audioEmit(10, h, 1, audioTypeCode(kind, s), 0, 0);
            }
        } else if (keyIs(key_h, "loop")) {
            audioEmit(10, h, 2, if (truthy(val)) 1 else 0, 0, 0);
        } else if (keyIs(key_h, "buffer")) {
            if (kind == 4) audioEmit(10, h, 3, val, 0, 0);
        }
    }
}
fn audioOnParamSched(param_h: u32, id: B, argc: u32, a0: u32) void {
    if (!GLREAL_ON or !audio_live_on) return;
    var o1: u32 = 0;
    var o2: u32 = 0;
    if (!amapGet(&aparam_k, &aparam_v1, &aparam_v2, param_h, &o1, &o2)) return;
    const method: u32 = switch (id) {
        .au_set_value => 0,
        .au_linear_ramp => 1,
        .au_exp_ramp => 2,
        .au_set_target => 3,
        else => 0,
    };
    const tv = if (argc >= 2) argAt(argc, 1) else V_UNDEF;
    const tcv = if (argc >= 3) argAt(argc, 2) else V_UNDEF;
    const time_bits: u32 = if (tv != V_UNDEF and tv != V_NULL) fb(numOf(tv)) else fb(0.0);
    const tc_bits: u32 = if (tcv != V_UNDEF and tcv != V_NULL) fb(numOf(tcv)) else fb(0.0);
    audioEmit(9, param_h, method, fb(numOf(a0)), time_bits, tc_bits);
}
fn audioOnBuiltin(ctx: u32, id: B, argc: u32) void {
    if (!GLREAL_ON or !audio_live_on) return;
    const a0 = argAt(argc, 0);
    switch (id) {
        .au_connect => audioEmit(4, ctx, a0, 0, 0, 0),
        .au_disconnect => audioEmit(5, ctx, a0, 0, 0, 0),
        .au_start, .au_stop => {
            var has: u32 = 0;
            var tbits: u32 = 0;
            if (argc >= 1 and a0 != V_UNDEF and a0 != V_NULL) {
                has = 1;
                tbits = fb(numOf(a0));
            }
            audioEmit(if (id == .au_start) 6 else 7, ctx, tbits, has, 0, 0);
        },
        .au_resume => audioEmit(11, ctx, 0, 0, 0, 0),
        .au_close => audioEmit(12, ctx, 0, 0, 0, 0),
        else => {},
    }
}

// Live DOM tree snapshot: CSS rules + every DOM node the program holds, in
// document order with parent handles. A generic host replays this into real
// HTML elements. Written to a static buffer outside the heap; read-only.
var snap_buf: [524288]u8 align(4) = undefined;
var snap_len: usize = 0;
var snap_ovf: bool = false;
var snap_nodes: u32 = 0;
fn snapU32(x: u32) void {
    if (snap_len + 4 > snap_buf.len) { snap_ovf = true; return; }
    snap_buf[snap_len] = @truncate(x);
    snap_buf[snap_len + 1] = @truncate(x >> 8);
    snap_buf[snap_len + 2] = @truncate(x >> 16);
    snap_buf[snap_len + 3] = @truncate(x >> 24);
    snap_len += 4;
}
fn snapPatch(off: usize, x: u32) void {
    if (off + 4 > snap_buf.len) return;
    snap_buf[off] = @truncate(x);
    snap_buf[off + 1] = @truncate(x >> 8);
    snap_buf[off + 2] = @truncate(x >> 16);
    snap_buf[off + 3] = @truncate(x >> 24);
}
fn snapBytes(b: []const u8) void {
    const rem: usize = if (snap_len < snap_buf.len) snap_buf.len - snap_len else 0;
    if (b.len + 4 > rem) snap_ovf = true;
    const n = @min(b.len, if (rem > 4) rem - 4 else 0);
    snapU32(@intCast(n));
    if (n > 0) {
        @memcpy(snap_buf[snap_len .. snap_len + n], b[0..n]);
        snap_len += n;
    }
}
fn snapStrVal(v: u32) void {
    if (kindOf(v) == K_STR) {
        var b: [2048]u8 = undefined;
        snapBytes(toBuf(v, &b));
        return;
    }
    var b: [128]u8 = undefined;
    snapBytes(valToStrTmp(v, &b));
}
fn snapStyle(h: u32) void {
    var buf: [2048]u8 = undefined;
    var n: usize = 0;
    if (kindOf(h) == K_DOM) {
        const st = field(h, 7);
        if (kindOf(st) == K_STYLE) {
            var p = rd(hIdx(st) + 2);
            var guard: u32 = 0;
            while (p != 0 and guard < 512) : (guard += 1) {
                var kb: [96]u8 = undefined;
                var vb: [512]u8 = undefined;
                const key = toBuf(rd(p + 1), &kb);
                const v = rd(p + 2);
                var vv: []const u8 = "";
                if (kindOf(v) == K_STR) vv = toBuf(v, &vb) else vv = valToStrTmp(v, &vb);
                if (key.len > 0 and key[0] != '_' and n + key.len + vv.len + 2 < buf.len) {
                    @memcpy(buf[n .. n + key.len], key);
                    n += key.len;
                    buf[n] = ':';
                    n += 1;
                    @memcpy(buf[n .. n + vv.len], vv);
                    n += vv.len;
                    buf[n] = ';';
                    n += 1;
                }
                p = rd(p);
            }
        }
    }
    snapBytes(buf[0..n]);
}
var snap_synth: u32 = 0;
fn snapSynthTextChild(text_h: u32, parent_h: u32) void {
    if (snap_nodes >= 4096) return;
    snap_nodes += 1;
    snap_synth += 1;
    snapU32(0x80000000 | (snap_synth & 0x7FFFFFFF));
    snapU32(parent_h);
    snapBytes("#text");
    snapBytes("");
    snapBytes("");
    snapStrVal(text_h);
    snapBytes("");
    snapBytes("");
    snapBytes("");
    snapBytes("");
    snapBytes("");
}
fn snapOwnTextChild(text_h: u32, parent_h: u32) void { snapSynthTextChild(text_h, parent_h); }
fn snapNode(h: u32, parent_h: u32, depth: u32) void {
    if (kindOf(h) != K_DOM or depth > 32 or snap_nodes >= 4096) return;
    snap_nodes += 1;
    snapU32(h);
    snapU32(parent_h);
    snapStrVal(field(h, 1));
    const idh = domId(h);
    if (idh != V_UNDEF and kindOf(idh) == K_STR and strLen(idh) > 0 and strByte(idh, 0) != 0x01) snapStrVal(idh) else snapBytes("");
    snapStrVal(domClass(h));
    const own_text = domText(h);
    snapStrVal(own_text);
    snapStrVal(getPropC(h, "value"));
    snapStrVal(getPropC(h, "type"));
    snapStrVal(getPropC(h, "title"));
    snapStrVal(getPropC(h, "placeholder"));
    snapStyle(h);
    const ch = field(h, 4);
    const n = arrLen(ch);
    var has_child = false;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        if (kindOf(arrGet(ch, i)) == K_DOM) { has_child = true; break; }
    }
    // Plain text held directly by an element that also has child elements is
    // a text node before those children in HTML (e.g. <h1>TURBO<em>RUSH!</em></h1>).
    // The runtime keeps it in the element's own text field, so emit it as a
    // synthetic #text child ahead of the element children for the DOM mirror.
    var tb: [32]u8 = undefined;
    const ws_h = getPropC(h, "_ws");
    const has_ws = kindOf(ws_h) == K_STR and strLen(ws_h) > 0;
    const own_emitted = has_child and kindOf(own_text) == K_STR and strLen(own_text) > 0 and !std.mem.eql(u8, toBuf(field(h, 1), &tb), "#text");
    if (own_emitted) snapOwnTextChild(own_text, h);
    if (own_emitted and has_ws and has_child) {
        var has_el = false;
        var j0: u32 = 0;
        while (j0 < n) : (j0 += 1) { if (kindOf(arrGet(ch, j0)) == K_DOM) { has_el = true; break; } }
        if (has_el) {
            const nl = getPropC(h, "_ws_nl");
            var ob: [1024]u8 = undefined;
            const os = toBuf(own_text, &ob);
            const sep = if (std.mem.indexOfScalar(u8, os, '\n') != null and kindOf(nl) == K_STR and strLen(nl) > 0) nl else ws_h;
            snapSynthTextChild(sep, h);
        }
    }
    i = 0;
    var seen_child = false;
    while (i < n) : (i += 1) {
        const c0 = arrGet(ch, i);
        if (kindOf(c0) == K_DOM) {
            if (has_ws and seen_child) snapSynthTextChild(ws_h, h);
            seen_child = true;
            snapNode(c0, h, depth + 1);
        }
    }
}
pub fn domSnapshotBuild() i32 {
    if (!GLREAL_ON) return -2;
    if (!isActive()) return 0;
    snap_len = 0;
    snap_ovf = false;
    snap_nodes = 0;
    snap_synth = 0;
    snapU32(0x4C533131);
    snapU32(1);
    snapU32(0);
    snapU32(0);
    const cn = rd(H_CSSN);
    var i: u32 = 0;
    while (i < cn) : (i += 1) {
        snapStrVal(rd(CSSREG + i * 2));
        snapStrVal(rd(CSSREG + i * 2 + 1));
    }
    snapPatch(8, cn);
    const dn = rd(H_DOMN);
    i = 0;
    while (i < dn) : (i += 1) {
        const h = rd(DOMTAB + i * 2 + 1);
        if (kindOf(h) == K_DOM and field(h, 3) == V_NULL) snapNode(h, 0, 0);
    }
    snapPatch(12, snap_nodes);
    if (snap_ovf) return -1;
    return @intCast(snap_len);
}
pub fn domSnapshotPtr() i32 { return @intCast(@intFromPtr(&snap_buf)); }
pub fn domSnapshotLen() i32 { return @intCast(snap_len); }
fn glB(op: u32, a: u32, b: u32, c0: u32, d: u32, e: u32, f: u32) u32 {
    if (GLREAL_ON) return lila_gl_bridge(op, a, b, c0, d, e, f);
    return 0;
}
fn fBits(x: f32) u32 { return @bitCast(x); }
fn glP(p: anytype) u32 { return @truncate(@intFromPtr(p)); }
const GLB_CREATE_SHADER: u32 = 1;
const GLB_SHADER_SOURCE: u32 = 2;
const GLB_COMPILE_SHADER: u32 = 3;
const GLB_GET_SHADER_PARAM: u32 = 4;
const GLB_GET_SHADER_LOG: u32 = 5;
const GLB_CREATE_PROGRAM: u32 = 6;
const GLB_ATTACH_SHADER: u32 = 7;
const GLB_LINK_PROGRAM: u32 = 8;
const GLB_GET_PROGRAM_PARAM: u32 = 9;
const GLB_GET_PROGRAM_LOG: u32 = 10;
const GLB_USE_PROGRAM: u32 = 11;
const GLB_GET_ATTRIB_LOC: u32 = 12;
const GLB_GET_UNIFORM_LOC: u32 = 13;
const GLB_ENABLE_ATTRIB: u32 = 14;
const GLB_VERTEX_ATTRIB: u32 = 15;
const GLB_CREATE_BUFFER: u32 = 16;
const GLB_BIND_BUFFER: u32 = 17;
const GLB_BUFFER_DATA_F32: u32 = 18;
const GLB_BUFFER_DATA_U16: u32 = 19;
const GLB_UNIFORM_MAT4: u32 = 20;
const GLB_UNIFORM3F: u32 = 21;
const GLB_UNIFORM3FV: u32 = 22;
const GLB_UNIFORM4FV: u32 = 23;
const GLB_UNIFORM2F: u32 = 24;
const GLB_UNIFORM1F: u32 = 25;
const GLB_UNIFORM1I: u32 = 26;
const GLB_CLEAR_COLOR: u32 = 27;
const GLB_CLEAR: u32 = 28;
const GLB_ENABLE: u32 = 29;
const GLB_DISABLE: u32 = 30;
const GLB_VIEWPORT: u32 = 31;
const GLB_DRAW_ELEMENTS: u32 = 32;
const GLB_DRAW_ARRAYS: u32 = 33;

var gl_fbuf: [32768]f32 = undefined;
var gl_ibuf: [32768]u16 = undefined;
var gl_sbuf: [4096]f32 = undefined;
var gl_srcbuf: [4096]u8 = undefined;
fn biGL(ctx: u32, id: B, argc: u32) u32 {
    _ = ctx;
    const a0 = argAt(argc, 0); const a1 = argAt(argc, 1);
    const n0 = toI32(a0);
    switch (id) {
        .gl_create_shader => {
            const r = gl.createShader(toI32(a0));
            if (glReal()) _ = glB(GLB_CREATE_SHADER, @intCast(@max(r, 0)), @bitCast(toI32(a0)), 0, 0, 0, 0);
            gl.traceCreateShader(toI32(a0), r);
            return fb(@floatFromInt(r));
        },
        .gl_shader_source => {
            const sh = toI32(a0);
            if (kindOf(a1) != K_STR) { setErr(4, 0); return V_UNDEF; }
            {
                const sl = @min(strLen(a1), @as(u32, gl_srcbuf.len));
                var ti: u32 = 0;
                while (ti < sl) : (ti += 1) gl_srcbuf[ti] = strByte(a1, ti);
                gl.traceShaderSource(sh, gl_srcbuf[0..sl]);
                if (glReal()) _ = glB(GLB_SHADER_SOURCE, @intCast(@max(sh, 0)), glP(&gl_srcbuf), sl, 0, 0, 0);
            }
            const nsh = rd(H_SHN);
            var i: u32 = 0;
            while (i < nsh) : (i += 1) {
                const st = rd(SHREG + i * 3);
                const off = rd(SHREG + i * 3 + 1);
                const len = rd(SHREG + i * 3 + 2);
                if (kindOf(st) == K_STR and strEq(st, a1)) {
                    var k: u32 = 0; const n = @min(len, 4096);
                    const r0 = roWord(off);
                    const fixmode = (r0 != 0x40E00000);
                    while (k < n) : (k += 1) {
                        const w = roWord(off + k);
                        gl_sbuf[k] = if (fixmode) @bitCast(ff.fromFix(@bitCast(w))) else @bitCast(w);
                    }
                    const ok = gl.shaderSourceF32(sh, gl_sbuf[0..n]);
                    if (!ok) setErr(5, 0);
                    return V_UNDEF;
                }
            }
            if (!glReal()) setErr(4, 0);
            return V_UNDEF;
        },
        .gl_compile_shader => {
            _ = gl.compileShader(toI32(a0));
            if (glReal()) _ = glB(GLB_COMPILE_SHADER, @intCast(@max(n0, 0)), 0, 0, 0, 0, 0);
            gl.traceCompileShader(toI32(a0));
            return V_UNDEF;
        },
        .gl_get_shader_param => {
            var r = gl.getShaderParameter(toI32(a0), toI32(a1));
            if (glReal()) r = @intCast(glB(GLB_GET_SHADER_PARAM, @intCast(@max(n0, 0)), @bitCast(toI32(a1)), 0, 0, 0, 0) & 1);
            gl.traceGetShaderParameter(toI32(a0), toI32(a1), r != 0);
            return if (r != 0) V_TRUE else V_FALSE;
        },
        .gl_get_shader_log => {
            if (glReal()) {
                const l = @min(glB(GLB_GET_SHADER_LOG, @intCast(@max(n0, 0)), glP(&gl_srcbuf), gl_srcbuf.len, 0, 0, 0), @as(u32, gl_srcbuf.len));
                const lg = gl_srcbuf[0..l];
                gl.traceGetShaderInfoLog(toI32(a0), lg);
                return newStrBytes(lg);
            }
            const lg = gl.getShaderInfoLog(toI32(a0));
            gl.traceGetShaderInfoLog(toI32(a0), lg);
            return newStrBytes(lg);
        },
        .gl_create_program => {
            const r = gl.createProgram();
            if (glReal()) _ = glB(GLB_CREATE_PROGRAM, @intCast(@max(r, 0)), 0, 0, 0, 0, 0);
            gl.traceCreateProgram(r);
            return fb(@floatFromInt(r));
        },
        .gl_attach_shader => {
            _ = gl.attachShader(toI32(a0), toI32(a1));
            if (glReal()) _ = glB(GLB_ATTACH_SHADER, @intCast(@max(n0, 0)), @intCast(@max(toI32(a1), 0)), 0, 0, 0, 0);
            gl.traceAttachShader(toI32(a0), toI32(a1));
            return V_UNDEF;
        },
        .gl_link_program => {
            _ = gl.linkProgram(toI32(a0));
            if (glReal()) _ = glB(GLB_LINK_PROGRAM, @intCast(@max(n0, 0)), 0, 0, 0, 0, 0);
            gl.traceLinkProgram(toI32(a0));
            return V_UNDEF;
        },
        .gl_get_program_param => {
            var r = gl.getProgramParameter(toI32(a0), toI32(a1));
            if (glReal()) r = @intCast(glB(GLB_GET_PROGRAM_PARAM, @intCast(@max(n0, 0)), @bitCast(toI32(a1)), 0, 0, 0, 0) & 1);
            gl.traceGetProgramParameter(toI32(a0), toI32(a1), r != 0);
            return if (r != 0) V_TRUE else V_FALSE;
        },
        .gl_get_program_log => {
            if (glReal()) {
                const l = @min(glB(GLB_GET_PROGRAM_LOG, @intCast(@max(n0, 0)), glP(&gl_srcbuf), gl_srcbuf.len, 0, 0, 0), @as(u32, gl_srcbuf.len));
                const lg = gl_srcbuf[0..l];
                gl.traceGetProgramInfoLog(toI32(a0), lg);
                return newStrBytes(lg);
            }
            const lg = gl.getProgramInfoLog(toI32(a0));
            gl.traceGetProgramInfoLog(toI32(a0), lg);
            return newStrBytes(lg);
        },
        .gl_use_program => {
            gl.useProgram(toI32(a0));
            if (glReal()) _ = glB(GLB_USE_PROGRAM, @intCast(@max(n0, 0)), 0, 0, 0, 0, 0);
            gl.traceUseProgram(toI32(a0));
            return V_UNDEF;
        },
        .gl_get_attrib_loc => {
            var nb: [128]u8 = undefined;
            const s = valToStrTmp(a1, &nb);
            var r = gl.getAttribLocation(toI32(a0), s);
            if (glReal()) r = @bitCast(glB(GLB_GET_ATTRIB_LOC, @intCast(@max(n0, 0)), glP(s.ptr), @intCast(s.len), 0, 0, 0));
            gl.traceGetAttribLocation(toI32(a0), s, r);
            return fb(@floatFromInt(r));
        },
        .gl_get_uniform_loc => {
            var nb: [128]u8 = undefined;
            const s = valToStrTmp(a1, &nb);
            if (glReal()) {
                // Real driver decides null/non-null; the bridge allocates a
                // per-program handle so two programs that share a uniform name
                // never share a location object.
                const rr: i32 = @bitCast(glB(GLB_GET_UNIFORM_LOC, @intCast(@max(n0, 0)), glP(s.ptr), @intCast(s.len), 0, 0, 0));
                gl.traceGetUniformLocation(toI32(a0), s, rr);
                return fb(@floatFromInt(rr));
            }
            const r = gl.getUniformLocation(toI32(a0), s);
            gl.traceGetUniformLocation(toI32(a0), s, r);
            return fb(@floatFromInt(r));
        },
        .gl_enable_attrib => {
            gl.enableVertexAttribArray(n0);
            if (glReal() and n0 >= 0) _ = glB(GLB_ENABLE_ATTRIB, @intCast(n0), 0, 0, 0, 0, 0);
            gl.traceEnableVertexAttribArray(n0);
            return V_UNDEF;
        },
        .gl_vertex_attrib => {
            const sz = toI32(a1); const ty = toI32(argAt(argc, 2)); const nm = toI32(argAt(argc, 3));
            const st = toI32(argAt(argc, 4)); const of = toI32(argAt(argc, 5));
            gl.vertexAttribPointer(toI32(a0), sz, ty, nm, st, of);
            if (glReal() and n0 >= 0) _ = glB(GLB_VERTEX_ATTRIB, @intCast(n0), @bitCast(sz), @bitCast(ty), @intCast(if (nm != 0) @as(u32, 1) else 0), @bitCast(st), @bitCast(of));
            gl.traceVertexAttribPointer(toI32(a0), sz, ty, nm != 0, st, of);
            return V_UNDEF;
        },
        .gl_create_buffer => {
            const r = gl.createBuffer();
            if (glReal()) _ = glB(GLB_CREATE_BUFFER, @intCast(@max(r, 0)), 0, 0, 0, 0, 0);
            gl.traceCreateBuffer(r);
            return fb(@floatFromInt(r));
        },
        .gl_bind_buffer => {
            gl.bindBuffer(n0, toI32(a1));
            if (glReal()) _ = glB(GLB_BIND_BUFFER, @bitCast(n0), @intCast(@max(toI32(a1), 0)), 0, 0, 0, 0);
            gl.traceBindBuffer(n0, toI32(a1));
            return V_UNDEF;
        },
        .gl_buffer_data => {
            const arr = argAt(argc, 1);
            const usage = toI32(argAt(argc, 2));
            if (kindOf(arr) == K_TYPED and field(arr, 1) == 0) {
                const n = readF32Array(arr, &gl_fbuf);
                gl.traceBufferDataF32(n0, usage, gl_fbuf[0..n]);
                if (glReal()) {
                    _ = glB(GLB_BUFFER_DATA_F32, @bitCast(n0), glP(&gl_fbuf), @intCast(n * 4), @bitCast(usage), 0, 0);
                } else if (!gl.bufferDataF32(n0, gl_fbuf[0..n])) setErr(6, 0);
            } else {
                const n = readU16Array(arr, &gl_ibuf);
                gl.traceBufferDataU16(n0, usage, gl_ibuf[0..n]);
                if (glReal()) {
                    _ = glB(GLB_BUFFER_DATA_U16, @bitCast(n0), glP(&gl_ibuf), @intCast(n * 2), @bitCast(usage), 0, 0);
                } else if (!gl.bufferDataU16(n0, gl_ibuf[0..n])) setErr(6, 0);
            }
            return V_UNDEF;
        },
        .gl_uniform_mat4 => {
            const loc = n0; const arr = argAt(argc, 2);
            const n = readF32Array(arr, &gl_fbuf);
            const tr = argAt(argc, 1) == V_TRUE;
            if (n >= 16) {
                if (glReal()) _ = glB(GLB_UNIFORM_MAT4, @intCast(@max(loc, 0)), @intCast(if (tr) @as(u32, 1) else 0), glP(&gl_fbuf), 0, 0, 0)
                else gl.uniformMatrix4fv(loc, gl_fbuf[0..16]);
            }
            gl.traceUniformMatrix4fv(loc, tr, if (n >= 16) gl_fbuf[0..16] else gl_fbuf[0..n]);
            return V_UNDEF;
        },
        .gl_uniform3f => {
            const x = numOf(a1); const y = numOf(argAt(argc, 2)); const z = numOf(argAt(argc, 3));
            if (glReal()) _ = glB(GLB_UNIFORM3F, @intCast(@max(n0, 0)), fBits(x), fBits(y), fBits(z), 0, 0)
            else gl.uniform3f(n0, x, y, z);
            gl.traceUniform3f(n0, x, y, z);
            return V_UNDEF;
        },
        .gl_uniform3fv => {
            const n = readF32Array(a1, &gl_fbuf);
            if (n >= 3) {
                if (glReal()) _ = glB(GLB_UNIFORM3FV, @intCast(@max(n0, 0)), glP(&gl_fbuf), 0, 0, 0, 0)
                else gl.uniform3fv(n0, gl_fbuf[0..3]);
            }
            gl.traceUniform3fv(n0, gl_fbuf[0..@min(n, 3)]);
            return V_UNDEF;
        },
        .gl_uniform4fv => {
            const n = readF32Array(a1, &gl_fbuf);
            const m: usize = if (n >= 16) 16 else if (n >= 4) 4 else n;
            gl.traceUniform4fv(n0, gl_fbuf[0..m]);
            if (glReal()) {
                if (m >= 4) _ = glB(GLB_UNIFORM4FV, @intCast(@max(n0, 0)), glP(&gl_fbuf), @intCast(m), 0, 0, 0);
            } else if (n >= 16) gl.uniform4fv(n0, gl_fbuf[0..16]) else if (n >= 4) gl.uniform4fv(n0, gl_fbuf[0..4]);
            return V_UNDEF;
        },
        .gl_uniform2f => {
            const x = numOf(a1); const y = numOf(argAt(argc, 2));
            if (glReal()) _ = glB(GLB_UNIFORM2F, @intCast(@max(n0, 0)), fBits(x), fBits(y), 0, 0, 0)
            else gl.uniform2f(n0, x, y);
            gl.traceUniform2f(n0, x, y);
            return V_UNDEF;
        },
        .gl_uniform1f => {
            const x = numOf(a1);
            if (glReal()) _ = glB(GLB_UNIFORM1F, @intCast(@max(n0, 0)), fBits(x), 0, 0, 0, 0)
            else gl.uniform1f(n0, x);
            gl.traceUniform1f(n0, x);
            return V_UNDEF;
        },
        .gl_uniform1i => {
            if (glReal()) _ = glB(GLB_UNIFORM1I, @intCast(@max(n0, 0)), @bitCast(toI32(a1)), 0, 0, 0, 0)
            else gl.uniform1i(n0, toI32(a1));
            gl.traceUniform1i(n0, toI32(a1));
            return V_UNDEF;
        },
        .gl_clear_color => {
            const r = numOf(a0); const g = numOf(a1); const b = numOf(argAt(argc, 2)); const a = numOf(argAt(argc, 3));
            if (glReal()) _ = glB(GLB_CLEAR_COLOR, fBits(r), fBits(g), fBits(b), fBits(a), 0, 0)
            else gl.clearColor(r, g, b, a);
            gl.traceClearColor(r, g, b, a);
            return V_UNDEF;
        },
        .gl_clear => {
            if (glReal()) _ = glB(GLB_CLEAR, @bitCast(toI32(a0)), 0, 0, 0, 0, 0)
            else gl.clear(toI32(a0));
            gl.traceClear(toI32(a0));
            return V_UNDEF;
        },
        .gl_enable => {
            if (glReal()) _ = glB(GLB_ENABLE, @bitCast(n0), 0, 0, 0, 0, 0)
            else gl.enable(n0);
            gl.traceEnable(n0);
            return V_UNDEF;
        },
        .gl_disable => {
            if (glReal()) _ = glB(GLB_DISABLE, @bitCast(n0), 0, 0, 0, 0, 0)
            else gl.disable(n0);
            gl.traceDisable(n0);
            return V_UNDEF;
        },
        .gl_viewport => {
            const w = toI32(argAt(argc, 2)); const h = toI32(argAt(argc, 3));
            if (glReal()) {
                _ = glB(GLB_VIEWPORT, @bitCast(n0), @bitCast(toI32(a1)), @bitCast(w), @bitCast(h), 0, 0);
            } else if (w > 0 and h > 0) gl.setViewport(n0, toI32(a1), w, h);
            gl.traceViewport(n0, toI32(a1), w, h);
            return V_UNDEF;
        },
        .gl_draw_elements => {
            const mode = n0; const count = toI32(a1); const et = toI32(argAt(argc, 2)); const off = toI32(argAt(argc, 3));
            if (glReal()) _ = glB(GLB_DRAW_ELEMENTS, @bitCast(mode), @bitCast(count), @bitCast(et), @bitCast(off), 0, 0)
            else gl.drawElements(mode, count, et, off);
            gl.traceDrawElements(mode, count, et, off);
            return V_UNDEF;
        },
        .gl_draw_arrays => {
            const mode = n0; const first = toI32(a1); const count = toI32(argAt(argc, 2));
            if (glReal()) _ = glB(GLB_DRAW_ARRAYS, @bitCast(mode), @bitCast(first), @bitCast(count), 0, 0, 0)
            else gl.drawArrays(mode, first, count);
            gl.traceDrawArrays(mode, first, count);
            return V_UNDEF;
        },
        .gl_present => { gl.present(); return V_UNDEF; },
        else => return V_UNDEF,
    }
}
fn makeAudioParam(v: f32, owner: u32, code: u32) u32 {
    const p = newPlain();
    setPropC(p, "value", fb(v));
    setPropC(p, "setValueAtTime", mkB(@intFromEnum(B.au_set_value)));
    setPropC(p, "linearRampToValueAtTime", mkB(@intFromEnum(B.au_linear_ramp)));
    setPropC(p, "exponentialRampToValueAtTime", mkB(@intFromEnum(B.au_exp_ramp)));
    setPropC(p, "setTargetAtTime", mkB(@intFromEnum(B.au_set_target)));
    if (GLREAL_ON) audioRegisterParam(p, owner, code);
    return p;
}
fn makeAudioNode(kind: u32) u32 {
    const n = newPlain();
    setPropC(n, "__node", fb(@floatFromInt(kind)));
    if (GLREAL_ON) audioRegisterNode(n, kind, 0, 0);
    setPropC(n, "type", newStrBytes("sine"));
    setPropC(n, "frequency", makeAudioParam(0, n, 0));
    setPropC(n, "gain", makeAudioParam(1, n, 1));
    setPropC(n, "Q", makeAudioParam(1, n, 2));
    setPropC(n, "detune", makeAudioParam(0, n, 3));
    setPropC(n, "connect", mkB(@intFromEnum(B.au_connect)));
    setPropC(n, "disconnect", mkB(@intFromEnum(B.au_disconnect)));
    setPropC(n, "start", mkB(@intFromEnum(B.au_start)));
    setPropC(n, "stop", mkB(@intFromEnum(B.au_stop)));
    setPropC(n, "buffer", V_NULL);
    setPropC(n, "loop", V_FALSE);
    return n;
}
fn makeAudioBuffer(raw_len: u32) u32 {
    const len: u32 = @intCast(@max(0, toI32(raw_len)));
    const b = newPlain();
    setPropC(b, "length", fb(@floatFromInt(len)));
    setPropC(b, "sampleRate", fb(44100.0));
    setPropC(b, "numberOfChannels", fb(1.0));
    setPropC(b, "getChannelData", mkB(@intFromEnum(B.au_get_channel)));
    if (GLREAL_ON) audioRegisterNode(b, 5, len, fb(44100.0));
    return b;
}
fn makeAudioCtx() u32 {
    const a = newPlain();
    const dest = newPlain();
    setPropC(dest, "maxChannelCount", fb(2.0));
    setPropC(a, "destination", dest);
    setPropC(a, "currentTime", fb(0.0));
    setPropC(a, "sampleRate", fb(44100.0));
    setPropC(a, "state", newStrBytes("suspended"));
    setPropC(a, "createGain", mkB(@intFromEnum(B.au_create_gain)));
    setPropC(a, "createOscillator", mkB(@intFromEnum(B.au_create_osc)));
    setPropC(a, "createBiquadFilter", mkB(@intFromEnum(B.au_create_biquad)));
    setPropC(a, "createBufferSource", mkB(@intFromEnum(B.au_create_bufsrc)));
    setPropC(a, "createBuffer", mkB(@intFromEnum(B.au_create_buffer)));
    setPropC(a, "resume", mkB(@intFromEnum(B.au_resume)));
    setPropC(a, "close", mkB(@intFromEnum(B.au_close)));
    if (GLREAL_ON) audioRegisterCtx(a, dest);
    return a;
}
fn biAudio(ctx: u32, id: B, argc: u32) u32 {
    const a0 = argAt(argc, 0);
    if (GLREAL_ON) audioOnBuiltin(ctx, id, argc);
    switch (id) {
        .au_create_gain => return makeAudioNode(1),
        .au_create_osc => return makeAudioNode(2),
        .au_create_biquad => return makeAudioNode(3),
        .au_create_bufsrc => return makeAudioNode(4),
        .au_create_buffer => return makeAudioBuffer(a2(argc)),
        .au_resume => { setPropC(ctx, "state", newStrBytes("running")); return V_UNDEF; },
        .au_close => { setPropC(ctx, "state", newStrBytes("closed")); return V_UNDEF; },
        .au_connect, .au_disconnect, .au_start, .au_stop => return V_UNDEF,
        .au_set_value, .au_linear_ramp, .au_exp_ramp, .au_set_target => return V_UNDEF,
        .au_get_channel => {
            const len = @max(1, toI32(a0));
            return newTyped(0, @intCast(len));
        },
        else => return V_UNDEF,
    }
}
fn a2(argc: u32) u32 { return argAt(argc, 1); }

fn copyProps(dst: u32, src: u32) void {
    if (kindOf(src) != K_OBJ) return;
    var p = rd(hIdx(src) + 2);
    var guard: u32 = 0;
    while (p != 0 and guard < 512) : (guard += 1) {
        setPropRaw(dst, rd(p + 1), rd(p + 2));
        p = rd(p);
    }
}
fn makeRegexp(pat: u32, flags: u32) u32 {
    const h = allocRec(K_REGEXP, 2);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, newStrFromVal(pat));
    setField(h, 2, if (flags == V_UNDEF) newStrBytes("") else newStrFromVal(flags));
    return h;
}

const SIM_GRID_MAX: u32 = 512;
threadlocal var sim_grid_buf: [sgrid.Grid.requiredBytes(SIM_GRID_MAX)]u8 align(8) = undefined;
threadlocal var sim_grid_pos: [SIM_GRID_MAX][2]i32 = undefined;
threadlocal var sim_grid_ids: [SIM_GRID_MAX]u32 = undefined;
threadlocal var sim_astar_solid: [astar_core.N]u8 = undefined;
threadlocal var sim_astar_path: [astar_core.N]u16 = undefined;

fn simReadPositions(arr: u32) u32 {
    if (kindOf(arr) != K_ARR) return 0;
    const len = arrLen(arr);
    const n: u32 = @min(len / 2, SIM_GRID_MAX);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        sim_grid_pos[i][0] = toI32(arrGet(arr, i * 2));
        sim_grid_pos[i][1] = toI32(arrGet(arr, i * 2 + 1));
    }
    return n;
}
fn simIdsArray(n: u32) u32 {
    const r = newArrayCap(if (n == 0) 4 else n);
    var i: u32 = 0;
    while (i < n) : (i += 1) _ = arrPush(r, fb(@floatFromInt(sim_grid_ids[i])));
    return r;
}
fn simGridQuery(id: B, argc: u32) u32 {
    if (argc < 3) return newArray();
    const n = simReadPositions(argAt(argc, 0));
    var g = sgrid.Grid.init(sim_grid_buf[0..sgrid.Grid.requiredBytes(SIM_GRID_MAX)], SIM_GRID_MAX);
    g.rebuild(sim_grid_pos[0..n], n);
    var qn: u32 = 0;
    if (id == .sim_grid_circle) {
        if (argc < 4) return newArray();
        qn = g.queryCircle(toI32(argAt(argc, 1)), toI32(argAt(argc, 2)), toI32(argAt(argc, 3)), sim_grid_ids[0..]);
    } else {
        if (argc < 5) return newArray();
        qn = g.queryBox(toI32(argAt(argc, 1)), toI32(argAt(argc, 2)), toI32(argAt(argc, 3)), toI32(argAt(argc, 4)), sim_grid_ids[0..]);
    }
    return simIdsArray(qn);
}
fn simAstar(argc: u32) u32 {
    const res = newArray();
    if (argc < 7) return res;
    const grid = argAt(argc, 0);
    const gw = toI32(argAt(argc, 1));
    const gh = toI32(argAt(argc, 2));
    const sx = toI32(argAt(argc, 3));
    const sy = toI32(argAt(argc, 4));
    const tx = toI32(argAt(argc, 5));
    const ty = toI32(argAt(argc, 6));
    if (gw <= 0 or gh <= 0) return res;
    const cells_u64 = @as(u64, @intCast(gw)) * @as(u64, @intCast(gh));
    if (cells_u64 > astar_core.N) return res;
    const ncells: u32 = @intCast(cells_u64);
    if (kindOf(grid) != K_ARR and kindOf(grid) != K_TYPED) return res;
    const glen: u32 = if (kindOf(grid) == K_ARR) arrLen(grid) else field(grid, 2);
    var k: u32 = 0;
    while (k < ncells) : (k += 1) {
        const v = if (k < glen) (if (kindOf(grid) == K_ARR) arrGet(grid, k) else typedGet(grid, k)) else fb(0.0);
        sim_astar_solid[k] = if (toI32(v) != 0) 1 else 0;
    }
    const out = astar_core.solve(gw, gh, sx, sy, tx, ty, sim_astar_solid[0..ncells], sim_astar_path[0..]);
    if (out <= 0) return res;
    const n: u32 = @intCast(out);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const node: u32 = sim_astar_path[i];
        _ = arrPush(res, fb(@floatFromInt(@rem(@as(i32, @intCast(node)), gw))));
        _ = arrPush(res, fb(@floatFromInt(@divTrunc(@as(i32, @intCast(node)), gw))));
    }
    return res;
}

fn callBuiltin(id: B, thisv: u32, argc: u32) u32 {
    const a0 = argAt(argc, 0);
    const a1 = argAt(argc, 1);
    switch (id) {
        .noop, .console_noop => return V_UNDEF,
        .sim_grid_circle, .sim_grid_box => return simGridQuery(id, argc),
        .sim_astar => return simAstar(argc),
        .math_abs, .math_floor, .math_ceil, .math_round, .math_min, .math_max, .math_sin, .math_cos,
        .math_tan, .math_sqrt, .math_hypot, .math_exp, .math_log, .math_pow, .math_atan2,
        .math_sign, .math_random, .math_imul, .math_clz32, .math_fround, .math_trunc => return biMath(id, argc),
        .parseInt => return fb(parseIntStr(a0, if (argc >= 2) toI32(a1) else 0)),
        .parseFloat => {
            var b: [64]u8 = undefined;
            return fb(parseF32Str(valToStrTmp(a0, &b)));
        },
        .isFinite => { const f = numOf(a0); return if (f == f and @abs(f) < std.math.inf(f32)) V_TRUE else V_FALSE; },
        .isNaN => { const f = numOf(a0); return if (f != f) V_TRUE else V_FALSE; },
        .number_isFinite => { const f = numOf(a0); return if (kindOf(a0) != K_STR and a0 != V_UNDEF and f == f and @abs(f) < std.math.inf(f32)) V_TRUE else V_FALSE; },
        .number_isNaN => { const f = numOf(a0); return if (kindOf(a0) == 0 and f != f) V_TRUE else V_FALSE; },
        .raf => {
            if (argc >= 1) _ = arrPush(rd(H_RAFN), a0);
            return fb(1.0);
        },
        .setTimeout => {
            const it = newPlain();
            setPropC(it, "cb", a0);
            setPropC(it, "done", V_FALSE);
            const ms = numOf(a1);
            const ticks: u32 = @intFromFloat(@max(0.0, std.math.ceil(ms * 60.0 / 1000.0)));
            setPropC(it, "due", fb(@floatFromInt(rd(H_TICK) + ticks)));
            _ = arrPush(rd(H_TIMERS), it);
            return fb(1.0);
        },
        .clearTimeout => return V_UNDEF,
        .global_add_listener, .global_rm_listener, .doc_add_listener, .doc_rm_listener => return biDoc(id, argc),
        .string_fn => return if (argc > 0) newStrFromVal(a0) else newStrBytes(""),
        .number_fn => return fb(if (argc > 0) numOf(a0) else 0.0),
        .boolean_fn => return if (argc > 0 and truthy(a0)) V_TRUE else V_FALSE,
        .array_fn => {
            const r = newArray();
            if (argc == 1 and kindOf(a0) == K_INT) {} else { var i: u32 = 0; while (i < argc) : (i += 1) _ = arrPush(r, argAt(argc, i)); }
            return r;
        },
        .object_fn => return if (argc > 0 and (kindOf(a0) == K_OBJ or kindOf(a0) == K_ARR or kindOf(a0) == K_DOM)) a0 else newPlain(),
        .regexp_fn => return makeRegexp(if (argc > 0) a0 else newStrBytes(""), if (argc > 1) a1 else V_UNDEF),
        .set_fn => {
            const s = newSet();
            if (argc > 0 and kindOf(a0) == K_ARR) { var i: u32 = 0; while (i < arrLen(a0)) : (i += 1) _ = setAdd(s, arrGet(a0, i)); }
            return s;
        },
        .map_fn => {
            const m = newMap();
            if (argc > 0 and kindOf(a0) == K_ARR) {
                var i: u32 = 0;
                while (i < arrLen(a0)) : (i += 1) {
                    const pair = arrGet(a0, i);
                    if (kindOf(pair) == K_ARR and arrLen(pair) >= 2) _ = mapSet(m, arrGet(pair, 0), arrGet(pair, 1));
                }
            }
            return m;
        },
        .f32_fn, .u32_fn, .u16_fn, .u8_fn => {
            const tk: u32 = if (id == .f32_fn) 0 else if (id == .u32_fn) 1 else if (id == .u16_fn) 2 else 3;
            var len: u32 = 0;
            if (argc >= 1 and kindOf(a0) == K_ARR) len = arrLen(a0)
            else if (argc >= 1 and kindOf(a0) == K_TYPED) len = field(a0, 2)
            else if (argc >= 1) len = @intCast(@max(0, toI32(a0)));
            const h = newTyped(tk, len);
            if (argc >= 1 and kindOf(a0) == K_ARR) { var i: u32 = 0; while (i < len) : (i += 1) typedSet(h, i, arrGet(a0, i)); }
            else if (argc >= 1 and kindOf(a0) == K_TYPED) { var i: u32 = 0; while (i < len) : (i += 1) typedSet(h, i, typedGet(a0, i)); }
            return h;
        },
        .audio_fn => return makeAudioCtx(),
        .ld_get => {
            const st = rd(H_STORAGE);
            if (getPropHead(rd(hIdx(st) + 2), newStrFromVal(a0))) |v| return v;
            return V_NULL;
        },
        .ld_set => { setPropRaw(rd(H_STORAGE), newStrFromVal(a0), newStrFromVal(a1)); return V_UNDEF; },
        .ld_remove => {
            const st = rd(H_STORAGE);
            const kh = newStrFromVal(a0);
            var p = rd(hIdx(st) + 2); var prev: u32 = 0;
            var guard: u32 = 0;
            while (p != 0 and guard < 256) : (guard += 1) {
                if (strEq(rd(p + 1), kh)) {
                    if (prev == 0) setField(st, 2, rd(p)) else wr(prev, rd(p));
                    return V_UNDEF;
                }
                prev = p; p = rd(p);
            }
            return V_UNDEF;
        },
        .ld_clear => { setField(rd(H_STORAGE), 2, 0); return V_UNDEF; },
        .json_parse => {
            var pb: [2048]u8 = undefined;
            const src = toBuf(newStrFromVal(a0), &pb);
            return jsonParse(src);
        },
        .json_stringify => {
            var out: [2048]u8 = undefined;
            var n: usize = 0;
            jsonStr(a0, &out, &n, 0);
            return newStrBytes(out[0..n]);
        },
        .perf_now => return rd(H_NOW),
        .doc_get_by_id, .doc_create, .doc_create_text, .doc_query_all, .doc_query => return biDoc(id, argc),
        .el_append_child, .el_append, .el_remove, .el_prepend, .el_add_listener, .el_rm_listener,
        .el_click, .el_focus, .el_select, .el_get_context, .el_closest, .el_query, .el_query_all,
        .el_contains, .el_set_attr, .el_get_attr, .el_remove_child, .el_insert_before => return biEl(thisv, id, argc),
        .cl_add, .cl_remove, .cl_toggle, .cl_contains, .cl_replace => return biClassList(thisv, id, argc),
        .st_set_property, .st_get_property, .st_remove_property => return biStyle(thisv, id, argc),
        .str_charAt, .str_charCodeAt, .str_slice, .str_substring, .str_substr, .str_indexOf, .str_lastIndexOf,
        .str_includes, .str_startsWith, .str_endsWith, .str_toLowerCase, .str_toUpperCase, .str_trim,
        .str_trimStart, .str_trimEnd, .str_split, .str_replace, .str_replaceAll, .str_concat, .str_padStart,
        .str_padEnd, .str_repeat, .str_at, .str_toString, .str_match => return biStr(newStrFromVal(thisv), id, argc),
        .number_toFixed => {
            const f = numOf(thisv);
            const d: u32 = @intCast(@min(@max(0, toI32(a0)), 8));
            var scale: f32 = 1; var k: u32 = 0; while (k < d) : (k += 1) scale *= 10;
            const iv: i64 = @intFromFloat(@floor(f * scale + 0.5));
            var buf: [32]u8 = undefined;
            if (d == 0) return newStrBytes(std.fmt.bufPrint(&buf, "{d}", .{iv}) catch "0");
            const neg = iv < 0; const av: u64 = @intCast(if (neg) -iv else iv);
            var pow: u64 = 1; k = 0; while (k < d) : (k += 1) pow *= 10;
            const whole = av / pow; const frac = av % pow;
            var out: [40]u8 = undefined; var on: usize = 0;
            if (neg) { out[on] = '-'; on += 1; }
            var wb: [24]u8 = undefined;
            const ws = std.fmt.bufPrint(&wb, "{d}", .{whole}) catch "0";
            @memcpy(out[on .. on + ws.len], ws); on += ws.len;
            out[on] = '.'; on += 1;
            var fb2: [24]u8 = undefined;
            const fs2 = std.fmt.bufPrint(&fb2, "{d}", .{frac}) catch "0";
            var z: usize = 0; while (z + fs2.len < d) : (z += 1) { out[on] = '0'; on += 1; }
            @memcpy(out[on .. on + fs2.len], fs2); on += fs2.len;
            return newStrBytes(out[0..on]);
        },
        .number_toString => {
            if (argc >= 1 and kindOf(thisv) != K_STR) {
                const rad = toI32(a0);
                if (rad >= 2 and rad <= 36) return numToRadixStr(thisv, @intCast(rad));
            }
            return newStrFromVal(thisv);
        },
        .string_fromCharCode => {
            var b: [1]u8 = .{@intCast(toU32(a0) & 0xFF)};
            return newStrBytes(b[0..1]);
        },
        .arr_push, .arr_pop, .arr_shift, .arr_unshift, .arr_slice, .arr_splice, .arr_indexOf,
        .arr_lastIndexOf, .arr_includes, .arr_join, .arr_map, .arr_filter, .arr_forEach, .arr_some,
        .arr_every, .arr_find, .arr_findIndex, .arr_reverse, .arr_sort, .arr_concat, .arr_fill,
        .arr_at, .arr_values, .arr_reduce => {
            if (kindOf(thisv) == K_TYPED) {
                if (id == .arr_join) {
                    // typed array join: build temporary array view
                    const tmp = newArray();
                    var i: u32 = 0; while (i < field(thisv, 2)) : (i += 1) _ = arrPush(tmp, typedGet(thisv, i));
                    return biArr(tmp, id, argc);
                }
                if (id == .arr_forEach) {
                    if (!isBuiltin(a0)) { setErr(3, 0); return V_UNDEF; }
                    var i: u32 = 0;
                    while (i < field(thisv, 2)) : (i += 1) { pushArg(typedGet(thisv, i)); pushArg(fb(@floatFromInt(i))); pushArg(thisv); _ = callBuiltinValue(a0, V_UNDEF, 3); dropArgs(3); }
                    return V_UNDEF;
                }
            }
            return biArr(thisv, id, argc);
        },
        .ta_set, .ta_subarray, .ta_fill, .ta_slice => return biTyped(thisv, id, argc),
        .set_add, .set_has, .set_delete, .set_clear, .set_forEach, .set_values, .set_keys, .set_entries => return biSet(thisv, id, argc),
        .map_set, .map_get, .map_has, .map_delete, .map_clear, .map_forEach, .map_values, .map_keys, .map_entries => return biMap(thisv, id, argc),
        .ev_prevent, .ev_stop => return V_UNDEF,
        .gl_create_shader, .gl_shader_source, .gl_compile_shader, .gl_get_shader_param, .gl_get_shader_log,
        .gl_create_program, .gl_attach_shader, .gl_link_program, .gl_get_program_param, .gl_get_program_log,
        .gl_use_program, .gl_get_attrib_loc, .gl_get_uniform_loc, .gl_enable_attrib, .gl_vertex_attrib,
        .gl_create_buffer, .gl_bind_buffer, .gl_buffer_data, .gl_uniform_mat4, .gl_uniform3f, .gl_uniform3fv,
        .gl_uniform4fv, .gl_uniform2f, .gl_uniform1f, .gl_uniform1i, .gl_clear_color, .gl_clear, .gl_enable,
        .gl_disable, .gl_viewport, .gl_draw_elements, .gl_draw_arrays, .gl_present => return biGL(thisv, id, argc),
        .au_create_gain, .au_create_osc, .au_create_biquad, .au_create_bufsrc, .au_create_buffer, .au_resume,
        .au_close, .au_connect, .au_disconnect, .au_start, .au_stop, .au_set_value, .au_linear_ramp,
        .au_exp_ramp, .au_set_target, .au_get_channel => {
            if (id == .au_set_value or id == .au_linear_ramp or id == .au_exp_ramp or id == .au_set_target) {
                if (GLREAL_ON) audioOnParamSched(thisv, id, argc, a0);
                if (kindOf(thisv) == K_OBJ or kindOf(thisv) == K_IFACE) setPropC(thisv, "value", fb(numOf(a0)));
                return V_UNDEF;
            }
            return biAudio(thisv, id, argc);
        },
        .envelope, .point, .roundrect, .fill, .stroke, .fillRect, .strokeRect, .fillText, .beginPath,
        .arc, .clearRect2, .save, .restore, .translate, .scale, .rotate, .createLinearGradient,
        .createRadialGradient, .addColorStop, .measureText => return V_UNDEF,
        .obj_keys => {
            const r = newArray();
            if (kindOf(a0) == K_OBJ) { var p = rd(hIdx(a0) + 2); var g: u32 = 0; while (p != 0 and g < 512) : (g += 1) { _ = arrPush(r, rd(p + 1)); p = rd(p); } }
            return r;
        },
        .obj_values => {
            const r = newArray();
            if (kindOf(a0) == K_OBJ) { var p = rd(hIdx(a0) + 2); var g: u32 = 0; while (p != 0 and g < 512) : (g += 1) { _ = arrPush(r, rd(p + 2)); p = rd(p); } }
            return r;
        },
        .obj_entries => {
            const r = newArray();
            if (kindOf(a0) == K_OBJ) { var p = rd(hIdx(a0) + 2); var g: u32 = 0; while (p != 0 and g < 512) : (g += 1) { const pair = newArray(); _ = arrPush(pair, rd(p + 1)); _ = arrPush(pair, rd(p + 2)); _ = arrPush(r, pair); p = rd(p); } }
            return r;
        },
        .obj_assign => {
            var dst = a0;
            if (kindOf(dst) != K_OBJ) { dst = newPlain(); }
            var i: u32 = 1; while (i < argc) : (i += 1) copyProps(dst, argAt(argc, i));
            return dst;
        },
        .object_toString => return newStrBytes("[object Object]"),
        .arr_from => {
            const r = newArray();
            if (kindOf(a0) == K_ARR) { var i: u32 = 0; while (i < arrLen(a0)) : (i += 1) _ = arrPush(r, arrGet(a0, i)); }
            else if (kindOf(a0) == K_TYPED) { var i: u32 = 0; while (i < field(a0, 2)) : (i += 1) _ = arrPush(r, typedGet(a0, i)); }
            else if (kindOf(a0) == K_DOM) { const ch = field(a0, 4); var i: u32 = 0; while (i < arrLen(ch)) : (i += 1) _ = arrPush(r, arrGet(ch, i)); }
            else if (kindOf(a0) == K_SET) { var i: u32 = 0; while (i < field(a0, 1)) : (i += 1) _ = arrPush(r, rd(field(a0, 3) + i)); }
            else if (kindOf(a0) == K_OBJ) { const lv = getPropC(a0, "length"); const n = @max(0, toI32(lv)); var i: u32 = 0; while (i < @as(u32, @intCast(n))) : (i += 1) _ = arrPush(r, getProp(a0, fb(@floatFromInt(i)))); }
            return r;
        },
        .arr_isArray => return if (kindOf(a0) == K_ARR) V_TRUE else V_FALSE,
        .re_test => {
            if (kindOf(thisv) != K_REGEXP) return V_FALSE;
            var pb: [128]u8 = undefined;
            const pat = toBuf(field(thisv, 1), &pb);
            var fb2: [16]u8 = undefined;
            const flg = toBuf(field(thisv, 2), &fb2);
            var sb: [512]u8 = undefined;
            const s = toBuf(newStrFromVal(a0), &sb);
            const ast = reParse(pat, flg) orelse return V_FALSE;
            return if (reFindFrom(&ast, s, 0) != null) V_TRUE else V_FALSE;
        },
        .re_exec => return V_NULL,
        else => return V_UNDEF,
    }
}

// ---- DOM / CSS overlay renderer ----
var frame_buf: [512 * 384 * 3]u8 = undefined;
var dbg_present: u32 = 0;
pub fn frameRGB() []const u8 { return frame_buf[0..]; }
pub fn frameWidth() u32 { return 512; }
pub fn frameHeight() u32 { return 384; }
pub fn isActive() bool { return rd(H_MAGIC) == MAGIC; }
pub fn heapUsed() u32 { return rd(H_BUMP) * 4; }
pub fn presentCalls() u32 { return dbg_present; }
pub fn glDrawCalls() u32 { return gl.drawCallCount(); }
pub fn glDbgTris() u32 { return gl.dbgTris(); }
pub fn glDbgPolys() u32 { return gl.dbgPolys(); }
pub fn glDbgPix() u32 { return gl.dbgPix(); }

fn selSpecificity(part: []const u8) u64 {
    var spec: u64 = 0;
    var i: usize = 0;
    while (i < part.len) {
        const ch = part[i];
        if (ch == '#') {
            spec += 10000; i += 1;
            while (i < part.len and part[i] != ' ' and part[i] != '.' and part[i] != '#' and part[i] != '>' and part[i] != ':') : (i += 1) {}
        } else if (ch == '.') {
            spec += 100; i += 1;
            while (i < part.len and part[i] != ' ' and part[i] != '.' and part[i] != '#' and part[i] != '>' and part[i] != ':') : (i += 1) {}
        } else if (ch == ' ' or ch == '>' or ch == '+' or ch == '~') {
            i += 1;
        } else if (ch == ':') {
            const pst = i;
            var dep: i32 = 0;
            while (i < part.len) : (i += 1) {
                if (part[i] == '(') dep += 1 else if (part[i] == ')') dep -= 1;
                if (dep == 0 and (part[i] == ' ' or part[i] == '\t' or part[i] == ',')) break;
            }
            if (std.mem.startsWith(u8, part[pst..], ":nth-child(") or std.mem.startsWith(u8, part[pst..], ":first-child") or std.mem.startsWith(u8, part[pst..], ":last-child")) spec += 100;
        } else {
            spec += 1;
            while (i < part.len and part[i] != ' ' and part[i] != '.' and part[i] != '#' and part[i] != '>' and part[i] != ':') : (i += 1) {}
        }
    }
    return spec;
}
fn selectorScore(el: u32, sel_h: u32) u64 {
    if (kindOf(el) != K_DOM) return 0;
    var sb: [256]u8 = undefined;
    const s = toBuf(sel_h, &sb);
    var best: u64 = 0;
    var si: usize = 0;
    while (si < s.len) {
        var se = si;
        while (se < s.len and s[se] != ',') : (se += 1) {}
        const part = std.mem.trim(u8, s[si..se], " \t\r\n");
        if (part.len > 0 and matchSelectorPart(el, part)) {
            const sp = selSpecificity(part);
            if (sp > best) best = sp;
        }
        si = se + 1;
    }
    return best;
}
const CpropEnt = struct {
    gen: u32 = 0,
    el: u32 = 0,
    nh: u64 = 0,
    name: [32]u8 = undefined,
    name_len: u8 = 0,
    val: [256]u8 = undefined,
    val_len: u16 = 0,
};
var cprop_cache: [2048]CpropEnt = undefined;
var cprop_gen: u32 = 1;
var cprop_cache_on: bool = false;
fn cprop(el: u32, name: []const u8, out: []u8) []const u8 {
    if (cprop_cache_on and name.len <= 32) {
        const nh = std.hash.Wyhash.hash(0, name) ^ (@as(u64, el) *% 0x9E3779B97F4A7C15);
        const slot: usize = @intCast(nh & 2047);
        const ent = &cprop_cache[slot];
        if (ent.gen == cprop_gen and ent.el == el and ent.nh == nh and ent.name_len == name.len and std.mem.eql(u8, ent.name[0..name.len], name)) {
            const vl: usize = ent.val_len;
            const cp = @min(vl, out.len);
            @memcpy(out[0..cp], ent.val[0..cp]);
            return out[0..cp];
        }
        const res = cpropUncached(el, name, out);
        if (res.len <= 256) {
            ent.gen = cprop_gen;
            ent.el = el;
            ent.nh = nh;
            ent.name_len = @intCast(name.len);
            @memcpy(ent.name[0..name.len], name);
            ent.val_len = @intCast(res.len);
            if (res.len > 0) @memcpy(ent.val[0..res.len], res);
        }
        return res;
    }
    return cpropUncached(el, name, out);
}
fn cpropUncached(el: u32, name: []const u8, out: []u8) []const u8 {
    var best: [256]u8 = undefined;
    var have: usize = 0;
    var best_score: u64 = 0;
    if (kindOf(el) == K_DOM) {
        const st = field(el, 7);
        if (kindOf(st) == K_STYLE) {
            if (getPropName(rd(hIdx(st) + 2), name)) |v| {
                var b: [256]u8 = undefined;
                const s = valToStrTmp(v, &b);
                const n = @min(s.len, best.len);
                @memcpy(best[0..n], s[0..n]);
                have = n;
                best_score = 1 << 32;
            }
        }
    }
    const n = rd(H_CSSN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const sel = rd(CSSREG + i * 2);
        const decl = rd(CSSREG + i * 2 + 1);
        const spec = selectorScore(el, sel);
        if (spec == 0) continue;
        var sb: [512]u8 = undefined;
        const ds = toBuf(decl, &sb);
        var p: usize = 0;
        while (p < ds.len) {
            var q = p;
            while (q < ds.len and ds[q] != ';') : (q += 1) {}
            const part = ds[p..q];
            if (std.mem.indexOfScalar(u8, part, ':')) |colon| {
                const pn = std.mem.trim(u8, part[0..colon], " \t\r\n");
                var pv = std.mem.trim(u8, part[colon + 1 ..], " \t\r\n");
                const important = std.mem.endsWith(u8, pv, "!important");
                if (important) pv = std.mem.trim(u8, pv[0 .. pv.len - 10], " \t");
                if (std.mem.eql(u8, pn, name)) {
                    const score = (if (important) @as(u64, 1) << 40 else 0) + spec * 1000 + i;
                    if (have == 0 or score >= best_score) {
                        const m = @min(pv.len, best.len);
                        @memcpy(best[0..m], pv[0..m]);
                        have = m;
                        best_score = score;
                    }
                }
            }
            p = q + 1;
        }
    }
    const m = @min(have, out.len);
    @memcpy(out[0..m], best[0..m]);
    return out[0..m];
}
fn selectorMatches(el: u32, sel_h: u32) bool { return selectorScore(el, sel_h) > 0; }
fn nthChildMatches(el: u32, want: []const u8) bool {
    const parent = field(el, 3);
    var idx: u32 = 1;
    var total: u32 = 0;
    if (kindOf(parent) == K_DOM) {
        const ch = field(parent, 4);
        const n = arrLen(ch);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const c0 = arrGet(ch, i);
            if (kindOf(c0) != K_DOM) continue;
            total += 1;
            if (c0 == el) idx = total;
        }
    } else {
        total = 1; idx = 1;
    }
    const w = std.mem.trim(u8, want, " \t");
    if (std.mem.eql(u8, w, "odd")) return (idx % 2) == 1;
    if (std.mem.eql(u8, w, "even")) return (idx % 2) == 0;
    const nv = std.fmt.parseInt(i32, w, 10) catch return false;
    if (nv > 0) return @as(i32, @intCast(idx)) == nv;
    if (nv < 0) return @as(i32, @intCast(idx)) <= @as(i32, @intCast(total)) + nv;
    return false;
}
fn matchCompoundToken(el: u32, tok: []const u8) bool {
    var base_end = tok.len;
    var i: usize = 0;
    while (i < tok.len) : (i += 1) {
        if (tok[i] == ':') { base_end = i; break; }
    }
    if (base_end == 0) return false;
    if (!tokenMatches(el, tok[0..base_end])) return false;
    i = base_end;
    while (i < tok.len) {
        if (tok[i] != ':') { i += 1; continue; }
        const pst = i + 1;
        var pend = pst;
        var dep: i32 = 0;
        while (pend < tok.len) : (pend += 1) {
            if (tok[pend] == '(') dep += 1 else if (tok[pend] == ')') { dep -= 1; if (dep == 0) { pend += 1; break; } }
            else if (tok[pend] == ':' and dep == 0) break;
        }
        const pseudo = tok[pst..pend];
        if (std.mem.startsWith(u8, pseudo, "nth-child(") and pseudo[pseudo.len - 1] == ')') {
            if (!nthChildMatches(el, pseudo[10 .. pseudo.len - 1])) return false;
        } else if (std.mem.eql(u8, pseudo, "first-child")) {
            if (!nthChildMatches(el, "1")) return false;
        } else if (std.mem.eql(u8, pseudo, "last-child")) {
            const parent = field(el, 3);
            var total: u32 = 1;
            if (kindOf(parent) == K_DOM) {
                const ch = field(parent, 4); const an = arrLen(ch);
                total = 0; var q: u32 = 0; while (q < an) : (q += 1) if (kindOf(arrGet(ch, q)) == K_DOM) { total += 1; };
            }
            var idx: u32 = 1; var cur: u32 = 0;
            if (kindOf(parent) == K_DOM) {
                const ch = field(parent, 4); const an = arrLen(ch);
                var q: u32 = 0; while (q < an) : (q += 1) { const c0 = arrGet(ch, q); if (kindOf(c0) != K_DOM) continue; cur += 1; if (c0 == el) { idx = cur; break; } }
            }
            if (idx != total) return false;
        } else if (std.mem.eql(u8, pseudo, "root")) {
            if (kindOf(field(el, 3)) == K_DOM) return false;
        } else {
            // unknown/dynamic pseudo classes (hover/active/focus) never match a static raster
            return false;
        }
        i = pend;
    }
    return true;
}
fn matchSelectorPart(el: u32, part: []const u8) bool {
    var toks: [12][]const u8 = undefined;
    var nt: usize = 0;
    var i: usize = 0;
    while (i < part.len and nt < 12) {
        while (i < part.len and (part[i] == ' ' or part[i] == '\t' or part[i] == '>' or part[i] == '+' or part[i] == '~')) : (i += 1) {}
        if (i >= part.len) break;
        if (part[i] == ':') {
            // leading pseudo (e.g. :root) is a token too
        }
        const st = i;
        var dep: i32 = 0;
        while (i < part.len) : (i += 1) {
            if (part[i] == '(') dep += 1 else if (part[i] == ')') dep -= 1;
            if (dep == 0 and (part[i] == ' ' or part[i] == '\t' or part[i] == '>' or part[i] == '+' or part[i] == '~')) break;
        }
        if (i > st) { toks[nt] = part[st..i]; nt += 1; }
    }
    if (nt == 0) return false;
    if (!matchCompoundToken(el, toks[nt - 1])) return false;
    if (nt == 1) return true;
    var ti: usize = nt - 1;
    var cur = field(el, 3);
    var guard: u32 = 0;
    while (ti > 0 and guard < 32) : (guard += 1) {
        if (kindOf(cur) != K_DOM) return false;
        if (matchCompoundToken(cur, toks[ti - 1])) { ti -= 1; }
        cur = field(cur, 3);
    }
    return ti == 0;
}
fn tokenMatches(el: u32, tok: []const u8) bool {
    if (kindOf(el) != K_DOM or tok.len == 0) return false;
    if (tok[0] == '#') {
        const idh = domId(el);
        if (idh == V_UNDEF) return false;
        var b: [64]u8 = undefined;
        return std.mem.eql(u8, toBuf(idh, &b), tok[1..]);
    }
    if (tok[0] == '.') {
        var k: usize = 1;
        while (k < tok.len) {
            var e = k;
            while (e < tok.len and tok[e] != '.') : (e += 1) {}
            if (!domHasClass(el, tok[k..e])) return false;
            k = e + 1;
        }
        return true;
    }
    if (tok[0] == '*') return true;
    var tb: [32]u8 = undefined;
    return std.ascii.eqlIgnoreCase(toBuf(field(el, 1), &tb), tok);
}
fn cssVar(val: []const u8, out: []u8) []const u8 {
    const s = std.mem.trim(u8, val, " \t\r\n");
    if (!std.mem.startsWith(u8, s, "var(")) return s;
    const inner = s[4 .. s.len - 1];
    const comma = std.mem.indexOfScalar(u8, inner, ',');
    const name = std.mem.trim(u8, if (comma) |cm| inner[0..cm] else inner, " \t");
    const n = rd(H_CSSN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        var sb: [512]u8 = undefined;
        const ds = toBuf(rd(CSSREG + i * 2 + 1), &sb);
        var p: usize = 0;
        while (p < ds.len) {
            var q = p; while (q < ds.len and ds[q] != ';') : (q += 1) {}
            const part = ds[p..q];
            if (std.mem.indexOfScalar(u8, part, ':')) |colon| {
                const pn = std.mem.trim(u8, part[0..colon], " \t");
                if (std.mem.eql(u8, pn, name)) {
                    const pv = std.mem.trim(u8, part[colon + 1 ..], " \t\r\n");
                    const m = @min(pv.len, out.len);
                    @memcpy(out[0..m], pv[0..m]);
                    return out[0..m];
                }
            }
            p = q + 1;
        }
    }
    if (comma) |cm| {
        const fb_ = std.mem.trim(u8, inner[cm + 1 ..], " \t");
        const m = @min(fb_.len, out.len); @memcpy(out[0..m], fb_[0..m]); return out[0..m];
    }
    return "";
}
fn parseHex2(s: u8, ok: *bool) u8 {
    ok.* = true;
    if (s >= '0' and s <= '9') return s - '0';
    if (s >= 'a' and s <= 'f') return s - 'a' + 10;
    if (s >= 'A' and s <= 'F') return s - 'A' + 10;
    ok.* = false; return 0;
}
fn parseColor(raw: []const u8) [4]u8 {
    var vb: [128]u8 = undefined;
    var s = cssVar(raw, &vb);
    s = std.mem.trim(u8, s, " \t\r\n");
    if (s.len == 0 or std.mem.eql(u8, s, "none") or std.mem.eql(u8, s, "transparent")) return .{ 0, 0, 0, 0 };
    if (std.mem.startsWith(u8, s, "rgba(") or std.mem.startsWith(u8, s, "rgb(")) {
        var nums: [4]f32 = .{ 0, 0, 0, 1 };
        var k: usize = 0; var i: usize = 4;
        while (i < s.len and k < 4) {
            while (i < s.len and (s[i] < '0' or s[i] > '9') and s[i] != '.') : (i += 1) {}
            const st = i;
            while (i < s.len and ((s[i] >= '0' and s[i] <= '9') or s[i] == '.')) : (i += 1) {}
            if (i > st) { nums[k] = parseF32Str(s[st..i]); k += 1; } else break;
        }
        const isrgba = std.mem.startsWith(u8, s, "rgba(");
        return .{ @intFromFloat(@min(255, @max(0, nums[0]))), @intFromFloat(@min(255, @max(0, nums[1]))), @intFromFloat(@min(255, @max(0, nums[2]))), @intFromFloat(@min(1, @max(0, if (isrgba) nums[3] else 1.0)) * 255.0) };
    }
    if (s.len >= 2 and s[0] == '#') {
        var ok = false;
        if (s.len >= 7) {
            const r = parseHex2(s[1], &ok) * 16 + parseHex2(s[2], &ok);
            const g = parseHex2(s[3], &ok) * 16 + parseHex2(s[4], &ok);
            const b = parseHex2(s[5], &ok) * 16 + parseHex2(s[6], &ok);
            return .{ r, g, b, 255 };
        }
        if (s.len >= 4) {
            const r = parseHex2(s[1], &ok) * 17; const g = parseHex2(s[2], &ok) * 17; const b = parseHex2(s[3], &ok) * 17;
            return .{ r, g, b, 255 };
        }
    }
    if (std.mem.eql(u8, s, "white")) return .{ 255, 255, 255, 255 };
    if (std.mem.eql(u8, s, "black")) return .{ 0, 0, 0, 255 };
    if (std.mem.eql(u8, s, "red")) return .{ 255, 0, 0, 255 };
    if (std.mem.eql(u8, s, "yellow")) return .{ 255, 220, 0, 255 };
    if (std.mem.eql(u8, s, "navy")) return .{ 23, 48, 107, 255 };
    if (std.mem.startsWith(u8, s, "conic-gradient(") or std.mem.startsWith(u8, s, "radial-gradient(") or std.mem.startsWith(u8, s, "linear-gradient(")) {
        return .{ 0, 0, 0, 0 };
    }
    return .{ 255, 255, 255, 255 };
}
fn parseLenSimple(s: []const u8, base: f32, fsz: f32) f32 {
    if (s.len == 0) return 0;
    var i: usize = 0;
    while (i < s.len and !((s[i] >= '0' and s[i] <= '9') or s[i] == '-' or s[i] == '.')) : (i += 1) {}
    const st = i;
    if (i < s.len and s[i] == '-') i += 1;
    while (i < s.len and ((s[i] >= '0' and s[i] <= '9') or s[i] == '.')) : (i += 1) {}
    if (i == st) return 0;
    const num = parseF32Str(s[st..i]);
    if (i < s.len and s[i] == '%') return num * base / 100.0;
    if (std.mem.startsWith(u8, s[i..], "vmin")) return num * 384.0 / 100.0;
    if (std.mem.startsWith(u8, s[i..], "vmax")) return num * 512.0 / 100.0;
    if (std.mem.startsWith(u8, s[i..], "vh")) return num * 384.0 / 100.0;
    if (std.mem.startsWith(u8, s[i..], "vw")) return num * 512.0 / 100.0;
    if (std.mem.startsWith(u8, s[i..], "em")) return num * fsz;
    return num;
}
fn parseLenArg(raw: []const u8, base: f32, fsz: f32) f32 {
    var vb: [128]u8 = undefined;
    const t = std.mem.trim(u8, cssVar(raw, &vb), " \t\r\n");
    return parseLen(t, base, fsz);
}
fn parseLen(raw: []const u8, base: f32, fsz: f32) f32 {
    var vb: [128]u8 = undefined;
    const s = std.mem.trim(u8, cssVar(raw, &vb), " \t\r\n");
    if (s.len == 0) return 0;
    if (s.len > 6 and s[s.len - 1] == ')') {
        const is_clamp = std.mem.startsWith(u8, s, "clamp(");
        const is_min = std.mem.startsWith(u8, s, "min(");
        const is_max = std.mem.startsWith(u8, s, "max(");
        const is_calc = std.mem.startsWith(u8, s, "calc(");
        if (is_clamp or is_min or is_max) {
            const inner = s[(if (is_clamp) 6 else 4) .. s.len - 1];
            var parts: [4][]const u8 = undefined;
            var np: usize = 0;
            var depth: i32 = 0;
            var start: usize = 0;
            var k: usize = 0;
            while (k <= inner.len and np < 4) : (k += 1) {
                if (k < inner.len and inner[k] == '(') depth += 1
                else if (k < inner.len and inner[k] == ')') depth -= 1;
                if (k == inner.len or (inner[k] == ',' and depth == 0)) {
                    parts[np] = inner[start..k]; np += 1; start = k + 1;
                }
            }
            if (np >= 2) {
                var vals: [4]f32 = .{ 0, 0, 0, 0 };
                var q: usize = 0;
                while (q < np) : (q += 1) vals[q] = parseLenArg(parts[q], base, fsz);
                if (is_clamp and np >= 3) return @min(@max(vals[0], vals[1]), vals[2]);
                if (is_min) { var r = vals[0]; q = 1; while (q < np) : (q += 1) r = @min(r, vals[q]); return r; }
                if (is_max) { var r = vals[0]; q = 1; while (q < np) : (q += 1) r = @max(r, vals[q]); return r; }
            }
        }
        if (is_calc) {
            const inner = s[5 .. s.len - 1];
            // fold simple a +/- b terms; unary signs allowed
            var total: f32 = 0; var sign: f32 = 1; var k: usize = 0; var any = false;
            while (k < inner.len) {
                while (k < inner.len and (inner[k] == ' ' or inner[k] == '\t')) : (k += 1) {}
                if (k >= inner.len) break;
                if (inner[k] == '+') { sign = 1; k += 1; continue; }
                if (inner[k] == '-') { sign = -1; k += 1; continue; }
                const term_st = k;
                var dep: i32 = 0;
                while (k < inner.len) : (k += 1) {
                    if (inner[k] == '(') dep += 1 else if (inner[k] == ')') dep -= 1;
                    if (dep == 0 and (inner[k] == '+' or inner[k] == '-') and k > term_st) break;
                }
                const term = std.mem.trim(u8, inner[term_st..k], " \t");
                total += sign * parseLenArg(term, base, fsz);
                sign = 1; any = true;
            }
            if (any) return total;
        }
    }
    return parseLenSimple(s, base, fsz);
}
fn box4(raw: []const u8, base: f32, fsz: f32) [4]f32 {
    const out: [4]f32 = .{ 0, 0, 0, 0 };
    var vals: [4]f32 = .{ 0, 0, 0, 0 };
    var n: usize = 0; var i: usize = 0;
    var vb: [128]u8 = undefined;
    const s0 = cssVar(raw, &vb);
    const s = std.mem.trim(u8, s0, " \t\r\n");
    while (i < s.len and n < 4) {
        while (i < s.len and (s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
        if (i >= s.len) break;
        const st = i;
        var pd: i32 = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == '(') pd += 1 else if (s[i] == ')') pd -= 1 else if ((s[i] == ' ' or s[i] == '\t') and pd <= 0) break;
        }
        if (i > st) { vals[n] = parseLen(s[st..i], base, fsz); n += 1; }
    }
    if (n == 0) return out;
    if (n == 1) return .{ vals[0], vals[0], vals[0], vals[0] };
    if (n == 2) return .{ vals[0], vals[1], vals[0], vals[1] };
    if (n == 3) return .{ vals[0], vals[1], vals[2], vals[1] };
    return vals;
}
fn paintRadialGrad(x: f32, y: f32, w: f32, h: f32, raw: []const u8) void {
    var stops_col: [4][4]u8 = undefined;
    var stops_pos: [4]f32 = .{ 0, 0, 0, 0 };
    var ns: usize = 0;
    var cx_rel: f32 = 0.5;
    var cy_rel: f32 = 0.5;
    if (std.mem.indexOf(u8, raw, " at ")) |at| {
        var j = at + 4;
        while (j < raw.len and (raw[j] == ' ' or raw[j] == '\t')) : (j += 1) {}
        // parse first % (cx)
        var st = j;
        while (j < raw.len and ((raw[j] >= '0' and raw[j] <= '9') or raw[j] == '.')) : (j += 1) {}
        if (j > st and j < raw.len and raw[j] == '%') {
            cx_rel = parseF32Str(raw[st..j]) / 100.0;
            j += 1;
        }
        while (j < raw.len and (raw[j] == ' ' or raw[j] == '\t' or raw[j] == '%')) : (j += 1) {}
        st = j;
        while (j < raw.len and ((raw[j] >= '0' and raw[j] <= '9') or raw[j] == '.')) : (j += 1) {}
        if (j > st and j < raw.len and raw[j] == '%') cy_rel = parseF32Str(raw[st..j]) / 100.0;
    }
    // find color stops in the gradient args
    var k: usize = 0;
    while (k + 3 < raw.len and ns < 4) {
        var clen: usize = 0;
        var cstart: usize = 0;
        if (std.mem.startsWith(u8, raw[k..], "rgba(")) { cstart = k; clen = 5; var e = k + 5; while (e < raw.len and raw[e] != ')') : (e += 1) {} if (e < raw.len) clen = e + 1 - k; }
        else if (std.mem.startsWith(u8, raw[k..], "rgb(")) { cstart = k; clen = 4; var e = k + 4; while (e < raw.len and raw[e] != ')') : (e += 1) {} if (e < raw.len) clen = e + 1 - k; }
        else if (raw[k] == '#' and k + 4 < raw.len) { cstart = k; clen = if (raw[k + 1] != ' ' and k + 7 < raw.len and ((raw[k+2]>='0' and raw[k+2]<='9') or (raw[k+2]>='a' and raw[k+2]<='f') or (raw[k+2]>='A' and raw[k+2]<='F'))) 7 else 4; }
        else if (std.mem.startsWith(u8, raw[k..], "transparent")) { cstart = k; clen = 11; }
        if (clen > 0) {
            const col = if (clen == 11 and std.mem.startsWith(u8, raw[k..], "transparent")) [4]u8{ 0, 0, 0, 0 } else parseColor(raw[cstart .. cstart + clen]);
            var e2 = k + clen;
            var pos: f32 = @as(f32, @floatFromInt(ns)) * 100.0 / 3.0;
            while (e2 < raw.len and (raw[e2] == ' ' or raw[e2] == '\t')) : (e2 += 1) {}
            const pst = e2;
            while (e2 < raw.len and ((raw[e2] >= '0' and raw[e2] <= '9') or raw[e2] == '.')) : (e2 += 1) {}
            if (e2 > pst and e2 < raw.len and raw[e2] == '%') pos = parseF32Str(raw[pst..e2]);
            stops_col[ns] = col;
            stops_pos[ns] = pos / 100.0;
            ns += 1;
            k = e2;
        } else k += 1;
    }
    if (ns == 0 or w <= 0 or h <= 0) return;
    const x0: i32 = @intFromFloat(x);
    const y0: i32 = @intFromFloat(y);
    const x1: i32 = @intFromFloat(x + w);
    const y1: i32 = @intFromFloat(y + h);
    const cxp = x + w * cx_rel;
    const cyp = y + h * cy_rel;
    const rxp = w * 0.5;
    const ryp = h * 0.5;
    var py: i32 = @max(0, y0);
    while (py < @min(384, y1)) : (py += 1) {
        var px: i32 = @max(0, x0);
        while (px < @min(512, x1)) : (px += 1) {
            const dx = (@as(f32, @floatFromInt(px)) + 0.5 - cxp) / @max(rxp, 1.0);
            const dy = (@as(f32, @floatFromInt(py)) + 0.5 - cyp) / @max(ryp, 1.0);
            const d = @sqrt(dx * dx + dy * dy);
            var c0 = stops_col[0];
            var a0 = stops_pos[0];
            if (d <= a0) {
                blendPx(px, py, c0);
                continue;
            }
            var si: usize = 1;
            while (si < ns) : (si += 1) {
                if (d <= stops_pos[si] or si + 1 == ns) {
                    const a1 = stops_pos[si];
                    const t: f32 = if (a1 > a0) @min(1.0, @max(0.0, (d - a0) / (a1 - a0))) else 1.0;
                    const c1 = stops_col[si];
                    const cc: [4]u8 = .{
                        @intFromFloat(@as(f32, @floatFromInt(c0[0])) + (@as(f32, @floatFromInt(c1[0])) - @as(f32, @floatFromInt(c0[0]))) * t),
                        @intFromFloat(@as(f32, @floatFromInt(c0[1])) + (@as(f32, @floatFromInt(c1[1])) - @as(f32, @floatFromInt(c0[1]))) * t),
                        @intFromFloat(@as(f32, @floatFromInt(c0[2])) + (@as(f32, @floatFromInt(c1[2])) - @as(f32, @floatFromInt(c0[2]))) * t),
                        @intFromFloat(@as(f32, @floatFromInt(c0[3])) + (@as(f32, @floatFromInt(c1[3])) - @as(f32, @floatFromInt(c0[3]))) * t),
                    };
                    blendPx(px, py, cc);
                    break;
                }
                c0 = stops_col[si];
                a0 = stops_pos[si];
            }
        }
    }
}
fn blendPx(x: i32, y: i32, col: [4]u8) void {
    if (x < 0 or y < 0 or x >= 512 or y >= 384) return;
    const a: u32 = col[3];
    if (a == 0) return;
    const o = (@as(usize, @intCast(y)) * 512 + @as(usize, @intCast(x))) * 3;
    if (a == 255) { frame_buf[o] = col[0]; frame_buf[o + 1] = col[1]; frame_buf[o + 2] = col[2]; return; }
    frame_buf[o] = @intCast((@as(u32, frame_buf[o]) * (255 - a) + @as(u32, col[0]) * a) / 255);
    frame_buf[o + 1] = @intCast((@as(u32, frame_buf[o + 1]) * (255 - a) + @as(u32, col[1]) * a) / 255);
    frame_buf[o + 2] = @intCast((@as(u32, frame_buf[o + 2]) * (255 - a) + @as(u32, col[2]) * a) / 255);
}
fn fillRectPx(x0: i32, y0: i32, w: i32, h: i32, col: [4]u8) void {
    if (w <= 0 or h <= 0) return;
    const xa: i64 = @max(@as(i64, x0), 0);
    const ya: i64 = @max(@as(i64, y0), 0);
    const xb: i64 = @min(@as(i64, x0) + w, 512);
    const yb: i64 = @min(@as(i64, y0) + h, 384);
    if (xa >= xb or ya >= yb) return;
    var y: i32 = @intCast(ya); while (y < @as(i32, @intCast(yb))) : (y += 1) {
        var x: i32 = @intCast(xa); while (x < @as(i32, @intCast(xb))) : (x += 1) blendPx(x, y, col);
    }
}
fn roundRectPx(x0: i32, y0: i32, w: i32, h: i32, r0: i32, col: [4]u8) void {
    if (w <= 0 or h <= 0) return;
    const r = @min(r0, @divTrunc(@min(w, h), 2));
    if (r <= 1) { fillRectPx(x0, y0, w, h, col); return; }
    const xs: i32 = @max(0, @max(x0, -x0) - @max(x0, 0) - @max(-x0, 0));
    _ = xs;
    var y: i32 = @max(0, -y0); const yend: i32 = @min(h, 384 - y0);
    while (y < yend) : (y += 1) {
        var x: i32 = @max(0, -x0); const xend: i32 = @min(w, 512 - x0);
        while (x < xend) : (x += 1) {
            const dx: i32 = if (x < r) r - x else if (x >= w - r) x - (w - r - 1) else 0;
            const dy: i32 = if (y < r) r - y else if (y >= h - r) y - (h - r - 1) else 0;
            if (dx * dx + dy * dy <= r * r) blendPx(x0 + x, y0 + y, col);
        }
    }
}
fn strokeRoundRect(x0: i32, y0: i32, w: i32, h: i32, r0: i32, bq: i32, col: [4]u8) void {
    if (w <= 0 or h <= 0 or bq <= 0) return;
    const ro = @min(r0, @divTrunc(@min(w, h), 2));
    const iw = w - bq * 2;
    const ih = h - bq * 2;
    const ri = @max(0, @min(ro - bq, @divTrunc(@min(iw, ih), 2)));
    var y: i32 = @max(0, -y0); const yend: i32 = @min(h, 384 - y0);
    while (y < yend) : (y += 1) {
        var x: i32 = @max(0, -x0); const xend: i32 = @min(w, 512 - x0);
        while (x < xend) : (x += 1) {
            var ino = true;
            if (ro > 0) {
                const dxo: i32 = if (x < ro) ro - x - 1 else if (x >= w - ro) x - (w - ro) else 0;
                const dyo: i32 = if (y < ro) ro - y - 1 else if (y >= h - ro) y - (h - ro) else 0;
                if (dxo * dxo + dyo * dyo > ro * ro) ino = false;
            }
            if (!ino) continue;
            var ini = false;
            const ix = x - bq; const iy = y - bq;
            if (ix >= 0 and iy >= 0 and ix < iw and iy < ih) {
                ini = true;
                if (ri > 0) {
                    const dxi: i32 = if (ix < ri) ri - ix - 1 else if (ix >= iw - ri) ix - (iw - ri) else 0;
                    const dyi: i32 = if (iy < ri) ri - iy - 1 else if (iy >= ih - ri) iy - (ih - ri) else 0;
                    if (dxi * dxi + dyi * dyi > ri * ri) ini = false;
                }
            }
            if (!ini) blendPx(x0 + x, y0 + y, col);
        }
    }
}
fn drawHeart(cx: i32, cy: i32, sz: i32, col: [4]u8) void {
    const r: f32 = @max(2.0, @as(f32, @floatFromInt(sz)) * 0.5);
    const r2: f32 = r * r;
    var dy: i32 = -@as(i32, @intFromFloat(r)); while (dy <= @as(i32, @intFromFloat(r))) : (dy += 1) {
        var dx: i32 = -@as(i32, @intFromFloat(r)); while (dx <= @as(i32, @intFromFloat(r))) : (dx += 1) {
            const fx = @as(f32, @floatFromInt(dx));
            const fy = @as(f32, @floatFromInt(dy));
            const lx = fx + r * 0.34; const ly = fy + r * 0.24;
            const rx = fx - r * 0.34;
            const cr = r * 0.40;
            const in_l = lx * lx + ly * ly <= cr * cr;
            const in_r = rx * rx + ly * ly <= cr * cr;
            const tri_w = (r * 0.95 - fy) * 0.62;
            const in_t = fy >= -r * 0.30 and fy <= r * 0.95 and @abs(fx) <= tri_w;
            if (in_l or in_r or in_t) blendPx(cx + dx, cy + dy, col);
        }
    }
    _ = &r2;
}

fn drawGlyphs(x0: i32, y0: i32, txt: []const u8, scale: i32, col: [4]u8, maxw: i32) void {
    var cx = x0;
    var i: usize = 0;
    while (i < txt.len) {
        if (i + 2 < txt.len and txt[i] == 0xE2 and txt[i + 1] == 0x9D and txt[i + 2] == 0xA4) {
            drawHeart(cx + @divTrunc(5 * scale, 2), y0 + 4 * scale, 7 * scale, .{ 230, 57, 70, col[3] });
            cx += 9 * scale;
            i += 3;
            if (i + 2 < txt.len and txt[i] == 0xEF and txt[i + 1] == 0xB8 and txt[i + 2] == 0x8F) i += 3;
            if (cx - x0 > maxw) return;
            continue;
        }
        const ch = txt[i];
        if (ch < 128) if (font.glyph5x7(ch)) |g| {
            var gy: usize = 0;
            while (gy < 7) : (gy += 1) {
                var gx: usize = 0;
                while (gx < 5) : (gx += 1) {
                    if ((g[gy] >> @intCast(4 - gx)) & 1 != 0) {
                        var sy: i32 = 0; while (sy < scale) : (sy += 1) {
                            var sx: i32 = 0; while (sx < scale) : (sx += 1) blendPx(cx + @as(i32, @intCast(gx)) * scale + sx, y0 + @as(i32, @intCast(gy)) * scale + sy, col);
                        }
                    }
                }
            }
        };
        cx += 6 * scale;
        if (cx - x0 > maxw) return;
        i += 1;
    }
}
fn textWidth(txt: []const u8, scale: i32) i32 {
    var w: i32 = 0; var i: usize = 0;
    while (i < txt.len) {
        if (i + 2 < txt.len and txt[i] == 0xE2 and txt[i + 1] == 0x9D and txt[i + 2] == 0xA4) {
            w += 9 * scale; i += 3;
            if (i + 2 < txt.len and txt[i] == 0xEF and txt[i + 1] == 0xB8 and txt[i + 2] == 0x8F) i += 3;
        } else { w += 6 * scale; i += 1; }
    }
    return w;
}
fn parseBorderColor(raw: []const u8) [4]u8 {
    const s = std.mem.trim(u8, raw, " \t\r\n");
    var i: usize = 0;
    while (i < s.len) {
        while (i < s.len and (s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
        if (i >= s.len) break;
        const st = i;
        if (std.mem.startsWith(u8, s[i..], "var(")) {
            var pd: i32 = 0;
            while (i < s.len) : (i += 1) {
                if (s[i] == '(') pd += 1 else if (s[i] == ')') { pd -= 1; if (pd == 0) { i += 1; break; } }
            }
            return parseColor(s[st..i]);
        }
        if (std.mem.startsWith(u8, s[i..], "rgb(") or std.mem.startsWith(u8, s[i..], "rgba(")) {
            while (i < s.len and s[i] != ')') : (i += 1) {}
            if (i < s.len) i += 1;
            return parseColor(s[st..i]);
        }
        while (i < s.len and s[i] != ' ' and s[i] != '\t') : (i += 1) {}
        const tok = s[st..i];
        if (std.mem.eql(u8, tok, "solid") or std.mem.eql(u8, tok, "dashed") or std.mem.eql(u8, tok, "dotted") or std.mem.eql(u8, tok, "none")) continue;
        if (std.mem.endsWith(u8, tok, "px") or std.mem.endsWith(u8, tok, "em") or std.mem.endsWith(u8, tok, "%")) continue;
        return parseColor(tok);
    }
    return .{ 0, 0, 0, 0 };
}
fn paintConic(el: u32, x: f32, y: f32, w: f32, h: f32) void {
    if (w <= 0 or h <= 0) return;
    var mb: [128]u8 = undefined;
    const ms = std.mem.trim(u8, cprop(el, "--m", &mb), " \t\r\n");
    var m: f32 = 0;
    if (ms.len > 0) m = parseF32Str(ms);
    const yellow = [4]u8{ 255, 210, 63, 255 };
    const pale = [4]u8{ 255, 255, 255, 102 };
    const cx = x + w * 0.5;
    const cy = y + h * 0.5;
    const r = @min(w, h) * 0.5;
    const r2 = r * r;
    var py: i32 = @intFromFloat(@max(0.0, y));
    const yend: i32 = @intFromFloat(@min(384.0, y + h));
    while (py < yend) : (py += 1) {
        var px: i32 = @intFromFloat(@max(0.0, x));
        const xend: i32 = @intFromFloat(@min(512.0, x + w));
        while (px < xend) : (px += 1) {
            const dx = @as(f32, @floatFromInt(px)) + 0.5 - cx;
            const dy = @as(f32, @floatFromInt(py)) + 0.5 - cy;
            if (dx * dx + dy * dy > r2) continue;
            var ang = std.math.atan2(dx, -dy) * 180.0 / std.math.pi;
            if (ang < 0) ang += 360.0;
            blendPx(px, py, if (ang <= m * 3.6) yellow else pale);
        }
    }
}
fn defaultDisplay(tag: []const u8) []const u8 {
    if (std.mem.eql(u8, tag, "span") or std.mem.eql(u8, tag, "a") or std.mem.eql(u8, tag, "strong") or std.mem.eql(u8, tag, "em") or std.mem.eql(u8, tag, "b") or std.mem.eql(u8, tag, "i") or std.mem.eql(u8, tag, "label")) return "inline";
    if (std.mem.eql(u8, tag, "button") or std.mem.eql(u8, tag, "input")) return "inline-block";
    return "block";
}
fn effDisplay(el: u32, out: []u8) []const u8 {
    const d = cprop(el, "display", out);
    if (d.len > 0) return d;
    var tb: [32]u8 = undefined;
    const tag = toBuf(field(el, 1), &tb);
    return defaultDisplay(tag);
}
fn isInlineDisp(d: []const u8) bool {
    return std.mem.eql(u8, d, "inline") or std.mem.eql(u8, d, "inline-block") or std.mem.eql(u8, d, "inline-flex");
}
fn renderTextOf(el: u32, buf: []u8) []const u8 {
    if (kindOf(el) != K_DOM) return "";
    var tb: [32]u8 = undefined;
    const tag = toBuf(field(el, 1), &tb);
    if (std.mem.eql(u8, tag, "input") or std.mem.eql(u8, tag, "textarea")) {
        const v = getPropC(el, "value");
        if (kindOf(v) == K_STR and strLen(v) > 0) return toBuf(v, buf);
        const ph = getPropC(el, "placeholder");
        if (kindOf(ph) == K_STR and strLen(ph) > 0) return toBuf(ph, buf);
        return "";
    }
    return toBuf(domText(el), buf);
}
fn borderPx(el: u32, fontsz: f32) f32 {
    var b: [256]u8 = undefined;
    const bs = cprop(el, "border", &b);
    if (bs.len == 0 or std.mem.eql(u8, std.mem.trim(u8, bs, " \t"), "none")) return 0;
    return @max(0, parseLen(bs, 1.0, fontsz));
}
fn flexGrowOf(el: u32) bool {
    var b: [128]u8 = undefined;
    const gs = cprop(el, "flex-grow", &b);
    if (gs.len > 0) return parseF32Str(gs) > 0.01;
    var fb_: [128]u8 = undefined;
    const fs = std.mem.trim(u8, cprop(el, "flex", &fb_), " \t");
    if (fs.len == 0) return false;
    // only a single positive number (flex:1 / flex:2) grows; "0 0 30px" does not
    if (std.mem.indexOfScalar(u8, fs, ' ') != null) return false;
    return parseF32Str(fs) > 0.01;
}
fn flexBasisOf(el: u32, fontsz: f32) f32 {
    var b: [128]u8 = undefined;
    const bs = cprop(el, "flex-basis", &b);
    if (bs.len > 0 and !std.mem.eql(u8, std.mem.trim(u8, bs, " \t"), "auto")) return @max(0, parseLen(bs, 512.0, fontsz));
    var fb_: [128]u8 = undefined;
    const fs = std.mem.trim(u8, cprop(el, "flex", &fb_), " \t");
    if (fs.len == 0 or std.mem.indexOfScalar(u8, fs, ' ') == null) return 0;
    var it = std.mem.tokenizeAny(u8, fs, " \t");
    var last: []const u8 = "";
    while (it.next()) |tok| last = tok;
    if (last.len == 0) return 0;
    if (std.ascii.isDigit(last[0])) return @max(0, parseLen(last, 512.0, fontsz));
    return 0;
}
fn marginAuto(el: u32, side: []const u8) bool {
    var nb: [64]u8 = undefined;
    var nbuf: [40]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "margin-{s}", .{side}) catch return false;
    const v = std.mem.trim(u8, cprop(el, name, &nbuf), " \t");
    if (v.len > 0) return std.mem.eql(u8, v, "auto");
    var mb: [128]u8 = undefined;
    const ms = std.mem.trim(u8, cprop(el, "margin", &mb), " \t");
    if (ms.len == 0) return false;
    var toks: [4][]const u8 = .{ "", "", "", "" };
    var nt: usize = 0;
    var it = std.mem.tokenizeAny(u8, ms, " \t");
    while (it.next()) |tok| { if (nt < 4) { toks[nt] = tok; nt += 1; } }
    if (nt == 0) return false;
    const idx: usize = if (std.mem.eql(u8, side, "top")) 0 else if (std.mem.eql(u8, side, "right")) (if (nt >= 4) @as(usize,1) else if (nt >= 2) @as(usize,1) else 0) else if (std.mem.eql(u8, side, "bottom")) (if (nt >= 3) @as(usize,2) else if (nt >= 2) @as(usize,0) else 0) else (if (nt >= 4) @as(usize,3) else if (nt >= 2) @as(usize,1) else 0);
    return std.mem.eql(u8, toks[idx], "auto");
}
fn marginOf(el: u32, side: []const u8, base: f32, fontsz: f32) f32 {
    if (marginAuto(el, side)) return 0;
    var nb: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "margin-{s}", .{side}) catch return 0;
    var vb: [128]u8 = undefined;
    const v = std.mem.trim(u8, cprop(el, name, &vb), " \t");
    if (v.len > 0) return parseLen(v, base, fontsz);
    var mb: [128]u8 = undefined;
    const ms = std.mem.trim(u8, cprop(el, "margin", &mb), " \t");
    if (ms.len == 0) return 0;
    var toks: [4][]const u8 = .{ "", "", "", "" };
    var nt: usize = 0;
    var it = std.mem.tokenizeAny(u8, ms, " \t");
    while (it.next()) |tok| { if (nt < 4) { toks[nt] = tok; nt += 1; } }
    if (nt == 0) return 0;
    const idx: usize = if (std.mem.eql(u8, side, "top")) 0 else if (std.mem.eql(u8, side, "right")) (if (nt >= 2) @as(usize,1) else 0) else if (std.mem.eql(u8, side, "bottom")) (if (nt >= 3) @as(usize,2) else if (nt >= 2) @as(usize,0) else 0) else (if (nt >= 4) @as(usize,3) else if (nt >= 2) @as(usize,1) else 0);
    if (std.mem.eql(u8, toks[idx], "auto")) return 0;
    return parseLen(toks[idx], base, fontsz);
}
fn wrapLines(txt: []const u8, maxw_px: i32, scale: i32, starts: *[64]usize, ends: *[64]usize) u32 {
    if (txt.len == 0) return 0;
    const cw_px: i32 = @max(1, 6 * scale);
    const maxpx: i32 = if (maxw_px <= 0) 1000000 else maxw_px;
    var nl: u32 = 0;
    var ls: usize = 0;
    var last_space: usize = 0;
    var has_space = false;
    var line_w: i32 = 0;
    var i: usize = 0;
    while (i < txt.len and nl < 64) {
        const ch = txt[i];
        if (ch == '\n') {
            starts[nl] = ls; ends[nl] = i; nl += 1;
            i += 1; ls = i; line_w = 0; has_space = false;
            continue;
        }
        if (ch == ' ' or ch == '\t') {
            if (line_w == 0) { i += 1; ls = i; continue; }
            has_space = true; last_space = i;
            i += 1; line_w += cw_px;
            continue;
        }
        var step: usize = 1;
        var tok_w: i32 = cw_px;
        if (i + 2 < txt.len and txt[i] == 0xE2 and txt[i + 1] == 0x9D and txt[i + 2] == 0xA4) {
            step = 3;
            if (i + 5 < txt.len and txt[i + 3] == 0xEF and txt[i + 4] == 0xB8 and txt[i + 5] == 0x8F) step = 6;
            tok_w = 9 * scale;
        } else if (ch >= 0xC0) {
            while (i + step < txt.len and step < 4 and (txt[i + step] & 0xC0) == 0x80) step += 1;
            tok_w = cw_px;
        }
        if (line_w > 0 and line_w + tok_w > maxpx) {
            if (has_space and last_space > ls) {
                starts[nl] = ls; ends[nl] = last_space; nl += 1;
                ls = last_space + 1; i = ls; line_w = 0; has_space = false;
                continue;
            }
            starts[nl] = ls; ends[nl] = i; nl += 1;
            ls = i; line_w = 0; has_space = false;
            continue;
        }
        i += step;
        line_w += tok_w;
    }
    if (nl < 64 and (ls < txt.len or nl == 0)) {
        var e = @min(i, txt.len);
        while (e > ls and (txt[e - 1] == ' ' or txt[e - 1] == '\t')) e -= 1;
        starts[nl] = ls; ends[nl] = e; nl += 1;
    }
    return nl;
}
fn textLinesHeight(txt: []const u8, maxw_px: i32, scale: i32, starts: *[64]usize, ends: *[64]usize) f32 {
    const nl = wrapLines(txt, maxw_px, scale, starts, ends);
    if (nl == 0) return 0;
    return @as(f32, @floatFromInt(nl * 8 - 1)) * @as(f32, @floatFromInt(scale));
}
fn drawWrapped(x0: i32, y0: i32, txt: []const u8, maxw_px: i32, scale: i32, col: [4]u8, al: []const u8, boxw: i32, starts: *[64]usize, ends: *[64]usize) void {
    const nl = wrapLines(txt, maxw_px, scale, starts, ends);
    var ln: u32 = 0;
    while (ln < nl) : (ln += 1) {
        const part = txt[starts[ln]..ends[ln]];
        if (part.len == 0) continue;
        const lw = textWidth(part, scale);
        var tx = x0;
        if (std.mem.eql(u8, al, "center")) tx = x0 + @divTrunc(boxw - lw, 2) else if (std.mem.eql(u8, al, "right")) tx = x0 + boxw - lw;
        if (tx < x0) tx = x0;
        drawGlyphs(tx, y0 + @as(i32, @intCast(ln)) * 8 * scale, part, scale, col, @max(maxw_px, lw + 8));
    }
}
const NatSz = struct { w: f32 = 0, h: f32 = 0, fs: f32 = 14 };
const MAX_FLOW = 32;
const FlowChild = struct {
    h: u32 = 0,
    sz: NatSz = .{},
    ml: f32 = 0,
    mr: f32 = 0,
    mt: f32 = 0,
    mb: f32 = 0,
    grow: bool = false,
    auto_lr: bool = false,
    auto_tb: bool = false,
    inline_d: bool = false,
};
fn natSize(el: u32, pfont: f32, depth: u32, cw: f32, ch: f32) NatSz {
    if (kindOf(el) != K_DOM or depth > 10) return .{ .fs = pfont };
    var b: [256]u8 = undefined;
    var bd: [256]u8 = undefined;
    const disp = effDisplay(el, &bd);
    if (std.mem.eql(u8, disp, "none")) return .{ .fs = pfont };
    var fb_: [256]u8 = undefined;
    const fs_s = cprop(el, "font-size", &fb_);
    var fontsz = if (fs_s.len > 0) parseLen(fs_s, 384.0, pfont) else pfont;
    if (fontsz < 4) fontsz = 12;
    const pad = box4(cprop(el, "padding", &b), cw, fontsz);
    const bq = borderPx(el, fontsz);
    var wb: [256]u8 = undefined;
    const ws = cprop(el, "width", &wb);
    var hb: [256]u8 = undefined;
    const hs = cprop(el, "height", &hb);
    var fixed_w = ws.len > 0;
    var wprop: f32 = if (fixed_w) parseLen(ws, cw, fontsz) else 0;
    if (!fixed_w) {
        const fbw = flexBasisOf(el, fontsz);
        if (fbw > 0) { wprop = fbw; fixed_w = true; }
    }
    const fixed_h = hs.len > 0;
    var hprop: f32 = if (fixed_h) parseLen(hs, ch, fontsz) else 0;
    var mb: [128]u8 = undefined;
    const mws = cprop(el, "max-width", &mb);
    const maxw: f32 = if (mws.len > 0) parseLen(mws, cw, fontsz) else -1;
    var mnb: [128]u8 = undefined;
    const mns = cprop(el, "min-width", &mnb);
    const minw: f32 = if (mns.len > 0) parseLen(mns, cw, fontsz) else -1;
    var mh2: [128]u8 = undefined;
    const mhs = cprop(el, "max-height", &mh2);
    const maxh: f32 = if (mhs.len > 0) parseLen(mhs, ch, fontsz) else -1;
    if (fixed_w) {
        if (maxw > 0 and wprop > maxw) wprop = maxw;
        if (minw > 0 and wprop < minw) wprop = minw;
    }
    if (fixed_h and maxh > 0 and hprop > maxh) hprop = maxh;
    var inner_avail: f32 = @max(0, cw - pad[3] - pad[1] - 2 * bq);
    if (fixed_w) inner_avail = @max(0, wprop - pad[3] - pad[1] - 2 * bq)
    else if (maxw > 0) {
        const cap = @max(0, maxw - pad[3] - pad[1] - 2 * bq);
        if (inner_avail > cap) inner_avail = cap;
    }
    const inner_h_avail: f32 = if (fixed_h) @max(0, hprop - pad[0] - pad[2] - 2 * bq) else 10000;
    var tbuf: [512]u8 = undefined;
    const ts = renderTextOf(el, &tbuf);
    const scale: i32 = @max(1, @as(i32, @intFromFloat(@floor(fontsz / 7.0 + 0.5))));
    var lstarts: [64]usize = undefined;
    var lends: [64]usize = undefined;
    var tw0: f32 = 0;
    if (ts.len > 0) {
        tw0 = @floatFromInt(textWidth(ts, scale));
        if (!fixed_w and tw0 > inner_avail) tw0 = inner_avail;
    }
    const flex = std.mem.eql(u8, disp, "flex") or std.mem.eql(u8, disp, "inline-flex");
    var fdb: [64]u8 = undefined;
    const col_flex = flex and std.mem.indexOf(u8, cprop(el, "flex-direction", &fdb), "column") != null;
    var fwb: [64]u8 = undefined;
    const row_wrap = flex and !col_flex and std.mem.indexOf(u8, cprop(el, "flex-wrap", &fwb), "wrap") != null;
    const is_grid = std.mem.startsWith(u8, disp, "grid");
    var gb: [64]u8 = undefined;
    const gs = cprop(el, "gap", &gb);
    const gap: f32 = if (gs.len > 0) parseLen(gs, cw, fontsz) else 0;
    var childs: [MAX_FLOW]FlowChild = undefined;
    var nc: usize = 0;
    var sumw: f32 = 0;
    var sumh: f32 = 0;
    var max_cw: f32 = 0;
    var max_ch: f32 = 0;
    var nflow: u32 = 0;
    var all_inline = true;
    var min_inline_h: f32 = 0;
    const chs = field(el, 4);
    const n = arrLen(chs);
    var j: u32 = 0;
    while (j < n) : (j += 1) {
        const c0 = arrGet(chs, j);
        if (kindOf(c0) != K_DOM) continue;
        var cb: [128]u8 = undefined;
        const cd = effDisplay(c0, &cb);
        if (std.mem.eql(u8, cd, "none")) continue;
        var pb: [128]u8 = undefined;
        const cp = cprop(c0, "position", &pb);
        if (std.mem.eql(u8, cp, "absolute") or std.mem.eql(u8, cp, "fixed")) continue;
        const sz = natSize(c0, fontsz, depth + 1, inner_avail, inner_h_avail);
        var fc = FlowChild{ .h = c0, .sz = sz };
        fc.ml = marginOf(c0, "left", inner_avail, fontsz);
        fc.mr = marginOf(c0, "right", inner_avail, fontsz);
        fc.mt = marginOf(c0, "top", inner_avail, fontsz);
        fc.mb = marginOf(c0, "bottom", inner_avail, fontsz);
        fc.grow = flex and !col_flex and flexGrowOf(c0);
        fc.auto_lr = marginAuto(c0, "left") or marginAuto(c0, "right");
        fc.auto_tb = marginAuto(c0, "top") or marginAuto(c0, "bottom");
        fc.inline_d = isInlineDisp(cd);
        if (nc < MAX_FLOW) { childs[nc] = fc; nc += 1; }
        sumw += sz.w + fc.ml + fc.mr;
        sumh += sz.h + fc.mt + fc.mb;
        if (sz.w + fc.ml + fc.mr > max_cw) max_cw = sz.w + fc.ml + fc.mr;
        if (sz.h + fc.mt + fc.mb > max_ch) max_ch = sz.h + fc.mt + fc.mb;
        nflow += 1;
        if (!fc.inline_d) all_inline = false;
        if (fc.inline_d and sz.h > min_inline_h) min_inline_h = sz.h;
    }
    var content_w: f32 = inner_avail;
    var content_h: f32 = 0;
    var text_h: f32 = 0;
    if (fixed_w) content_w = inner_avail;
    if (flex and col_flex) {
        if (!fixed_w) {
            var cw_nat = @max(tw0, max_cw);
            if (cw_nat > inner_avail) cw_nat = inner_avail;
            content_w = cw_nat;
        }
        text_h = textLinesHeight(ts, @intFromFloat(@max(1, content_w)), scale, &lstarts, &lends);
        var ch_nat = text_h + sumh;
        if (nflow > 1) ch_nat += gap * @as(f32, @floatFromInt(nflow - 1));
        content_h = ch_nat;
    } else if (flex and !col_flex) {
        if (!fixed_w) {
            if (row_wrap) {
                const sw = sumw + (if (nflow > 1) gap * @as(f32, @floatFromInt(nflow - 1)) else 0);
                content_w = @min(inner_avail, @max(sw, 1));
            } else {
                const sw = sumw + (if (nflow > 1) gap * @as(f32, @floatFromInt(nflow - 1)) else 0);
                content_w = @min(inner_avail, @max(sw, 1));
            }
        }
        text_h = textLinesHeight(ts, @intFromFloat(@max(1, content_w)), scale, &lstarts, &lends);
        if (row_wrap) {
            var row_w: f32 = 0; var row_h: f32 = 0; var total_h: f32 = 0; var rows: u32 = 0;
            var k: usize = 0;
            while (k < nc) : (k += 1) {
                const cw_ = childs[k].sz.w + childs[k].ml + childs[k].mr;
                const ch_ = childs[k].sz.h + childs[k].mt + childs[k].mb;
                const add = if (row_w > 0) gap + cw_ else cw_;
                if (row_w > 0 and row_w + add > content_w) {
                    total_h += row_h; rows += 1; row_w = cw_; row_h = ch_;
                } else {
                    row_w += add; if (ch_ > row_h) row_h = ch_;
                }
            }
            if (row_w > 0) { total_h += row_h; rows += 1; }
            if (rows > 1) total_h += gap * @as(f32, @floatFromInt(rows - 1));
            content_h = @max(text_h, total_h);
        } else {
            content_h = @max(text_h, max_ch);
        }
    } else if (is_grid) {
        if (!fixed_w) content_w = inner_avail;
        var cols: usize = 1;
        var gtb: [128]u8 = undefined;
        const gts = cprop(el, "grid-template-columns", &gtb);
        if (gts.len > 0) {
            var it = std.mem.tokenizeAny(u8, gts, " \t");
            var cc: usize = 0;
            while (it.next()) |_| cc += 1;
            if (cc > 0) cols = cc;
        }
        if (cols > 8) cols = 8;
        const cell_w = @max(1, (content_w - gap * @as(f32, @floatFromInt(cols - 1))) / @as(f32, @floatFromInt(cols)));
        const rows: usize = if (nc == 0) 0 else (nc + cols - 1) / cols;
        var total_h: f32 = 0;
        var r: usize = 0;
        while (r < rows) : (r += 1) {
            var rh: f32 = 0;
            var cc: usize = 0;
            while (cc < cols) : (cc += 1) {
                const idx = r * cols + cc;
                if (idx >= nc) break;
                const sz2 = natSize(childs[idx].h, fontsz, depth + 1, cell_w, inner_h_avail);
                if (sz2.h > rh) rh = sz2.h;
            }
            total_h += rh;
        }
        if (rows > 0) total_h += gap * @as(f32, @floatFromInt(rows - 1));
        content_h = @max(text_h, total_h);
    } else if (ts.len > 0 and nflow > 0) {
        if (!fixed_w) {
            var cw_nat = @max(tw0, max_cw);
            if (cw_nat > inner_avail) cw_nat = inner_avail;
            content_w = cw_nat;
        }
        text_h = textLinesHeight(ts, @intFromFloat(@max(1, content_w)), scale, &lstarts, &lends);
        content_h = text_h + sumh;
    } else if (nflow > 0 and all_inline) {
        if (!fixed_w) {
            var cw_nat = tw0 + sumw;
            if (cw_nat > inner_avail) cw_nat = inner_avail;
            content_w = cw_nat;
        }
        text_h = textLinesHeight(ts, @intFromFloat(@max(1, content_w)), scale, &lstarts, &lends);
        content_h = @max(text_h, min_inline_h);
        if (ts.len > 0) content_h = @max(content_h, text_h + min_inline_h);
    } else if (nflow > 0) {
        if (!fixed_w) {
            var cw_nat = @max(tw0, max_cw);
            if (cw_nat > inner_avail) cw_nat = inner_avail;
            content_w = cw_nat;
        }
        text_h = textLinesHeight(ts, @intFromFloat(@max(1, content_w)), scale, &lstarts, &lends);
        content_h = text_h + sumh;
    } else {
        if (!fixed_w) content_w = wind_tw(tw0, inner_avail);
        text_h = textLinesHeight(ts, @intFromFloat(@max(1, content_w)), scale, &lstarts, &lends);
        content_h = text_h;
    }
    var w_out: f32 = if (fixed_w) wprop else content_w + pad[1] + pad[3] + 2 * bq;
    var h_out: f32 = if (fixed_h) hprop else content_h + pad[0] + pad[2] + 2 * bq;
    if (maxw > 0 and w_out > maxw) w_out = maxw;
    if (minw > 0 and w_out < minw) w_out = minw;
    if (maxh > 0 and h_out > maxh) h_out = maxh;
    return .{ .w = w_out, .h = h_out, .fs = fontsz };
}
fn wind_tw(tw0: f32, avail: f32) f32 {
    if (tw0 <= 0) return 0;
    return @min(tw0, @max(0, avail));
}
fn renderEl(el: u32, ox: f32, oy: f32, ow: f32, oh: f32, pfont: f32, pcol: [4]u8, depth: u32, pcw: f32, pch: f32) void {
    if (kindOf(el) != K_DOM or depth > 16) return;
    if (dbg_render_budget >= 8192) return;
    dbg_render_budget += 1;
    var tgb: [32]u8 = undefined;
    const tag_s = toBuf(field(el, 1), &tgb);
    const skip_paint = std.mem.eql(u8, tag_s, "canvas") or std.mem.eql(u8, tag_s, "body") or std.mem.eql(u8, tag_s, "html") or std.mem.eql(u8, tag_s, "br");
    var b: [256]u8 = undefined;
    var bd: [256]u8 = undefined;
    const disp = effDisplay(el, &bd);
    if (std.mem.eql(u8, disp, "none")) return;
    var fb_: [256]u8 = undefined;
    const fs_s = cprop(el, "font-size", &fb_);
    var fontsz = if (fs_s.len > 0) parseLen(fs_s, 384.0, pfont) else pfont;
    if (fontsz < 4) fontsz = 12;
    const color = parseColor(cprop(el, "color", &b));
    const col = if (color[3] > 0) color else pcol;
    const pos_s = cprop(el, "position", &b);
    const is_fixed = std.mem.eql(u8, pos_s, "fixed");
    const is_abs = is_fixed or std.mem.eql(u8, pos_s, "absolute");
    const bx: f32 = if (is_fixed) 0 else ox;
    const by: f32 = if (is_fixed) 0 else oy;
    const bw: f32 = if (is_fixed) 512 else pcw;
    const bh: f32 = if (is_fixed) 384 else pch;
    var b_l: [256]u8 = undefined; const left_s = cprop(el, "left", &b_l);
    var b_r: [256]u8 = undefined; const right_s = cprop(el, "right", &b_r);
    var b_t: [256]u8 = undefined; const top_s = cprop(el, "top", &b_t);
    var b_bt: [256]u8 = undefined; const bottom_s = cprop(el, "bottom", &b_bt);
    var b_w: [256]u8 = undefined; const width_s = cprop(el, "width", &b_w);
    var b_h: [256]u8 = undefined; const height_s = cprop(el, "height", &b_h);
    var b_i: [256]u8 = undefined; const inset_s = cprop(el, "inset", &b_i);
    var b_mw: [128]u8 = undefined; const maxw_s = cprop(el, "max-width", &b_mw);
    var b_mh: [128]u8 = undefined; const maxh_s = cprop(el, "max-height", &b_mh);
    var x: f32 = ox; var y: f32 = oy;
    var w: f32 = ow; var h: f32 = oh;
    if (is_abs) {
        x = bx; y = by; w = bw; h = bh;
        var inset_fill = false;
        if (inset_s.len > 0) {
            const iv = parseLen(inset_s, bw, fontsz);
            x = bx + iv; y = by + iv; w = bw - 2 * iv; h = bh - 2 * iv;
            inset_fill = true;
        }
        const lv = if (left_s.len > 0) parseLen(left_s, bw, fontsz) else -99999;
        const rv = if (right_s.len > 0) parseLen(right_s, bw, fontsz) else -99999;
        const tv = if (top_s.len > 0) parseLen(top_s, bh, fontsz) else -99999;
        const bv = if (bottom_s.len > 0) parseLen(bottom_s, bh, fontsz) else -99999;
        if (width_s.len > 0) w = parseLen(width_s, bw, fontsz)
        else if (lv > -90000 and rv > -90000) w = bw - lv - rv
        else if (!inset_fill) {
            const sz0 = natSize(el, pfont, depth, bw, bh);
            w = sz0.w;
        }
        if (height_s.len > 0) h = parseLen(height_s, bh, fontsz)
        else if (tv > -90000 and bv > -90000) h = bh - tv - bv
        else if (!inset_fill) {
            const sz0 = natSize(el, pfont, depth, bw, bh);
            h = sz0.h;
        }
        if (lv > -90000) x = bx + lv else if (rv > -90000) x = bx + bw - rv - w;
        if (tv > -90000) y = by + tv else if (bv > -90000) y = by + bh - bv - h;
        if (maxw_s.len > 0) { const mw = parseLen(maxw_s, bw, fontsz); if (mw > 0 and w > mw) w = mw; }
        if (maxh_s.len > 0) { const mh = parseLen(maxh_s, bh, fontsz); if (mh > 0 and h > mh) h = mh; }
    } else {
        if (width_s.len > 0 and !std.mem.eql(u8, width_s, "auto")) {
            const ww = parseLen(width_s, pcw, fontsz);
            if (ww > 0) w = ww;
        }
        if (height_s.len > 0 and !std.mem.eql(u8, height_s, "auto")) {
            const hh = parseLen(height_s, pch, fontsz);
            if (hh > 0) h = hh;
        }
        if (maxw_s.len > 0) { const mw = parseLen(maxw_s, pcw, fontsz); if (mw > 0 and w > mw) w = mw; }
        if (maxh_s.len > 0) { const mh = parseLen(maxh_s, pch, fontsz); if (mh > 0 and h > mh) h = mh; }
    }
    var tbuf: [512]u8 = undefined;
    const ts = renderTextOf(el, &tbuf);
    const scale: i32 = @max(1, @as(i32, @intFromFloat(@floor(fontsz / 7.0 + 0.5))));
    const tr_s = cprop(el, "transform", &b);
    if (std.mem.indexOf(u8, tr_s, "translateX(-50%)") != null) x -= w * 0.5;
    if (std.mem.indexOf(u8, tr_s, "translate(-50%,-50%)") != null) { x -= w * 0.5; y -= h * 0.5; }
    const pad = box4(cprop(el, "padding", &b), bw, fontsz);
    const bq_f = borderPx(el, fontsz);
    const bq: i32 = @intFromFloat(bq_f);
    var b_bg: [512]u8 = undefined;
    const bg_raw = cprop(el, "background", &b_bg);
    const is_radial = std.mem.indexOf(u8, bg_raw, "radial-gradient(") != null;
    const is_conic = std.mem.indexOf(u8, bg_raw, "conic-gradient(") != null;
    if (!skip_paint and is_radial) paintRadialGrad(x, y, w, h, bg_raw);
    if (!skip_paint and is_conic) paintConic(el, x, y, w, h);
    var bg = if (is_radial or is_conic) [4]u8{ 0, 0, 0, 0 } else parseColor(bg_raw);
    if (bg[3] == 0 and !is_conic and !is_radial) bg = parseColor(cprop(el, "background-color", &b));
    const op_s = cprop(el, "opacity", &b);
    if (op_s.len > 0) { const op = parseLen(op_s, 1.0, fontsz); bg[3] = @intFromFloat(@as(f32, @floatFromInt(bg[3])) * @min(1.0, @max(0.0, op))); }
    const rad = parseLen(cprop(el, "border-radius", &b), @min(bw, bh), fontsz);
    if (!skip_paint and bq == 0 and !is_radial and !is_conic and bg[3] > 0 and w > 0 and h > 0) roundRectPx(@intFromFloat(x), @intFromFloat(y), @intFromFloat(w), @intFromFloat(h), @intFromFloat(rad), bg);
    if (!skip_paint and bg[3] > 0 and w > 0 and h > 0 and (bq > 0 or is_radial) and !is_conic) roundRectPx(@intFromFloat(x + @as(f32, @floatFromInt(bq))), @intFromFloat(y + @as(f32, @floatFromInt(bq))), @intFromFloat(w - @as(f32, @floatFromInt(bq * 2))), @intFromFloat(h - @as(f32, @floatFromInt(bq * 2))), @intFromFloat(@max(0.0, rad - @as(f32, @floatFromInt(bq)))), bg);
    var b_br: [256]u8 = undefined;
    const border_s = cprop(el, "border", &b_br);
    if (!skip_paint and border_s.len > 0 and bq > 0) {
        const bc = parseBorderColor(border_s);
        if (bc[3] > 0) {
            if (rad > 0.5) {
                strokeRoundRect(@intFromFloat(x), @intFromFloat(y), @intFromFloat(w), @intFromFloat(h), @intFromFloat(rad), bq, bc);
            } else {
                fillRectPx(@intFromFloat(x), @intFromFloat(y), @intFromFloat(w), bq, bc);
                fillRectPx(@intFromFloat(x), @as(i32, @intFromFloat(y + h)) - bq, @intFromFloat(w), bq, bc);
                fillRectPx(@intFromFloat(x), @intFromFloat(y), bq, @intFromFloat(h), bc);
                fillRectPx(@as(i32, @intFromFloat(x + w)) - bq, @intFromFloat(y), bq, @intFromFloat(h), bc);
            }
        }
    }
    const inner_x: f32 = x + bq_f + pad[3];
    var inner_y: f32 = y + bq_f + pad[0];
    const inner_w: f32 = @max(0, w - 2 * bq_f - pad[1] - pad[3]);
    const inner_h: f32 = @max(0, h - 2 * bq_f - pad[0] - pad[2]);
    const stop_raw = getPropC(el, "__scrollTop");
    if (stop_raw != V_UNDEF and stop_raw != V_NULL and kindOf(stop_raw) == 0) {
        const off = numOf(stop_raw);
        if (off != 0 and off == off) inner_y -= off;
    }
    const flex = std.mem.eql(u8, disp, "flex") or std.mem.eql(u8, disp, "inline-flex");
    var fdb: [64]u8 = undefined;
    const col_flex = flex and std.mem.indexOf(u8, cprop(el, "flex-direction", &fdb), "column") != null;
    var fwb: [64]u8 = undefined;
    const row_wrap = flex and !col_flex and std.mem.indexOf(u8, cprop(el, "flex-wrap", &fwb), "wrap") != null;
    const is_grid = std.mem.startsWith(u8, disp, "grid");
    var gb: [64]u8 = undefined;
    const gs = cprop(el, "gap", &gb);
    const gap: f32 = if (gs.len > 0) parseLen(gs, bw, fontsz) else 0;
    var ajb: [64]u8 = undefined;
    const aj = std.mem.trim(u8, cprop(el, "align-items", &ajb), " \t");
    var jcb: [64]u8 = undefined;
    const jc = std.mem.trim(u8, cprop(el, "justify-content", &jcb), " \t");
    const ta = cprop(el, "text-align", &b);
    var lstarts: [64]usize = undefined;
    var lends: [64]usize = undefined;
    var text_h: f32 = 0;
    if (ts.len > 0) {
        var al: []const u8 = ta;
        if (flex and std.mem.eql(u8, jc, "center")) al = "center"
        else if (flex and std.mem.eql(u8, jc, "flex-end")) al = "right";
        const cx0: i32 = @intFromFloat(inner_x);
        const cw_i: i32 = @intFromFloat(@max(1, inner_w));
        var tyf: f32 = inner_y;
        if (flex and std.mem.eql(u8, aj, "center")) {
            const th = textLinesHeight(ts, cw_i, scale, &lstarts, &lends);
            tyf = inner_y + (inner_h - th) * 0.5;
            text_h = th;
        } else {
            text_h = textLinesHeight(ts, cw_i, scale, &lstarts, &lends);
        }
        drawWrapped(cx0, @intFromFloat(tyf), ts, cw_i, scale, col, al, cw_i, &lstarts, &lends);
    }
    const chs = field(el, 4);
    const n = arrLen(chs);
    // collect flow children and render absolute children in DOM order afterwards
    var abs_children: [MAX_FLOW]u32 = undefined;
    var nabs: usize = 0;
    var flow: [MAX_FLOW]FlowChild = undefined;
    var nf: usize = 0;
    var j: u32 = 0;
    while (j < n) : (j += 1) {
        const c0 = arrGet(chs, j);
        if (kindOf(c0) != K_DOM) continue;
        var cb: [128]u8 = undefined;
        const cd = effDisplay(c0, &cb);
        if (std.mem.eql(u8, cd, "none")) continue;
        var pb: [128]u8 = undefined;
        const cp = cprop(c0, "position", &pb);
        if (std.mem.eql(u8, cp, "absolute") or std.mem.eql(u8, cp, "fixed")) {
            if (nabs < MAX_FLOW) { abs_children[nabs] = c0; nabs += 1; }
            continue;
        }
        var fc = FlowChild{ .h = c0 };
        fc.sz = natSize(c0, fontsz, depth + 1, inner_w, inner_h);
        fc.ml = marginOf(c0, "left", inner_w, fontsz);
        fc.mr = marginOf(c0, "right", inner_w, fontsz);
        fc.mt = marginOf(c0, "top", inner_w, fontsz);
        fc.mb = marginOf(c0, "bottom", inner_w, fontsz);
        fc.grow = flex and !col_flex and flexGrowOf(c0);
        fc.auto_lr = marginAuto(c0, "left") or marginAuto(c0, "right");
        fc.auto_tb = marginAuto(c0, "top") or marginAuto(c0, "bottom");
        fc.inline_d = isInlineDisp(cd);
        if (nf < MAX_FLOW) { flow[nf] = fc; nf += 1; }
    }
    const base_y: f32 = inner_y + (if (ts.len > 0 and !col_flex and !is_grid) text_h else 0);
    if (flex and col_flex) {
        var total_h: f32 = 0;
        var k: usize = 0;
        while (k < nf) : (k += 1) {
            total_h += flow[k].sz.h + flow[k].mt + flow[k].mb;
            if (k > 0) total_h += gap;
        }
        var cy = base_y;
        if (std.mem.eql(u8, jc, "center")) cy += (inner_h - total_h) * 0.5
        else if (std.mem.eql(u8, jc, "flex-end")) cy += inner_h - total_h;
        k = 0;
        while (k < nf) : (k += 1) {
            const fc = flow[k];
            var cw_ = fc.sz.w;
            var ch_ = fc.sz.h;
            const stretch = !fc.inline_d and !std.mem.eql(u8, aj, "center") and !std.mem.eql(u8, aj, "flex-end") and !std.mem.eql(u8, aj, "flex-start");
            if (stretch and cw_ < inner_w) {
                const sz2 = natSize(fc.h, fontsz, depth + 1, inner_w, inner_h);
                if (sz2.h > 0) ch_ = sz2.h;
                cw_ = inner_w;
            }
            cy += fc.mt;
            var cx = inner_x + fc.ml;
            if (fc.auto_lr) cx = inner_x + (inner_w - cw_) * 0.5
            else if (std.mem.eql(u8, aj, "center")) cx = inner_x + (inner_w - cw_) * 0.5
            else if (std.mem.eql(u8, aj, "flex-end")) cx = inner_x + inner_w - cw_ - fc.mr;
            renderEl(fc.h, cx, cy, cw_, ch_, fontsz, col, depth + 1, inner_w, inner_h);
            cy += ch_ + fc.mb + gap;
        }
    } else if (flex and !col_flex) {
        // flex-grow distribution
        var fixed_sum: f32 = 0;
        var ngrow: usize = 0;
        var k: usize = 0;
        while (k < nf) : (k += 1) {
            const fc = flow[k];
            if (fc.grow) ngrow += 1 else fixed_sum += fc.sz.w + fc.ml + fc.mr;
            if (k > 0) fixed_sum += gap;
        }
        if (ngrow > 0) {
            const rem = @max(20, (inner_w - fixed_sum) / @as(f32, @floatFromInt(ngrow)));
            k = 0;
            while (k < nf) : (k += 1) {
                if (flow[k].grow) {
                    flow[k].sz.w = rem;
                    const sz2 = natSize(flow[k].h, fontsz, depth + 1, rem, inner_h);
                    if (sz2.h > 0) flow[k].sz.h = sz2.h;
                }
            }
        }
        if (row_wrap) {
            var row_start: usize = 0;
            var rows_h: [MAX_FLOW]f32 = undefined;
            var row_starts: [MAX_FLOW]usize = undefined;
            var row_ends: [MAX_FLOW]usize = undefined;
            var nrows: usize = 0;
            var row_w: f32 = 0;
            var k2: usize = 0;
            while (k2 < nf) : (k2 += 1) {
                const cw_ = flow[k2].sz.w + flow[k2].ml + flow[k2].mr;
                const add = if (row_w > 0) gap + cw_ else cw_;
                if (row_w > 0 and row_w + add > inner_w) {
                    row_starts[nrows] = row_start; row_ends[nrows] = k2; nrows += 1;
                    row_start = k2; row_w = cw_;
                } else row_w += add;
            }
            if (row_start < nf) { row_starts[nrows] = row_start; row_ends[nrows] = nf; nrows += 1; }
            var total_h: f32 = 0;
            var r: usize = 0;
            while (r < nrows) : (r += 1) {
                var rh: f32 = 0;
                var q: usize = row_starts[r];
                while (q < row_ends[r]) : (q += 1) {
                    const hh = flow[q].sz.h + flow[q].mt + flow[q].mb;
                    if (hh > rh) rh = hh;
                }
                rows_h[r] = rh; total_h += rh;
                r += 1;
            }
            if (nrows > 1) total_h += gap * @as(f32, @floatFromInt(nrows - 1));
            var cy = base_y;
            if (std.mem.eql(u8, jc, "center")) cy += (inner_h - total_h) * 0.5
            else if (std.mem.eql(u8, jc, "flex-end")) cy += inner_h - total_h;
            r = 0;
            while (r < nrows) : (r += 1) {
                var used_w: f32 = 0;
                var q: usize = row_starts[r];
                while (q < row_ends[r]) : (q += 1) used_w += flow[q].sz.w + flow[q].ml + flow[q].mr;
                const ngaps: f32 = if (row_ends[r] > row_starts[r] + 1) @floatFromInt(row_ends[r] - row_starts[r] - 1) else 0;
                used_w += gap * ngaps;
                var cx = inner_x;
                if (std.mem.eql(u8, jc, "center")) cx += (inner_w - used_w) * 0.5
                else if (std.mem.eql(u8, jc, "flex-end")) cx += inner_w - used_w;
                q = row_starts[r];
                while (q < row_ends[r]) : (q += 1) {
                    const fc = flow[q];
                    cx += fc.ml;
                    var yy = cy + fc.mt;
                    if (std.mem.eql(u8, aj, "center")) yy += (rows_h[r] - fc.sz.h) * 0.5
                    else if (std.mem.eql(u8, aj, "flex-end")) yy += rows_h[r] - fc.sz.h - fc.mb;
                    renderEl(fc.h, cx, yy, fc.sz.w, fc.sz.h, fontsz, col, depth + 1, inner_w, inner_h);
                    cx += fc.sz.w + fc.mr + gap;
                }
                cy += rows_h[r] + gap;
            }
        } else {
            var total_w: f32 = 0;
            var k2: usize = 0;
            while (k2 < nf) : (k2 += 1) {
                total_w += flow[k2].sz.w + flow[k2].ml + flow[k2].mr;
                if (k2 > 0) total_w += gap;
            }
            var auto_any = false;
            for (flow[0..nf]) |fc| if (fc.auto_lr) { auto_any = true; };
            var extra_gap: f32 = 0;
            if (std.mem.eql(u8, jc, "space-between") and nf > 1) extra_gap = @max(0, (inner_w - total_w) / @as(f32, @floatFromInt(nf - 1)));
            var cx = inner_x;
            if (auto_any) {
                // single auto-margin child in the row centres on the main axis
                var only: ?usize = null;
                var q: usize = 0;
                var autoc: usize = 0;
                while (q < nf) : (q += 1) if (flow[q].auto_lr) { only = q; autoc += 1; };
                if (autoc == 1 and only != null) {
                    const fc = flow[only.?];
                    cx = inner_x + (inner_w - (fc.sz.w + fc.ml + fc.mr)) * 0.5 + fc.ml;
                }
            } else if (std.mem.eql(u8, jc, "center")) cx += (inner_w - total_w) * 0.5
            else if (std.mem.eql(u8, jc, "flex-end")) cx += inner_w - total_w;
            var row_h: f32 = 0;
            var max_h: f32 = 0;
            var q: usize = 0;
            while (q < nf) : (q += 1) {
                if (flow[q].sz.h + flow[q].mt + flow[q].mb > row_h) row_h = flow[q].sz.h + flow[q].mt + flow[q].mb;
                if (flow[q].sz.h > max_h) max_h = flow[q].sz.h;
            }
            // a single flex line stretches to the container cross size when that is larger
            const cross_h: f32 = @max(row_h, inner_h);
            k2 = 0;
            while (k2 < nf) : (k2 += 1) {
                const fc = flow[k2];
                cx += fc.ml;
                var yy = base_y + fc.mt;
                if (fc.auto_tb) {
                    yy = inner_y + @max(0, (inner_h - max_h) * 0.5);
                } else if (std.mem.eql(u8, aj, "center")) yy = base_y + (cross_h - fc.sz.h) * 0.5
                else if (std.mem.eql(u8, aj, "flex-end")) yy = base_y + cross_h - fc.sz.h - fc.mb;
                renderEl(fc.h, cx, yy, fc.sz.w, fc.sz.h, fontsz, col, depth + 1, inner_w, inner_h);
                cx += fc.sz.w + fc.mr + gap + extra_gap;
            }
        }
    } else if (is_grid) {
        var cols: usize = 1;
        var gtb: [128]u8 = undefined;
        const gts = cprop(el, "grid-template-columns", &gtb);
        if (gts.len > 0) {
            var it = std.mem.tokenizeAny(u8, gts, " \t");
            var cc: usize = 0;
            while (it.next()) |_| cc += 1;
            if (cc > 0) cols = cc;
        }
        if (cols > 8) cols = 8;
        const cell_w = @max(1, (inner_w - gap * @as(f32, @floatFromInt(cols - 1))) / @as(f32, @floatFromInt(cols)));
        const nrows = if (nf == 0) 0 else (nf + cols - 1) / cols;
        var grid_rows: [MAX_FLOW]f32 = undefined;
        var r: usize = 0;
        while (r < nrows) : (r += 1) {
            var rh: f32 = 0;
            var cc: usize = 0;
            while (cc < cols) : (cc += 1) {
                const idx = r * cols + cc;
                if (idx >= nf) break;
                const sz2 = natSize(flow[idx].h, fontsz, depth + 1, cell_w, inner_h);
                if (sz2.h > rh) rh = sz2.h;
            }
            grid_rows[r] = rh;
        }
        r = 0;
        while (r < nrows) : (r += 1) {
            var cc: usize = 0;
            while (cc < cols) : (cc += 1) {
                const idx = r * cols + cc;
                if (idx >= nf) break;
                const gx = inner_x + @as(f32, @floatFromInt(cc)) * (cell_w + gap);
                const gy = base_y + @as(f32, @floatFromInt(r)) * (grid_rows[r] + gap);
                renderEl(flow[idx].h, gx, gy, cell_w, grid_rows[r], fontsz, col, depth + 1, cell_w, grid_rows[r]);
            }
        }
    } else {
        const has_text_block = ts.len > 0 and nf > 0;
        var all_inline = true;
        var k: usize = 0;
        while (k < nf) : (k += 1) if (!flow[k].inline_d) { all_inline = false; };
        if (nf > 0 and all_inline and !has_text_block) {
            var max_h: f32 = 0;
            for (flow[0..nf]) |fc| if (fc.sz.h > max_h) { max_h = fc.sz.h; };
            var cx = inner_x;
            k = 0;
            while (k < nf) : (k += 1) {
                const fc = flow[k];
                cx += fc.ml;
                renderEl(fc.h, cx, inner_y + (max_h - fc.sz.h), fc.sz.w, fc.sz.h, fontsz, col, depth + 1, inner_w, inner_h);
                cx += fc.sz.w + fc.mr;
            }
        } else {
            var cy: f32 = base_y;
            k = 0;
            while (k < nf) : (k += 1) {
                const fc = flow[k];
                cy += fc.mt;
                if (!fc.inline_d) {
                    const cw_ = fc.sz.w;
                    const ch_ = fc.sz.h;
                    var cx_ = inner_x;
                    if (fc.auto_lr) cx_ = inner_x + (inner_w - cw_) * 0.5
                    else if (std.mem.eql(u8, ta, "center") and cw_ < inner_w) cx_ = inner_x + (inner_w - cw_) * 0.5;
                    renderEl(fc.h, cx_, cy, cw_, ch_, fontsz, col, depth + 1, inner_w, inner_h);
                    cy += ch_ + fc.mb;
                } else {
                    renderEl(fc.h, inner_x + fc.ml, cy, fc.sz.w, fc.sz.h, fontsz, col, depth + 1, inner_w, inner_h);
                    cy += fc.sz.h + fc.mb;
                }
            }
        }
    }
    // absolute / fixed children paint last, in document order
    var ai: usize = 0;
    while (ai < nabs) : (ai += 1) {
        const c0 = abs_children[ai];
        renderEl(c0, x, y, w, h, fontsz, col, depth + 1, w, h);
    }
}


fn debugMatchSel(h: u32, sel: []const u8) bool {
    if (kindOf(h) != K_DOM or sel.len == 0) return false;
    if (sel[0] == '#') {
        const idh = domId(h);
        if (idh == V_UNDEF) return false;
        var ab: [64]u8 = undefined;
        return std.mem.eql(u8, toBuf(idh, &ab), sel[1..]);
    }
    if (sel[0] == '.') {
        var cb: [64]u8 = undefined;
        const want = sel[1..@min(sel.len, 64)];
        @memcpy(cb[0..want.len], want);
        return domHasClass(h, cb[0..want.len]);
    }
    var tb: [32]u8 = undefined;
    return std.ascii.eqlIgnoreCase(toBuf(field(h, 1), &tb), sel);
}
fn debugFind(selector: []const u8) u32 {
    var sel = std.mem.trim(u8, selector, " \t\r\n");
    var want: usize = 0;
    if (std.mem.lastIndexOfScalar(u8, sel, '@')) |at| {
        want = std.fmt.parseInt(usize, sel[at + 1 ..], 10) catch 0;
        sel = sel[0..at];
    }
    var seen: usize = 0;
    const n = rd(H_DOMN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const h = rd(DOMTAB + i * 2 + 1);
        if (kindOf(h) == K_DOM and field(h, 3) == V_NULL) {
            const r = debugFindDfs(h, sel, want, &seen);
            if (r != V_NULL) return r;
        }
    }
    return V_NULL;
}
fn debugFindDfs(h: u32, sel: []const u8, want: usize, seen: *usize) u32 {
    if (kindOf(h) != K_DOM) return V_NULL;
    if (debugMatchSel(h, sel)) {
        if (seen.* == want) return h;
        seen.* += 1;
    }
    const chs = field(h, 4);
    const n = arrLen(chs);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const c0 = arrGet(chs, i);
        const r = debugFindDfs(c0, sel, want, seen);
        if (r != V_NULL) return r;
    }
    return V_NULL;
}
var dbg_json_buf: [262144]u8 = undefined;
var dbg_json_len: usize = 0;
fn jPut(s: []const u8) void {
    if (dbg_json_len + s.len > dbg_json_buf.len) return;
    @memcpy(dbg_json_buf[dbg_json_len..dbg_json_len + s.len], s);
    dbg_json_len += s.len;
}
fn jStr(h: u32) void {
    jPut("\"");
    var i: u32 = 0;
    const n = strLen(h);
    while (i < n and i < 200) : (i += 1) {
        const ch = strByte(h, i);
        if (ch == '"' or ch == '\\') { jPut("\\"); const b = [_]u8{ch}; jPut(&b); }
        else if (ch == '\n') jPut("\\n")
        else if (ch == '\r') jPut("\\r")
        else if (ch == '\t') jPut("\\t")
        else if (ch < 32) jPut("?")
        else { const b = [_]u8{ch}; jPut(&b); }
    }
    jPut("\"");
}
fn jVal(v: u32, depth: u32) void {
    if (depth > 4) { jPut("null"); return; }
    if (v == V_UNDEF or v == V_NULL) { jPut("null"); return; }
    if (v == V_TRUE) { jPut("true"); return; }
    if (v == V_FALSE) { jPut("false"); return; }
    if (isBuiltin(v)) { jPut("null"); return; }
    if (kindOf(v) == K_STR) { jStr(v); return; }
    if (kindOf(v) == K_ARR) {
        jPut("[");
        const n = @min(arrLen(v), 400);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (i != 0) jPut(",");
            jVal(arrGet(v, i), depth + 1);
        }
        jPut("]");
        return;
    }
    if (kindOf(v) == K_OBJ) {
        jPut("{");
        var p = propHead(v);
        var guard: u32 = 0;
        var first = true;
        while (p != 0 and guard < 512) : (guard += 1) {
            const k = rd(p + 1);
            const val = rd(p + 2);
            if (kindOf(k) == K_STR) {
                if (!first) jPut(",");
                first = false;
                jStr(k); jPut(":");
                jVal(val, depth + 1);
            }
            p = rd(p);
        }
        jPut("}");
        return;
    }
    if (kindOf(v) == K_INT) {
        var tmp: [32]u8 = undefined;
        const t = std.fmt.bufPrint(&tmp, "{d}", .{int64Of(v)}) catch return;
        jPut(t);
        return;
    }
    const f = numOf(v);
    if (f != f or f == std.math.inf(f32) or f == -std.math.inf(f32)) { jPut("null"); return; }
    var tmp: [48]u8 = undefined;
    const t = std.fmt.bufPrint(&tmp, "{d}", .{@as(f64, f)}) catch return;
    jPut(t);
}
pub fn debugGlobalJson(name: []const u8) i32 {
    ensureInit();
    dbg_json_len = 0;
    const g = rd(H_GLOBALS);
    const v = getPropC(g, name);
    if (v == V_UNDEF) { jPut("null"); return @intCast(dbg_json_len); }
    jVal(v, 0);
    return @intCast(dbg_json_len);
}
pub fn debugGlobalJsonPtr() [*]const u8 { return dbg_json_buf[0..dbg_json_len].ptr; }
pub fn debugGlobalJsonLen() usize { return dbg_json_len; }

pub fn debugClick(selector: []const u8) bool {
    const h = debugFind(selector);
    if (h == V_NULL or kindOf(h) != K_DOM) return false;
    const ev = mkEvent("click", h);
    dispatchOn(h, field(h, 9), "click", ev);
    return true;
}
pub fn debugSetValue(selector: []const u8, val: []const u8) bool {
    const h = debugFind(selector);
    if (h == V_NULL or kindOf(h) != K_DOM) return false;
    setPropC(h, "value", newStrBytes(val));
    return true;
}
pub fn debugScroll(selector: []const u8, dy: f32) bool {
    const h = debugFind(selector);
    if (h == V_NULL or kindOf(h) != K_DOM) return false;
    var cur: f32 = 0;
    const raw = getPropC(h, "__scrollTop");
    if (raw != V_UNDEF and raw != V_NULL and kindOf(raw) == 0) cur = numOf(raw);
    var nv = cur + dy;
    if (nv < 0) nv = 0;
    setPropC(h, "__scrollTop", fb(nv));
    return true;
}
fn dumpEscape(src: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    for (src) |ch| {
        if (n + 2 >= out.len) break;
        if (ch == '\n') { out[n] = '\\'; out[n + 1] = 'n'; n += 2; }
        else if (ch == '\r') { out[n] = '\\'; out[n + 1] = 'r'; n += 2; }
        else if (ch == '\t') { out[n] = '\\'; out[n + 1] = 't'; n += 2; }
        else if (ch < 32) { out[n] = ' '; n += 1; }
        else { out[n] = ch; n += 1; }
    }
    return out[0..n];
}
fn dumpFullText(h: u32, out: []u8) []const u8 {
    var n: usize = 0;
    if (kindOf(h) != K_DOM) return out[0..0];
    var vb: [128]u8 = undefined;
    const direct = renderTextOf(h, &vb);
    if (direct.len > 0) {
        const esc = dumpEscape(direct, out[n..]);
        n += esc.len;
        return out[0..n];
    }
    const chs = field(h, 4);
    const an = arrLen(chs);
    var i: u32 = 0;
    while (i < an) : (i += 1) {
        const c0 = arrGet(chs, i);
        if (n > 0 and n + 1 < out.len) { out[n] = ' '; n += 1; }
        const sub = dumpFullText(c0, out[n..]);
        n += sub.len;
        if (n + 2 >= out.len) break;
    }
    return out[0..n];
}
fn debugCollect(h: u32, list: *[512]u32, cnt: *usize) void {
    if (kindOf(h) != K_DOM) return;
    var tb: [32]u8 = undefined;
    const tag = toBuf(field(h, 1), &tb);
    if (!std.mem.eql(u8, tag, "#text") and cnt.* < list.len) { list[cnt.*] = h; cnt.* += 1; }
    const chs = field(h, 4);
    const n = arrLen(chs);
    var i: u32 = 0;
    while (i < n) : (i += 1) debugCollect(arrGet(chs, i), list, cnt);
}
pub fn debugDump() void {
    var list: [512]u32 = undefined;
    var cnt: usize = 0;
    const n = rd(H_DOMN);
    var ri: u32 = 0;
    while (ri < n) : (ri += 1) {
        const h = rd(DOMTAB + ri * 2 + 1);
        if (kindOf(h) == K_DOM and field(h, 3) == V_NULL) debugCollect(h, &list, &cnt);
    }
    std.debug.print("DOM_DUMP elements={d} tick={d}\n", .{ cnt, rd(H_TICK) });
    var i: usize = 0;
    while (i < cnt) : (i += 1) {
        const h = list[i];
        var tb: [32]u8 = undefined;
        var ib: [64]u8 = undefined;
        var cb: [128]u8 = undefined;
        var e1: [512]u8 = undefined;
        var e2: [512]u8 = undefined;
        var e3: [512]u8 = undefined;
        const tag = toBuf(field(h, 1), &tb);
        const idh = domId(h);
        const ids = if (idh != V_UNDEF) toBuf(idh, &ib) else "";
        const cls = toBuf(domClass(h), &cb);
        var disp_buf: [256]u8 = undefined;
        const disp = effDisplay(h, &disp_buf);
        const text = dumpEscape(toBuf(domText(h), &e1), &e2);
        const valraw = getPropC(h, "value");
        var vbuf: [512]u8 = undefined;
        const val = if (kindOf(valraw) == K_STR) dumpEscape(toBuf(valraw, &vbuf), &e3) else "";
        var fbuf: [512]u8 = undefined;
        const full = dumpFullText(h, &fbuf);
        std.debug.print("DOM idx={d} tag={s} id={s} class=\"{s}\" display={s} text=\"{s}\" value=\"{s}\" full=\"{s}\"\n", .{ i, tag, ids, cls, disp, text, val, full });
    }
    const st = rd(H_STORAGE);
    if (kindOf(st) == K_OBJ) {
        var pr = rd(hIdx(st) + 2);
        var guard: u32 = 0;
        while (pr != 0 and guard < 64) : (guard += 1) {
            var kb: [96]u8 = undefined;
            var vb: [768]u8 = undefined;
            var kraw: [512]u8 = undefined;
            const key = if (kindOf(rd(pr + 1)) == K_STR) toBuf(rd(pr + 1), &kb) else "";
            const skipkey = std.mem.eql(u8, key, "clear") or std.mem.eql(u8, key, "removeItem") or std.mem.eql(u8, key, "setItem") or std.mem.eql(u8, key, "getItem") or key.len == 0;
            if (!skipkey) {
                const val = if (kindOf(rd(pr + 2)) == K_STR) dumpEscape(toBuf(rd(pr + 2), &vb), &kraw) else "";
                std.debug.print("STORAGE key=\"{s}\" val=\"{s}\"\n", .{ key, val });
            }
            pr = rd(pr);
        }
    }
    std.debug.print("DOM_DUMP_END\n", .{});
}

const line_h_placeholder: u8 = 0;
fn compositeOverlay() void {
    const glbuf = gl.rgbBuffer();
    @memcpy(&frame_buf, glbuf[0..frame_buf.len]);
    dbg_render_budget = 0;
    cprop_gen +%= 1;
    if (cprop_gen == 0) { cprop_gen = 1; }
    cprop_cache_on = true;
    const n = rd(H_DOMN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const h = rd(DOMTAB + i * 2 + 1);
        if (kindOf(h) == K_DOM and field(h, 3) == V_NULL) {
            var tagb: [32]u8 = undefined;
            const tag = toBuf(field(h, 1), &tagb);
            if (!std.mem.eql(u8, tag, "#text")) renderEl(h, 0, 0, 512, 384, 14, .{ 255, 255, 255, 255 }, 0, 512, 384);
        }
    }
}
var dbg_last_strid: u32 = 0;
fn domDebug() u32 { return rd(H_DOMN); }

// A12.3: typed host-surface op window (op >= 64). Each op number matches the
// fixed signature table in compiler/src/host_surface.rs. Existing selectors
// 0..63 stay untouched; this window only adds typed host intrinsics emitted by
// the JS lowering (f32 numbers, deterministic handles, no f64).
const LIT_CAP: usize = 16384;
var lit_ids: [LIT_CAP]u32 = [_]u32{0} ** LIT_CAP;
var lit_off: [LIT_CAP]u32 = [_]u32{0} ** LIT_CAP;
var lit_len: [LIT_CAP]u32 = [_]u32{0} ** LIT_CAP;
var lit_handles: [LIT_CAP]u32 = [_]u32{0} ** LIT_CAP;
var lit_buf: [262144]u8 = undefined;
var lit_buf_n: u32 = 0;
pub var new_path_active: bool = false;

fn litFind(id: u32, create: bool) ?usize {
    if (id == 0) return null;
    var h: usize = (id *% 2654435761) & (LIT_CAP - 1);
    var guard: usize = 0;
    while (guard < LIT_CAP) : (guard += 1) {
        if (lit_ids[h] == id) return h;
        if (lit_ids[h] == 0) {
            if (!create) return null;
            lit_ids[h] = id;
            return h;
        }
        h = (h + 1) & (LIT_CAP - 1);
    }
    return null;
}
fn litReg(id: u32, chunk: u32, p1: u32, p2: u32) void {
    const slot = litFind(id, true) orelse return;
    const valid: u32 = chunk & 7;
    const ci: u32 = chunk >> 3;
    if (lit_off[slot] == 0) {
        lit_off[slot] = lit_buf_n + 1;
    }
    const base: u32 = lit_off[slot] - 1 + ci * 6;
    if (base + 6 > lit_buf.len) return;
    var k: u32 = 0;
    while (k < 6) : (k += 1) {
        const word: u32 = if (k < 3) p1 else p2;
        const shift: u5 = @intCast(((if (k < 3) k else k - 3)) * 8);
        lit_buf[base + k] = @truncate(word >> shift);
    }
    const end: u32 = ci * 6 + valid;
    if (end > lit_len[slot]) lit_len[slot] = end;
    if (lit_buf_n < base + 6) lit_buf_n = base + 6;
}
fn litGet(id: u32) u32 {
    const slot = litFind(id, false) orelse return V_UNDEF;
    if (lit_handles[slot] != 0) return lit_handles[slot];
    const off: u32 = if (lit_off[slot] == 0) 0 else lit_off[slot] - 1;
    const len: u32 = @min(lit_len[slot], @as(u32, @intCast(lit_buf.len)) - off);
    const h = newStrBytes(lit_buf[off .. off + len]);
    lit_handles[slot] = h;
    return h;
}
const K_ENV2: u32 = 14;
var env_pool: [96]u32 = [_]u32{0} ** 96;
fn envAcquire(parent: u32, n_in: u32) u32 {
    const n: u32 = @min(n_in, 95);
    const h = env_pool[n];
    if (h != 0) {
        env_pool[n] = field(h, 2);
        setField(h, 1, n);
        setField(h, 2, parent);
        var k: u32 = 0;
        while (k < n) : (k += 1) setField(h, 3 + k, 0);
        return h;
    }
    return newEnv2(parent, n);
}
fn envRelease(h: u32) void {
    if (kindOf(h) != K_ENV2) return;
    const n = field(h, 1);
    if (n >= 96) return;
    setField(h, 2, env_pool[n]);
    env_pool[n] = h;
}
fn newEnv2(parent: u32, n: u32) u32 {
    const h = allocRec(K_ENV2, 2 + n);
    if (h == V_NULL) return V_NULL;
    setField(h, 1, n);
    setField(h, 2, parent);
    return h;
}
fn env2Get(h: u32, up: u32, slot: u32) u32 {
    var cur = h;
    var k: u32 = 0;
    while (k < up) : (k += 1) {
        if (kindOf(cur) != K_ENV2) return V_UNDEF;
        cur = field(cur, 2);
    }
    if (kindOf(cur) != K_ENV2 or slot >= field(cur, 1)) return V_UNDEF;
    return field(cur, 3 + slot);
}
fn env2Set(h: u32, up: u32, slot: u32, v: u32) void {
    var cur = h;
    var k: u32 = 0;
    while (k < up) : (k += 1) {
        if (kindOf(cur) != K_ENV2) return;
        cur = field(cur, 2);
    }
    if (kindOf(cur) != K_ENV2 or slot >= field(cur, 1)) return;
    setField(cur, 3 + slot, v);
}
fn domAddVal(idv: u32, tagv: u32, clsv: u32, parentv: u32, attrv: u32) u32 {
    const tagh = newStrFromVal(tagv);
    const idh = newStrFromVal(idv);
    const h = newDom(if (kindOf(tagh) == K_STR) tagh else newStrBytes("div"), if (kindOf(idh) == K_STR and strLen(idh) > 0) idh else V_UNDEF);
    if (kindOf(h) != K_DOM) return V_NULL;
    if (kindOf(tagh) == K_STR) {
        var tb: [16]u8 = undefined;
        const ts = toBuf(tagh, &tb);
        if (std.mem.eql(u8, ts, "input") or std.mem.eql(u8, ts, "textarea")) {
            const ah = newStrFromVal(attrv);
            if (kindOf(ah) == K_STR) {
                var ab: [512]u8 = undefined;
                const as = toBuf(ah, &ab);
                if (std.mem.indexOfScalar(u8, as, 0x1f)) |sep| {
                    if (sep > 0) setPropC(h, "placeholder", newStrBytes(as[0..sep]));
                    if (std.mem.indexOf(u8, as[sep + 1 ..], "ws") != null) { setPropC(h, "_ws", newStrBytes(" ")); setPropC(h, "_ws_nl", newStrBytes("\n")); }
                } else if (as.len > 0) setPropC(h, "placeholder", newStrBytes(as));
            }
        } else {
            const ah = newStrFromVal(attrv);
            if (kindOf(ah) == K_STR) {
                var ab: [512]u8 = undefined;
                const as = toBuf(ah, &ab);
                if (std.mem.indexOfScalar(u8, as, 0x1f)) |sep| {
                    if (std.mem.indexOf(u8, as[sep + 1 ..], "ws") != null) { setPropC(h, "_ws", newStrBytes(" ")); setPropC(h, "_ws_nl", newStrBytes("\n")); }
                }
            }
        }
    }
    const clsh = newStrFromVal(clsv);
    if (kindOf(clsh) == K_STR and strLen(clsh) > 0) setPropC(h, "className", clsh);
    if (kindOf(parentv) == K_STR and strLen(parentv) > 0) {
        const ph = domFindById(parentv);
        if (ph != V_NULL) domAppend(ph, h);
    }
    if (kindOf(idh) == K_STR and strLen(idh) > 0) domRegisterId(idh, h);
    return h;
}
fn domDefTextVal(idv: u32, tv: u32) u32 {
    const h = domFindById(newStrFromVal(idv));
    if (h != V_NULL) domSetText(h, newStrFromVal(tv));
    return V_UNDEF;
}
fn domDefStyleVal(idv: u32, sv: u32) u32 {
    const h = domFindById(newStrFromVal(idv));
    const sh = newStrFromVal(sv);
    if (h != V_NULL and kindOf(sh) == K_STR) {
        var b: [1024]u8 = undefined;
        const t = toBuf(sh, &b);
        parseStyleDecl(h, t);
    }
    return V_UNDEF;
}
fn cssRuleVal(selv: u32, declv: u32) u32 {
    const n = rd(H_CSSN);
    if (n >= MAX_CSS) return V_UNDEF;
    wr(CSSREG + n * 2, newStrFromVal(selv));
    wr(CSSREG + n * 2 + 1, newStrFromVal(declv));
    wr(H_CSSN, n + 1);
    return V_UNDEF;
}
fn callB(id: B, thisv: u32, argv: []const u32) u32 {
    var i: u32 = 0;
    while (i < argv.len) : (i += 1) pushArg(argv[i]);
    const r = callBuiltin(id, thisv, @intCast(argv.len));
    dropArgs(@intCast(argv.len));
    return r;
}
fn callB1(id: B, thisv: u32, a0: u32) u32 { return callB(id, thisv, &[_]u32{a0}); }
fn callB2(id: B, thisv: u32, a0: u32, a1: u32) u32 { return callB(id, thisv, &[_]u32{ a0, a1 }); }
fn callB3(id: B, thisv: u32, x0: u32, x1: u32, x2: u32) u32 { return callB(id, thisv, &[_]u32{ x0, x1, x2 }); }
fn numProp(h: u32, name: []const u8, dflt: f32) f32 {
    const v = getPropC(h, name);
    if (v == V_UNDEF or v == V_NULL) return dflt;
    return numOf(v);
}
fn propOrNull(h: u32, name: []const u8) u32 {
    const v = getPropC(h, name);
    return if (v == V_UNDEF) V_NULL else v;
}
fn hostTyped(op: u32, args: []const i32) u32 {
    const a0: u32 = @bitCast(args[1]);
    const a1: u32 = @bitCast(args[2]);
    const a2v: u32 = @bitCast(args[3]);
    const a3: u32 = if (args.len > 4) @bitCast(args[4]) else 0;
    const a4: u32 = if (args.len > 5) @bitCast(args[5]) else 0;
    return switch (op) {
        // GL methods
        64 => callB2(.gl_get_shader_param, V_UNDEF, a0, a1),
        65 => callB1(.gl_get_shader_log, V_UNDEF, a0),
        66 => callB2(.gl_get_program_param, V_UNDEF, a0, a1),
        67 => callB1(.gl_get_program_log, V_UNDEF, a0),
        68 => callB1(.gl_enable, V_UNDEF, a0),
        69 => callB(.gl_uniform2f, V_UNDEF, &[_]u32{ a0, a1, a2v }),
        70 => callB2(.gl_uniform3fv, V_UNDEF, a0, a1),
        71 => callB2(.gl_uniform4fv, V_UNDEF, a0, a1),
        72 => callB(.gl_uniform_mat4, V_UNDEF, &[_]u32{ a0, a1, a2v }),
        73 => callB(.gl_buffer_data, V_UNDEF, &[_]u32{ a0, a1, a2v }),
        74 => fb(@floatFromInt(0x8B81)),
        75 => fb(@floatFromInt(0x8B82)),
        76 => fb(@floatFromInt(0x8B31)),
        77 => fb(@floatFromInt(0x8B30)),
        78 => fb(@floatFromInt(0x8892)),
        79 => fb(@floatFromInt(0x8893)),
        80 => fb(@floatFromInt(0x88E4)),
        81 => fb(@floatFromInt(5126)),
        82 => fb(@floatFromInt(5123)),
        83 => fb(@floatFromInt(4)),
        84 => fb(@floatFromInt(16384)),
        85 => fb(@floatFromInt(256)),
        86 => fb(@floatFromInt(2929)),
        87 => fb(@floatFromInt(2884)),
        // document / window / storage / canvas / timers
        88 => callB1(.doc_get_by_id, V_UNDEF, a0),
        89 => callB1(.doc_create, V_UNDEF, a0),
        90 => callB1(.doc_query_all, V_UNDEF, a0),
        91 => callB2(.doc_add_listener, V_UNDEF, a0, a1),
        92 => blk: { const b = getPropC(rd(H_IF_DOC), "body"); break :blk if (b == V_UNDEF) rd(H_DOM_ROOT) else b; },
        93 => V_FALSE,
        94 => fb(0.0),
        95, 96 => makeAudioCtx(),
        97 => callB2(.global_add_listener, V_UNDEF, a0, a1),
        98 => callB1(.ld_get, V_UNDEF, a0),
        99 => callB2(.ld_set, V_UNDEF, a0, a1),
        100 => callB1(.ld_remove, V_UNDEF, a0),
        101 => blk: { new_path_active = true; break :blk makeGLContext(); },
        102 => fb(numProp(a0, "width", 512.0)),
        103 => blk: { setPropC(a0, "width", a1); break :blk V_UNDEF; },
        104 => fb(numProp(a0, "height", 384.0)),
        105 => blk: { setPropC(a0, "height", a1); break :blk V_UNDEF; },
        106 => callB1(.raf, V_UNDEF, a0),
        107 => callB2(.setTimeout, V_UNDEF, a0, a1),
        // DOM element
        108 => callB2(.el_add_listener, a0, a1, a2v),
        109 => callB1(.el_append_child, a0, a1),
        110 => blk: {
            const argv = [_]u32{ a1, a2v, a3 };
            var i: u32 = 0;
            while (i < 3) : (i += 1) { if (argv[i] != 0 and argv[i] != V_UNDEF) _ = callB1(.el_append_child, a0, argv[i]); }
            break :blk a1;
        },
        111 => callB(.el_remove, a0, &[_]u32{}),
        112 => callB(.el_click, a0, &[_]u32{}),
        113 => V_UNDEF,
        114 => V_UNDEF,
        115 => if (kindOf(a0) == K_DOM) rd(hIdx(a0) + 8) else V_UNDEF,
        116 => callB1(.cl_add, a0, a1),
        117 => callB1(.cl_remove, a0, a1),
        118 => callB2(.cl_toggle, a0, a1, a2v),
        119 => callB1(.cl_contains, a0, a1),
        120 => if (kindOf(a0) == K_DOM) rd(hIdx(a0) + 7) else V_UNDEF,
        121 => callB2(.st_set_property, a0, a1, a2v),
        122 => blk: { if (kindOf(a0) == K_DOM) domSetText(a0, newStrFromVal(a1)); break :blk V_UNDEF; },
        123 => if (kindOf(a0) == K_DOM) domText(a0) else getPropC(a0, "textContent"),
        124 => blk: { if (kindOf(a0) == K_DOM) domSetText(a0, newStrFromVal(a1)); break :blk V_UNDEF; },
        125 => if (kindOf(a0) == K_DOM) domText(a0) else getPropC(a0, "innerHTML"),
        126 => getPropC(a0, "value"),
        127 => blk: { setPropC(a0, "value", a1); break :blk V_UNDEF; },
        128, 130 => fb(numProp(a0, "width", 0.0)),
        129 => blk: { setPropC(a0, "width", a1); break :blk V_UNDEF; },
        131 => blk: { setPropC(a0, "height", a1); break :blk V_UNDEF; },
        132 => getPropC(a0, "hidden"),
        133 => blk: { setPropC(a0, "hidden", a1); break :blk V_UNDEF; },
        134 => propOrNull(a0, "children"),
        135 => callB1(.el_get_attr, a0, a1),
        136 => callB2(.el_set_attr, a0, a1, a2v),
        137 => blk: { setPropC(a0, "href", a1); break :blk V_UNDEF; },
        138 => blk: { setPropC(a0, "download", a1); break :blk V_UNDEF; },
        139 => propOrNull(a0, "files"),
        140 => blk: { setPropC(a0, "className", a1); break :blk V_UNDEF; },
        141 => blk: { setPropC(a0, "title", a1); break :blk V_UNDEF; },
        142 => blk: { setPropC(a0, "type", a1); break :blk V_UNDEF; },
        143 => blk: { setPropC(a0, "placeholder", a1); break :blk V_UNDEF; },
        144 => callB1(.el_closest, a0, a1),
        // events
        145 => fb(numProp(a0, "pointerId", 0.0)),
        146 => fb(numProp(a0, "clientX", 0.0)),
        147 => fb(numProp(a0, "clientY", 0.0)),
        148 => fb(numProp(a0, "deltaY", 0.0)),
        149 => propOrNull(a0, "key"),
        150 => blk: {
            const c_v = getPropC(a0, "code");
            if (c_v != V_UNDEF and c_v != V_NULL) break :blk c_v;
            const key = getPropC(a0, "key");
            var kb: [32]u8 = undefined;
            const ks = toBuf(key, &kb);
            if (std.mem.eql(u8, ks, "ArrowLeft")) break :blk newStrBytes("ArrowLeft");
            if (std.mem.eql(u8, ks, "ArrowRight")) break :blk newStrBytes("ArrowRight");
            if (std.mem.eql(u8, ks, "ArrowUp")) break :blk newStrBytes("ArrowUp");
            if (std.mem.eql(u8, ks, "ArrowDown")) break :blk newStrBytes("ArrowDown");
            if (ks.len == 1 and ks[0] >= 'a' and ks[0] <= 'z') {
                var cb: [8]u8 = .{ 'K', 'e', 'y', 'A', 0, 0, 0, 0 };
                cb[3] = ks[0] - 32;
                break :blk newStrBytes(cb[0..4]);
            }
            if (std.mem.eql(u8, ks, " ")) break :blk newStrBytes("Space");
            break :blk newStrBytes("");
        },
        151 => fb(numProp(a0, "button", 0.0)),
        152 => propOrNull(a0, "pointerType"),
        153 => propOrNull(a0, "type"),
        154 => propOrNull(a0, "target"),
        155 => propOrNull(a0, "dataTransfer"),
        156, 157 => V_UNDEF,
        // WebAudio
        158 => makeAudioCtx(),
        159 => callB(.au_create_gain, a0, &[_]u32{}),
        160 => callB(.au_create_osc, a0, &[_]u32{}),
        161 => callB(.au_create_biquad, a0, &[_]u32{}),
        162 => callB(.au_create_buffer, a0, &[_]u32{ a1, a2v, a3 }),
        163 => callB(.au_create_bufsrc, a0, &[_]u32{}),
        164 => callB(.au_resume, a0, &[_]u32{}),
        165 => fb(numProp(a0, "currentTime", 0.0)),
        166 => propOrNull(a0, "destination"),
        167 => fb(numProp(a0, "sampleRate", 44100.0)),
        168 => propOrNull(a0, "state"),
        169 => propOrNull(a0, "type"),
        170 => blk: { setPropC(a0, "type", a1); break :blk V_UNDEF; },
        171 => propOrNull(a0, "buffer"),
        172 => blk: { setPropC(a0, "buffer", a1); break :blk V_UNDEF; },
        173 => callB1(.au_connect, a0, a1),
        174 => callB2(.au_start, a0, a1, 0),
        175 => callB2(.au_stop, a0, a1, 0),
        176 => propOrNull(a0, "frequency"),
        177 => propOrNull(a0, "gain"),
        178 => fb(numProp(a0, "value", 0.0)),
        179 => callB1(.au_set_value, a0, a1),
        180 => callB2(.au_set_value, a0, a1, a2v),
        181 => callB2(.au_exp_ramp, a0, a1, a2v),
        182 => callB2(.au_linear_ramp, a0, a1, a2v),
        183 => callB(.au_set_target, a0, &[_]u32{ a1, a2v, a3 }),
        184 => callB1(.au_get_channel, a0, a1),
        // files / blob / URL / clipboard / console
        185 => newPlain(),
        186 => blk: { setPropC(a0, "onload", a1); break :blk V_UNDEF; },
        187 => blk: { const r = getPropC(a1, "content"); setPropC(a0, "result", r); break :blk V_UNDEF; },
        188 => propOrNull(a0, "result"),
        189 => propOrNull(a0, "name"),
        190 => newPlain(),
        191 => newStrBytes("blob:typed"),
        192 => V_UNDEF,
        193 => V_UNDEF,
        194 => blk: { const x = bf(a0); const y = bf(a1); const z = bf(a2v); break :blk fb(@sqrt(x * x + y * y + z * z)); },
        195 => fb(3.1415927),
        196 => fb(0.70710677),
        // A12.4 new-lowering bridge ops (not in the typed host surface)
        197 => blk: { litReg(@intCast(@max(0, fi(args[1]))), @intCast(@max(0, fi(args[2]))), @intCast(@max(0, fi(args[3]))), @intCast(@max(0, fi(args[4])))); break :blk V_UNDEF; },
        198 => litGet(@intCast(@max(0, fi(args[1])))),
        199 => newEnv2(a0, @intCast(@max(0, fi(args[2])))),
        265 => envAcquire(a0, @intCast(@max(0, fi(args[2])))),
        266 => blk: { envRelease(a0); break :blk V_UNDEF; },
        200 => env2Get(a0, @intCast(@max(0, fi(args[2]))), @intCast(@max(0, fi(args[3])))),
        201 => blk: { env2Set(a0, @intCast(@max(0, fi(args[2]))), @intCast(@max(0, fi(args[3]))), @bitCast(args[4])); break :blk V_UNDEF; },
        202 => getProp(a0, a1),
        203 => blk: { setProp(a0, a1, a2v); break :blk a2v; },
        204 => newStrFromVal(a0),
        205 => blk: {
            const tk: u32 = @intCast(@max(0, @min(3, fi(args[1]))));
            if (kindOf(a1) == K_ARR or kindOf(a1) == K_TYPED or kindOf(a1) == K_SET or kindOf(a1) == K_STR) {
                const n = iterLen(a1);
                const out = newTyped(tk, n);
                var i: u32 = 0;
                while (i < n) : (i += 1) typedSet(out, i, iterGet(a1, i));
                break :blk out;
            }
            const n: u32 = @intCast(@max(0, @as(i64, @intFromFloat(@max(0.0, numOf(a1))))));
            break :blk newTyped(tk, n);
        },
        206 => V_TRUE,
        207 => V_FALSE,
        208 => V_NULL,
        209 => V_UNDEF,
        210 => callB1(.el_get_context, a0, a1),
        // runtime JS method / conversion helpers for the A12.4 lowering
        211 => blk: { const is_arr = kindOf(a0) == K_ARR; break :blk if (is_arr) V_TRUE else V_FALSE; },
        212 => fb(numOf(a0)),
        213 => newStrFromVal(a0),
        214 => opUn(4, a0),
        215 => blk: { const n = numOf(a0); break :blk if (n != n) V_TRUE else V_FALSE; },
        216 => blk: { const n = numOf(a0); break :blk if (n == n and !std.math.isInf(n)) V_TRUE else V_FALSE; },
        217 => callB(.parseInt, V_UNDEF, &[_]u32{ newStrFromVal(a0), a1 }),
        218 => callB1(.string_fromCharCode, V_UNDEF, a0),
        219 => callB1(.json_parse, V_UNDEF, newStrFromVal(a0)),
        220 => callB1(.json_stringify, V_UNDEF, a0),
        221 => callB2(.obj_assign, V_UNDEF, a0, a1),
        222 => callB(.arr_from, V_UNDEF, &[_]u32{a0}),
        223 => makeRegexp(a0, a1),
        224 => callB(.re_test, a0, &[_]u32{newStrFromVal(a1)}),
        226 => callB(.str_trim, newStrFromVal(a0), &[_]u32{}),
        227 => callB(.str_toLowerCase, newStrFromVal(a0), &[_]u32{}),
        228 => callB(.str_toUpperCase, newStrFromVal(a0), &[_]u32{}),
        229 => callB(.str_replace, newStrFromVal(a0), &[_]u32{ a1, a2v }),
        230 => blk: {
            if (kindOf(a0) == K_STR) break :blk callB(.str_slice, a0, &[_]u32{ a1, a2v });
            if (kindOf(a0) == K_TYPED) break :blk callB(.ta_slice, a0, &[_]u32{ a1, a2v });
            break :blk callB(.arr_slice, a0, &[_]u32{ a1, a2v });
        },
        231 => blk: {
            if (kindOf(a0) == K_STR) break :blk callB(.str_includes, a0, &[_]u32{newStrFromVal(a1)});
            break :blk callB(.arr_includes, a0, &[_]u32{a1});
        },
        232 => blk: {
            if (kindOf(a0) == K_STR) break :blk callB(.str_indexOf, a0, &[_]u32{newStrFromVal(a1)});
            break :blk callB(.arr_indexOf, a0, &[_]u32{a1});
        },
        233 => callB(.str_split, newStrFromVal(a0), &[_]u32{a1}),
        234 => callB(.str_match, newStrFromVal(a0), &[_]u32{a1}),
        235 => blk: {
            var b: [512]u8 = undefined;
            const sb = toBuf(newStrFromVal(a0), &b);
            const idx: i64 = @intFromFloat(@max(0.0, numOf(a1)));
            if (idx < 0 or idx >= @as(i64, @intCast(sb.len))) break :blk fb(std.math.nan(f32));
            break :blk fb(@floatFromInt(sb[@intCast(idx)]));
        },
        236 => if (a1 == V_UNDEF) callB(.arr_join, a0, &[_]u32{}) else callB(.arr_join, a0, &[_]u32{newStrFromVal(a1)}),
        238 => callB(.arr_pop, a0, &[_]u32{}),
        239 => callB(.arr_splice, a0, &[_]u32{ a1, a2v }),
        240 => callB1(.set_add, a0, a1),
        241 => callB1(.set_has, a0, a1),
        242 => callB2(.map_set, a0, a1, a2v),
        243 => callB1(.map_get, a0, a1),
        244 => callB1(.map_has, a0, a1),
        245 => if (kindOf(a0) == K_SET) callB1(.set_delete, a0, a1) else callB1(.map_delete, a0, a1),
        246 => callB(.ta_set, a0, &[_]u32{ a1, a2v }),
        247 => callB(.ta_subarray, a0, &[_]u32{ a1, a2v }),
        248 => callB(.number_toFixed, a0, &[_]u32{a1}),
        250 => blk: {
            // strict equality / identity for runtime handles
            if (a0 == a1) break :blk V_TRUE;
            const ha = isHeap(a0);
            const hb = isHeap(a1);
            if (ha or hb) break :blk V_FALSE;
            const na = numOf(a0);
            const nb = numOf(a1);
            if (na != na or nb != nb) break :blk V_FALSE;
            break :blk if (na == nb) V_TRUE else V_FALSE;
        },
        251 => blk: { const t = opUn(4, a0); break :blk t; },
        252 => blk: { const vs = switch (a0) {
            V_UNDEF => "undefined", V_NULL => "object", V_TRUE, V_FALSE => "boolean",
            else => if (isHeap(a0)) switch (kindOf(a0)) {
                K_STR => "string", K_ARR, K_TYPED => "object", K_CLOSURE => "function", K_REGEXP => "object", else => "object",
            } else "number",
        }; break :blk newStrBytes(vs); },
        253 => blk: { const s = newStrFromVal(a0); const f = callB1(.parseFloat, V_UNDEF, s); break :blk f; },
        254 => callB1(.isNaN, V_UNDEF, a0),
        255 => callB1(.isFinite, V_UNDEF, a0),
        256 => blk: {
            if (kindOf(a0) == K_SET) break :blk callB1(.set_has, a0, a1);
            if (kindOf(a0) == K_MAP) break :blk callB1(.map_has, a0, a1);
            break :blk if (getPropHead(propHead(a0), a1) != null) V_TRUE else V_FALSE;
        },
        257 => callB1(.map_get, a0, a1),
        258 => if (kindOf(a0) == K_SET) callB1(.set_clear, a0, a1) else callB1(.map_clear, a0, a1),
        260 => domAddVal(a0, a1, a2v, a3, a4),
        261 => domDefTextVal(a0, a1),
        262 => domDefStyleVal(a0, a1),
        263 => cssRuleVal(a0, a1),
        264 => getProp(rd(H_GLOBALS), newStrFromVal(a0)),
        else => blk: { setErr(9, op); break :blk V_UNDEF; },
    };
}
pub fn legacyGL(sel: u8, args: []const i32) i32 {
    ensureInit();
    var raw = [_]u32{0} ** 6;
    var n: u32 = 0;
    while (n < 6) : (n += 1) raw[n] = @bitCast(args[n]);
    const r: u32 = switch (sel) {
        0 => callB1(.gl_create_shader, V_UNDEF, raw[0]),
        1 => callB2(.gl_shader_source, V_UNDEF, raw[0], raw[1]),
        2 => callB1(.gl_compile_shader, V_UNDEF, raw[0]),
        3 => callB(.gl_create_program, V_UNDEF, &[_]u32{}),
        4 => callB2(.gl_attach_shader, V_UNDEF, raw[0], raw[1]),
        5 => callB1(.gl_link_program, V_UNDEF, raw[0]),
        6 => callB1(.gl_use_program, V_UNDEF, raw[0]),
        7 => callB2(.gl_get_attrib_loc, V_UNDEF, raw[0], raw[1]),
        8 => callB2(.gl_get_uniform_loc, V_UNDEF, raw[0], raw[1]),
        9 => callB1(.gl_enable_attrib, V_UNDEF, raw[0]),
        10 => callB(.gl_vertex_attrib, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2], raw[3], raw[4], raw[5] }),
        11 => callB(.gl_uniform_mat4, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2] }),
        12 => callB(.gl_uniform3f, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2], raw[3] }),
        13 => callB(.gl_uniform3f, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2], raw[3] }),
        14 => callB2(.gl_uniform1f, V_UNDEF, raw[0], raw[1]),
        15 => callB2(.gl_uniform1i, V_UNDEF, raw[0], raw[1]),
        16 => callB(.gl_clear_color, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2], raw[3] }),
        17 => callB1(.gl_clear, V_UNDEF, raw[0]),
        19 => callB(.gl_viewport, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2], raw[3] }),
        20 => callB(.gl_draw_elements, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2], raw[3] }),
        21 => callB(.gl_draw_arrays, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2] }),
        22 => callB(.gl_create_buffer, V_UNDEF, &[_]u32{}),
        23 => callB2(.gl_bind_buffer, V_UNDEF, raw[0], raw[1]),
        24 => callB(.gl_buffer_data, V_UNDEF, &[_]u32{ raw[0], raw[1], raw[2] }),
        25 => callB(.gl_present, V_UNDEF, &[_]u32{}),
        else => V_UNDEF,
    };
    // Old typed dom_* intrinsics carry integer handles/values (the LILA
    // caller wraps results in f32(...)); convert the JS value to its integer
    // value, not to f32 bits.
    return toI32(r);
}
var dbg_calls: u64 = 0;
var dbg_last_op: u32 = 0;
var dbg_hist: [512]u32 = [_]u32{0} ** 512;
var dbg_ring: [32]u32 = [_]u32{0} ** 32;
var dbg_ring_n: u32 = 0;
pub fn exec(sel: u8, sid: u32, extra: u8, args: []const i32) i32 {
    _ = extra;
    ensureInit();
    wr(H_ROSID, sid);
    if (sel != 65) return 0;
    const op: u32 = @intCast(@max(0, @min(511, fi(args[0]))));
    dbg_calls +%= 1;
    dbg_last_op = op;
    if (op < 512) dbg_hist[op] +%= 1;
    dbg_ring[dbg_ring_n & 31] = op; dbg_ring_n +%= 1;
    const a0: u32 = @bitCast(args[1]);
    const a1: u32 = @bitCast(args[2]);
    const a2v: u32 = @bitCast(args[3]);
    _ = args[4]; _ = args[5];
    const ret = switch (op) {
        0 => opBin(fi(args[1]), a1, a2v),
        1 => opUn(fi(args[1]), a1),
        2 => if (truthy(a0)) fb(1.0) else fb(0.0),
        3 => blk: { dbg_last_strid = @intCast(@max(0, fi(args[2]))); break :blk getProp(a0, staticStrI(fi(args[2]))); },
        4 => blk: { setProp(a0, staticStrI(fi(args[2])), a2v); break :blk V_UNDEF; },
        5 => getElem(a0, a1),
        6 => blk: { setElem(a0, a1, a2v); break :blk V_UNDEF; },
        7 => newPlain(),
        8 => newArray(),
        9 => arrPush(a0, a1),
        10 => newTyped(@intCast(@max(0, fi(args[1]))), @as(u32, @intCast(@max(0, fi(args[2]))))),
        11 => newSet(),
        12 => newMap(),
        13 => blk: { const h = allocRec(K_CLOSURE, 2); if (h != V_NULL) { setField(h, 1, fb(@floatFromInt(fi(args[1])))); setField(h, 2, a1); } break :blk h; },
        14 => newEnv(@as(u32, @intCast(@max(0, fi(args[1]))))),
        15 => blk: { envSet(a0, @as(u32, @intCast(@max(0, fi(args[2])))), a2v); break :blk V_UNDEF; },
        16 => envGet(a0, @as(u32, @intCast(@max(0, fi(args[2]))))),
        17 => if (kindOf(a0) == K_CLOSURE) field(a0, 1) else fb(-1.0),
        18 => if (kindOf(a0) == K_CLOSURE) field(a0, 2) else V_UNDEF,
        19 => blk: { if (dbg_last_strid == 0) dbg_last_strid = 0; break :blk callBuiltinValue(a0, a1, @as(u32, @intCast(@max(0, fi(args[3]))))); },
        20 => blk: { pushArg(a0); break :blk V_UNDEF; },
        21 => blk: { dropArgs(@as(u32, @intCast(@max(0, fi(args[1]))))); break :blk V_UNDEF; },
        22 => argAt(@as(u32, @intCast(@max(0, fi(args[1])))), @as(u32, @intCast(@max(0, fi(args[2]))))),
        23 => construct(a0, @as(u32, @intCast(@max(0, fi(args[2]))))),
        24 => getProp(rd(H_GLOBALS), staticStrI(fi(args[1]))),
        25 => blk: { setProp(rd(H_GLOBALS), staticStrI(fi(args[1])), a1); break :blk V_UNDEF; },
        26 => staticStrI(fi(args[1])),
        27 => blk: { _ = setAdd(a0, a1); break :blk a0; },
        28 => if (setHas(a0, a1)) V_TRUE else V_FALSE,
        29 => blk: { const del = [1]u32{a1}; _ = del; const n = field(a0, 1); var i: u32 = 0; var w: u32 = 0; var found = false; while (i < n) : (i += 1) { const v = rd(field(a0, 3) + i); if (valEq(v, a1, true)) { found = true; continue; } wr(field(a0, 3) + w, v); w += 1; } setField(a0, 1, w); break :blk if (found) V_TRUE else V_FALSE; },
        30 => blk: { _ = mapSet(a0, a1, a2v); break :blk a0; },
        31 => blk: { const i = mapFind(a0, a1); if (i < 0) break :blk V_UNDEF; break :blk rd(field(a0, 3) + @as(u32, @intCast(i)) * 2 + 1); },
        32 => if (mapFind(a0, a1) >= 0) V_TRUE else V_FALSE,
        33 => blk: { const n = field(a0, 1); var i: u32 = 0; var w: u32 = 0; var found = false; while (i < n) : (i += 1) { const k = rd(field(a0, 3) + i * 2); if (valEq(k, a1, true)) { found = true; continue; } wr(field(a0, 3) + w * 2, k); wr(field(a0, 3) + w * 2 + 1, rd(field(a0, 3) + i * 2 + 1)); w += 1; } setField(a0, 1, w); break :blk if (found) V_TRUE else V_FALSE; },
        34 => spreadVal(a0),
        35 => fb(@floatFromInt(iterLen(a0))),
        36 => iterGet(a0, @as(u32, @intCast(@max(0, fi(args[2]))))),
        37 => fb(numOf(a0)),
        38 => newStrFromVal(a0),
        39 => opMath(fi(args[1]), bf(a1), bf(a2v)),
        40 => mkB(@intFromEnum(B.math_random)),
        41 => rd(H_NOW),
        42 => blk: { frameBegin(); break :blk V_UNDEF; },
        43 => blk: { frameEnd(); break :blk V_UNDEF; },
        44 => if (pumpReady()) fb(1.0) else fb(0.0),
        45 => rd(H_CUR_CB),
        46 => rd(H_CUR_THIS),
        47 => rd(H_CUR_ARGC),
        48 => blk: {
            const code = fi(args[1]);
            if (code == 0) {
                // Clear a caught JS exception (Slice 4 exception lowering).
                if (rd(H_ERR) != 0) { wr(H_ERR, 0); wr(H_ERRMSG, 0); }
            } else if (code == 2) {
                // JS throw value: store the opaque value in H_ERRMSG.
                if (rd(H_ERR) == 0) { wr(H_ERR, 2); wr(H_ERRMSG, a1); }
            } else {
                setErr(@as(u32, @intCast(code)), @as(u32, @intCast(@max(0, fi(args[2])))));
            }
            break :blk V_UNDEF;
        },
        49 => if (fi(args[1]) == 1) rd(H_ERRMSG) else fb(@floatFromInt(rd(H_ERR))),
        50 => opRoString(fi(args[1]), fi(args[2]), fi(args[3])),
        51 => opShaderReg(fi(args[1]), fi(args[2]), fi(args[3])),
        52 => domAdd(@intCast(@max(0, fi(args[1]))), @intCast(@max(0, fi(args[2]))), @intCast(@max(0, fi(args[3]))), @intCast(@max(0, fi(args[4])))),
        53 => opDomDefText(fi(args[1]), fi(args[2])),
        54 => opDomDefStyle(fi(args[1]), fi(args[2])),
        55 => opCssRule(fi(args[1]), fi(args[2])),
        56 => opStorageSeed(fi(args[1]), fi(args[2])),
        57 => blk: { compositeOverlay(); break :blk V_UNDEF; },
        58 => fb(@floatFromInt(domDebug())),
        63 => fb(@floatFromInt(hudTextCount())),
        else => blk: { if (op >= 64) break :blk hostTyped(op, args); setErr(9, op); break :blk V_UNDEF; },
    };
    return @bitCast(ret);
}
fn fi(raw: i32) i64 { const f: f32 = @bitCast(raw); if (f != f) return 0; return @intFromFloat(f); }
fn opBin(op_in: i64, a: u32, b: u32) u32 {
    const op: u32 = @intCast(@max(0, @min(31, op_in)));
    if (op == 0) {
        if (kindOf(a) == K_STR or kindOf(b) == K_STR) return newStrConcat(newStrFromVal(a), newStrFromVal(b));
        if (kindOf(a) == K_INT or kindOf(b) == K_INT) {
            const fa_ = numOf(a); const fb_ = numOf(b);
            if (fa_ == @floor(fa_) and fb_ == @floor(fb_) and @abs(fa_) < 9e15 and @abs(fb_) < 9e15) return mkInt64(toI64(a) + toI64(b));
            return fb(fa_ + fb_);
        }
        return fb(numOf(a) + numOf(b));
    }
    if (op == 1) return if (kindOf(a) == K_INT and kindOf(b) != K_STR) mkInt64(toI64(a) - toI64(b)) else fb(numOf(a) - numOf(b));
    if (op == 2) {
        if (kindOf(a) == K_INT or kindOf(b) == K_INT) {
            const fa_ = numOf(a); const fb_ = numOf(b);
            if (fa_ == @floor(fa_) and fb_ == @floor(fb_) and @abs(fa_) < 9e15 and @abs(fb_) < 9e15) return mkInt64(toI64(a) * toI64(b));
        }
        return fb(numOf(a) * numOf(b));
    }
    if (op == 3) { const den = numOf(b); return fb(if (den == 0) std.math.nan(f32) else numOf(a) / den); }
    if (op == 4) { const den = numOf(b); return fb(if (den == 0) std.math.nan(f32) else @rem(numOf(a), den)); }
    if (op == 5 or op == 6 or op == 7 or op == 8) {
        if (kindOf(a) == K_STR and kindOf(b) == K_STR) {
            var ba: [128]u8 = undefined; var bb: [128]u8 = undefined;
            const sa = toBuf(a, &ba); const sb = toBuf(b, &bb);
            const o = std.mem.order(u8, sa, sb);
            const r = switch (op) { 5 => o == .lt, 6 => o != .gt, 7 => o == .gt, else => o != .lt };
            return if (r) V_TRUE else V_FALSE;
        }
        const fa_ = numOf(a); const fb_ = numOf(b);
        const r = switch (op) { 5 => fa_ < fb_, 6 => fa_ <= fb_, 7 => fa_ > fb_, else => fa_ >= fb_ };
        return if (r) V_TRUE else V_FALSE;
    }
    if (op == 9) return if (valEq(a, b, false)) V_TRUE else V_FALSE;
    if (op == 10) return if (!valEq(a, b, false)) V_TRUE else V_FALSE;
    if (op == 11) return if (valEq(a, b, true)) V_TRUE else V_FALSE;
    if (op == 12) return if (!valEq(a, b, true)) V_TRUE else V_FALSE;
    if (op == 13) return mkInt64(@as(i64, toI32(a) & toI32(b)));
    if (op == 14) return mkInt64(@as(i64, toI32(a) | toI32(b)));
    if (op == 15) return mkInt64(@as(i64, toI32(a) ^ toI32(b)));
    if (op == 16) return mkInt64(@as(i64, toI32(a)) << @intCast(toU32(b) & 31));
    if (op == 17) return mkInt64(@as(i64, toI32(a) >> @intCast(toU32(b) & 31)));
    if (op == 18) return mkInt64(@as(i64, @as(u32, @bitCast(toI32(a))) >> @intCast(toU32(b) & 31)));
    return V_UNDEF;
}
fn opUn(op_in: i64, a: u32) u32 {
    const op: u32 = @intCast(@max(0, @min(9, op_in)));
    switch (op) {
        0 => return fb(-numOf(a)),
        1 => return fb(numOf(a)),
        2 => return if (truthy(a)) V_FALSE else V_TRUE,
        3 => return mkInt64(~@as(i64, toI32(a))),
        4 => {
            const t: []const u8 = if (a == V_UNDEF) "undefined" else if (a == V_NULL) "object" else if (a == V_TRUE or a == V_FALSE) "boolean" else if (kindOf(a) == K_STR) "string" else if (kindOf(a) == K_CLOSURE or isBuiltin(a)) "function" else "number";
            return newStrBytes(t);
        },
        else => return V_UNDEF,
    }
}
fn getElem(obj: u32, key: u32) u32 {
    if (kindOf(obj) == K_ARR) {
        const idx = toI32(key);
        return arrGet(obj, @intCast(@max(0, idx)));
    }
    if (kindOf(obj) == K_TYPED) {
        const idx = toI32(key);
        return typedGet(obj, @intCast(@max(0, idx)));
    }
    if (kindOf(obj) == K_STR) {
        const idx = toI32(key);
        if (idx < 0 or idx >= @as(i32, @intCast(strLen(obj)))) return V_UNDEF;
        var b = [1]u8{strByte(obj, @intCast(idx))};
        return newStrBytes(b[0..1]);
    }
    if (kindOf(obj) == K_SET) {
        return iterGet(obj, @intCast(@max(0, toI32(key))));
    }
    if (kindOf(obj) == K_MAP) {
        const i = mapFind(obj, key);
        if (i < 0) return V_UNDEF;
        return rd(field(obj, 3) + @as(u32, @intCast(i)) * 2 + 1);
    }
    const kh = newStrFromVal(key);
    return getProp(obj, kh);
}
fn setElem(obj: u32, key: u32, val: u32) void {
    if (kindOf(obj) == K_ARR) { arrSet(obj, @intCast(@max(0, toI32(key))), val); return; }
    if (kindOf(obj) == K_TYPED) { typedSet(obj, @intCast(@max(0, toI32(key))), val); return; }
    if (kindOf(obj) == K_MAP) { _ = mapSet(obj, key, val); return; }
    setProp(obj, newStrFromVal(key), val);
}
fn construct(ctor: u32, argc: u32) u32 {
    if (isBuiltin(ctor)) {
        const id: B = @enumFromInt(biId(ctor));
        switch (id) {
            .f32_fn, .u32_fn, .u16_fn, .u8_fn, .set_fn, .map_fn, .audio_fn, .regexp_fn, .string_fn, .number_fn, .boolean_fn, .array_fn, .object_fn => return callBuiltin(id, V_UNDEF, argc),
            else => return newPlain(),
        }
    }
    return newPlain();
}
fn spreadVal(v: u32) u32 {
    const res = newArray();
    if (kindOf(v) == K_ARR) { var i: u32 = 0; while (i < arrLen(v)) : (i += 1) _ = arrPush(res, arrGet(v, i)); }
    else if (kindOf(v) == K_TYPED) { var i: u32 = 0; while (i < field(v, 2)) : (i += 1) _ = arrPush(res, typedGet(v, i)); }
    else if (kindOf(v) == K_STR) { var i: u32 = 0; while (i < strLen(v)) : (i += 1) { const b = [1]u8{strByte(v, i)}; _ = arrPush(res, newStrBytes(b[0..1])); } }
    else if (kindOf(v) == K_SET) { var i: u32 = 0; while (i < field(v, 1)) : (i += 1) _ = arrPush(res, rd(field(v, 3) + i)); }
    else if (kindOf(v) == K_MAP) { var i: u32 = 0; while (i < field(v, 1)) : (i += 1) { const pair = newArray(); _ = arrPush(pair, rd(field(v, 3) + i * 2)); _ = arrPush(pair, rd(field(v, 3) + i * 2 + 1)); _ = arrPush(res, pair); } }
    return res;
}
fn iterLen(v: u32) u32 {
    return switch (kindOf(v)) { K_ARR => arrLen(v), K_TYPED => field(v, 2), K_STR => strLen(v), K_SET => field(v, 1), K_MAP => field(v, 1), else => 0 };
}
fn iterGet(v: u32, i: u32) u32 {
    if (kindOf(v) == K_ARR) return arrGet(v, i);
    if (kindOf(v) == K_TYPED) return typedGet(v, i);
    if (kindOf(v) == K_SET) return if (i < field(v, 1)) rd(field(v, 3) + i) else V_UNDEF;
    if (kindOf(v) == K_MAP) {
        if (i >= field(v, 1)) return V_UNDEF;
        const pair = newArray(); _ = arrPush(pair, rd(field(v, 3) + i * 2)); _ = arrPush(pair, rd(field(v, 3) + i * 2 + 1)); return pair;
    }
    if (kindOf(v) == K_STR) { const b = [1]u8{strByte(v, i)}; return newStrBytes(b[0..1]); }
    return V_UNDEF;
}
fn opMath(kind_in: i64, a: f32, b: f32) u32 {
    const k: u32 = @intCast(@max(0, @min(20, kind_in)));
    return switch (k) {
        0 => fb(@abs(a)), 1 => fb(@floor(a)), 2 => fb(@ceil(a)), 3 => fb(@floor(a + 0.5)),
        4 => fb(@min(a, b)), 5 => fb(@max(a, b)), 6 => fb(fsinPath(a)), 7 => fb(fcosPath(a)), 8 => fb(ftanPath(a)),
        9 => fb(@sqrt(a)), 10 => fb(@sqrt(a * a + b * b)), 11 => fb(fexpPath(a)), 12 => fb(flogPath(a)),
        13 => fb(fpow(a, b)), 14 => fb(fatan2Path(a, b)), 15 => fb(if (a > 0) 1 else if (a < 0) -1 else a),
        else => V_UNDEF,
    };
}
fn opRoString(id_i: i64, off_i: i64, len_i: i64) u32 {
    const off: u32 = @intCast(@max(0, off_i));
    const len: u32 = @intCast(@max(0, @min(len_i, 4096)));
    var buf: [4096]u8 = undefined;
    const n = roStrBytes(off, len, &buf);
    const id: u32 = @intCast(@max(0, @min(id_i, MAX_STRS - 1)));
    internStatic(id, buf[0..n]);
    return V_UNDEF;
}
fn opShaderReg(str_id_i: i64, off_i: i64, len_i: i64) u32 {
    const n = rd(H_SHN);
    if (n >= MAX_SHC) return V_UNDEF;
    wr(SHREG + n * 3, staticStr(@intCast(@max(0, str_id_i))));
    wr(SHREG + n * 3 + 1, @intCast(@max(0, off_i)));
    wr(SHREG + n * 3 + 2, @intCast(@max(0, @min(len_i, 4096))));
    wr(H_SHN, n + 1);
    return V_UNDEF;
}
fn opDomDefText(id_i: i64, text_id_i: i64) u32 {
    const h = domFindById(staticStr(@intCast(@max(0, id_i))));
    if (h != V_NULL) domSetText(h, staticStr(@intCast(@max(0, text_id_i))));
    return V_UNDEF;
}
fn opDomDefStyle(id_i: i64, style_i: i64) u32 {
    const h = domFindById(staticStr(@intCast(@max(0, id_i))));
    const sv = staticStr(@intCast(@max(0, style_i)));
    if (h != V_NULL and kindOf(sv) == K_STR) {
        var buf: [512]u8 = undefined;
        const s = toBuf(sv, &buf);
        parseStyleDecl(h, s);
    }
    return V_UNDEF;
}
fn opCssRule(sel_i: i64, decl_i: i64) u32 {
    const n = rd(H_CSSN);
    if (n >= MAX_CSS) return V_UNDEF;
    wr(CSSREG + n * 2, staticStr(@intCast(@max(0, @min(sel_i, MAX_STRS - 1)))));
    wr(CSSREG + n * 2 + 1, staticStr(@intCast(@max(0, @min(decl_i, MAX_STRS - 1)))));
    wr(H_CSSN, n + 1);
    return V_UNDEF;
}
fn opStorageSeed(key_i: i64, val_i: i64) u32 {
    const k = staticStr(@intCast(@max(0, @min(key_i, MAX_STRS - 1))));
    const v = staticStr(@intCast(@max(0, @min(val_i, MAX_STRS - 1))));
    if (kindOf(k) == K_STR and kindOf(v) == K_STR) setPropRaw(rd(H_STORAGE), k, v);
    return V_UNDEF;
}
fn hudTextCount() u32 {
    var count: u32 = 0;
    const n = rd(H_DOMN);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const h = rd(DOMTAB + i * 2 + 1);
        if (kindOf(h) == K_DOM) {
            var b: [32]u8 = undefined;
            const d = cprop(h, "display", &b);
            if (!std.mem.eql(u8, d, "none") and strLen(domText(h)) > 0) count += 1;
        }
    }
    return count;
}



