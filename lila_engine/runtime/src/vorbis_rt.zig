//! Slice 14c-2: native-only runtime bridge for OGG decode (OGG knob).
//! Exports `lila_ogg_set_out_path` and `lila_ogg_decode_load` only when
//! imported under the native+OGG comptime guard in lila_aot_bridge.zig.
//! The Wasm build never analyzes this file.

const std = @import("std");
const c = @import("core.zig");
const v = @import("vorbis.zig");

var out_path: [4096]u8 = undefined;
var out_path_len: usize = 0;

pub export fn lila_ogg_set_out_path(ptr: [*]const u8, len: i32) callconv(.c) void {
    if (len <= 0) {
        out_path_len = 0;
        return;
    }
    const n: usize = @min(@as(usize, @intCast(len)), out_path.len);
    @memcpy(out_path[0..n], ptr[0..n]);
    out_path_len = n;
}

pub export fn lila_ogg_decode_load(data_arr: i32) callconv(.c) i32 {
    if (out_path_len == 0) {
        std.debug.print("ogg decode error: E_VORBIS_NO_OUT_PATH\n", .{});
        return -4;
    }
    const id: u32 = @as(u32, @bitCast(data_arr)) & 0xFF;
    if (id >= c.n_arrs or c.arr_ent[id] != 0xFF) return -1;
    const len_i: i32 = @bitCast(c.rd32(c.garrElem(id, 0)));
    if (len_i <= 0 or len_i > 16_000_000) return -2;
    const len: usize = @intCast(len_i);
    const buf = std.heap.page_allocator.alloc(u8, len) catch return -3;
    defer std.heap.page_allocator.free(buf);
    var i: usize = 0;
    while (i < len) : (i += 1) {
        const cell: u32 = 1 + @as(u32, @intCast(i / 4));
        const word: u32 = c.rd32(c.garrElem(id, cell));
        buf[i] = @truncate(word >> @intCast((i % 4) * 8));
    }
    _ = v.decodeOggToWav(std.heap.page_allocator, buf, out_path[0..out_path_len]) catch |e| {
        std.debug.print("ogg decode error: {s}\n", .{v.errorName(e)});
        return -5;
    };
    return 0;
}
