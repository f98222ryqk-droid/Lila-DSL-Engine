//! General wasm entry for browser-JS (DOM_OP / js_front) carts.
//!
//! Build: zig build-exe src/wasm_domjs.zig -target wasm32-freestanding
//!        -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall
//! It exports the complete standard LILA wasm ABI (through wasm.zig) plus
//! the frame the browser-JS runtime draws (the general DOM/WebGL frame of
//! `dom_js.zig`), so any web host can present it:
//!   lila_js_frame_ptr() -> linear address of 512x384 RGB bytes
//!   lila_js_frame_w()   -> frame width
//!   lila_js_frame_h()   -> frame height
//!   lila_js_active()    -> 1 when the loaded cart uses the browser-JS runtime
//! These are thin getters over dom_js.zig; no game logic lives here.

comptime {
    _ = @import("wasm.zig");
}

const js = @import("dom_js.zig");
const gl = @import("dom_gl.zig");
const cover = @import("cover.zig");
const engine = @import("engine.zig");

/// Linear address of the current RGB frame (w*h*3 bytes, row-major, top first).
export fn lila_js_frame_ptr() i32 {
    return @intCast(@intFromPtr(js.frameRGB().ptr));
}

export fn lila_js_frame_w() i32 {
    return @intCast(js.frameWidth());
}

export fn lila_js_frame_h() i32 {
    return @intCast(js.frameHeight());
}

export fn lila_js_active() i32 {
    return if (js.isActive()) 1 else 0;
}

export fn lila_js_error_code() i32 {
    return @intCast(js.errorCode());
}

export fn lila_vm_dbg(k: i32) i32 {
    return engine.dbgVm(k);
}

export fn lila_js_debug(k: i32) i32 {
    return @bitCast(js.debugInfo(@intCast(@max(0, k))));
}

export fn lila_js_global_json(name_ptr: i32, name_len: i32) i32 {
    const name = hostSlice(name_ptr, name_len) orelse return -1;
    return js.debugGlobalJson(name);
}
export fn lila_js_global_json_ptr() i32 { return @intCast(@intFromPtr(js.debugGlobalJsonPtr())); }
export fn lila_js_global_json_len() i32 { return @intCast(js.debugGlobalJsonLen()); }

fn hostSlice(ptr: i32, len: i32) ?[]const u8 {
    if (len < 0 or len > 4096) return null;
    if (len == 0) return "";
    if (ptr <= 0) return null;
    const p: [*]const u8 = @ptrFromInt(@as(usize, @intCast(ptr)));
    return p[0..@intCast(len)];
}

/// Copy the textContent of the DOM element with id `id_ptr[0..id_len]` into
/// the host buffer `dst_ptr[0..dst_len]`. Returns the copied length (>= 0),
/// -1 when no element has that id, -2 when the text is longer than the
/// buffer, -3 on a bad host pointer/length. Read-only: never allocates or
/// changes the hashed state.
export fn lila_js_dom_text(id_ptr: i32, id_len: i32, dst_ptr: i32, dst_len: i32) i32 {
    const id = hostSlice(id_ptr, id_len) orelse return -3;
    if (dst_len < 0 or dst_len > 65536) return -3;
    if (dst_len > 0 and dst_ptr <= 0) return -3;
    const dst: []u8 = if (dst_len == 0) &[_]u8{} else blk: {
        const p: [*]u8 = @ptrFromInt(@as(usize, @intCast(dst_ptr)));
        break :blk p[0..@intCast(dst_len)];
    };
    return js.domTextById(id, dst);
}

/// Count DOM elements whose class list contains `cls` and not `excl` (an empty
/// `excl` skips the second test). General read-only query for hosts; returns
/// -3 on bad host pointers/lengths.
export fn lila_js_dom_class_count(cls_ptr: i32, cls_len: i32, excl_ptr: i32, excl_len: i32) i32 {
    const cls = hostSlice(cls_ptr, cls_len) orelse return -3;
    const excl = hostSlice(excl_ptr, excl_len) orelse return -3;
    return js.domClassCount(cls, excl);
}

// ---- Slice C: DOMJS_TRACE WebGL call-stream trace getters ----
// All return inert zeros when the build knob `DOMJS_TRACE` is off (the
// default `web/lila_domjs.wasm`); the traced build
// (`web/lila_domjs_trace.wasm`) returns the live per-frame stream.
export fn lila_js_gltrace_enabled() i32 {
    return if (gl.TRACE_ON) 1 else 0;
}
/// Drop the current frame's records (keep handle/source maps).
export fn lila_js_gltrace_frame_reset() void {
    gl.traceFrameReset();
}
/// Number of call records in the current frame.
export fn lila_js_gltrace_count() i32 {
    return @bitCast(gl.traceCount());
}
/// FNV-1a-32 digest over the current frame's record lines (each + '\n').
export fn lila_js_gltrace_digest() i32 {
    return @bitCast(gl.traceDigest());
}
/// Linear address of the current frame's canonical JSON-lines stream.
export fn lila_js_gltrace_ptr() i32 {
    return @bitCast(@as(u32, @truncate(gl.tracePtr())));
}
/// Byte length of the current frame's canonical JSON-lines stream.
export fn lila_js_gltrace_len() i32 {
    return @bitCast(@as(u32, @truncate(gl.traceLen())));
}

// ---- E10.4b: runtime fastmath switch (FASTMATH build only) ----
// The default committed wasm has no such exports and keeps the current path.
comptime {
    if (js.FASTMATH_ON) {
        @export(&fastmathSetExport, .{ .name = "lila_fastmath_set" });
        @export(&fastmathGetExport, .{ .name = "lila_fastmath_get" });
        @export(&fastmathSetMaskExport, .{ .name = "lila_fastmath_set_mask" });
        @export(&fastmathGetMaskExport, .{ .name = "lila_fastmath_get_mask" });
        @export(&fastmathTraceSetExport, .{ .name = "lila_fastmath_trace_set" });
        @export(&fastmathStatsResetExport, .{ .name = "lila_fastmath_stats_reset" });
        @export(&fastmathStatsPtrExport, .{ .name = "lila_fastmath_stats_ptr" });
        @export(&fastmathStatsNExport, .{ .name = "lila_fastmath_stats_n" });
    }
}
fn fastmathSetExport(on: i32) callconv(.c) i32 {
    js.fastmathSet(on != 0);
    return if (js.fastmathGet()) 1 else 0;
}
fn fastmathGetExport() callconv(.c) i32 { return if (js.fastmathGet()) 1 else 0; }
fn fastmathSetMaskExport(mask: i32) callconv(.c) i32 { return @intCast(js.fastmathSetMask(@bitCast(mask))); }
fn fastmathGetMaskExport() callconv(.c) i32 { return @intCast(js.fastmathGetMask()); }
fn fastmathTraceSetExport(on: i32) callconv(.c) void { js.fastmathTraceSet(on != 0); }
fn fastmathStatsResetExport() callconv(.c) void { js.fastmathStatsReset(); }
fn fastmathStatsPtrExport() callconv(.c) i32 { return @intCast(@intFromPtr(js.fastmathStatsPtr())); }
fn fastmathStatsNExport() callconv(.c) i32 { return @intCast(js.fastmathStatsN()); }

// ---- Slice D: real-context mode (DOMJS_GLREAL build only) ----
// The export exists only in the on-demand real-context build
// (web/lila_domjs_glreal.wasm); the default and trace builds are unchanged.
fn clockSetOriginExport(origin_ms: f64) callconv(.c) i32 {
    return js.clockSetOrigin(origin_ms);
}
fn clockSetNextExport(now_ms: f64) callconv(.c) void {
    js.clockSetNext(now_ms);
}
fn hostClickExport(id_ptr: i32, id_len: i32) callconv(.c) i32 {
    const id = hostSlice(id_ptr, id_len) orelse return -3;
    return js.hostClick(id);
}
fn hostPointerExport(type_ptr: i32, type_len: i32, target_ptr: i32, target_len: i32, x: f32, y: f32, pid: i32, ptype_ptr: i32, ptype_len: i32) callconv(.c) i32 {
    const typ = hostSlice(type_ptr, type_len) orelse return -3;
    const target = hostSlice(target_ptr, target_len) orelse return -3;
    const ptype = hostSlice(ptype_ptr, ptype_len) orelse return -3;
    return js.hostPointer(typ, target, x, y, pid, ptype);
}
fn liveViewportExport(w: f32, h: f32, dpr: f32) callconv(.c) i32 {
    return js.liveViewportSet(w, h, dpr);
}
fn hostClickHandleExport(h: u32) callconv(.c) i32 {
    return js.hostClickHandle(h);
}
fn hostPointerHandleExport(type_ptr: i32, type_len: i32, target_h: u32, x: f32, y: f32, pid: i32, ptype_ptr: i32, ptype_len: i32) callconv(.c) i32 {
    const typ = hostSlice(type_ptr, type_len) orelse return -3;
    const ptype = hostSlice(ptype_ptr, ptype_len) orelse return -3;
    return js.hostPointerHandle(typ, target_h, x, y, pid, ptype);
}
fn hostSetValueExport(h: u32, ptr: i32, len: i32) callconv(.c) i32 {
    const s = hostSlice(ptr, len) orelse return -3;
    return js.hostSetValue(h, s);
}
fn domSnapshotBuildExport() callconv(.c) i32 { return js.domSnapshotBuild(); }
fn domSnapshotPtrExport() callconv(.c) i32 { return js.domSnapshotPtr(); }
fn domSnapshotLenExport() callconv(.c) i32 { return js.domSnapshotLen(); }
fn domTextSelectorExport(sel_ptr: i32, sel_len: i32, dst_ptr: i32, dst_len: i32) callconv(.c) i32 {
    const sel = hostSlice(sel_ptr, sel_len) orelse return -3;
    if (dst_len < 0 or dst_len > 65536) return -3;
    if (dst_len > 0 and dst_ptr <= 0) return -3;
    const dst: []u8 = if (dst_len == 0) &[_]u8{} else blk: {
        const p: [*]u8 = @ptrFromInt(@as(usize, @intCast(dst_ptr)));
        break :blk p[0..@intCast(dst_len)];
    };
    return js.domTextSelector(sel, dst);
}
fn audioEnableExport(on: i32) callconv(.c) void { js.audioEnable(on); }
fn audioLogCountExport() callconv(.c) i32 { return js.audioLogCount(); }
fn audioLogPtrExport() callconv(.c) i32 { return js.audioLogPtr(); }
fn audioLogClearExport() callconv(.c) void { js.audioLogClear(); }

// Slice E5: clock + host event API, present only in the DOMJS_GLREAL build.
// The default committed wasm (web/lila_domjs.wasm) compiles this block out.
comptime {
    if (js.GLREAL_ON) {
        @export(&js.glRealSet, .{ .name = "lila_js_glreal_set" });
        @export(&clockSetOriginExport, .{ .name = "lila_js_clock_set_origin" });
        @export(&clockSetNextExport, .{ .name = "lila_js_clock_set_next" });
        @export(&hostClickExport, .{ .name = "lila_js_host_click" });
        @export(&hostPointerExport, .{ .name = "lila_js_host_pointer" });
        // Slice A11: generic live host bridge (viewport, DOM tree snapshot,
        // handle-targeted events, real WebAudio graph log), glreal only.
        @export(&liveViewportExport, .{ .name = "lila_js_live_viewport" });
        @export(&hostClickHandleExport, .{ .name = "lila_js_host_click_handle" });
        @export(&hostPointerHandleExport, .{ .name = "lila_js_host_pointer_handle" });
        @export(&hostSetValueExport, .{ .name = "lila_js_host_set_value" });
        @export(&domSnapshotBuildExport, .{ .name = "lila_js_dom_snapshot_build" });
        @export(&domSnapshotPtrExport, .{ .name = "lila_js_dom_snapshot_ptr" });
        @export(&domSnapshotLenExport, .{ .name = "lila_js_dom_snapshot_len" });
        @export(&domTextSelectorExport, .{ .name = "lila_js_dom_text_selector" });
        @export(&audioEnableExport, .{ .name = "lila_js_audio_enable" });
        @export(&audioLogCountExport, .{ .name = "lila_js_audio_log_count" });
        @export(&audioLogPtrExport, .{ .name = "lila_js_audio_log_ptr" });
        @export(&audioLogClearExport, .{ .name = "lila_js_audio_log_clear" });
        // E9c: real interpreter control-flow coverage (cover.zig exact site
        // counters + AFL-style map) and input-read trace, glreal only.
        @export(&coverEnableExport, .{ .name = "lila_js_cover_enable" });
        @export(&coverResetExport, .{ .name = "lila_js_cover_reset" });
        @export(&coverFilledExport, .{ .name = "lila_js_cover_filled" });
        @export(&coverEventsExport, .{ .name = "lila_js_cover_events" });
        @export(&coverDistinctExport, .{ .name = "lila_js_cover_distinct" });
        @export(&coverMapPtrExport, .{ .name = "lila_js_cover_map_ptr" });
        @export(&coverMapSizeExport, .{ .name = "lila_js_cover_map_size" });
        @export(&traceEnableExport, .{ .name = "lila_js_trace_enable" });
        @export(&traceResetExport, .{ .name = "lila_js_trace_reset" });
        @export(&tracePtrExport, .{ .name = "lila_js_trace_ptr" });
        @export(&traceLenExport, .{ .name = "lila_js_trace_len" });
    }
}

fn coverEnableExport(on: i32) callconv(.c) void { cover.on = on != 0; }
fn coverResetExport() callconv(.c) void { cover.reset(); }
fn coverFilledExport() callconv(.c) i32 { return @intCast(cover.filled); }
fn coverEventsExport() callconv(.c) f64 { return @floatFromInt(cover.events); }
fn coverDistinctExport() callconv(.c) i32 { return @intCast(cover.distinct_sites); }
fn coverMapPtrExport() callconv(.c) i32 { return @intCast(@intFromPtr(&cover.map)); }
fn coverMapSizeExport() callconv(.c) i32 { return @intCast(cover.MAP_SIZE); }
fn traceEnableExport(on: i32) callconv(.c) void { js.traceEnable(on != 0); }
fn traceResetExport() callconv(.c) void { js.traceReset(); }
fn tracePtrExport() callconv(.c) i32 { return @intCast(@intFromPtr(js.tracePtr())); }
fn traceLenExport() callconv(.c) i32 { return @intCast(js.traceLen()); }
