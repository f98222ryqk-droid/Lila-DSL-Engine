//! Slice 13c: 2D visual-only particle system (PARTICLES knob, default off).
//!
//! Emitter records and live particles live in the OutArena `.particles`
//! section, OUTSIDE `c.mem` and outside the state hash. Every field is
//! integer Q24.8. One step runs per fixed tick, after the draw phase and
//! before present. Particles draw through the existing sprite path
//! (`render.drawSprite` sprite id 0), so the same draw list / stream used
//! by 13a lights and 13b tiles carries them.

const c = @import("core.zig");
const render = @import("render.zig");
const out_arena = @import("out_arena.zig");
const tilemap = @import("tilemap.zig");
const cfg = @import("engine_config.zig");

pub const MAX_PARTICLES: usize = 512;
pub const MAX_EMITTERS: usize = 8;
const MAX_SPRITE_ID: i32 = 0;

/// B3: particles bounce off the tilemap solid grid and are killed after
/// MAX_BOUNCES hits or when a bounce cannot free them. The line below is the
/// gate's sabotage marker: it is rewritten to false in a throwaway copy.
const COLLIDE_ENABLE: bool = true; // PARTICLE_COLLIDE_ENABLE
pub const MAX_BOUNCES: u8 = 3;

const Header = extern struct {
    magic: u32 = 0x50542331, // "PT#1"
    frame_emitters: u32 = 0,
    live: u32 = 0,
    ready: u32 = 0,
};
const Particle = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    vx: i32 = 0,
    vy: i32 = 0,
    age: i32 = 0,
    life: i32 = 256,
    size0: i32 = 256,
    size1: i32 = 256,
    col0: u32 = 0xFFFFFFFF,
    col1: u32 = 0xFFFFFFFF,
    grav: i32 = 0,
    emitter: u32 = 0,
    bounces: u8 = 0,
    active: u8 = 0,
    _pad: [2]u8 = .{ 0, 0 },
};
const Emitter = extern struct {
    x: i32 = 0,
    y: i32 = 0,
    dir: i32 = 0,
    spread: i32 = 0,
    speed: i32 = 0,
    rate: i32 = 0,
    life: i32 = 256,
    size0: i32 = 256,
    size1: i32 = 256,
    grav: i32 = 0,
    col0: u32 = 0xFFFFFFFF,
    col1: u32 = 0xFFFFFFFF,
    max_count: u32 = 64,
    acc: i32 = 0,
    rng: u32 = 0,
    live: u32 = 0,
    seen: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
};
const Storage = extern struct {
    header: Header,
    emitters: [MAX_EMITTERS]Emitter,
    particles: [MAX_PARTICLES]Particle,
};

const BYTES: usize = @sizeOf(Storage);

fn storage() ?*Storage {
    out_arena.ensure(.particles, BYTES) catch return null;
    if (out_arena.reservedBytes(.particles) < BYTES) return null;
    const p = out_arena.ptr(.particles, 0) catch return null;
    const s: *Storage = @ptrCast(@alignCast(p));
    if (s.header.ready != 1) {
        @memset(@as([*]u8, @ptrCast(s))[0..BYTES], 0);
        s.header.magic = 0x50542331;
        s.header.ready = 1;
    }
    return s;
}

pub fn reset() void {
    out_arena.ensure(.particles, BYTES) catch return;
    if (out_arena.reservedBytes(.particles) < BYTES) return;
    const p = out_arena.ptr(.particles, 0) catch return;
    const s: *Storage = @ptrCast(@alignCast(p));
    @memset(@as([*]u8, @ptrCast(s))[0..BYTES], 0);
    s.header.magic = 0x50542331;
    s.header.ready = 1;
}

/// Start a draw frame: emitters must re-register via drawq(#slot, emitter, ...).
pub fn beginFrame() void {
    const s = storage() orelse return;
    s.header.frame_emitters = 0;
    var i: usize = 0;
    while (i < MAX_EMITTERS) : (i += 1) s.emitters[i].seen = 0;
}

/// Register one emitter for this tick (the drawq emitter source form).
pub fn setup(
    x: i32,
    y: i32,
    dir: i32,
    spread: i32,
    speed: i32,
    rate: i32,
    life: i32,
    size0: i32,
    size1: i32,
    col0: i32,
    col1: i32,
    grav: i32,
    max_count: i32,
) i32 {
    const s = storage() orelse return 0;
    const idx: usize = s.header.frame_emitters;
    if (idx >= MAX_EMITTERS) return 0;
    s.header.frame_emitters += 1;
    const em = &s.emitters[idx];
    em.x = x;
    em.y = y;
    em.dir = dir;
    em.spread = spread;
    em.speed = speed;
    em.rate = @max(rate, 0);
    em.life = @max(life, 256);
    em.size0 = size0;
    em.size1 = size1;
    em.grav = grav;
    em.col0 = @bitCast(col0);
    em.col1 = @bitCast(col1);
    em.max_count = @intCast(@min(@max(max_count, 1), @as(i32, @intCast(MAX_PARTICLES))));
    if (em.rng == 0) {
        const seed: u32 = 0x9E3779B9 ^ (@as(u32, @intCast(idx + 1)) *% 0x85EBCA6B);
        em.rng = if (seed == 0) 1 else seed;
    }
    em.seen = 1;
    return 0;
}

fn nextRng(state: *u32) u32 {
    var x = state.*;
    if (x == 0) x = 0x9E3779B9;
    x ^= x << 13;
    x ^= x >> 17;
    x ^= x << 5;
    state.* = x;
    return x;
}

/// Q24.8 radians -> 12-bit angle units (4096 per turn), integer only.
fn radToBrads(q8: i32) i32 {
    const n: i64 = @as(i64, q8) * 166886; // 4096/(2*pi) * 256 * 65536
    return @intCast(@divTrunc(n, 65536));
}

fn lerp(a: i32, b: i32, t: i32, life: i32) i32 {
    const num: i64 = @as(i64, b - a) * @as(i64, t);
    return a + @as(i32, @intCast(@divTrunc(num, @as(i64, @max(life, 1)))));
}

fn lerpColor(c0: u32, c1: u32, t: i32, life: i32) u32 {
    var out: u32 = 0;
    var sh: u32 = 0;
    while (sh <= 24) : (sh += 8) {
        const a: i32 = @intCast((c0 >> @as(u5, @intCast(sh))) & 0xFF);
        const b: i32 = @intCast((c1 >> @as(u5, @intCast(sh))) & 0xFF);
        const v: i32 = @min(255, @max(0, lerp(a, b, t, life)));
        out |= @as(u32, @intCast(v)) << @as(u5, @intCast(sh));
    }
    return out;
}

fn wrapB(x: i32) i32 {
    return @bitCast(@as(u32, @bitCast(x)) & 0x00FFFFFF);
}

fn retire(s: *Storage, p: *Particle) void {
    p.active = 0;
    if (s.header.live > 0) s.header.live -= 1;
    const pe: usize = p.emitter;
    if (pe < MAX_EMITTERS and s.emitters[pe].live > 0) s.emitters[pe].live -= 1;
}

/// B3 collision: test the candidate point against the tilemap solid grid.
/// Returns true when the particle must die (corner stuck or bounce cap).
/// On a hit the blocked axis velocity is negated and halved (integer only).
fn collide(p: *Particle, nx: *i32, ny: *i32) bool {
    if (!COLLIDE_ENABLE or !cfg.TILEMAP) return false;
    if (tilemap.solidAt(nx.*, ny.*) == 0) return false;
    var hit = false;
    if (tilemap.solidAt(nx.*, p.y) == 1) {
        p.vx = -@divTrunc(p.vx, 2);
        nx.* = p.x;
        hit = true;
    }
    if (tilemap.solidAt(p.x, ny.*) == 1) {
        p.vy = -@divTrunc(p.vy, 2);
        ny.* = p.y;
        hit = true;
    }
    if (!hit or tilemap.solidAt(nx.*, ny.*) == 1) return true;
    p.bounces +|= 1;
    return p.bounces >= MAX_BOUNCES;
}

/// One fixed tick: advance live particles, spawn from registered emitters,
/// then draw every live particle through the existing sprite path.
pub fn stepAndDraw() void {
    const s = storage() orelse return;
    // 1. Advance existing particles (one step per tick).
    var i: usize = 0;
    while (i < MAX_PARTICLES) : (i += 1) {
        const p = &s.particles[i];
        if (p.active == 0) continue;
        p.vy +%= p.grav;
        var nx = wrapB(p.x +% p.vx);
        var ny = wrapB(p.y +% p.vy);
        if (collide(p, &nx, &ny)) {
            retire(s, p);
            continue;
        }
        p.x = nx;
        p.y = ny;
        p.age +%= 256;
        if (p.age >= p.life) retire(s, p);
    }
    // 2. Spawn from emitters registered this frame.
    var ei: usize = 0;
    while (ei < MAX_EMITTERS) : (ei += 1) {
        const em = &s.emitters[ei];
        if (em.seen == 0) continue;
        em.acc +%= em.rate;
        const spawn_enable: bool = true; // PARTICLE_SPAWN_ENABLE
        var want: u32 = 0;
        while (spawn_enable and em.acc >= 256 and want < MAX_PARTICLES) : (want += 1) {
            em.acc -= 256;
            if (s.header.live >= MAX_PARTICLES or em.live >= em.max_count) {
                em.acc = 0;
                break;
            }
            // Find a free particle slot.
            var slot: usize = MAX_PARTICLES;
            var k: usize = 0;
            while (k < MAX_PARTICLES) : (k += 1) {
                if (s.particles[k].active == 0) {
                    slot = k;
                    break;
                }
            }
            if (slot == MAX_PARTICLES) {
                em.acc = 0;
                break;
            }
            const p = &s.particles[slot];
            const r: i64 = @as(i64, @intCast(nextRng(&em.rng) >> 16)) - 32768;
            const dir_b = radToBrads(em.dir);
            const spread_b = radToBrads(em.spread);
            const off_b: i32 = @intCast(@divTrunc(r * @as(i64, spread_b), 32768));
            const ang: i32 = dir_b +% off_b;
            const sn = c.sinA(ang);
            const cs = c.cosA(ang);
            p.* = .{
                .x = em.x,
                .y = em.y,
                .vx = @intCast(@divTrunc(@as(i64, sn) * @as(i64, em.speed), 256)),
                .vy = @intCast(@divTrunc(@as(i64, cs) * @as(i64, em.speed), 256)),
                .age = 0,
                .life = em.life,
                .size0 = em.size0,
                .size1 = em.size1,
                .col0 = em.col0,
                .col1 = em.col1,
                .grav = em.grav,
                .emitter = @intCast(ei),
                .active = 1,
            };
            s.header.live += 1;
            em.live += 1;
        }
    }
    // 3. Draw live particles in slot order through render.drawSprite.
    var di: usize = 0;
    while (di < MAX_PARTICLES) : (di += 1) {
        const p = &s.particles[di];
        if (p.active == 0) continue;
        if (MAX_SPRITE_ID >= @as(i32, @intCast(c.n_sprites))) continue;
        const t = p.age;
        const size = lerp(p.size0, p.size1, t, p.life);
        const rgba = lerpColor(p.col0, p.col1, t, p.life);
        render.drawSprite(@intCast(MAX_SPRITE_ID), p.x, p.y, 0, size, rgba);
    }
}

/// Paused / scrubbed ticks: draw the current live particles without stepping.
pub fn drawOnly() void {
    const s = storage() orelse return;
    if (MAX_SPRITE_ID >= @as(i32, @intCast(c.n_sprites))) return;
    var di: usize = 0;
    while (di < MAX_PARTICLES) : (di += 1) {
        const p = &s.particles[di];
        if (p.active == 0) continue;
        const size = lerp(p.size0, p.size1, p.age, p.life);
        const rgba = lerpColor(p.col0, p.col1, p.age, p.life);
        render.drawSprite(@intCast(MAX_SPRITE_ID), p.x, p.y, 0, size, rgba);
    }
}
