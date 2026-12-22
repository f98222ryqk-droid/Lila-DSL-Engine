//! lua_rt.zig — Slice 15a Lua runtime bridge (only linked when LUA is true).
//!
//! The compiler lowers Lua tables to generational SimArena handles and table
//! operations to the single extended LUA_OP bridge opcode. No Lua parser or
//! compiler code lives here: this module owns only the deterministic table
//! store, a few floor/math helpers, and the print bridge used by fixtures.

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core.zig");
const sa = @import("sim_arena.zig");
const ff = @import("ffast.zig");

pub const TABLE_BYTES: u32 = 4096;
const HEADER: u32 = 16;
const ENTRY: u32 = 12;
pub const TABLE_CAP: u32 = (TABLE_BYTES - HEADER) / ENTRY;

fn emit(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.os.tag == .freestanding) return;
    std.debug.print(fmt, args);
}

fn rd(h: u32, off: u32) u32 {
    return sa.handleReadU32(h, off) catch 0;
}

fn wr(h: u32, off: u32, v: u32) void {
    sa.handleWriteU32(h, off, v) catch {};
}

/// Allocate a generational handle. Returns HANDLE_INVALID on bounds/full.
pub fn arenaAlloc(bytes: u32) u32 {
    const n: u32 = if (bytes == 0 or bytes > sa.HANDLE_MAX_ALLOC) sa.HANDLE_MAX_ALLOC else bytes;
    return sa.handleAlloc(n) catch sa.HANDLE_INVALID;
}

pub fn arenaFree(h: u32) void {
    sa.handleFree(h) catch {};
}

fn keyMatch(h: u32, i: u32, str_key: bool, key: u32) bool {
    const off = HEADER + i * ENTRY;
    const kk = rd(h, off);
    const kv = rd(h, off + 4);
    if (str_key) return kk == 1 and kv == key;
    return kk == 0 and kv == @as(u32, @bitCast(key));
}

pub fn tableSet(h_in: u32, str_key: bool, key_bits: u32, val_bits: u32) void {
    if (!sa.handleValid(h_in)) return;
    const count = rd(h_in, 4);
    var i: u32 = 0;
    while (i < count and i < TABLE_CAP) : (i += 1) {
        if (keyMatch(h_in, i, str_key, key_bits)) {
            wr(h_in, HEADER + i * ENTRY + 8, val_bits);
            return;
        }
    }
    if (count >= TABLE_CAP) return;
    const off = HEADER + count * ENTRY;
    wr(h_in, off, if (str_key) 1 else 0);
    wr(h_in, off + 4, if (str_key) key_bits else @as(u32, @bitCast(key_bits)));
    wr(h_in, off + 8, val_bits);
    wr(h_in, 4, count + 1);
    if (!str_key) {
        const k: f32 = @bitCast(key_bits);
        const t = @trunc(k);
        if (k == t and k >= 1.0 and k <= 4096.0) {
            const len = rd(h_in, 0);
            const ku: u32 = @intFromFloat(k);
            if (ku > len) wr(h_in, 0, ku);
        }
    }
}

pub fn tableGet(h_in: u32, str_key: bool, key_bits: u32) u32 {
    if (!sa.handleValid(h_in)) return 0;
    const count = rd(h_in, 4);
    var i: u32 = 0;
    while (i < count and i < TABLE_CAP) : (i += 1) {
        if (keyMatch(h_in, i, str_key, key_bits)) return rd(h_in, HEADER + i * ENTRY + 8);
    }
    return 0;
}

pub fn tableLen(h_in: u32) u32 {
    if (!sa.handleValid(h_in)) return 0;
    return rd(h_in, 0);
}

pub fn tableCount(h_in: u32) u32 {
    if (!sa.handleValid(h_in)) return 0;
    const n = rd(h_in, 4);
    return if (n > TABLE_CAP) TABLE_CAP else n;
}

pub fn tableKeyAt(h_in: u32, idx: u32) u32 {
    if (!sa.handleValid(h_in) or idx >= tableCount(h_in)) return 0;
    return rd(h_in, HEADER + idx * ENTRY + 4);
}

pub fn tableValAt(h_in: u32, idx: u32) u32 {
    if (!sa.handleValid(h_in) or idx >= tableCount(h_in)) return 0;
    return rd(h_in, HEADER + idx * ENTRY + 8);
}

pub fn floorBits(bits: u32) u32 {
    return @bitCast(ff.ffloor(@as(f32, @bitCast(bits))));
}

pub fn floorDiv(a_bits: u32, b_bits: u32) u32 {
    const a: f32 = @bitCast(a_bits);
    const b: f32 = @bitCast(b_bits);
    if (b == 0) return 0x7FC00000;
    return @bitCast(ff.ffloor(a / b));
}

pub fn floorMod(a_bits: u32, b_bits: u32) u32 {
    const a: f32 = @bitCast(a_bits);
    const b: f32 = @bitCast(b_bits);
    if (b == 0) return 0x7FC00000;
    const q = ff.ffloor(a / b);
    return @bitCast(a - q * b);
}

pub fn sqrtBits(bits: u32) u32 {
    return ff.sqrt(bits);
}

pub fn sinBits(bits: u32) u32 {
    return ff.sin32(bits);
}

pub fn cosBits(bits: u32) u32 {
    return ff.cos32(bits);
}

pub fn powBits(a_bits: u32, b_bits: u32) u32 {
    return ff.pow32(a_bits, b_bits);
}

pub fn absBits(bits: u32) u32 {
    return @bitCast(ff.fabs32(@as(f32, @bitCast(bits))));
}

pub fn minBits(a_bits: u32, b_bits: u32) u32 {
    return @bitCast(ff.fmin(@as(f32, @bitCast(a_bits)), @as(f32, @bitCast(b_bits))));
}

pub fn maxBits(a_bits: u32, b_bits: u32) u32 {
    return @bitCast(ff.fmax(@as(f32, @bitCast(a_bits)), @as(f32, @bitCast(b_bits))));
}

pub fn ceilBits(bits: u32) u32 {
    const x: f32 = @bitCast(bits);
    return @bitCast(-ff.ffloor(-x));
}

fn printF32(bits: u32) void {
    const x: f32 = @bitCast(bits);
    if (std.math.isNan(x)) {
        emit("nan", .{});
        return;
    }
    if (std.math.isInf(x)) {
        emit("{s}inf", .{if (x < 0) "-" else ""});
        return;
    }
    emit("{d}", .{x});
}

pub fn printNum(bits: u32) void {
    printF32(bits);
}

pub fn printBool(v: i32) void {
    emit("{s}", .{if (v != 0) "true" else "false"});
}

pub fn printStr(text_idx: u32) void {
    if (text_idx >= c.MAX_TEXTS) return;
    const row = c.ADDR_TEXTS + text_idx * c.TEXT_STRIDE;
    const n: usize = c.mem[row];
    const s = c.mem[row + 1 .. row + 1 + n];
    emit("{s}", .{s});
}

pub fn printNl() void {
    emit("\n", .{});
}
