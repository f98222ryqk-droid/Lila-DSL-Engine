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
const ent = @import("entity.zig");
const out_arena = @import("out_arena.zig");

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
    if (err_code == 8) emit("E_LUA_CORO_CAP:{d}:{d}: coroutine limit exceeded (16 live slots)\n", .{ err_line, err_col });
    if (err_code == 9) emit("E_LUA_CORO_BAD_HANDLE:{d}:{d}: invalid coroutine handle\n", .{ err_line, err_col });
    if (err_code == 10) emit("E_LUA_CORO_DEAD:{d}:{d}: cannot resume dead coroutine\n", .{ err_line, err_col });
    if (err_code == 11) emit("E_LUA_CORO_NESTED_YIELD:{d}:{d}: yield across a pcall boundary\n", .{ err_line, err_col });
    if (err_code == 12) emit("E_LUA_CORO_SELF_RESUME:{d}:{d}: cannot resume the running coroutine\n", .{ err_line, err_col });
    if (err_code == 13) emit("E_LUA_UNSUPPORTED_YIELD_SITE:{d}:{d}: yield is only allowed as a statement in a coroutine body\n", .{ err_line, err_col });
    if (err_code == 14) emit("E_LUA_STRING_POOL_FULL:{d}:{d}: dynamic string pool is full (960 bytes)\n", .{ err_line, err_col });
    if (err_code == 15) emit("E_LUA_STRING_TYPE:{d}:{d}: string value expected\n", .{ err_line, err_col });
    if (err_code == 16) emit("E_LUA_STRING_CHAR_RANGE:{d}:{d}: string.char value out of range\n", .{ err_line, err_col });
    if (err_code == 17) emit("E_LUA_STRING_FORMAT:{d}:{d}: unsupported string.format specifier\n", .{ err_line, err_col });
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
    if (str_key) return kk == 1 and strEqual(kv, key);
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
// Static literals stay in `__lua_strpool` (array id 0). Dynamic strings use a
// fixed 960-byte pool in the OutArena `.strings` section, starting at byte
// offset 3136 (after Slice C1's 3136-byte text rows; 3136 + 960 = 4096, the
// page already reserved by `strings.reset` on native and inside the first
// 64 KiB slab on wasm). A dynamic handle has bit 31 set and offset bits 0..30;
// the slot is [len u32][bytes...] padded to 4. The pool is bump-only (no free
// list): a string never reuses an earlier slot.
pub const STR_DYN_FLAG: u32 = 0x80000000;
pub const STR_POOL_OFF: usize = 3136;
pub const STR_POOL_CAP: u32 = 960;
pub const STR_POOL_HDR: u32 = 4;
var str_pool_used: u32 = 0;

pub fn resetStrPool() void { str_pool_used = 0; }

fn poolCell(i: u32) u32 {
    const base = c.arr_base[0];
    return c.rd32(base + i * 4);
}
fn strCount() u32 { return poolCell(0); }
fn isDynStr(h: u32) bool { return (h & STR_DYN_FLAG) != 0; }
fn dynOff(h: u32) u32 { return h & ~STR_DYN_FLAG; }
fn dynLenOff(off: u32) u32 {
    if (off > STR_POOL_CAP or off + STR_POOL_HDR > STR_POOL_CAP) return 0;
    return out_arena.readU32(.strings, STR_POOL_OFF + off);
}
pub fn strLen(idx: u32) u32 {
    if (isDynStr(idx)) {
        const len = dynLenOff(dynOff(idx));
        return if (len > STR_POOL_CAP) 0 else len;
    }
    if (idx >= strCount()) return 0;
    const a = poolCell(1 + idx);
    const b = poolCell(2 + idx);
    return if (b >= a) b - a else 0;
}
fn strByte(idx: u32, pos: u32) u8 {
    const len = strLen(idx);
    if (pos >= len) return 0;
    if (isDynStr(idx)) {
        return out_arena.readByte(.strings, STR_POOL_OFF + dynOff(idx) + STR_POOL_HDR + pos);
    }
    const n = strCount();
    if (idx >= n) return 0;
    const off = poolCell(1 + idx);
    const data_cell = 1 + n + 1;
    const base = c.arr_base[0] + data_cell * 4 + off;
    return c.mem[base + pos];
}
pub fn strCmp(a: u32, b: u32) i32 {
    const la = strLen(a);
    const lb = strLen(b);
    if (a == b) return 0;
    const n = if (la < lb) la else lb;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const ba = strByte(a, i);
        const bb = strByte(b, i);
        if (ba < bb) return -1;
        if (ba > bb) return 1;
    }
    if (la < lb) return -1;
    if (la > lb) return 1;
    return 0;
}
pub fn strEqual(a: u32, b: u32) bool { return strCmp(a, b) == 0; }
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
    if (isDynStr(idx)) {
        const len = strLen(idx);
        if (len == 0) return;
        var chunk: [64]u8 = undefined;
        var at: u32 = 0;
        while (at < len) {
            const take = @min(len - at, 64);
            out_arena.get(.strings, STR_POOL_OFF + dynOff(idx) + STR_POOL_HDR + at, chunk[0..take]) catch return;
            emit("{s}", .{chunk[0..take]});
            at += take;
        }
        return;
    }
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
    if (tag_a == 4) return if (strEqual(pay_a, pay_b)) 1 else 0;
    return if (pay_a == pay_b) 1 else 0;
}

// ---------------- D2a dynamic string pool (OutArena .strings) ----------------
fn poolFull(line: u32, col: u32) void { setError(14, 0, 0, line, col, 1); }
fn stringTypeErr(line: u32, col: u32) void { setError(15, 0, 0, line, col, 1); }

fn ensureStrPool() bool {
    if (out_arena.reservedBytes(.strings) >= STR_POOL_OFF + STR_POOL_CAP) return true;
    out_arena.reserve(.strings, STR_POOL_OFF + STR_POOL_CAP) catch return false;
    return true;
}

fn dynAllocFrom(bytes: []const u8, line: u32, col: u32) u32 {
    if (!ensureStrPool()) { poolFull(line, col); return 0; }
    const len: u32 = @intCast(bytes.len);
    if (bytes.len > STR_POOL_CAP or len > STR_POOL_CAP - STR_POOL_HDR) { poolFull(line, col); return 0; }
    const need = STR_POOL_HDR + len;
    const aligned = (need + 3) & ~@as(u32, 3);
    if (str_pool_used + aligned > STR_POOL_CAP) { poolFull(line, col); return 0; }
    const off = str_pool_used;
    out_arena.writeU32(.strings, STR_POOL_OFF + off, len) catch { poolFull(line, col); return 0; };
    if (bytes.len > 0) out_arena.put(.strings, STR_POOL_OFF + off + STR_POOL_HDR, bytes) catch { poolFull(line, col); return 0; };
    str_pool_used += aligned;
    return STR_DYN_FLAG | off;
}

fn fmtNumBuf(bits: u32, buf: []u8) []const u8 {
    const x: f32 = @bitCast(bits);
    if (std.math.isNan(x)) return "nan";
    if (std.math.isInf(x)) return if (x < 0) "-inf" else "inf";
    return std.fmt.bufPrint(buf, "{d}", .{x}) catch "?";
}

fn appendBytes(tmp: []u8, n: *u32, src: []const u8, line: u32, col: u32) bool {
    if (src.len > tmp.len or n.* + src.len > tmp.len) { poolFull(line, col); return false; }
    @memcpy(tmp[n.* .. n.* + src.len], src);
    n.* += @intCast(src.len);
    return true;
}
fn appendStrHandle(tmp: []u8, n: *u32, handle: u32, line: u32, col: u32) bool {
    const len = strLen(handle);
    if (len > tmp.len or n.* + len > tmp.len) { poolFull(line, col); return false; }
    var i: u32 = 0;
    while (i < len) : (i += 1) tmp[n.* + i] = strByte(handle, i);
    n.* += len;
    return true;
}
fn appendNum(tmp: []u8, n: *u32, bits: u32, line: u32, col: u32) bool {
    var nb: [64]u8 = undefined;
    const s = fmtNumBuf(bits, &nb);
    return appendBytes(tmp, n, s, line, col);
}

pub fn strConcat(tag_a: u32, pay_a: u32, tag_b: u32, pay_b: u32, line: u32, col: u32) u32 {
    var tmp: [STR_POOL_CAP]u8 = undefined;
    var n: u32 = 0;
    if (tag_a == 4) {
        if (!appendStrHandle(&tmp, &n, pay_a, line, col)) return 0;
    } else if (tag_a == 1) {
        if (!appendNum(&tmp, &n, pay_a, line, col)) return 0;
    } else { stringTypeErr(line, col); return 0; }
    if (tag_b == 4) {
        if (!appendStrHandle(&tmp, &n, pay_b, line, col)) return 0;
    } else if (tag_b == 1) {
        if (!appendNum(&tmp, &n, pay_b, line, col)) return 0;
    } else { stringTypeErr(line, col); return 0; }
    return dynAllocFrom(tmp[0..n], line, col);
}

pub fn strTostring(tag: u32, pay: u32, line: u32, col: u32) u32 {
    if (tag == 4) return pay;
    var tmp: [64]u8 = undefined;
    if (tag == 1) return dynAllocFrom(fmtNumBuf(pay, &tmp), line, col);
    if (tag == 0) return dynAllocFrom("nil", line, col);
    if (tag == 2) return dynAllocFrom(if (pay != 0) "true" else "false", line, col);
    stringTypeErr(line, col);
    return 0;
}

fn strMap(src: u32, up: bool, rev: bool, line: u32, col: u32) u32 {
    const len = strLen(src);
    if (len > STR_POOL_CAP - STR_POOL_HDR) { poolFull(line, col); return 0; }
    var tmp: [STR_POOL_CAP]u8 = undefined;
    var i: u32 = 0;
    while (i < len) : (i += 1) {
        var b = if (rev) strByte(src, len - 1 - i) else strByte(src, i);
        if (up and b >= 'a' and b <= 'z') b -= 32;
        if (!up and !rev and b >= 'A' and b <= 'Z') b += 32;
        tmp[i] = b;
    }
    return dynAllocFrom(tmp[0..len], line, col);
}
pub fn strUpper(src: u32, line: u32, col: u32) u32 { return strMap(src, true, false, line, col); }
pub fn strLower(src: u32, line: u32, col: u32) u32 { return strMap(src, false, false, line, col); }
pub fn strReverse(src: u32, line: u32, col: u32) u32 { return strMap(src, false, true, line, col); }

fn f32Count(bits: u32) i64 {
    const x: f32 = @bitCast(bits);
    if (std.math.isNan(x)) return 0;
    if (x <= 0) return 0;
    if (x > 1000000000.0) return 1000000000;
    return @intFromFloat(@trunc(x));
}

pub fn strRep(src: u32, count_bits: u32, line: u32, col: u32) u32 {
    const slen = strLen(src);
    const cnt = f32Count(count_bits);
    if (slen == 0 or cnt == 0) return dynAllocFrom("", line, col);
    const total: u64 = @as(u64, slen) * @as(u64, @intCast(cnt));
    if (total > STR_POOL_CAP - STR_POOL_HDR) { poolFull(line, col); return 0; }
    var tmp: [STR_POOL_CAP]u8 = undefined;
    var n: u32 = 0;
    var k: i64 = 0;
    while (k < cnt) : (k += 1) {
        var i: u32 = 0;
        while (i < slen) : (i += 1) tmp[n + i] = strByte(src, i);
        n += slen;
    }
    return dynAllocFrom(tmp[0..n], line, col);
}

pub fn strSub(src: u32, i_bits: u32, j_bits: u32, has_j: u32, line: u32, col: u32) u32 {
    const len: i64 = @intCast(strLen(src));
    const fi: f32 = @bitCast(i_bits);
    const ii: i64 = if (std.math.isNan(fi)) 1 else @intFromFloat(@trunc(@max(@min(fi, 1000000000.0), -1000000000.0)));
    var si: i64 = if (ii < 0) len + ii + 1 else ii;
    if (si < 1) si = 1;
    var sj: i64 = len;
    if (has_j != 0) {
        const fj: f32 = @bitCast(j_bits);
        const jj: i64 = if (std.math.isNan(fj)) len else @intFromFloat(@trunc(@max(@min(fj, 1000000000.0), -1000000000.0)));
        sj = if (jj < 0) len + jj + 1 else jj;
    }
    if (sj > len) sj = len;
    if (si > sj or si > len) return dynAllocFrom("", line, col);
    const start: u32 = @intCast(si - 1);
    const count: u32 = @intCast(sj - si + 1);
    var tmp: [STR_POOL_CAP]u8 = undefined;
    var i: u32 = 0;
    while (i < count) : (i += 1) tmp[i] = strByte(src, start + i);
    return dynAllocFrom(tmp[0..count], line, col);
}

pub fn strByteAt(src: u32, idx_bits: u32, has_idx: u32, line: u32, col: u32) f32 {
    _ = line;
    _ = col;
    const len: i64 = @intCast(strLen(src));
    var idx: i64 = 1;
    if (has_idx != 0) {
        const fx: f32 = @bitCast(idx_bits);
        idx = if (std.math.isNan(fx)) 1 else @intFromFloat(@trunc(@max(@min(fx, 1000000000.0), -1000000000.0)));
    }
    if (idx < 0) idx = len + idx + 1;
    if (idx < 1 or idx > len) return 0.0;
    return @floatFromInt(strByte(src, @intCast(idx - 1)));
}

pub fn strChar4(v0: u32, v1: u32, v2: u32, v3: u32, count_bits: u32, line: u32, col: u32) u32 {
    const vals = [4]u32{ v0, v1, v2, v3 };
    const cnt: u32 = @intCast(@min(f32Count(count_bits), 4));
    var tmp: [4]u8 = undefined;
    var i: u32 = 0;
    while (i < cnt) : (i += 1) {
        const x: f32 = @bitCast(vals[i]);
        const t = @trunc(x);
        if (std.math.isNan(x) or x != t or t < 0.0 or t > 255.0) { setError(16, 0, 0, line, col, 1); return 0; }
        tmp[i] = @intFromFloat(t);
    }
    return dynAllocFrom(tmp[0..cnt], line, col);
}

fn appendValForFmt(tmp: []u8, n: *u32, tag: u32, pay: u32, line: u32, col: u32) bool {
    if (tag == 4) return appendStrHandle(tmp, n, pay, line, col);
    if (tag == 1) return appendNum(tmp, n, pay, line, col);
    if (tag == 0) return appendBytes(tmp, n, "nil", line, col);
    if (tag == 2) return appendBytes(tmp, n, if (pay != 0) "true" else "false", line, col);
    stringTypeErr(line, col);
    return false;
}

pub fn strFormat3(fmt_pay: u32, t0: u32, p0: u32, t1: u32, p1: u32, t2: u32, p2: u32, line: u32, col: u32) u32 {
    const tags = [3]u32{ t0, t1, t2 };
    const pays = [3]u32{ p0, p1, p2 };
    const flen = strLen(fmt_pay);
    var tmp: [STR_POOL_CAP]u8 = undefined;
    var n: u32 = 0;
    var ai: u32 = 0;
    var i: u32 = 0;
    while (i < flen) {
        const c0 = strByte(fmt_pay, i);
        if (c0 != '%') {
            if (!appendBytes(&tmp, &n, &[_]u8{c0}, line, col)) return 0;
            i += 1;
            continue;
        }
        if (i + 1 >= flen) { setError(17, 0, 0, line, col, 1); return 0; }
        const spec = strByte(fmt_pay, i + 1);
        i += 2;
        if (spec == '%') {
            if (!appendBytes(&tmp, &n, "%", line, col)) return 0;
            continue;
        }
        if (ai >= 3) { setError(17, 0, 0, line, col, 1); return 0; }
        const tag = tags[ai]; const pay = pays[ai]; ai += 1;
        if (spec == 's') {
            if (!appendValForFmt(&tmp, &n, tag, pay, line, col)) return 0;
        } else if (spec == 'd' or spec == 'i') {
            if (tag != 1) { stringTypeErr(line, col); return 0; }
            const x: f32 = @bitCast(pay);
            const iv: i64 = if (std.math.isNan(x)) 0 else @intFromFloat(@trunc(@max(@min(x, 1e15), -1e15)));
            var nb: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&nb, "{d}", .{iv}) catch "?";
            if (!appendBytes(&tmp, &n, s, line, col)) return 0;
        } else if (spec == 'f') {
            if (tag != 1) { stringTypeErr(line, col); return 0; }
            const x: f32 = @bitCast(pay);
            var nb: [64]u8 = undefined;
            const s = std.fmt.bufPrint(&nb, "{d:.6}", .{x}) catch "?";
            if (!appendBytes(&tmp, &n, s, line, col)) return 0;
        } else {
            setError(17, 0, 0, line, col, 1);
            return 0;
        }
    }
    return dynAllocFrom(tmp[0..n], line, col);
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

// ---------------- Slice 15f: coroutine static frames (outside c.mem) ---------------- //
// Each coroutine owns one fixed static frame outside c.mem. The frame holds
// the saved VM locals plus the body's compiled SSA register region, copied out
// of __ssa_regs when the body yields. The region is zeroed while suspended, so
// coroutine internals are never part of the state hash. There is no allocator,
// no dynamic stack, and no coroutine GC (slots stay occupied after close/dead).
pub const MAX_COROS: u32 = 16;
pub const MAX_CORO_FRAME: u32 = 1024;
pub const MAX_CORO_ARGS: u32 = 16;
pub const CORO_FREE: u8 = 0;
pub const CORO_SUSPENDED: u8 = 1;
pub const CORO_RUNNING: u8 = 2;
pub const CORO_NORMAL: u8 = 3;
pub const CORO_DEAD: u8 = 4;

pub var coro_state: [MAX_COROS]u8 = [_]u8{0} ** MAX_COROS;
pub var coro_started: [MAX_COROS]bool = [_]bool{false} ** MAX_COROS;
pub var coro_fn: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_frame_size: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_nparams: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_ret_count: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_ret_mode: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_base: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_pc: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_locals: [MAX_COROS][32]i32 = [_][32]i32{[_]i32{0} ** 32} ** MAX_COROS;
pub var coro_spill: [MAX_COROS][MAX_CORO_FRAME]i32 = [_][MAX_CORO_FRAME]i32{[_]i32{0} ** MAX_CORO_FRAME} ** MAX_COROS;
pub var coro_arg_tag: [MAX_COROS][MAX_CORO_ARGS]u32 = [_][MAX_CORO_ARGS]u32{[_]u32{0} ** MAX_CORO_ARGS} ** MAX_COROS;
pub var coro_arg_pay: [MAX_COROS][MAX_CORO_ARGS]u32 = [_][MAX_CORO_ARGS]u32{[_]u32{0} ** MAX_CORO_ARGS} ** MAX_COROS;
pub var coro_arg_len: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_pcall_depth: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_stack: [MAX_COROS]u32 = [_]u32{0} ** MAX_COROS;
pub var coro_stack_len: u32 = 0;
pub var coro_status_idx: [4]u32 = [_]u32{0} ** 4;
var coro_regs_arr: i32 = -1;
var coro_tf_fp: i32 = -1;
var coro_yield_pending: bool = false;

pub fn coroSetRegs(arr: i32, tf_fp: i32) void {
    coro_regs_arr = arr;
    coro_tf_fp = tf_fp;
    coro_state = [_]u8{0} ** MAX_COROS;
    coro_started = [_]bool{false} ** MAX_COROS;
    coro_stack_len = 0;
    coro_yield_pending = false;
    var s: u32 = 0;
    while (s < MAX_COROS) : (s += 1) {
        coro_arg_len[s] = 0;
        coro_pcall_depth[s] = 0;
    }
}
pub fn coroSetKeys(susp: u32, running: u32, normal: u32, dead: u32) void {
    coro_status_idx = .{ susp, running, normal, dead };
}
pub fn coroYieldPending() bool { return coro_yield_pending; }
pub fn coroSetYieldPending(v: bool) void { coro_yield_pending = v; }
pub fn resDropFirst() void {
    if (res_len == 0) return;
    var i: u32 = 0;
    while (i + 1 < res_len) : (i += 1) {
        res_tags[i] = res_tags[i + 1];
        res_pays[i] = res_pays[i + 1];
    }
    res_len -= 1;
}

fn coroRegRead(base: u32, i: u32) u32 {
    if (coro_regs_arr < 0) return 0;
    const id: u32 = @intCast(coro_regs_arr);
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return 0;
    const idx = c.arrIndex(id, @intCast(base + i));
    return c.rd32(c.garrElem(id, idx));
}
fn coroRegWrite(base: u32, i: u32, v: u32) void {
    if (coro_regs_arr < 0) return;
    const id: u32 = @intCast(coro_regs_arr);
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return;
    const idx = c.arrIndex(id, @intCast(base + i));
    c.wr32(c.garrElem(id, idx), v);
}
pub fn coroReadFp() u32 {
    if (coro_tf_fp < 0) return 0;
    return @bitCast(ent.globalLoad(@intCast(coro_tf_fp)));
}
pub fn coroWriteFp(v: u32) void {
    if (coro_tf_fp < 0) return;
    ent.globalStore(@intCast(coro_tf_fp), @bitCast(v));
}

pub fn coroAlloc(fn_idx: u32, frame_size: u32, nparams: u32, ret_count: u32, ret_mode: u32, line: u32, col: u32) u32 {
    var s: u32 = 0;
    while (s < MAX_COROS) : (s += 1) {
        if (coro_state[s] == CORO_FREE) {
            coro_state[s] = CORO_SUSPENDED;
            coro_started[s] = false;
            coro_fn[s] = fn_idx;
            coro_frame_size[s] = @min(frame_size, MAX_CORO_FRAME);
            coro_nparams[s] = nparams;
            coro_ret_count[s] = ret_count;
            coro_ret_mode[s] = ret_mode;
            coro_base[s] = 0;
            coro_pc[s] = 0;
            coro_arg_len[s] = 0;
            coro_pcall_depth[s] = 0;
            return s + 1;
        }
    }
    setError(8, 0, 0, line, col, 1);
    return 0;
}

pub fn coroLookup(tag: u32, pay: u32) ?u32 {
    if (tag != 1) return null;
    const x: f32 = @bitCast(pay);
    const t = @trunc(x);
    if (x != t or x < 1.0 or x > @as(f32, @floatFromInt(MAX_COROS))) return null;
    const s: u32 = @intFromFloat(x - 1.0);
    if (s >= MAX_COROS or coro_state[s] == CORO_FREE) return null;
    return s;
}

pub fn coroSpillOut(slot: u32, base: u32, fs_in: u32) void {
    const fs = @min(fs_in, MAX_CORO_FRAME);
    var i: u32 = 0;
    while (i < fs) : (i += 1) {
        coro_spill[slot][i] = @bitCast(coroRegRead(base, i));
        coroRegWrite(base, i, 0);
    }
}
pub fn coroSpillIn(slot: u32, base: u32, fs_in: u32) void {
    const fs = @min(fs_in, MAX_CORO_FRAME);
    var i: u32 = 0;
    while (i < fs) : (i += 1) {
        coroRegWrite(base, i, @bitCast(coro_spill[slot][i]));
    }
}
pub fn coroZeroRegion(base: u32, fs_in: u32) void {
    const fs = @min(fs_in, MAX_CORO_FRAME);
    var i: u32 = 0;
    while (i < fs) : (i += 1) coroRegWrite(base, i, 0);
}
pub fn coroActiveSlot() ?u32 {
    if (coro_stack_len == 0) return null;
    return coro_stack[coro_stack_len - 1];
}
pub fn coroPcallEnter() void {
    if (coroActiveSlot()) |s| coro_pcall_depth[s] += 1;
}
pub fn coroPcallLeave() void {
    if (coroActiveSlot()) |s| if (coro_pcall_depth[s] > 0) { coro_pcall_depth[s] -= 1; };
}
pub fn coroActivePcallDepth() u32 {
    if (coroActiveSlot()) |s| return coro_pcall_depth[s];
    return 0;
}
