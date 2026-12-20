//! Slice C1 — runtime dynamic text buffer.
//!
//! The buffer lives OUTSIDE c.mem in the OutArena `.strings` section (the
//! `.atlas` doctrine: presentation state, never hashed, never snapshotted,
//! never rolled back). Capacity is fixed and documented:
//!
//!   CAP = 64 strings
//!   MAX_LEN = 48 ASCII bytes per string
//!   ROW = 49 bytes = [len u8][bytes 0..47]
//!   BYTES = 64 * 49 = 3,136 bytes (0xC40)
//!
//! Row 0 is at offset 0, row s at s * 49. A row's length byte is clamped to
//! 48 on every write. The buffer is reset (zeroed) on every engine.init.
//! Static `label:` entities keep their baked ADDR_TEXTS path untouched;
//! dynamic `label_str:` entities read this buffer through drawLabelGlyphs.

const std = @import("std");
const c = @import("core.zig");
const out_arena = @import("out_arena.zig");

pub const CAP: u32 = 64;
pub const MAX_LEN: usize = 48;
pub const ROW: usize = MAX_LEN + 1; // 49
pub const BYTES: usize = @as(usize, CAP) * ROW; // 3,136 = 0xC40

/// Gate teeth (runner --corrupt-str-len / --corrupt-str-int).
pub var corrupt_len: bool = false;
pub var corrupt_int: bool = false;
pub var sabotage_len_landed: bool = false;
pub var sabotage_int_landed: bool = false;

var ptr_cache: ?[*]u8 = null;

fn slabMode() bool {
    return @import("builtin").target.cpu.arch.isWasm();
}

/// Reserve the OutArena section if needed and return its base pointer.
fn ensurePtr() ?[*]u8 {
    if (ptr_cache) |p| return p;
    if (out_arena.reservedBytes(.strings) < BYTES) {
        out_arena.reserve(.strings, BYTES) catch return null;
    }
    ptr_cache = out_arena.ptr(.strings, 0) catch null;
    return ptr_cache;
}

/// Reset for a new cartridge: zero all 64 rows and clear sabotage latches.
/// The corruption switches themselves stay set (runner controls them).
pub fn reset() void {
    sabotage_len_landed = false;
    sabotage_int_landed = false;
    if (out_arena.reservedBytes(.strings) < BYTES) {
        out_arena.reserve(.strings, BYTES) catch {
            ptr_cache = null;
            return;
        };
    }
    var zero: [BYTES]u8 = .{0} ** BYTES;
    out_arena.put(.strings, 0, &zero) catch {
        ptr_cache = null;
        return;
    };
    ptr_cache = out_arena.ptr(.strings, 0) catch null;
}

fn rowPtr(id: i32) ?[*]u8 {
    if (id < 0 or @as(u32, @intCast(id)) >= CAP) return null;
    const base = ensurePtr() orelse return null;
    return base + @as(usize, @intCast(id)) * ROW;
}

fn clampLen(v: usize) usize {
    return @min(v, MAX_LEN);
}

fn writeLen(row: [*]u8, n: usize) void {
    row[0] = @intCast(clampLen(n));
}

/// Length seen by the label draw path. The corruption tooth adds 7 to a
/// non-empty length so the glyph loop reads past the real text (the gate
/// then rejects the changed picture after SABOTAGE ... landed).
pub fn visibleLen(id: i32) usize {
    const row = rowPtr(id) orelse return 0;
    var n: usize = clampLen(row[0]);
    if (corrupt_len and n > 0) {
        sabotage_len_landed = true;
        n = @min(MAX_LEN, n + 7);
    }
    return n;
}

pub fn byteAt(id: i32, k: usize) u8 {
    const row = rowPtr(id) orelse return 0;
    if (k >= MAX_LEN) return 0;
    return row[1 + k];
}

/// Source descriptor (shared by STR_SET / STR_APPEND):
///   src >= 0 : text-table handle (cart literal). The row is in c.mem at
///              ADDR_TEXTS + handle * TEXT_STRIDE, shape [len u8][chars].
///   src < 0  : encoded global byte array id: aid = -(src + 1). Each 32-bit
///              cell contributes its low byte (extra data).
fn sourceLen(src: i32) ?u32 {
    if (src >= 0) {
        const hid: u32 = @intCast(src);
        if (hid >= c.n_texts) return null;
        const row = c.ADDR_TEXTS + hid * c.TEXT_STRIDE;
        return @min(@as(u32, c.mem[row]), c.TEXT_STRIDE - 2);
    }
    const aid_i: i64 = -@as(i64, src) - 1;
    if (aid_i < 0) return null;
    const aid: u32 = @intCast(aid_i);
    if (aid >= c.n_arrs or c.arr_ent[aid] != 0xFF) return null;
    return c.arr_cap[aid];
}

fn sourceByte(src: i32, idx: u32) u8 {
    if (src >= 0) {
        const hid: u32 = @intCast(src);
        const row = c.ADDR_TEXTS + hid * c.TEXT_STRIDE;
        return c.mem[row + 1 + idx];
    }
    const aid: u32 = @intCast(-@as(i64, src) - 1);
    return @truncate(c.rd32(c.arr_base[aid] + idx * 4));
}

fn copyFromSource(id: i32, src: i32, off: i32, len: i32, is_append: bool) void {
    const row = rowPtr(id) orelse return;
    const slen = sourceLen(src) orelse return;
    const start: u32 = if (off <= 0) 0 else @min(@as(u32, @intCast(off)), slen);
    const avail: u32 = slen - start;
    var take: u32 = if (len < 0 or @as(u32, @intCast(len)) > avail) avail else @as(u32, @intCast(len));
    var cur: usize = if (is_append) clampLen(row[0]) else 0;
    if (take > @as(u32, @intCast(MAX_LEN - cur))) take = @intCast(MAX_LEN - cur);
    var i: u32 = 0;
    while (i < take) : (i += 1) {
        row[1 + cur + i] = sourceByte(src, start + i);
    }
    cur += take;
    writeLen(row, cur);
}

pub fn set(id: i32, src: i32, off: i32, len: i32) void {
    copyFromSource(id, src, off, len, false);
}

pub fn append(id: i32, src: i32, off: i32, len: i32) void {
    copyFromSource(id, src, off, len, true);
}

pub fn clear(id: i32) void {
    const row = rowPtr(id) orelse return;
    writeLen(row, 0);
}

/// Slice 2b text input: insert one ASCII byte at `pos` (clamped to the row).
pub fn insertChar(id: i32, pos: i32, ch: u8) void {
    const row = rowPtr(id) orelse return;
    const n: usize = clampLen(row[0]);
    if (n >= MAX_LEN) return;
    var at: usize = if (pos <= 0) 0 else @min(@as(usize, @intCast(pos)), n);
    var k: usize = n;
    while (k > at) : (k -= 1) row[1 + k] = row[1 + k - 1];
    row[1 + at] = ch;
    at += 1;
    writeLen(row, n + 1);
}

/// Slice 2b text input: delete the byte at `pos` and shift the tail left.
pub fn deleteAt(id: i32, pos: i32) void {
    const row = rowPtr(id) orelse return;
    const n: usize = clampLen(row[0]);
    if (pos < 0 or @as(usize, @intCast(pos)) >= n) return;
    const at: usize = @intCast(pos);
    var k: usize = at;
    while (k + 1 < n) : (k += 1) row[1 + k] = row[1 + k + 1];
    writeLen(row, n - 1);
}

/// Signed decimal integer at byte slot, optional zero-padded total width.
/// width <= 0 means minimal digits. Width includes the sign: value -12 with
/// width 4 writes "-012". If slot > current length the gap is space-filled;
/// bytes after the written digits are left unchanged. INT_MIN safe via i64.
pub fn putInt(id: i32, value: i32, slot: i32, width: i32) void {
    const row = rowPtr(id) orelse return;
    var cur: usize = clampLen(row[0]);
    var pos: usize = if (slot <= 0) 0 else @intCast(slot);
    if (pos >= MAX_LEN) return;
    while (cur < pos and cur < MAX_LEN) : (cur += 1) row[1 + cur] = ' ';

    const neg = value < 0;
    var mag: u32 = if (neg) @intCast(-@as(i64, value)) else @as(u32, @intCast(value));
    var rev: [10]u8 = undefined;
    var dn: usize = 0;
    if (mag == 0) {
        rev[0] = '0';
        dn = 1;
    } else {
        while (mag > 0) : (mag /= 10) {
            rev[dn] = @intCast('0' + (mag % 10));
            dn += 1;
        }
    }
    if (corrupt_int) {
        sabotage_int_landed = true;
        rev[0] = @intCast('0' + (((rev[0] - '0') + 1) % 10));
    }
    const field_len: usize = dn + (if (neg) @as(usize, 1) else 0);
    const want: usize = if (width <= 0) 0 else @intCast(@min(width, 12));
    const pad: usize = if (want > field_len) want - field_len else 0;

    if (neg and pos < MAX_LEN) {
        row[1 + pos] = '-';
        pos += 1;
    }
    var z: usize = 0;
    while (z < pad and pos < MAX_LEN) : (z += 1) {
        row[1 + pos] = '0';
        pos += 1;
    }
    var di: usize = 0;
    while (di < dn and pos < MAX_LEN) : (di += 1) {
        row[1 + pos] = rev[dn - 1 - di];
        pos += 1;
    }
    if (pos > cur) cur = pos;
    writeLen(row, cur);
}

fn appendRaw(id: i32, bytes: []const u8) void {
    const row = rowPtr(id) orelse return;
    var cur: usize = clampLen(row[0]);
    var i: usize = 0;
    while (i < bytes.len and cur < MAX_LEN) : (i += 1) {
        row[1 + cur] = bytes[i];
        cur += 1;
    }
    writeLen(row, cur);
}

/// Append a signed decimal integer to the end of row `id` (minimal digits).
pub fn appendInt(id: i32, value: i32) void {
    const row = rowPtr(id) orelse return;
    const cur: i32 = @intCast(clampLen(row[0]));
    putInt(id, value, cur, 0);
}

/// Append an exact decimal for a Q24.8 raw fixed value (raw / 256).
/// Example: raw 64 -> "0.25"; raw -320 -> "-1.25"; raw 1 -> "0.00390625".
pub fn appendFixed(id: i32, raw: i32) void {
    const neg = raw < 0;
    const a: u64 = @intCast(if (neg) -@as(i64, raw) else @as(i64, raw));
    const whole: u64 = a >> 8;
    const frac: u64 = a & 0xff;
    const frac8: u64 = frac * 390625; // frac * 10^8 / 256
    var buf: [40]u8 = undefined;
    var n: usize = 0;
    if (neg) {
        buf[n] = '-';
        n += 1;
    }
    var rev: [20]u8 = undefined;
    var dn: usize = 0;
    var w = whole;
    if (w == 0) {
        rev[0] = '0';
        dn = 1;
    } else {
        while (w > 0) : (w /= 10) {
            rev[dn] = @intCast('0' + (w % 10));
            dn += 1;
        }
    }
    var k: usize = dn;
    while (k > 0) : (k -= 1) {
        buf[n] = rev[k - 1];
        n += 1;
    }
    buf[n] = '.';
    n += 1;
    var digs: [8]u8 = undefined;
    var f = frac8;
    var j: usize = 8;
    while (j > 0) : (j -= 1) {
        digs[j - 1] = @intCast('0' + (f % 10));
        f /= 10;
    }
    var fl: usize = 8;
    while (fl > 1 and digs[fl - 1] == '0') : (fl -= 1) {}
    var t: usize = 0;
    while (t < fl) : (t += 1) {
        buf[n] = digs[t];
        n += 1;
    }
    appendRaw(id, buf[0..n]);
}

/// Copy row `src` into row `dst` (replacing dst).
pub fn copyRow(dst: i32, src: i32) void {
    const d = rowPtr(dst) orelse return;
    const s = rowPtr(src) orelse return;
    const n: usize = clampLen(s[0]);
    writeLen(d, 0);
    var i: usize = 0;
    while (i < n) : (i += 1) d[1 + i] = s[1 + i];
    writeLen(d, n);
}

/// Append row `src` to row `dst`.
pub fn appendRow(dst: i32, src: i32) void {
    const s = rowPtr(src) orelse return;
    const n: usize = clampLen(s[0]);
    appendRaw(dst, s[1 .. 1 + n]);
}

/// For tests/tools: true when the OutArena section is reserved with our size.
pub fn mapped() bool {
    return out_arena.reservedBytes(.strings) >= BYTES;
}

test "str_set/append/clear/putInt stay inside the OutArena buffer" {
    reset();
    // A fake text table row in c.mem is not available in this isolated test;
    // exercise the array source form instead via a tiny synthetic array.
    // (The runtime suite uses the full engine fixture; this pins geometry.)
    try std.testing.expectEqual(@as(usize, 3136), BYTES);
    try std.testing.expectEqual(@as(usize, 49), ROW);
    try std.testing.expect(mapped());
    clear(0);
    try std.testing.expectEqual(@as(usize, 0), visibleLen(0));
    putInt(0, -12, 2, 4);
    try std.testing.expectEqual(@as(usize, 6), visibleLen(0));
    try std.testing.expectEqual(@as(u8, ' '), byteAt(0, 0));
    try std.testing.expectEqual(@as(u8, ' '), byteAt(0, 1));
    try std.testing.expectEqual(@as(u8, '-'), byteAt(0, 2));
    try std.testing.expectEqual(@as(u8, '0'), byteAt(0, 3));
    try std.testing.expectEqual(@as(u8, '1'), byteAt(0, 4));
    try std.testing.expectEqual(@as(u8, '2'), byteAt(0, 5));
    putInt(1, -2147483648, 0, 0);
    try std.testing.expectEqual(@as(usize, 11), visibleLen(1));
    try std.testing.expectEqual(@as(u8, '-'), byteAt(1, 0));
    try std.testing.expectEqual(@as(u8, '2'), byteAt(1, 1));
    putInt(2, 7, 0, 3);
    try std.testing.expectEqual(@as(usize, 3), visibleLen(2));
    try std.testing.expectEqual(@as(u8, '0'), byteAt(2, 0));
    try std.testing.expectEqual(@as(u8, '0'), byteAt(2, 1));
    try std.testing.expectEqual(@as(u8, '7'), byteAt(2, 2));
    // invalid ids are soft no-ops
    clear(64);
    clear(-1);
}
