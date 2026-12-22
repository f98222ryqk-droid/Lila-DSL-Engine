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

// ---------------- Slice 15c: errors, protected calls, multi-result buffer ----------------
pub const MAX_RESULTS: u32 = 16;
var res_tags: [MAX_RESULTS]u32 = [_]u32{0} ** MAX_RESULTS;
var res_pays: [MAX_RESULTS]u32 = [_]u32{0} ** MAX_RESULTS;
var res_len: u32 = 0;

pub fn resReset() void { res_len = 0; }
pub fn resPush(tag: u32, pay: u32) void {
    if (res_len < MAX_RESULTS) {
        res_tags[res_len] = tag;
        res_pays[res_len] = pay;
        res_len += 1;
    }
}
pub fn resPrepend(tag: u32, pay: u32) void {
    const n = if (res_len < MAX_RESULTS) res_len else MAX_RESULTS - 1;
    var i: u32 = n;
    while (i > 0) : (i -= 1) {
        res_tags[i] = res_tags[i - 1];
        res_pays[i] = res_pays[i - 1];
    }
    res_tags[0] = tag;
    res_pays[0] = pay;
    res_len = n + 1;
}
pub fn resPad(want: u32) void {
    const w = if (want > MAX_RESULTS) MAX_RESULTS else want;
    while (res_len < w) : (res_len += 1) {
        res_tags[res_len] = 0;
        res_pays[res_len] = 0;
    }
    if (res_len > w) res_len = w;
}
pub fn resGetTag(i: u32) u32 { return if (i < res_len and i < MAX_RESULTS) res_tags[i] else 0; }
pub fn resGetPay(i: u32) u32 { return if (i < res_len and i < MAX_RESULTS) res_pays[i] else 0; }

var err_active: bool = false;
var err_tag: u32 = 0;
var err_pay: u32 = 0;
var err_line: u32 = 0;
var err_col: u32 = 0;
var err_code: u32 = 0;
var err_level: i32 = 1;

// ---------------- Slice 15e: metatable link table (hashed __ssa_regs tail) ---------------- //
// Links live in the reserved tail of the existing hidden global array
// `__ssa_regs` (hashed c.mem, cells 16000..16383), not in OutArena table
// payloads.  Each occupied slot is [table_handle+1, metatable_handle];
// zero in both cells means free.  The tail is zero in every 15a/15b/15c
// fixture, so every existing pinned hash stays identical.
const MT_BASE: u32 = 16000;
const MT_SLOTS: u32 = 192;
const MT_NONE: u32 = 0xFFFFFFFF;
var mt_regs_arr: i32 = -1;
var mt_key_index: u32 = 0;
var mt_key_newindex: u32 = 0;

pub fn mtSetRegs(arr: i32) void { mt_regs_arr = arr; }
pub fn mtSetKeys(index_idx: u32, newindex_idx: u32) void {
    mt_key_index = index_idx;
    mt_key_newindex = newindex_idx;
}
pub fn mtKeyIndex() u32 { return mt_key_index; }
pub fn mtKeyNewindex() u32 { return mt_key_newindex; }

fn mtRead(i: u32) u32 {
    if (mt_regs_arr < 0) return 0;
    const id: u32 = @intCast(mt_regs_arr);
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return 0;
    const idx = c.arrIndex(id, @intCast(MT_BASE + i));
    return c.rd32(c.garrElem(id, idx));
}
fn mtWrite(i: u32, v: u32) void {
    if (mt_regs_arr < 0) return;
    const id: u32 = @intCast(mt_regs_arr);
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return;
    const idx = c.arrIndex(id, @intCast(MT_BASE + i));
    c.wr32(c.garrElem(id, idx), v);
}

pub fn mtLinkGet(h: u32) u32 {
    var s: u32 = 0;
    while (s < MT_SLOTS) : (s += 1) {
        const enc = mtRead(s * 2);
        if (enc == 0) continue;
        if (enc -% 1 == h) return mtRead(s * 2 + 1);
    }
    return MT_NONE;
}

pub fn mtLinkSet(h: u32, mt: u32) void {
    var free_slot: u32 = MT_SLOTS;
    var s: u32 = 0;
    while (s < MT_SLOTS) : (s += 1) {
        const enc = mtRead(s * 2);
        if (enc == h +% 1) {
            if (mt == MT_NONE) {
                mtWrite(s * 2, 0);
                mtWrite(s * 2 + 1, 0);
            } else {
                mtWrite(s * 2 + 1, mt);
            }
            return;
        }
        if (enc == 0 and free_slot == MT_SLOTS) free_slot = s;
    }
    if (mt == MT_NONE or free_slot == MT_SLOTS) return;
    mtWrite(free_slot * 2, h +% 1);
    mtWrite(free_slot * 2 + 1, mt);
}

pub fn clearError() void { err_active = false; }
pub fn errorActive() bool { return err_active; }
pub fn setError(code: u32, tag_in: u32, pay: u32, line: u32, col: u32, level: i32) void {
    const tag = if (tag_in == 0 or tag_in == 1 or tag_in == 3 or tag_in == 4) tag_in else 0;
    err_active = true;
    err_code = code;
    err_tag = tag;
    err_pay = pay;
    err_line = line;
    err_col = col;
    err_level = level;
}
pub fn errTag() u32 { return err_tag; }
pub fn errPay() u32 { return err_pay; }
pub fn errLine() u32 { return err_line; }
pub fn errCol() u32 { return err_col; }
pub fn errCode() u32 { return err_code; }
pub fn errLevel() i32 { return err_level; }
pub fn printErrorValue() void { printValue(err_tag, err_pay); }
pub fn printUncaughtError() void {
    emit("E_LUA_RUNTIME_ERROR:{d}:{d}: ", .{ err_line, err_col });
    printErrorValue();
    emit("\n", .{});
    if (err_code == 1) runtimeErrorIndexNil();
    if (err_code == 2) runtimeErrorIndexNonTable();
    if (err_code == 3) emit("E_LUA_RUNTIME_CALL_NON_FUNCTION: attempt to call a non-function value\n", .{});
    if (err_code == 4) emit("E_LUA_MT_BAD_TABLE:{d}:{d}: table expected\n", .{ err_line, err_col });
    if (err_code == 5) emit("E_LUA_MT_BAD_VALUE:{d}:{d}: bad metatable value\n", .{ err_line, err_col });
    if (err_code == 6) emit("E_LUA_MT_NOT_TABLE:{d}:{d}: attempt to index a non-table value\n", .{ err_line, err_col });
    if (err_code == 7) emit("E_LUA_MT_DEPTH:{d}:{d}: metatable chain exceeds depth 8\n", .{ err_line, err_col });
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
