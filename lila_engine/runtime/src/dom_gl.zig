//! Slice 6 — general deterministic software WebGL-1 backend (512x384).
//!
//! Compiled GLSL node packets (from compiler/src/opt/glsl.rs) are uploaded
//! by shaderSource(), linked by name (uniforms/varyings/attributes) and
//! rasterized into a 512x384 RGB8 framebuffer with depth test, backface
//! culling, near-plane clipping and perspective-correct varyings. Node
//! evaluation uses the same strict-f32 deterministic math helpers as
//! dom_webgl (ffast polynomials for sin/cos/pow/exp).
//!
//! Immutable resources (shader packets, geometry buffers) live in module
//! statics; mutable GL state (uniform values, uniforms, current program,
//! bindings, attribute pointers, viewport, clear color, caps) is small and
//! can be saved/restored with saveMutable/loadMutable.

const std = @import("std");
const ff = @import("ffast.zig");

pub const W: u32 = 512;
pub const H: u32 = 384;

const MAX_SHADERS: usize = 8;
const MAX_PROGS: usize = 8;
const MAX_BUFS: usize = 64;
const MAX_NODES: usize = 2048;
const MAX_SHADER_WORDS: usize = 6000;
const MAX_UNIF_SLOTS: usize = 32;
const MAX_ATTR_SLOTS: usize = 8;
const MAX_VARY_SLOTS: usize = 8;
const MAX_UNIF_VALS: usize = 64;
const MAX_BUF_F32: usize = 524288;
const MAX_BUF_U16: usize = 262144;
const MAX_VCACHE: usize = 8192;

pub const FB_W: u32 = W;
pub const FB_H: u32 = H;

const TEXTURE_ENABLED: u32 = 35660;

const Shader = struct {
    used: bool = false,
    kind: u32 = 0,
    stage: u8 = 0,
    valid: bool = false,
    n_words: usize = 0,
    n_nodes: usize = 0,
    root: usize = 0,
    meta_off: usize = 0,
    vary_root: [MAX_VARY_SLOTS]usize = [_]usize{0} ** MAX_VARY_SLOTS,
    n_unif: usize = 0,
    unif_hash: [MAX_UNIF_SLOTS]u64 = [_]u64{0} ** MAX_UNIF_SLOTS,
    n_attr: usize = 0,
    attr_hash: [MAX_ATTR_SLOTS]u64 = [_]u64{0} ** MAX_ATTR_SLOTS,
    n_vary: usize = 0,
    vary_hash: [MAX_VARY_SLOTS]u64 = [_]u64{0} ** MAX_VARY_SLOTS,
    op: [MAX_NODES]u8 = [_]u8{0} ** MAX_NODES,
    lanes: [MAX_NODES]u8 = [_]u8{0} ** MAX_NODES,
    na: [MAX_NODES]u32 = [_]u32{0} ** MAX_NODES,
    nb: [MAX_NODES]u32 = [_]u32{0} ** MAX_NODES,
    nc: [MAX_NODES]u32 = [_]u32{0} ** MAX_NODES,
    nd: [MAX_NODES]u32 = [_]u32{0} ** MAX_NODES,
};

const Program = struct {
    used: bool = false,
    linked: bool = false,
    vs: i32 = 0,
    fs: i32 = 0,
    vmap: [MAX_VARY_SLOTS]u8 = [_]u8{0} ** MAX_VARY_SLOTS,
};

const Buffer = struct {
    used: bool = false,
    is_u16: bool = false,
    f_off: usize = 0,
    f_len: usize = 0,
    u_off: usize = 0,
    u_len: usize = 0,
};

const AttrPtr = struct {
    enabled: bool = false,
    size: u32 = 0,
    atype: u32 = 0,
    stride: u32 = 0,
    offset: u32 = 0,
    buf: i32 = 0,
};

const UnifSlot = struct {
    used: bool = false,
    hash: u64 = 0,
    vals: [16]f32 = [_]f32{0} ** 16,
};

// Immutable-ish resources
var shaders: [MAX_SHADERS]Shader = [_]Shader{.{}} ** MAX_SHADERS;
var progs: [MAX_PROGS]Program = [_]Program{.{}} ** MAX_PROGS;
var bufs: [MAX_BUFS]Buffer = [_]Buffer{.{}} ** MAX_BUFS;
var buf_f32: [MAX_BUF_F32]f32 = undefined;
var buf_u16: [MAX_BUF_U16]u16 = undefined;
var buf_f32_n: usize = 0;
var buf_u16_n: usize = 0;

// Mutable GL state (small; save/restore supported)
var cur_prog: i32 = 0;
var bound_array: i32 = 0;
var bound_elem: i32 = 0;
var vp: [4]f32 = .{ 0, 0, @floatFromInt(W), @floatFromInt(H) };
var clear_col: [4]f32 = .{ 0, 0, 0, 1 };
var depth_on: bool = false;
var cull_on: bool = false;
var attrs: [MAX_ATTR_SLOTS]AttrPtr = [_]AttrPtr{.{}} ** MAX_ATTR_SLOTS;
var unifs: [MAX_UNIF_VALS]UnifSlot = [_]UnifSlot{.{}} ** MAX_UNIF_VALS;
var draw_calls: u32 = 0;
var dbg_tris: u32 = 0;
var dbg_polys: u32 = 0;
var dbg_pix: u32 = 0;

// Render targets (module-static scratch, not part of c.mem snapshot)
pub var fb: [W * H * 3]u8 = [_]u8{0} ** (W * H * 3);
var zbuf: [W * H]f32 = undefined;
var vcache: [MAX_VCACHE]Vert = undefined;
var vcache_stamp: [MAX_VCACHE]u32 = [_]u32{0} ** MAX_VCACHE;
var cur_vstamp: u32 = 1;

pub fn rgbBuffer() []const u8 { return fb[0..]; }
pub fn width() u32 { return W; }
pub fn height() u32 { return H; }
pub fn drawCallCount() u32 { return draw_calls; }
pub fn dbgTris() u32 { return dbg_tris; }
pub fn dbgPolys() u32 { return dbg_polys; }
pub fn dbgPix() u32 { return dbg_pix; }

pub fn reset() void {
    for (&shaders) |*s| s.* = .{};
    for (&progs) |*p| p.* = .{};
    for (&bufs) |*b| b.* = .{};
    buf_f32_n = 0;
    buf_u16_n = 0;
    cur_prog = 0;
    bound_array = 0;
    bound_elem = 0;
    vp = .{ 0, 0, @floatFromInt(W), @floatFromInt(H) };
    clear_col = .{ 0, 0, 0, 1 };
    depth_on = false;
    cull_on = false;
    for (&attrs) |*a| a.* = .{};
    for (&unifs) |*u| u.* = .{};
    draw_calls = 0;
    @memset(&fb, 0);
    for (&zbuf) |*z| z.* = 1.0e9;
    cur_vstamp = 1;
    @memset(&vcache_stamp, 0);
}

pub fn present() void {
    // All draws are immediate into fb; present is a no-op.
}

// ---------------------------------------------------------------------------
// Shader upload / program link
// ---------------------------------------------------------------------------
fn fnv64(bytes: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x100000001b3;
    }
    return h;
}
fn metaName(words: []const f32, pos: *usize) u64 {
    if (pos.* >= words.len) return 0;
    const nf = words[pos.*];
    pos.* += 1;
    const n: usize = @intFromFloat(@max(nf, 0.0));
    var buf: [64]u8 = undefined;
    const m = @min(n, buf.len);
    var i: usize = 0;
    while (i < m and pos.* < words.len) : (i += 1) {
        const vf = words[pos.*];
        pos.* += 1;
        const vi: i32 = @intFromFloat(@mod(vf + 256.0, 256.0));
        buf[i] = @intCast(@max(0, @min(255, vi)));
    }
    pos.* += (n - m);
    return fnv64(buf[0..m]);
}

pub fn createShader(kind: i32) i32 {
    var i: usize = 0;
    while (i < MAX_SHADERS) : (i += 1) {
        if (!shaders[i].used) {
            shaders[i] = .{};
            shaders[i].used = true;
            shaders[i].kind = @intCast(@max(kind, 0));
            shaders[i].stage = if (kind == 35633) 1 else 2;
            return @intCast(i + 1);
        }
    }
    return 0;
}

/// Upload a compiled node packet (f32 words from opt/glsl.rs) to a shader.
pub fn shaderSourceF32(sh: i32, words: []const f32) bool {
    if (sh < 1 or sh > MAX_SHADERS) return false;
    const s = &shaders[@as(usize, @intCast(sh)) - 1];
    if (!s.used) return false;
    if (words.len < 16 or words.len > MAX_SHADER_WORDS) { s.valid = false; return false; }
    if (words[0] != 7.0) { s.valid = false; return false; }
    const nn: usize = @intFromFloat(@max(words[2], 0.0));
    if (nn > MAX_NODES or 16 + nn * 6 > words.len) { s.valid = false; return false; }
    s.n_nodes = nn;
    s.root = @intFromFloat(@max(words[4], 0.0));
    s.meta_off = @intFromFloat(@max(words[3], 0.0));
    s.stage = if (words[1] == 1.0) 1 else 2;
    s.valid = true;
    var i: usize = 0;
    while (i < MAX_VARY_SLOTS) : (i += 1) s.vary_root[i] = @intFromFloat(@max(words[5 + i], 0.0));
    // Precompile nodes: integer fields are converted once; child refs stored as indices.
    i = 0;
    while (i < nn) : (i += 1) {
        const base = 16 + i * 6;
        const opf = words[base + 0];
        const op: i32 = @intFromFloat(opf);
        const lanes_f = words[base + 1];
        const w2 = words[base + 2];
        const w3 = words[base + 3];
        const w4 = words[base + 4];
        const w5 = words[base + 5];
        const ri = struct { fn f(x: f32) u32 { const v: i32 = @intFromFloat(x); return if (v < 0) 0 else @intCast(v); } };
        s.op[i] = @intCast(@max(0, @min(255, op)));
        s.lanes[i] = lanesOfCode(lanes_f);
        s.na[i] = 0; s.nb[i] = 0; s.nc[i] = 0; s.nd[i] = 0;
        switch (op) {
            0 => { s.na[i] = @bitCast(w2); }, // CONST1 f32 bits
            1 => { s.na[i] = ri.f(w2); s.nb[i] = ri.f(w3); }, // UCOMP slot, cell
            2, 3 => { s.na[i] = ri.f(w2); }, // ATTRIB / VARYING slot
            4, 5, 6, 7, 9, 10, 11, 12, 13, 19, 28, 29, 30, 31, 32, 33, 34, 35 => {
                s.na[i] = ri.f(w2); s.nb[i] = ri.f(w3);
            },
            8, 16, 17, 18, 20, 21, 22, 36, 38 => { s.na[i] = ri.f(w2); },
            14, 15, 39 => { s.na[i] = ri.f(w2); s.nb[i] = ri.f(w3); s.nc[i] = ri.f(w4); },
            23 => { s.na[i] = ri.f(w2); s.nb[i] = ri.f(w3); }, // COMP child, component
            24 => { s.na[i] = ri.f(w2); s.nb[i] = ri.f(w3); },
            25 => { s.na[i] = ri.f(w2); s.nb[i] = ri.f(w3); s.nc[i] = ri.f(w4); },
            26 => { s.na[i] = ri.f(w2); s.nb[i] = ri.f(w3); s.nc[i] = ri.f(w4); s.nd[i] = ri.f(w5); },
            27 => { s.na[i] = ri.f(w2); }, // FRAGCOORD component
            37 => { s.na[i] = ri.f(w2); s.nb[i] = ri.f(w3); s.nc[i] = ri.f(w4); }, // SELECT cond,true,false
            else => {},
        }
    }
    // metadata
    s.n_unif = 0; s.n_attr = 0; s.n_vary = 0;
    if (s.meta_off >= 16 and s.meta_off < words.len) {
        var pos: usize = s.meta_off;
        var n: usize = @intFromFloat(@max(words[pos], 0.0)); pos += 1;
        s.n_unif = @min(n, MAX_UNIF_SLOTS);
        var k: usize = 0;
        while (k < n and pos < words.len) : (k += 1) {
            const h = metaName(words, &pos);
            if (k < MAX_UNIF_SLOTS) s.unif_hash[k] = h;
        }
        if (pos < words.len) {
            n = @intFromFloat(@max(words[pos], 0.0)); pos += 1;
            s.n_attr = @min(n, MAX_ATTR_SLOTS);
            k = 0;
            while (k < n and pos < words.len) : (k += 1) {
                const h = metaName(words, &pos);
                if (k < MAX_ATTR_SLOTS) s.attr_hash[k] = h;
            }
        }
        if (pos < words.len) {
            n = @intFromFloat(@max(words[pos], 0.0)); pos += 1;
            s.n_vary = @min(n, MAX_VARY_SLOTS);
            k = 0;
            while (k < n and pos < words.len) : (k += 1) {
                const h = metaName(words, &pos);
                if (k < MAX_VARY_SLOTS) s.vary_hash[k] = h;
            }
        }
    }
    return true;
}

pub fn shaderSource(sh: i32, words: []const f32) bool { return shaderSourceF32(sh, words); }
pub fn compileShader(sh: i32) bool {
    if (sh < 1 or sh > MAX_SHADERS) return false;
    const s = &shaders[@as(usize, @intCast(sh)) - 1];
    return s.used and s.valid;
}

pub fn getShaderParameter(sh: i32, pname: i32) i32 {
    if (sh < 1 or sh > MAX_SHADERS) return 0;
    const s = &shaders[@as(usize, @intCast(sh)) - 1];
    if (pname == 35713) return if (s.used and s.valid) 1 else 0; // COMPILE_STATUS
    return 0;
}

pub fn getShaderInfoLog(sh: i32) []const u8 { return shaderLog(sh); }
pub fn shaderLog(sh: i32) []const u8 {
    if (sh < 1 or sh > MAX_SHADERS) return "invalid shader";
    const s = &shaders[@as(usize, @intCast(sh)) - 1];
    if (s.valid) return "";
    return "E_GLSL_NO_PRECOMPILED_NODE_PACKET";
}

pub fn createProgram() i32 {
    var i: usize = 0;
    while (i < MAX_PROGS) : (i += 1) {
        if (!progs[i].used) {
            progs[i] = .{};
            progs[i].used = true;
            return @intCast(i + 1);
        }
    }
    return 0;
}

pub fn attachShader(prog: i32, sh: i32) bool {
    if (prog < 1 or prog > MAX_PROGS or sh < 1 or sh > MAX_SHADERS) return false;
    const p = &progs[@as(usize, @intCast(prog)) - 1];
    const s = &shaders[@as(usize, @intCast(sh)) - 1];
    if (!p.used or !s.used) return false;
    if (s.kind == 35633 or s.stage == 1) p.vs = sh else p.fs = sh;
    return true;
}

pub fn linkProgram(prog: i32) bool {
    if (prog < 1 or prog > MAX_PROGS) return false;
    const p = &progs[@as(usize, @intCast(prog)) - 1];
    if (!p.used or p.vs < 1 or p.fs < 1) return false;
    const vs = &shaders[@as(usize, @intCast(p.vs)) - 1];
    const fs = &shaders[@as(usize, @intCast(p.fs)) - 1];
    if (!vs.used or !fs.used or !vs.valid or !fs.valid) { p.linked = false; return false; }
    if (vs.stage != 1 or fs.stage != 2) { p.linked = false; return false; }
    var j: usize = 0;
    while (j < MAX_VARY_SLOTS) : (j += 1) {
        p.vmap[j] = 0;
        if (j < fs.n_vary) {
            var i: usize = 0;
            var found: i32 = -1;
            while (i < MAX_VARY_SLOTS) : (i += 1) {
                if (i < vs.n_vary and vs.vary_hash[i] == fs.vary_hash[j] and p.vmap[j] == 0) {
                    // allow slot 0 match: use explicit found sentinel
                    if (found < 0) { found = @intCast(i); }
                }
            }
            if (found >= 0) p.vmap[j] = @intCast(found);
        }
    }
    p.linked = true;
    return true;
}

pub fn getProgramParameter(prog: i32, pname: i32) i32 {
    if (prog < 1 or prog > MAX_PROGS) return 0;
    const p = &progs[@as(usize, @intCast(prog)) - 1];
    if (pname == 35714) return if (p.used and p.linked) 1 else 0; // LINK_STATUS
    return 0;
}
pub fn getProgramInfoLog(prog: i32) []const u8 { return programLog(prog); }
pub fn programLog(prog: i32) []const u8 {
    if (prog < 1 or prog > MAX_PROGS) return "invalid program";
    const p = &progs[@as(usize, @intCast(prog)) - 1];
    if (p.used and p.linked) return "";
    return "E_GLSL_LINK_FAILED";
}

pub fn useProgram(prog: i32) void {
    cur_prog = if (prog >= 1 and prog <= MAX_PROGS) prog else 0;
}

pub fn getAttribLocation(prog: i32, name: []const u8) i32 {
    if (prog < 1 or prog > MAX_PROGS) return -1;
    const p = &progs[@as(usize, @intCast(prog)) - 1];
    if (!p.used or p.vs < 1) return -1;
    const vs = &shaders[@as(usize, @intCast(p.vs)) - 1];
    const h = fnv64(name);
    var i: usize = 0;
    while (i < MAX_ATTR_SLOTS) : (i += 1) {
        if (i < vs.n_attr and vs.attr_hash[i] == h) return @intCast(i);
    }
    return -1;
}

fn baseUniformName(name: []const u8) []const u8 {
    if (name.len > 0 and name[name.len - 1] == ']') {
        var i: usize = name.len;
        while (i > 0) : (i -= 1) {
            if (name[i - 1] == '[') return name[0 .. i - 1];
        }
    }
    return name;
}

pub fn getUniformLocation(prog: i32, name: []const u8) i32 {
    if (prog < 1 or prog > MAX_PROGS) return -1;
    const p = &progs[@as(usize, @intCast(prog)) - 1];
    if (!p.used or !p.linked or p.vs < 1 or p.fs < 1) return -1;
    const vs = &shaders[@as(usize, @intCast(p.vs)) - 1];
    const fs = &shaders[@as(usize, @intCast(p.fs)) - 1];
    const bn = baseUniformName(name);
    if (bn.len == 0) return -1;
    const h = fnv64(bn);
    // Slice C: like real WebGL, a uniform location exists only when the
    // linked program's shaders actually declare that uniform. Before this
    // check the runtime handed out a slot for any name on any program
    // (e.g. prog 1 returned non-null for the car shader's uTShad/uPShad),
    // while the original got null from the real GL. That divergence was
    // proven by the call-stream trace (records 36/38/39/48 of frame 0).
    var active = false;
    var k: usize = 0;
    while (k < vs.n_unif) : (k += 1) if (vs.unif_hash[k] == h) { active = true; break; };
    if (!active) {
        k = 0;
        while (k < fs.n_unif) : (k += 1) if (fs.unif_hash[k] == h) { active = true; break; };
    }
    if (!active) return -1;
    var i: usize = 0;
    while (i < MAX_UNIF_VALS) : (i += 1) {
        if (unifs[i].used and unifs[i].hash == h) return @intCast(i + 1);
    }
    i = 0;
    while (i < MAX_UNIF_VALS) : (i += 1) {
        if (!unifs[i].used) {
            unifs[i] = .{};
            unifs[i].used = true;
            unifs[i].hash = h;
            return @intCast(i + 1);
        }
    }
    return -1;
}

pub fn enableVertexAttribArray(loc: i32) void {
    if (loc < 0 or loc >= MAX_ATTR_SLOTS) return;
    attrs[@as(usize, @intCast(loc))].enabled = true;
}

pub fn vertexAttribPointer(loc: i32, size: i32, atype: i32, norm: i32, stride: i32, offset: i32) void {
    _ = norm;
    if (loc < 0 or loc >= MAX_ATTR_SLOTS) return;
    const a = &attrs[@as(usize, @intCast(loc))];
    a.size = @intCast(@max(size, 0));
    a.atype = @intCast(@max(atype, 0));
    a.stride = @intCast(@max(stride, 0));
    a.offset = @intCast(@max(offset, 0));
    a.buf = bound_array;
    a.enabled = true;
}

pub fn createBuffer() i32 {
    var i: usize = 0;
    while (i < MAX_BUFS) : (i += 1) {
        if (!bufs[i].used) {
            bufs[i] = .{};
            bufs[i].used = true;
            return @intCast(i + 1);
        }
    }
    return 0;
}

pub fn bindBuffer(target: i32, buffer: i32) void {
    if (target == 34962) bound_array = buffer
    else if (target == 34963) bound_elem = buffer;
}

pub fn bufferDataF32(target: i32, data: []const f32) bool {
    const b = if (target == 34963) bound_elem else bound_array;
    if (b < 1 or b > MAX_BUFS) return false;
    const bufi = &bufs[@as(usize, @intCast(b)) - 1];
    if (!bufi.used) return false;
    if (buf_f32_n + data.len > MAX_BUF_F32) return false;
    bufi.is_u16 = false;
    bufi.f_off = buf_f32_n;
    bufi.f_len = data.len;
    @memcpy(buf_f32[buf_f32_n .. buf_f32_n + data.len], data);
    buf_f32_n += data.len;
    return true;
}

pub fn bufferDataU16(target: i32, data: []const u16) bool {
    const b = if (target == 34963) bound_elem else bound_array;
    if (b < 1 or b > MAX_BUFS) return false;
    const bufi = &bufs[@as(usize, @intCast(b)) - 1];
    if (!bufi.used) return false;
    if (buf_u16_n + data.len > MAX_BUF_U16) return false;
    bufi.is_u16 = true;
    bufi.u_off = buf_u16_n;
    bufi.u_len = data.len;
    @memcpy(buf_u16[buf_u16_n .. buf_u16_n + data.len], data);
    buf_u16_n += data.len;
    return true;
}

fn unifSlot(loc: i32) ?*UnifSlot {
    if (loc < 1 or loc > MAX_UNIF_VALS) return null;
    const u = &unifs[@as(usize, @intCast(loc)) - 1];
    if (!u.used) return null;
    return u;
}

pub fn uniform1f(loc: i32, x: f32) void {
    if (unifSlot(loc)) |u| { u.vals[0] = x; }
}
pub fn uniform1i(loc: i32, x: i32) void { uniform1f(loc, @floatFromInt(x)); }
pub fn uniform2f(loc: i32, x: f32, y: f32) void {
    if (unifSlot(loc)) |u| { u.vals[0] = x; u.vals[1] = y; }
}
pub fn uniform3f(loc: i32, x: f32, y: f32, z: f32) void {
    if (unifSlot(loc)) |u| { u.vals[0] = x; u.vals[1] = y; u.vals[2] = z; }
}
pub fn uniform4f(loc: i32, x: f32, y: f32, z: f32, w: f32) void {
    if (unifSlot(loc)) |u| { u.vals[0] = x; u.vals[1] = y; u.vals[2] = z; u.vals[3] = w; }
}
pub fn uniform1fv(loc: i32, vals: []const f32) void {
    if (unifSlot(loc)) |u| { if (vals.len > 0) u.vals[0] = vals[0]; }
}
pub fn uniform2fv(loc: i32, vals: []const f32) void {
    if (unifSlot(loc)) |u| { var i: usize = 0; while (i < 2 and i < vals.len) : (i += 1) u.vals[i] = vals[i]; }
}
pub fn uniform3fv(loc: i32, vals: []const f32) void {
    if (unifSlot(loc)) |u| { var i: usize = 0; while (i < 3 and i < vals.len) : (i += 1) u.vals[i] = vals[i]; }
}
pub fn uniform4fv(loc: i32, vals: []const f32) void {
    if (unifSlot(loc)) |u| {
        // vec4 (4 values) or a uniform vec4 array (16 values, e.g. uTShad[4]).
        const n: usize = if (vals.len >= 16) 16 else @min(vals.len, 4);
        var i: usize = 0;
        while (i < n) : (i += 1) u.vals[i] = vals[i];
    }
}
pub fn uniformMatrix4fvT(loc: i32, transpose: bool, vals: []const f32) void { _ = transpose; uniformMatrix4fv(loc, vals); }
pub fn uniformMatrix4fv(loc: i32, vals: []const f32) void {
    if (unifSlot(loc)) |u| {
        var i: usize = 0;
        while (i < 16 and i < vals.len) : (i += 1) u.vals[i] = vals[i];
    }
}

pub fn viewport(x: i32, y: i32, w: i32, h: i32) void { setViewport(x, y, w, h); }
pub fn setViewport(x: i32, y: i32, w: i32, h: i32) void {
    vp = .{ @floatFromInt(x), @floatFromInt(y), @floatFromInt(w), @floatFromInt(h) };
}
pub fn clearColor(r: f32, g: f32, b: f32, a: f32) void {
    clear_col = .{ r, g, b, a };
}
fn toU8(x: f32) u8 {
    @setFloatMode(.strict);
    const c = @min(@max(x, 0.0), 1.0);
    const v: i32 = @intFromFloat(c * 255.0 + 0.5);
    return @intCast(@max(0, @min(255, v)));
}
pub fn clear(mask: i32) void {
    if ((mask & 0x4000) != 0) {
        const r = toU8(clear_col[0]);
        const g = toU8(clear_col[1]);
        const b = toU8(clear_col[2]);
        var i: usize = 0;
        while (i < W * H) : (i += 1) {
            fb[i * 3 + 0] = r;
            fb[i * 3 + 1] = g;
            fb[i * 3 + 2] = b;
        }
    }
    if ((mask & 0x0100) != 0) {
        var i: usize = 0;
        while (i < W * H) : (i += 1) zbuf[i] = 1.0e9;
    }
}
pub fn enable(cap: i32) void {
    if (cap == 2929) depth_on = true else if (cap == 2884) cull_on = true;
}
pub fn disable(cap: i32) void {
    if (cap == 2929) depth_on = false else if (cap == 2884) cull_on = false;
}

// ---------------------------------------------------------------------------
// Node program evaluator
// ---------------------------------------------------------------------------
const V4 = [4]f32;
const EvalCtx = struct {
    sh: *const Shader,
    attrs: *const [MAX_ATTR_SLOTS]V4,
    vary: *const [MAX_VARY_SLOTS]V4,
    frag: V4,
};

var memo_val: [MAX_NODES]V4 = undefined;
var memo_lanes: [MAX_NODES]u8 = undefined;
var memo_stamp: [MAX_NODES]u32 = [_]u32{0} ** MAX_NODES;
var cur_stamp: u32 = 0;

fn nextStamp() void {
    cur_stamp +%= 1;
    if (cur_stamp == 0) {
        @memset(&memo_stamp, 0);
        cur_stamp = 1;
    }
}

fn lanesOfCode(code: f32) u8 {
    const v: i32 = @intFromFloat(code);
    return switch (v) { 1 => 2, 2 => 3, 3 => 4, else => 1 };
}
fn lane(v: V4, lanes: u8, i: u32) f32 {
    if (lanes <= 1) return v[0];
    return v[@min(i, @as(u32, lanes) - 1)];
}
fn fsin(x: f32) f32 { return @bitCast(ff.sin32(@bitCast(x))); }
fn fcos(x: f32) f32 { return @bitCast(ff.cos32(@bitCast(x))); }
fn fexp(x: f32) f32 { return @bitCast(ff.exp32(@bitCast(x))); }
fn fpow(x: f32, y: f32) f32 { return @bitCast(ff.pow32(@bitCast(x), @bitCast(y))); }
fn fsqrt(x: f32) f32 {
    @setFloatMode(.strict);
    if (x <= 0.0) return 0.0;
    return @sqrt(x);
}

fn childScalarRef(ctx: *const EvalCtx, r: u32) f32 {
    var v: V4 = undefined;
    var l: u8 = 1;
    evalNode(ctx, r, &v, &l);
    return lane(v, l, 0);
}
fn uniformComp(ctx: *const EvalCtx, slot: usize, cell: usize) f32 {
    if (slot >= ctx.sh.n_unif or cell >= 16) return 0.0;
    const h = ctx.sh.unif_hash[slot];
    var i: usize = 0;
    while (i < MAX_UNIF_VALS) : (i += 1) {
        if (unifs[i].used and unifs[i].hash == h) return unifs[i].vals[cell];
    }
    return 0.0;
}

fn evalNode(ctx: *const EvalCtx, idx: usize, out: *V4, out_lanes: *u8) void {
    @setFloatMode(.strict);
    if (idx >= ctx.sh.n_nodes or idx >= MAX_NODES) {
        out.* = .{ 0, 0, 0, 0 };
        out_lanes.* = 1;
        return;
    }
    if (memo_stamp[idx] == cur_stamp) {
        out.* = memo_val[idx];
        out_lanes.* = memo_lanes[idx];
        return;
    }
    const sh = ctx.sh;
    const op: u8 = sh.op[idx];
    const lcode: u8 = sh.lanes[idx];
    const aa: u32 = sh.na[idx];
    const bb: u32 = sh.nb[idx];
    const cc: u32 = sh.nc[idx];
    const dd: u32 = sh.nd[idx];
    var res: V4 = .{ 0, 0, 0, 0 };
    var lanes: u8 = 1;
    switch (op) {
        0 => { res[0] = @bitCast(aa); lanes = 1; },
        1 => { res[0] = uniformComp(ctx, aa, bb); lanes = 1; },
        2 => { if (aa < MAX_ATTR_SLOTS) res = ctx.attrs[aa]; lanes = lcode; },
        3 => { if (aa < MAX_VARY_SLOTS) res = ctx.vary[aa]; lanes = lcode; },
        4, 5, 6, 7 => {
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            evalNode(ctx, bb, &bv, &bl);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(av, al, i);
                const y = lane(bv, bl, i);
                res[i] = switch (op) { 4 => x + y, 5 => x - y, 6 => x * y, else => if (y != 0.0) x / y else 0.0 };
            }
        },
        8 => {
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) res[i] = -lane(av, al, i);
        },
        9 => {
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            evalNode(ctx, bb, &bv, &bl);
            const n = @min(@as(u32, al), @as(u32, bl));
            var sum: f32 = 0.0;
            var i: u32 = 0;
            while (i < n) : (i += 1) sum += lane(av, al, i) * lane(bv, bl, i);
            res[0] = sum;
            lanes = 1;
        },
        10 => {
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            lanes = lcode;
            const n = @max(@as(u32, al), 1);
            var sum: f32 = 0.0;
            var i: u32 = 0;
            while (i < n) : (i += 1) { const x = lane(av, al, i); sum += x * x; }
            const l = fsqrt(sum);
            i = 0;
            while (i < lanes) : (i += 1) res[i] = if (l > 0.0) lane(av, al, i) / l else 0.0;
        },
        11 => {
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            const n = @max(@as(u32, al), 1);
            var sum: f32 = 0.0;
            var i: u32 = 0;
            while (i < n) : (i += 1) { const x = lane(av, al, i); sum += x * x; }
            res[0] = fsqrt(sum);
            lanes = 1;
        },
        12, 13, 19 => {
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            evalNode(ctx, bb, &bv, &bl);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(av, al, i);
                const y = lane(bv, bl, i);
                res[i] = switch (op) { 12 => @max(x, y), 13 => @min(x, y), else => fpow(x, y) };
            }
        },
        14 => {
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            var cv: V4 = undefined; var cl: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            evalNode(ctx, bb, &bv, &bl);
            evalNode(ctx, cc, &cv, &cl);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) res[i] = @min(@max(lane(av, al, i), lane(bv, bl, i)), lane(cv, cl, i));
        },
        15 => {
            var av: V4 = undefined; var al: u8 = 1;
            var bv: V4 = undefined; var bl: u8 = 1;
            var tv: V4 = undefined; var tl: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            evalNode(ctx, bb, &bv, &bl);
            evalNode(ctx, cc, &tv, &tl);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(av, al, i);
                const y = lane(bv, bl, i);
                const t = lane(tv, tl, i);
                res[i] = x * (1.0 - t) + y * t;
            }
        },
        16, 17, 18, 20, 21, 22, 38 => {
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            lanes = lcode;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(av, al, i);
                res[i] = switch (op) {
                    16 => fsin(x), 17 => fcos(x), 18 => @abs(x),
                    20 => fsqrt(x), 21 => @floor(x), 22 => @ceil(x), else => fexp(x),
                };
            }
        },
        23 => {
            var av: V4 = undefined; var al: u8 = 1;
            evalNode(ctx, aa, &av, &al);
            res[0] = lane(av, al, bb);
            lanes = 1;
        },
        24 => { lanes = 2; res[0] = childScalarRef(ctx, aa); res[1] = childScalarRef(ctx, bb); },
        25 => { lanes = 3; res[0] = childScalarRef(ctx, aa); res[1] = childScalarRef(ctx, bb); res[2] = childScalarRef(ctx, cc); },
        26 => { lanes = 4; res[0] = childScalarRef(ctx, aa); res[1] = childScalarRef(ctx, bb); res[2] = childScalarRef(ctx, cc); res[3] = childScalarRef(ctx, dd); },
        27 => { res[0] = if (aa < 4) ctx.frag[aa] else 0.0; lanes = 1; },
        28, 29, 30, 31, 32, 33 => {
            const x = childScalarRef(ctx, aa);
            const y = childScalarRef(ctx, bb);
            const keep = switch (op) {
                28 => x < y, 29 => x <= y, 30 => x > y, 31 => x >= y, 32 => x == y, else => x != y,
            };
            res[0] = if (keep) 1.0 else 0.0;
            lanes = 1;
        },
        34, 35 => {
            const x = childScalarRef(ctx, aa);
            const y = childScalarRef(ctx, bb);
            const keep = if (op == 34) (x > 0.5 and y > 0.5) else (x > 0.5 or y > 0.5);
            res[0] = if (keep) 1.0 else 0.0;
            lanes = 1;
        },
        36 => { res[0] = if (childScalarRef(ctx, aa) > 0.5) 0.0 else 1.0; lanes = 1; },
        37 => {
            const cnd = childScalarRef(ctx, aa);
            const pick = if (cnd > 0.5) bb else cc;
            var tv: V4 = undefined; var tl: u8 = 1;
            evalNode(ctx, pick, &tv, &tl);
            if (lcode <= 1) { lanes = tl; res = tv; }
            else {
                lanes = lcode;
                var i: u32 = 0;
                while (i < lanes) : (i += 1) res[i] = lane(tv, tl, i);
            }
        },
        39 => {
            const e0 = childScalarRef(ctx, aa);
            const e1 = childScalarRef(ctx, bb);
            var xv: V4 = undefined; var xl: u8 = 1;
            evalNode(ctx, cc, &xv, &xl);
            lanes = lcode;
            const denom = e1 - e0;
            var i: u32 = 0;
            while (i < lanes) : (i += 1) {
                const x = lane(xv, xl, i);
                var t: f32 = if (denom != 0.0) (x - e0) / denom else (if (x < e0) 0.0 else 1.0);
                t = @min(@max(t, 0.0), 1.0);
                res[i] = t * t * (3.0 - 2.0 * t);
            }
        },
        else => {},
    }
    memo_val[idx] = res;
    memo_lanes[idx] = lanes;
    memo_stamp[idx] = cur_stamp;
    out.* = res;
    out_lanes.* = lanes;
}

const VC = struct {
    clip: [4]f32,
    vary: [MAX_VARY_SLOTS]V4,
};
const Vert = struct {
    clip: [4]f32,
    vary: [MAX_VARY_SLOTS]V4,
};

fn attrRead(vi: usize, a: *const AttrPtr, comp: u32) f32 {
    if (a.buf < 1 or a.buf > MAX_BUFS or comp >= a.size or comp >= 4) return 0.0;
    const b = &bufs[@as(usize, @intCast(a.buf)) - 1];
    if (!b.used or b.is_u16) return 0.0;
    const stride: u32 = if (a.stride == 0) a.size * 4 else a.stride;
    const byte_off: usize = @as(usize, @intCast(a.offset)) + vi * @as(usize, @intCast(stride)) + @as(usize, @intCast(comp)) * 4;
    const fi = b.f_off + byte_off / 4;
    if (byte_off / 4 >= b.f_len) return 0.0;
    return buf_f32[fi];
}

fn evalVertex(vs: *const Shader, p: *const Program, vi: usize) Vert {
    @setFloatMode(.strict);
    var av: [MAX_ATTR_SLOTS]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** MAX_ATTR_SLOTS;
    var s: usize = 0;
    while (s < MAX_ATTR_SLOTS) : (s += 1) {
        if (attrs[s].enabled) {
            var comp: u32 = 0;
            while (comp < 4) : (comp += 1) {
                if (comp < attrs[s].size) av[s][comp] = attrRead(vi, &attrs[s], comp);
            }
        }
    }
    var dummy_vary: [MAX_VARY_SLOTS]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** MAX_VARY_SLOTS;
    var ctx = EvalCtx{
        .sh = vs,
        .attrs = &av,
        .vary = &dummy_vary,
        .frag = .{ 0, 0, 0, 1 },
    };
    nextStamp();
    var pos: V4 = undefined;
    var pl: u8 = 1;
    evalNode(&ctx, vs.root, &pos, &pl);
    var out = Vert{
        .clip = .{ pos[0], pos[1], pos[2], if (pos[3] != 0.0) pos[3] else 1.0 },
        .vary = [_]V4{.{ 0, 0, 0, 0 }} ** MAX_VARY_SLOTS,
    };
    s = 0;
    while (s < MAX_VARY_SLOTS) : (s += 1) {
        const rw = vs.vary_root[s];
        if (rw != 0 and rw < vs.n_nodes) {
            var vv: V4 = undefined;
            var vl: u8 = 1;
            evalNode(&ctx, rw, &vv, &vl);
            out.vary[s] = vv;
        }
    }
    _ = p;
    return out;
}

fn getVertCached(vs: *const Shader, p: *const Program, vi: usize) Vert {
    if (vi < MAX_VCACHE) {
        if (vcache_stamp[vi] == cur_vstamp) return vcache[vi];
        const v = evalVertex(vs, p, vi);
        vcache[vi] = v;
        vcache_stamp[vi] = cur_vstamp;
        return v;
    }
    return evalVertex(vs, p, vi);
}

const ScreenV = struct {
    x: f32,
    y: f32,
    z: f32, // screen depth 0..1 (used with depth test)
    w: f32,
    invw: f32,
    vary: [MAX_VARY_SLOTS]V4,
};

fn toScreen(v: VC) ScreenV {
    @setFloatMode(.strict);
    const w = if (v.clip[3] != 0.0) v.clip[3] else 1.0;
    const iw = 1.0 / w;
    const ndcx = v.clip[0] * iw;
    const ndcy = v.clip[1] * iw;
    const ndcz = v.clip[2] * iw;
    return .{
        .x = vp[0] + (ndcx * 0.5 + 0.5) * vp[2],
        .y = vp[1] + (0.5 - ndcy * 0.5) * vp[3],
        .z = 0.5 + ndcz * 0.5,
        .w = w,
        .invw = iw,
        .vary = v.vary,
    };
}

fn lerpVC(a: VC, b: VC, t: f32) VC {
    var out: VC = undefined;
    var k: usize = 0;
    while (k < 4) : (k += 1) out.clip[k] = a.clip[k] + (b.clip[k] - a.clip[k]) * t;
    var s: usize = 0;
    while (s < MAX_VARY_SLOTS) : (s += 1) {
        var l: usize = 0;
        while (l < 4) : (l += 1) out.vary[s][l] = a.vary[s][l] + (b.vary[s][l] - a.vary[s][l]) * t;
    }
    return out;
}

fn edgeFn(ax: f32, ay: f32, bx: f32, by: f32, px: f32, py: f32) f32 {
    return (px - ax) * (by - ay) - (py - ay) * (bx - ax);
}

fn rasterTri(a: ScreenV, b: ScreenV, c: ScreenV, fs: *const Shader, p: *const Program) void {
    @setFloatMode(.strict);
    const area = edgeFn(a.x, a.y, b.x, b.y, c.x, c.y);
    if (@abs(area) < 1.0e-7) return;
    if (cull_on and area < 0.0) return;
    const mnx = @min(a.x, @min(b.x, c.x));
    const mxx = @max(a.x, @max(b.x, c.x));
    const mny = @min(a.y, @min(b.y, c.y));
    const mxy = @max(a.y, @max(b.y, c.y));
    const fw: f32 = @floatFromInt(W);
    const fh: f32 = @floatFromInt(H);
    const x0: i32 = @intFromFloat(@max(@floor(mnx - 0.5), 0.0));
    const x1: i32 = @intFromFloat(@min(@ceil(mxx + 0.5), fw));
    const y0: i32 = @intFromFloat(@max(@floor(mny - 0.5), 0.0));
    const y1: i32 = @intFromFloat(@min(@ceil(mxy + 0.5), fh));
    if (x1 <= x0 or y1 <= y0) return;

    var attr_zero: [MAX_ATTR_SLOTS]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** MAX_ATTR_SLOTS;
    var fvary: [MAX_VARY_SLOTS]V4 = [_]V4{.{ 0, 0, 0, 0 }} ** MAX_VARY_SLOTS;
    var py: i32 = y0;
    while (py < y1) : (py += 1) {
        const sy = @as(f32, @floatFromInt(py)) + 0.5;
        var px: i32 = x0;
        while (px < x1) : (px += 1) {
            const sx = @as(f32, @floatFromInt(px)) + 0.5;
            const w0 = edgeFn(b.x, b.y, c.x, c.y, sx, sy) / area;
            if (w0 < -1.0e-4) continue;
            const w1 = edgeFn(c.x, c.y, a.x, a.y, sx, sy) / area;
            if (w1 < -1.0e-4) continue;
            const w2 = 1.0 - w0 - w1;
            if (w2 < -1.0e-4) continue;
            const z = w0 * a.z + w1 * b.z + w2 * c.z;
            const pi: usize = @as(usize, @intCast(py)) * W + @as(usize, @intCast(px));
            if (depth_on and z >= zbuf[pi]) continue;
            // perspective-correct interpolation weights
            const d0 = w0 * a.invw;
            const d1 = w1 * b.invw;
            const d2 = w2 * c.invw;
            const denom = d0 + d1 + d2;
            const p0 = if (denom != 0.0) d0 / denom else w0;
            const p1 = if (denom != 0.0) d1 / denom else w1;
            const p2 = if (denom != 0.0) d2 / denom else w2;
            var j: usize = 0;
            while (j < MAX_VARY_SLOTS) : (j += 1) {
                const vsc: usize = p.vmap[j];
                if (fs.n_vary == 0 or j >= fs.n_vary or vsc >= MAX_VARY_SLOTS) {
                    fvary[j] = .{ 0, 0, 0, 0 };
                } else {
                    const va = a.vary[vsc];
                    const vb = b.vary[vsc];
                    const vc = c.vary[vsc];
                    var l: usize = 0;
                    while (l < 4) : (l += 1) {
                        fvary[j][l] = p0 * va[l] + p1 * vb[l] + p2 * vc[l];
                    }
                }
            }
            var fctx = EvalCtx{
                .sh = fs,
                .attrs = &attr_zero,
                .vary = &fvary,
                .frag = .{ sx, sy, z, 1.0 },
            };
            nextStamp();
            var col: V4 = undefined;
            var cl: u8 = 1;
            evalNode(&fctx, fs.root, &col, &cl);
            dbg_pix += 1;
            if (depth_on) zbuf[pi] = z;
            fb[pi * 3 + 0] = toU8(col[0]);
            fb[pi * 3 + 1] = toU8(col[1]);
            fb[pi * 3 + 2] = toU8(col[2]);
        }
    }
}

fn emitClippedTri(verts: *const [3]VC, fs: *const Shader, p: *const Program) void {
    @setFloatMode(.strict);
    var poly: [4]VC = undefined;
    var npoly: usize = 0;
    const d = [3]f32{
        verts[0].clip[2] + verts[0].clip[3],
        verts[1].clip[2] + verts[1].clip[3],
        verts[2].clip[2] + verts[2].clip[3],
    };
    var i: usize = 0;
    while (i < 3) : (i += 1) {
        const j = (i + 1) % 3;
        const ina = d[i] >= 0.0;
        const inb = d[j] >= 0.0;
        if (ina) {
            if (npoly < 4) { poly[npoly] = verts[i]; npoly += 1; }
        }
        if (ina != inb) {
            const denom = d[i] - d[j];
            const t = if (denom != 0.0) d[i] / denom else 0.0;
            const cv = lerpVC(verts[i], verts[j], t);
            if (npoly < 4) { poly[npoly] = cv; npoly += 1; }
        }
    }
    if (npoly < 3) return;
    dbg_polys += 1;
    const s0 = toScreen(poly[0]);
    var k: usize = 1;
    while (k + 1 < npoly) : (k += 1) {
        rasterTri(s0, toScreen(poly[k]), toScreen(poly[k + 1]), fs, p);
    }
}

pub fn drawElements(mode: i32, count: i32, etype: i32, offset: i32) void {
    _ = etype;
    if (mode != 4) return; // TRIANGLES
    if (count <= 0 or offset < 0) return;
    if (bound_elem < 1 or bound_elem > MAX_BUFS) return;
    const eb = &bufs[@as(usize, @intCast(bound_elem)) - 1];
    if (!eb.used or !eb.is_u16) return;
    const start = @as(usize, @intCast(offset)) / 2;
    const n: usize = @intCast(count);
    if (start + n > eb.u_len) return;
    drawIndexed(eb.u_off + start, n, null);
}

pub fn drawArrays(mode: i32, first: i32, count: i32) void {
    if (mode != 4) return;
    if (count <= 0 or first < 0) return;
    drawIndexed(0, @intCast(count), @intCast(first));
}

fn drawIndexed(idx_off: usize, count: usize, first_idx: ?usize) void {
    if (cur_prog < 1 or cur_prog > MAX_PROGS) return;
    const p = &progs[@as(usize, @intCast(cur_prog)) - 1];
    if (!p.used or !p.linked) return;
    if (p.vs < 1 or p.fs < 1) return;
    const vs = &shaders[@as(usize, @intCast(p.vs)) - 1];
    const fs = &shaders[@as(usize, @intCast(p.fs)) - 1];
    if (!vs.used or !fs.used or !vs.valid or !fs.valid) return;
    cur_vstamp +%= 1;
    if (cur_vstamp == 0) { @memset(&vcache_stamp, 0); cur_vstamp = 1; }
    draw_calls +%= 1;
    var t: usize = 0;
    while (t + 2 < count) : (t += 3) {
        dbg_tris += 1;
        const ia: usize = if (first_idx) |fi| fi + t else buf_u16[idx_off + t];
        const ib: usize = if (first_idx) |fi| fi + t + 1 else buf_u16[idx_off + t + 1];
        const ic: usize = if (first_idx) |fi| fi + t + 2 else buf_u16[idx_off + t + 2];
        const va = getVertCached(vs, p, ia);
        const vb = getVertCached(vs, p, ib);
        const vc = getVertCached(vs, p, ic);
        const cverts = [3]VC{
            .{ .clip = va.clip, .vary = va.vary },
            .{ .clip = vb.clip, .vary = vb.vary },
            .{ .clip = vc.clip, .vary = vc.vary },
        };
        emitClippedTri(&cverts, fs, p);
    }
}

// ---------------------------------------------------------------------------
// Mutable GL state save/restore (rollback of uniform/binding/cap state)
// ---------------------------------------------------------------------------
const StateHeader = extern struct {
    magic: u32 = 0x56474C36,
    cur_prog: i32,
    bound_array: i32,
    bound_elem: i32,
    vp: [4]f32,
    clear_col: [4]f32,
    depth_on: u8,
    cull_on: u8,
    draw_calls: u32,
    attrs: [MAX_ATTR_SLOTS]AttrPtr,
    unifs: [MAX_UNIF_VALS]UnifSlot,
};
pub fn mutableStateSize() usize { return @sizeOf(StateHeader); }
pub fn saveMutable(out: []u8) bool {
    if (out.len < @sizeOf(StateHeader)) return false;
    var st = StateHeader{
        .cur_prog = cur_prog, .bound_array = bound_array, .bound_elem = bound_elem,
        .vp = vp, .clear_col = clear_col, .depth_on = if (depth_on) 1 else 0,
        .cull_on = if (cull_on) 1 else 0, .draw_calls = draw_calls,
        .attrs = attrs, .unifs = unifs,
    };
    @memcpy(out[0..@sizeOf(StateHeader)], std.mem.asBytes(&st));
    return true;
}
pub fn loadMutable(in: []const u8) bool {
    if (in.len < @sizeOf(StateHeader)) return false;
    var st: StateHeader = undefined;
    @memcpy(std.mem.asBytes(&st), in[0..@sizeOf(StateHeader)]);
    if (st.magic != 0x56474C36) return false;
    cur_prog = st.cur_prog; bound_array = st.bound_array; bound_elem = st.bound_elem;
    vp = st.vp; clear_col = st.clear_col;
    depth_on = st.depth_on != 0; cull_on = st.cull_on != 0; draw_calls = st.draw_calls;
    attrs = st.attrs; unifs = st.unifs;
    return true;
}

// ---------------------------------------------------------------------------
// DOMJS_TRACE — per-frame canonical WebGL call-stream trace (Slice C).
//
// Build-time knob `engine_config.DOMJS_TRACE` (default false). When false
// every hook below is comptime-dead and no trace storage or code is emitted
// into the shipped wasm. When true, each WebGL call made by the cart into
// `dom_js.biGL` is serialized to one canonical JSON record (see
// docs/SLICE6_JS_ABI.md) and appended to the OutArena `.gltrace` section —
// outside `c.mem` and outside the state hash. A per-frame FNV-1a-32 digest
// covers the ordered record bytes (each record line plus '\n').
// ---------------------------------------------------------------------------
const engine_config = @import("engine_config.zig");
const out_arena = @import("out_arena.zig");
pub const TRACE_ON: bool = engine_config.DOMJS_TRACE;

const TR_HANDLES: usize = 64;
const TR_LOCS: usize = 65;
const TR_NAME_MAX: usize = 48;
const TR_REC_MAX: usize = 8192;

var tr_shader_ser: [TR_HANDLES]u32 = [_]u32{0} ** TR_HANDLES;
var tr_prog_ser: [TR_HANDLES]u32 = [_]u32{0} ** TR_HANDLES;
var tr_buf_ser: [TR_HANDLES]u32 = [_]u32{0} ** TR_HANDLES;
var tr_shader_next: u32 = 0;
var tr_prog_next: u32 = 0;
var tr_buf_next: u32 = 0;
var tr_unif_name: [TR_LOCS][TR_NAME_MAX]u8 = [_][TR_NAME_MAX]u8{[_]u8{0} ** TR_NAME_MAX} ** TR_LOCS;
var tr_unif_nlen: [TR_LOCS]u8 = [_]u8{0} ** TR_LOCS;
var tr_attr_name: [TR_LOCS][TR_NAME_MAX]u8 = [_][TR_NAME_MAX]u8{[_]u8{0} ** TR_NAME_MAX} ** TR_LOCS;
var tr_attr_nlen: [TR_LOCS]u8 = [_]u8{0} ** TR_LOCS;
var tr_seen_src: [32]u32 = [_]u32{0} ** 32;
var tr_seen_n: u32 = 0;
var tr_count: u32 = 0;
var tr_digest: u32 = 0x811c9dc5;
var tr_off: usize = 0;
var tr_rec: [TR_REC_MAX]u8 = undefined;
var tr_n: usize = 0;

pub fn traceCount() u32 {
    return if (TRACE_ON) tr_count else 0;
}
pub fn traceDigest() u32 {
    return if (TRACE_ON) tr_digest else 0x811c9dc5;
}
pub fn traceLen() usize {
    return if (TRACE_ON) tr_off else 0;
}
pub fn tracePtr() usize {
    if (TRACE_ON) {
        if (tr_off == 0) return 0;
        const p = out_arena.ptr(.gltrace, 0) catch return 0;
        return @intFromPtr(p);
    }
    return 0;
}

pub fn traceReset() void {
    if (TRACE_ON) {
        tr_count = 0;
        tr_digest = 0x811c9dc5;
        tr_off = 0;
        tr_shader_next = 0;
        tr_prog_next = 0;
        tr_buf_next = 0;
        tr_seen_n = 0;
        @memset(&tr_shader_ser, 0);
        @memset(&tr_prog_ser, 0);
        @memset(&tr_buf_ser, 0);
        @memset(&tr_unif_nlen, 0);
        @memset(&tr_attr_nlen, 0);
        out_arena.resetUsed(.gltrace);
    }
}

pub fn traceFrameReset() void {
    if (TRACE_ON) {
        tr_count = 0;
        tr_digest = 0x811c9dc5;
        tr_off = 0;
        out_arena.resetUsed(.gltrace);
    }
}

// ---- canonical record builder ----
fn trW(s: []const u8) void {
    const room = tr_rec.len - tr_n;
    const n = @min(s.len, room);
    @memcpy(tr_rec[tr_n..][0..n], s[0..n]);
    tr_n += n;
}
fn trI(v: i64) void {
    var buf: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return;
    trW(s);
}
const TR_HEX = "0123456789abcdef";
fn trHex8(v: u32) void {
    var b: [8]u8 = undefined;
    var i: usize = 0;
    while (i < 8) : (i += 1) b[i] = TR_HEX[(v >> @intCast((7 - i) * 4)) & 0xF];
    trW(&b);
}
fn trHexBytes(bytes: []const u8) void {
    if (tr_n + bytes.len * 2 > tr_rec.len) return;
    for (bytes) |c| {
        tr_rec[tr_n] = TR_HEX[c >> 4];
        tr_rec[tr_n + 1] = TR_HEX[c & 0xF];
        tr_n += 2;
    }
}
fn trStr(bytes: []const u8) void {
    for (bytes) |c| {
        switch (c) {
            '"' => trW("\\\""),
            '\\' => trW("\\\\"),
            '\n' => trW("\\n"),
            '\r' => trW("\\r"),
            '\t' => trW("\\t"),
            else => {
                if (c < 0x20) {
                    var b: [6]u8 = undefined;
                    _ = std.fmt.bufPrint(&b, "\\u{x:0>4}", .{c}) catch {};
                    trW(&b);
                } else trW(&[_]u8{c});
            },
        }
    }
}
fn trF32(x: f32) void {
    trW("\"");
    trHex8(@bitCast(x));
    trW("\"");
}
fn trF32Bytes(x: f32) void {
    const bits: u32 = @bitCast(x);
    const b = [4]u8{ @truncate(bits), @truncate(bits >> 8), @truncate(bits >> 16), @truncate(bits >> 24) };
    trHexBytes(&b);
}
fn trF32Arr(vals: []const f32) void {
    trW("\"");
    if (tr_n + vals.len * 8 <= tr_rec.len) {
        for (vals) |v| trF32Bytes(v);
    }
    trW("\"");
}
fn trU16Arr(vals: []const u16) void {
    trW("\"");
    if (tr_n + vals.len * 4 <= tr_rec.len) {
        for (vals) |v| {
            const b = [2]u8{ @truncate(v), @truncate(v >> 8) };
            trHexBytes(&b);
        }
    }
    trW("\"");
}
fn trHash(bytes: []const u8) u32 {
    var h: u32 = 0x811c9dc5;
    for (bytes) |b| {
        h ^= b;
        h *%= 0x01000193;
    }
    return h;
}
fn trEmit() void {
    var h = tr_digest;
    for (tr_rec[0..tr_n]) |b| {
        h ^= b;
        h *%= 0x01000193;
    }
    h ^= '\n';
    h *%= 0x01000193;
    const len = tr_n;
    tr_n = 0;
    const need = tr_off + len + 1;
    out_arena.ensure(.gltrace, need) catch return;
    out_arena.put(.gltrace, tr_off, tr_rec[0..len]) catch return;
    out_arena.put(.gltrace, tr_off + len, "\n") catch return;
    tr_off = need;
    tr_digest = h;
    tr_count +%= 1;
}

fn trSerial(map: *const [TR_HANDLES]u32, handle: i32) u32 {
    if (handle <= 0 or handle >= TR_HANDLES) return 0;
    return map[@intCast(handle)];
}
fn trHandle(serial: u32) void {
    if (serial == 0) trW("null") else trI(@intCast(serial));
}
fn trLoc(loc: i32) void {
    if (loc <= 0 or loc >= TR_LOCS or tr_unif_nlen[@intCast(loc)] == 0) {
        trW("null");
        return;
    }
    const l: usize = tr_unif_nlen[@intCast(loc)];
    trW("\"u:");
    trW(tr_unif_name[@intCast(loc)][0..l]);
    trW("\"");
}
fn trAttr(loc: i32) void {
    if (loc < 0 or loc >= TR_LOCS or tr_attr_nlen[@intCast(loc)] == 0) {
        trW("null");
        return;
    }
    const l: usize = tr_attr_nlen[@intCast(loc)];
    trW("\"a:");
    trW(tr_attr_name[@intCast(loc)][0..l]);
    trW("\"");
}
fn trNameStore(dst: *[TR_LOCS][TR_NAME_MAX]u8, lens: *[TR_LOCS]u8, handle: i32, name: []const u8) void {
    if (handle < 0 or handle >= TR_LOCS) return;
    const n = @min(name.len, TR_NAME_MAX);
    @memcpy(dst[@intCast(handle)][0..n], name[0..n]);
    lens[@intCast(handle)] = @intCast(n);
}

// ---- hooks (one per traced WebGL method; called from dom_js.biGL) ----
pub fn traceCreateShader(kind: i32, ret: i32) void {
    if (TRACE_ON) {
        var ser: u32 = 0;
        if (ret > 0 and ret < TR_HANDLES) {
            tr_shader_next +%= 1;
            ser = tr_shader_next;
            tr_shader_ser[@intCast(ret)] = ser;
        }
        tr_n = 0;
        trW("{\"m\":\"createShader\",\"kind\":");
        trI(kind);
        trW(",\"ret\":");
        trHandle(ser);
        trW("}");
        trEmit();
    }
}

pub fn traceShaderSource(sh: i32, src: []const u8) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"shaderSource\",\"sh\":");
        trHandle(trSerial(&tr_shader_ser, sh));
        trW(",\"len\":");
        trI(@intCast(src.len));
        const h = trHash(src);
        trW(",\"fnv\":\"");
        trHex8(h);
        trW("\"");
        var seen = false;
        var i: u32 = 0;
        while (i < tr_seen_n) : (i += 1) {
            if (tr_seen_src[i] == h) seen = true;
        }
        if (!seen) {
            if (tr_seen_n < tr_seen_src.len) {
                tr_seen_src[tr_seen_n] = h;
                tr_seen_n += 1;
            }
            trW(",\"src\":\"");
            trStr(src);
            trW("\"");
        }
        trW("}");
        trEmit();
    }
}

pub fn traceCompileShader(sh: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"compileShader\",\"sh\":");
        trHandle(trSerial(&tr_shader_ser, sh));
        trW("}");
        trEmit();
    }
}
pub fn traceGetShaderParameter(sh: i32, pname: i32, ok: bool) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"getShaderParameter\",\"sh\":");
        trHandle(trSerial(&tr_shader_ser, sh));
        trW(",\"pname\":");
        trI(pname);
        trW(",\"ret\":");
        trW(if (ok) "true" else "false");
        trW("}");
        trEmit();
    }
}
pub fn traceGetShaderInfoLog(sh: i32, log: []const u8) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"getShaderInfoLog\",\"sh\":");
        trHandle(trSerial(&tr_shader_ser, sh));
        trW(",\"len\":");
        trI(@intCast(log.len));
        trW(",\"fnv\":\"");
        trHex8(trHash(log));
        trW("\"}");
        trEmit();
    }
}
pub fn traceCreateProgram(ret: i32) void {
    if (TRACE_ON) {
        var ser: u32 = 0;
        if (ret > 0 and ret < TR_HANDLES) {
            tr_prog_next +%= 1;
            ser = tr_prog_next;
            tr_prog_ser[@intCast(ret)] = ser;
        }
        tr_n = 0;
        trW("{\"m\":\"createProgram\",\"ret\":");
        trHandle(ser);
        trW("}");
        trEmit();
    }
}
pub fn traceAttachShader(p: i32, sh: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"attachShader\",\"p\":");
        trHandle(trSerial(&tr_prog_ser, p));
        trW(",\"sh\":");
        trHandle(trSerial(&tr_shader_ser, sh));
        trW("}");
        trEmit();
    }
}
pub fn traceLinkProgram(p: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"linkProgram\",\"p\":");
        trHandle(trSerial(&tr_prog_ser, p));
        trW("}");
        trEmit();
    }
}
pub fn traceGetProgramParameter(p: i32, pname: i32, ok: bool) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"getProgramParameter\",\"p\":");
        trHandle(trSerial(&tr_prog_ser, p));
        trW(",\"pname\":");
        trI(pname);
        trW(",\"ret\":");
        trW(if (ok) "true" else "false");
        trW("}");
        trEmit();
    }
}
pub fn traceGetProgramInfoLog(p: i32, log: []const u8) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"getProgramInfoLog\",\"p\":");
        trHandle(trSerial(&tr_prog_ser, p));
        trW(",\"len\":");
        trI(@intCast(log.len));
        trW(",\"fnv\":\"");
        trHex8(trHash(log));
        trW("\"}");
        trEmit();
    }
}
pub fn traceUseProgram(p: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"useProgram\",\"p\":");
        trHandle(trSerial(&tr_prog_ser, p));
        trW("}");
        trEmit();
    }
}
pub fn traceGetUniformLocation(p: i32, name: []const u8, loc: i32) void {
    if (TRACE_ON) {
        if (loc > 0) trNameStore(&tr_unif_name, &tr_unif_nlen, loc, name);
        tr_n = 0;
        trW("{\"m\":\"getUniformLocation\",\"p\":");
        trHandle(trSerial(&tr_prog_ser, p));
        trW(",\"name\":\"");
        trStr(name);
        trW("\",\"ret\":");
        if (loc > 0 and loc < TR_LOCS) {
            trW("\"u:");
            trStr(name);
            trW("\"");
        } else trW("null");
        trW("}");
        trEmit();
    }
}
pub fn traceGetAttribLocation(p: i32, name: []const u8, loc: i32) void {
    if (TRACE_ON) {
        if (loc >= 0) trNameStore(&tr_attr_name, &tr_attr_nlen, loc, name);
        tr_n = 0;
        trW("{\"m\":\"getAttribLocation\",\"p\":");
        trHandle(trSerial(&tr_prog_ser, p));
        trW(",\"name\":\"");
        trStr(name);
        trW("\",\"ret\":");
        if (loc >= 0 and loc < TR_LOCS) {
            trW("\"a:");
            trStr(name);
            trW("\"");
        } else trW("null");
        trW("}");
        trEmit();
    }
}
pub fn traceEnableVertexAttribArray(a: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"enableVertexAttribArray\",\"a\":");
        trAttr(a);
        trW("}");
        trEmit();
    }
}
pub fn traceVertexAttribPointer(a: i32, size: i32, atype: i32, norm: bool, stride: i32, offset: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"vertexAttribPointer\",\"a\":");
        trAttr(a);
        trW(",\"size\":");
        trI(size);
        trW(",\"type\":");
        trI(atype);
        trW(",\"norm\":");
        trW(if (norm) "true" else "false");
        trW(",\"stride\":");
        trI(stride);
        trW(",\"offset\":");
        trI(offset);
        trW("}");
        trEmit();
    }
}
pub fn traceCreateBuffer(ret: i32) void {
    if (TRACE_ON) {
        var ser: u32 = 0;
        if (ret > 0 and ret < TR_HANDLES) {
            tr_buf_next +%= 1;
            ser = tr_buf_next;
            tr_buf_ser[@intCast(ret)] = ser;
        }
        tr_n = 0;
        trW("{\"m\":\"createBuffer\",\"ret\":");
        trHandle(ser);
        trW("}");
        trEmit();
    }
}
pub fn traceBindBuffer(target: i32, b: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"bindBuffer\",\"target\":");
        trI(target);
        trW(",\"b\":");
        trHandle(trSerial(&tr_buf_ser, b));
        trW("}");
        trEmit();
    }
}
pub fn traceBufferDataF32(target: i32, usage: i32, vals: []const f32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"bufferData\",\"target\":");
        trI(target);
        trW(",\"usage\":");
        trI(usage);
        trW(",\"bytes\":");
        trI(@intCast(vals.len * 4));
        trW(",\"fnv\":\"");
        var h: u32 = 0x811c9dc5;
        for (vals) |v| {
            const bits: u32 = @bitCast(v);
            const b = [4]u8{ @truncate(bits), @truncate(bits >> 8), @truncate(bits >> 16), @truncate(bits >> 24) };
            for (b) |c| {
                h ^= c;
                h *%= 0x01000193;
            }
        }
        trHex8(h);
        trW("\"}");
        trEmit();
    }
}
pub fn traceBufferDataU16(target: i32, usage: i32, vals: []const u16) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"bufferData\",\"target\":");
        trI(target);
        trW(",\"usage\":");
        trI(usage);
        trW(",\"bytes\":");
        trI(@intCast(vals.len * 2));
        trW(",\"fnv\":\"");
        var h: u32 = 0x811c9dc5;
        for (vals) |v| {
            const b = [2]u8{ @truncate(v), @truncate(v >> 8) };
            for (b) |c| {
                h ^= c;
                h *%= 0x01000193;
            }
        }
        trHex8(h);
        trW("\"}");
        trEmit();
    }
}
pub fn traceEnable(cap: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"enable\",\"cap\":");
        trI(cap);
        trW("}");
        trEmit();
    }
}
pub fn traceDisable(cap: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"disable\",\"cap\":");
        trI(cap);
        trW("}");
        trEmit();
    }
}
pub fn traceClearColor(r: f32, g: f32, b: f32, a: f32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"clearColor\",\"r\":");
        trF32(r);
        trW(",\"g\":");
        trF32(g);
        trW(",\"b\":");
        trF32(b);
        trW(",\"a\":");
        trF32(a);
        trW("}");
        trEmit();
    }
}
pub fn traceClear(mask: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"clear\",\"mask\":");
        trI(mask);
        trW("}");
        trEmit();
    }
}
pub fn traceViewport(x: i32, y: i32, w: i32, h: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"viewport\",\"x\":");
        trI(x);
        trW(",\"y\":");
        trI(y);
        trW(",\"w\":");
        trI(w);
        trW(",\"h\":");
        trI(h);
        trW("}");
        trEmit();
    }
}
pub fn traceUniform1f(loc: i32, x: f32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"uniform1f\",\"loc\":");
        trLoc(loc);
        trW(",\"x\":");
        trF32(x);
        trW("}");
        trEmit();
    }
}
pub fn traceUniform1i(loc: i32, x: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"uniform1i\",\"loc\":");
        trLoc(loc);
        trW(",\"x\":");
        trI(x);
        trW("}");
        trEmit();
    }
}
pub fn traceUniform2f(loc: i32, x: f32, y: f32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"uniform2f\",\"loc\":");
        trLoc(loc);
        trW(",\"x\":");
        trF32(x);
        trW(",\"y\":");
        trF32(y);
        trW("}");
        trEmit();
    }
}
pub fn traceUniform3f(loc: i32, x: f32, y: f32, z: f32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"uniform3f\",\"loc\":");
        trLoc(loc);
        trW(",\"x\":");
        trF32(x);
        trW(",\"y\":");
        trF32(y);
        trW(",\"z\":");
        trF32(z);
        trW("}");
        trEmit();
    }
}
pub fn traceUniform3fv(loc: i32, vals: []const f32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"uniform3fv\",\"loc\":");
        trLoc(loc);
        trW(",\"bytes\":");
        trF32Arr(vals);
        trW("}");
        trEmit();
    }
}
pub fn traceUniform4fv(loc: i32, vals: []const f32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"uniform4fv\",\"loc\":");
        trLoc(loc);
        trW(",\"bytes\":");
        trF32Arr(vals);
        trW("}");
        trEmit();
    }
}
pub fn traceUniformMatrix4fv(loc: i32, transpose: bool, vals: []const f32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"uniformMatrix4fv\",\"loc\":");
        trLoc(loc);
        trW(",\"transpose\":");
        trW(if (transpose) "true" else "false");
        trW(",\"bytes\":");
        trF32Arr(vals);
        trW("}");
        trEmit();
    }
}
pub fn traceDrawElements(mode: i32, count: i32, etype: i32, offset: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"drawElements\",\"mode\":");
        trI(mode);
        trW(",\"count\":");
        trI(count);
        trW(",\"type\":");
        trI(etype);
        trW(",\"offset\":");
        trI(offset);
        trW("}");
        trEmit();
    }
}
pub fn traceDrawArrays(mode: i32, first: i32, count: i32) void {
    if (TRACE_ON) {
        tr_n = 0;
        trW("{\"m\":\"drawArrays\",\"mode\":");
        trI(mode);
        trW(",\"first\":");
        trI(first);
        trW(",\"count\":");
        trI(count);
        trW("}");
        trEmit();
    }
}
