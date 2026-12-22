//! lua_rt.zig — Slice 15b Lua runtime bridge (only linked when LUA is true).
//!
//! Tagged Lua value words: tag 0 = nil (no payload), 1 = number (f32 bits),
//! 2 = boolean, 3 = table handle, 4 = interned string pool index, 5 = function.
//! Tables are generational SimArena handles with [key_kind,key,val,val_tag]
//! 16-byte entries; key_kind/key/val keep offsets 0/4/8. String literals live
//! in the baked cold-data pool array (`__lua_strpool`, array id 0).

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core.zig");
const sa = @import("sim_arena.zig");
const ff = @import("ffast.zig");

const HEADER: u32 = 16;
const ENTRY: u32 = 16;
pub const TABLE_BYTES: u32 = 4096;
pub const TABLE_CAP: u32 = (TABLE_BYTES - HEADER) / ENTRY;

fn emit(comptime fmt: []const u8, args: anytype) void {
    if (comptime builtin.os.tag == .freestanding) return;
    std.debug.print(fmt, args);
}

pub fn runtimeErrorIndexNil() void {
    emit("E_LUA_RUNTIME_INDEX_NIL: attempt to index a nil value\n", .{});
}
pub fn runtimeErrorIndexNonTable() void {
    emit("E_LUA_RUNTIME_INDEX_NON_TABLE: attempt to index a non-table value\n", .{});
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

fn recomputeLen(h: u32, count: u32) void {
    var len: u32 = 0;
    var i: u32 = 0;
    while (i < count and i < TABLE_CAP) : (i += 1) {
        const off = HEADER + i * ENTRY;
        if (rd(h, off) != 0) continue;
        const kb: u32 = rd(h, off + 4);
        const k: f32 = @bitCast(kb);
        const t = @trunc(k);
        if (k == t and k >= 1.0 and k <= 4096.0) {
            const ku: u32 = @intFromFloat(k);
            if (ku > len) len = ku;
        }
    }
    wr(h, 0, len);
}

pub fn tableSetTag(h_in: u32, str_key: bool, key_bits: u32, val_tag: u32, val_bits: u32) void {
    if (!sa.handleValid(h_in)) return;
    const count = rd(h_in, 4);
    var i: u32 = 0;
    while (i < count and i < TABLE_CAP) : (i += 1) {
        if (keyMatch(h_in, i, str_key, key_bits)) {
            if (val_tag == 0) {
                // Lua semantics: t[k] = nil removes the entry (and frees it).
                var j: u32 = i;
                while (j + 1 < count) : (j += 1) {
                    const src = HEADER + (j + 1) * ENTRY;
                    const dst = HEADER + j * ENTRY;
                    wr(h_in, dst + 0, rd(h_in, src + 0));
                    wr(h_in, dst + 4, rd(h_in, src + 4));
                    wr(h_in, dst + 8, rd(h_in, src + 8));
                    wr(h_in, dst + 12, rd(h_in, src + 12));
                }
                const last = HEADER + (count - 1) * ENTRY;
                wr(h_in, last + 0, 0);
                wr(h_in, last + 4, 0);
                wr(h_in, last + 8, 0);
                wr(h_in, last + 12, 0);
                wr(h_in, 4, count - 1);
                recomputeLen(h_in, count - 1);
                return;
            }
            wr(h_in, HEADER + i * ENTRY + 8, val_bits);
            wr(h_in, HEADER + i * ENTRY + 12, val_tag);
            return;
        }
    }
    if (val_tag == 0) return;
    if (count >= TABLE_CAP) return;
    const off = HEADER + count * ENTRY;
    wr(h_in, off, if (str_key) 1 else 0);
    wr(h_in, off + 4, if (str_key) key_bits else @as(u32, @bitCast(key_bits)));
    wr(h_in, off + 8, val_bits);
    wr(h_in, off + 12, val_tag);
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

pub fn tableGetPay(h_in: u32, str_key: bool, key_bits: u32) u32 {
    if (!sa.handleValid(h_in)) return 0;
    const count = rd(h_in, 4);
    var i: u32 = 0;
    while (i < count and i < TABLE_CAP) : (i += 1) {
        if (keyMatch(h_in, i, str_key, key_bits)) return rd(h_in, HEADER + i * ENTRY + 8);
    }
    return 0;
}

pub fn tableGetTag(h_in: u32, str_key: bool, key_bits: u32) u32 {
    if (!sa.handleValid(h_in)) return 0;
    const count = rd(h_in, 4);
    var i: u32 = 0;
    while (i < count and i < TABLE_CAP) : (i += 1) {
        if (keyMatch(h_in, i, str_key, key_bits)) return rd(h_in, HEADER + i * ENTRY + 12);
    }
    return 0;
}

pub fn tableGet(h_in: u32, str_key: bool, key_bits: u32) u32 {
    return tableGetPay(h_in, str_key, key_bits);
}

pub fn tableSet(h_in: u32, str_key: bool, key_bits: u32, val_bits: u32) void {
    tableSetTag(h_in, str_key, key_bits, 1, val_bits);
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

// ---------------- interned string pool (baked global array id 0) ----------------
fn poolCell(i: u32) u32 {
    const base = c.arr_base[0];
    return c.rd32(base + i * 4);
}
fn strCount() u32 { return poolCell(0); }
pub fn strLen(idx: u32) u32 {
    if (idx >= strCount()) return 0;
    const a = poolCell(1 + idx);
    const b = poolCell(2 + idx);
    return if (b >= a) b - a else 0;
}
pub fn strCmp(a: u32, b: u32) i32 {
    if (a < b) return -1;
    if (a > b) return 1;
    return 0;
}
pub fn strIndexCmp(tag_a: u32, pay_a: u32, tag_b: u32, pay_b: u32) i32 {
    if (tag_a == 4 and tag_b == 4) return strCmp(pay_a, pay_b);
    if (tag_a == 1 and tag_b == 1) {
        const a: f32 = @bitCast(pay_a);
        const b: f32 = @bitCast(pay_b);
        if (a < b) return -1;
        if (a > b) return 1;
        return 0;
    }
    if (tag_a < tag_b) return -1;
    if (tag_a > tag_b) return 1;
    return 0;
}
fn printStrIndex(idx: u32) void {
    const n = strCount();
    if (idx >= n) return;
    const off = poolCell(1 + idx);
    const len = strLen(idx);
    const data_cell = 1 + n + 1;
    const base = c.arr_base[0] + data_cell * 4 + off;
    const s = c.mem[base .. base + len];
    emit("{s}", .{s});
}
pub fn typeIndex(tag: u32) u32 {
    return switch (tag) {
        0 => 0, // nil
        1 => 1, // number
        2 => 5, // boolean
        3 => 3, // table
        4 => 2, // string
        5 => 4, // function
        else => 0,
    };
}
pub fn valEq(tag_a: u32, pay_a: u32, tag_b: u32, pay_b: u32) u32 {
    if (tag_a != tag_b) return 0;
    if (tag_a == 0) return 1;
    return if (pay_a == pay_b) 1 else 0;
}
pub fn truthy(tag: u32, pay: u32) u32 {
    if (tag == 0) return 0;
    if (tag == 2) return if (pay == 0) 0 else 1;
    return 1;
}

pub fn floorBits(bits: u32) u32 { return @bitCast(ff.ffloor(@as(f32, @bitCast(bits)))); }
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
pub fn sqrtBits(bits: u32) u32 { return ff.sqrt(bits); }
pub fn sinBits(bits: u32) u32 { return ff.sin32(bits); }
pub fn cosBits(bits: u32) u32 { return ff.cos32(bits); }
pub fn powBits(a_bits: u32, b_bits: u32) u32 { return ff.pow32(a_bits, b_bits); }
pub fn absBits(bits: u32) u32 { return @bitCast(ff.fabs32(@as(f32, @bitCast(bits)))); }
pub fn minBits(a_bits: u32, b_bits: u32) u32 { return @bitCast(ff.fmin(@as(f32, @bitCast(a_bits)), @as(f32, @bitCast(b_bits)))); }
pub fn maxBits(a_bits: u32, b_bits: u32) u32 { return @bitCast(ff.fmax(@as(f32, @bitCast(a_bits)), @as(f32, @bitCast(b_bits)))); }
pub fn ceilBits(bits: u32) u32 {
    const x: f32 = @bitCast(bits);
    return @bitCast(-ff.ffloor(-x));
}

fn printF32(bits: u32) void {
    const x: f32 = @bitCast(bits);
    if (std.math.isNan(x)) { emit("nan", .{}); return; }
    if (std.math.isInf(x)) { emit("{s}inf", .{if (x < 0) "-" else ""}); return; }
    emit("{d}", .{x});
}
pub fn printNum(bits: u32) void { printF32(bits); }
pub fn printBool(v: i32) void { emit("{s}", .{if (v != 0) "true" else "false"}); }
pub fn printStr(text_idx: u32) void { printStrIndex(text_idx); }
pub fn printNl() void { emit("\n", .{}); }
pub fn printValue(tag: u32, pay: u32) void {
    switch (tag) {
        0 => emit("nil", .{}),
        1 => printNum(pay),
        2 => printBool(@intCast(pay)),
        3 => emit("table", .{}),
        4 => printStrIndex(pay),
        5 => emit("function", .{}),
        else => emit("nil", .{}),
    }
}
