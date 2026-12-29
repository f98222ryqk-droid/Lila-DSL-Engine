//! probe_world_stream.zig — C7 deterministic world-streaming proof.
//!
//! Runs the SHIPPED `world_stream.Manager` against the 8 x 8 fixture world:
//!   1. a 720-tick circular camera path (3 loops) with the 8-unit frame budget:
//!      exact load/unload order, peak resident count, frame state hashes at
//!      fixed ticks, and resident memory at each loop end;
//!   2. the same path checked every tick for visible-state honesty: absent and
//!      loading chunks must equal their declared placeholder, loaded chunks
//!      must equal their full content (half_built must stay 0);
//!   3. a 5-station dwell path run with frame_budget=1 and frame_budget=8:
//!      both runs must produce the same load/unload order and the same state
//!      hashes (load order is independent of frame timing);
//!   4. every WORLD_STREAM error code, by name.
//!
//! Usage (from runtime/): zig run -OReleaseFast src/probe_world_stream.zig

const std = @import("std");
const ws = @import("world_stream.zig");
const fx = @import("world_stream_fixture.zig");

const CIRCLE_FRAMES: u32 = 720;
const LOOP_FRAMES: u32 = 240;
const CHECK_FRAMES = [_]u32{ 0, 8, 16, 40, 80, 160, 240, 360, 480, 600, 719 };

fn append(buf: []u8, len: *usize, comptime fmt: []const u8, args: anytype) void {
    if (len.* >= buf.len) return;
    const s = std.fmt.bufPrint(buf[len.*..], fmt, args) catch return;
    len.* += s.len;
}

fn appendId(buf: []u8, len: *usize, id: u32) void {
    if (len.* != 0) append(buf, len, ",", .{});
    append(buf, len, "{d}", .{id});
}

fn fnvBytes(h0: u64, bytes: []const u8) u64 {
    var h = h0;
    for (bytes) |b| {
        h ^= b;
        h *%= 1099511628211;
    }
    return h;
}

fn eqlVisible(a: ws.VisibleChunk, b: ws.VisibleChunk) bool {
    if (a.terrain != b.terrain or a.rgba != b.rgba or a.flags != b.flags or a.height != b.height) return false;
    for (a.features, b.features) |x, y| {
        if (x.x != y.x or x.y != y.y or x.kind != y.kind or x.param != y.param) return false;
    }
    return true;
}

const Honesty = struct {
    pending_frames: u32 = 0,
    half_built: u32 = 0,
};

/// Check every chunk's visible record: loaded => full content; absent or
/// loading => declared placeholder. A loading slot with a partial staging
/// buffer must still show the placeholder.
fn checkVisible(mgr: *const ws.Manager, honesty: *Honesty) void {
    var any_loading = false;
    var id: u32 = 0;
    while (id < ws.chunkCount(mgr)) : (id += 1) {
        const vis = ws.visible(mgr, id);
        const spec = fx.specs[id];
        const st = ws.chunkState(mgr, id);
        if (st) |s| {
            if (s == .loaded) {
                if (!eqlVisible(vis, spec.content)) honesty.half_built += 1;
            } else {
                any_loading = true;
                if (!eqlVisible(vis, spec.placeholder)) honesty.half_built += 1;
            }
        } else {
            if (!eqlVisible(vis, spec.placeholder)) honesty.half_built += 1;
        }
    }
    if (any_loading) honesty.pending_frames += 1;
}

const MainStats = struct {
    loads: u32 = 0,
    unloads: u32 = 0,
    events: u32 = 0,
    pending_frames: u32 = 0,
    half_built: u32 = 0,
};

fn runCircle(
    load_buf: []u8,
    load_len: *usize,
    unload_buf: []u8,
    unload_len: *usize,
    hashes: *[CHECK_FRAMES.len]u64,
    mem_loops: *[3]u32,
    peak: *u32,
    peak_bytes: *u32,
    slot_bytes: *u32,
) MainStats {
    var mgr: ws.Manager = .{};
    const rc = ws.init(&mgr, fx.options, fx.specs[0..]);
    if (rc != ws.ERR_OK) {
        std.debug.print("PROBE_INIT_ERROR rc={d} {s}\n", .{ rc, ws.errorName(rc) });
        std.process.exit(2);
    }
    load_len.* = 0;
    unload_len.* = 0;
    var cam = fx.CircleCamera{};
    var stats: MainStats = .{};
    var honesty: Honesty = .{};
    var f: u32 = 0;
    var checkpoint_i: usize = 0;
    while (f < CIRCLE_FRAMES) : (f += 1) {
        const p = cam.next();
        var evbuf: [ws.MAX_EVENTS_PER_TICK]ws.Event = undefined;
        const res = ws.tick(&mgr, p[0], p[1], &evbuf);
        if (res.status != ws.ERR_OK) {
            std.debug.print("PROBE_TICK_ERROR frame={d} rc={d} {s}\n", .{ f, res.status, ws.errorName(res.status) });
            std.process.exit(2);
        }
        var ei: u32 = 0;
        while (ei < res.n_events) : (ei += 1) {
            const ev = evbuf[ei];
            if (ev.kind == .load) {
                stats.loads += 1;
                appendId(load_buf, load_len, ev.id);
            } else {
                stats.unloads += 1;
                appendId(unload_buf, unload_len, ev.id);
            }
            stats.events += 1;
        }
        checkVisible(&mgr, &honesty);
        if (checkpoint_i < CHECK_FRAMES.len and CHECK_FRAMES[checkpoint_i] == f) {
            hashes[checkpoint_i] = ws.frameHash(&mgr, p[0], p[1], f);
            checkpoint_i += 1;
        }
        if ((f + 1) % LOOP_FRAMES == 0) {
            const loop_i = ((f + 1) / LOOP_FRAMES) - 1;
            if (loop_i < 3) mem_loops[loop_i] = ws.residentSlotBytes(&mgr);
        }
    }
    stats.pending_frames = honesty.pending_frames;
    stats.half_built = honesty.half_built;
    peak.* = mgr.peak_resident;
    peak_bytes.* = mgr.peak_resident * @as(u32, @sizeOf(ws.Slot));
    slot_bytes.* = ws.residentSlotBytes(&mgr);
    return stats;
}

const DwellResult = struct {
    loads: u32 = 0,
    unloads: u32 = 0,
    pending_frames: u32 = 0,
    half_built: u32 = 0,
    peak: u32 = 0,
    order_hash: u64 = 0,
    state_hash: u64 = 0,
};

fn runDwell(budget: u32, load_buf: []u8, load_len: *usize, unload_buf: []u8, unload_len: *usize) DwellResult {
    var opts = fx.options;
    opts.frame_budget = budget;
    var mgr: ws.Manager = .{};
    const rc = ws.init(&mgr, opts, fx.specs[0..]);
    if (rc != ws.ERR_OK) {
        std.debug.print("DWELL_INIT_ERROR rc={d} {s}\n", .{ rc, ws.errorName(rc) });
        std.process.exit(2);
    }
    load_len.* = 0;
    unload_len.* = 0;
    var out: DwellResult = .{};
    var honesty: Honesty = .{};
    var state_h: u64 = 14695981039346656037;
    var order_h: u64 = 14695981039346656037;
    const frames = @as(u32, @intCast(fx.DWELL_STATIONS.len)) * fx.DWELL_TICKS;
    var t: u32 = 0;
    while (t < frames) : (t += 1) {
        const p = fx.dwellCamera(t);
        var evbuf: [ws.MAX_EVENTS_PER_TICK]ws.Event = undefined;
        const res = ws.tick(&mgr, p[0], p[1], &evbuf);
        if (res.status != ws.ERR_OK) {
            std.debug.print("DWELL_TICK_ERROR tick={d} rc={d} {s}\n", .{ t, res.status, ws.errorName(res.status) });
            std.process.exit(2);
        }
        var ei: u32 = 0;
        while (ei < res.n_events) : (ei += 1) {
            const ev = evbuf[ei];
            const b = std.mem.asBytes(&ev.id);
            if (ev.kind == .load) {
                out.loads += 1;
                appendId(load_buf, load_len, ev.id);
                order_h = fnvBytes(order_h, b);
            } else {
                out.unloads += 1;
                appendId(unload_buf, unload_len, ev.id);
                order_h = fnvBytes(order_h, b);
            }
            order_h ^= @intFromEnum(ev.kind);
            order_h *%= 1099511628211;
        }
        checkVisible(&mgr, &honesty);
        if ((t + 1) % fx.DWELL_TICKS == 0) {
            const h = ws.frameHash(&mgr, p[0], p[1], t);
            const hb = std.mem.asBytes(&h);
            state_h = fnvBytes(state_h, hb);
            state_h ^= 0x5A;
            state_h *%= 1099511628211;
        }
    }
    out.pending_frames = honesty.pending_frames;
    out.half_built = honesty.half_built;
    out.peak = mgr.peak_resident;
    out.order_hash = order_h;
    out.state_hash = state_h;
    return out;
}

fn errorLegs() u32 {
    var ok: u32 = 0;
    var total: u32 = 0;

    // ERR_NOT_INIT
    total += 1;
    var uninit: ws.Manager = .{};
    var ev: [4]ws.Event = undefined;
    if (ws.tick(&uninit, 0, 0, &ev).status == ws.ERR_NOT_INIT) ok += 1;

    // ERR_BAD_OPTIONS: unload radius below load radius, zero budget, zero cap
    total += 1;
    var bad = fx.options;
    bad.unload_radius = bad.load_radius - 1.0;
    var m: ws.Manager = .{};
    if (ws.init(&m, bad, fx.specs[0..]) == ws.ERR_BAD_OPTIONS) ok += 1;
    total += 1;
    bad = fx.options;
    bad.frame_budget = 0;
    if (ws.init(&m, bad, fx.specs[0..]) == ws.ERR_BAD_OPTIONS) ok += 1;
    total += 1;
    bad = fx.options;
    bad.max_resident = 0;
    if (ws.init(&m, bad, fx.specs[0..]) == ws.ERR_BAD_OPTIONS) ok += 1;

    // ERR_WORLD_TOO_LARGE: 10000 x 10000 with 1-unit chunks = 100M chunks
    total += 1;
    bad = fx.options;
    bad.world_w = 10000;
    bad.world_h = 10000;
    bad.chunk_size = 1;
    if (ws.init(&m, bad, fx.specs[0..]) == ws.ERR_WORLD_TOO_LARGE) ok += 1;

    // ERR_SPEC_MISMATCH: one spec short
    total += 1;
    if (ws.init(&m, fx.options, fx.specs[0 .. fx.N_CHUNKS - 1]) == ws.ERR_SPEC_MISMATCH) ok += 1;

    // ERR_BAD_CAMERA: NaN
    total += 1;
    if (ws.init(&m, fx.options, fx.specs[0..]) == ws.ERR_OK) {
        const nan32: f32 = @bitCast(@as(u32, 0x7FC0_0000));
        if (ws.tick(&m, nan32, 0, &ev).status == ws.ERR_BAD_CAMERA) ok += 1;
    }

    // ERR_EVENT_CAP: a zero-length event buffer cannot record a completion
    total += 1;
    var cap_opts = fx.options;
    cap_opts.frame_budget = fx.BUILD_COST;
    if (ws.init(&m, cap_opts, fx.specs[0..]) == ws.ERR_OK) {
        var none_buf: [0]ws.Event = .{};
        const r = ws.tick(&m, 24, 24, &none_buf);
        if (r.status == ws.ERR_EVENT_CAP) ok += 1;
    }

    // ERR_RESIDENT_CAP: cap 1, camera near several chunks; the first chunk
    // must finish before the second one hits the cap
    total += 1;
    bad = fx.options;
    bad.max_resident = 1;
    bad.frame_budget = fx.BUILD_COST;
    if (ws.init(&m, bad, fx.specs[0..]) == ws.ERR_OK) {
        var ev_cap: [8]ws.Event = undefined;
        var got_cap = false;
        var tries: u32 = 0;
        while (tries < 4) : (tries += 1) {
            const r = ws.tick(&m, 24, 24, &ev_cap);
            if (r.status == ws.ERR_RESIDENT_CAP) {
                got_cap = true;
                break;
            }
        }
        if (got_cap) ok += 1;
    }

    // errorName is total for every code, and names the unknown code
    total += 1;
    var names_ok = true;
    var c: i32 = 0;
    while (c >= ws.ERR_EVENT_CAP) : (c -= 1) {
        if (ws.errorName(c).len == 0) names_ok = false;
    }
    if (!std.mem.eql(u8, ws.errorName(99), "world stream: unknown error")) names_ok = false;
    if (names_ok) ok += 1;

    std.debug.print("ERRORS ok={d}/{d}\n", .{ ok, total });
    return total - ok;
}

pub fn main() void {
    const err_bad = errorLegs();

    var load_buf: [8192]u8 = undefined;
    var unload_buf: [8192]u8 = undefined;
    var load_len: usize = 0;
    var unload_len: usize = 0;
    var hashes: [CHECK_FRAMES.len]u64 = undefined;
    var mem_loops = [_]u32{ 0, 0, 0 };
    var peak: u32 = 0;
    var peak_bytes: u32 = 0;
    var slot_bytes: u32 = 0;

    const st = runCircle(&load_buf, &load_len, &unload_buf, &unload_len, &hashes, &mem_loops, &peak, &peak_bytes, &slot_bytes);

    std.debug.print(
        "STREAM frames={d} loads={d} unloads={d} events={d} peak_resident={d} peak_bytes={d} manager_bytes={d} slot_bytes={d} mem_loop0={d} mem_loop1={d} mem_loop2={d} pending_frames={d} half_built={d} errors_bad={d}\n",
        .{ CIRCLE_FRAMES, st.loads, st.unloads, st.events, peak, peak_bytes, @sizeOf(ws.Manager), slot_bytes, mem_loops[0], mem_loops[1], mem_loops[2], st.pending_frames, st.half_built, err_bad },
    );
    std.debug.print("LOAD_ORDER {s}\n", .{load_buf[0..load_len]});
    std.debug.print("UNLOAD_ORDER {s}\n", .{unload_buf[0..unload_len]});
    for (CHECK_FRAMES, 0..) |f, i| {
        std.debug.print("HASH frame={d} hash=0x{X}\n", .{ f, hashes[i] });
    }
    std.debug.print("MEM loop0={d} loop1={d} loop2={d} peak_bytes={d} manager_bytes={d}\n", .{ mem_loops[0], mem_loops[1], mem_loops[2], peak_bytes, @sizeOf(ws.Manager) });

    // Frame-timing independence: same dwell path, budgets 1 and 8.
    var lo1: [2048]u8 = undefined;
    var uo1: [2048]u8 = undefined;
    var lo1n: usize = 0;
    var uo1n: usize = 0;
    var lo8: [2048]u8 = undefined;
    var uo8: [2048]u8 = undefined;
    var lo8n: usize = 0;
    var uo8n: usize = 0;
    const d1 = runDwell(1, &lo1, &lo1n, &uo1, &uo1n);
    const d8 = runDwell(8, &lo8, &lo8n, &uo8, &uo8n);
    const order_equal = std.mem.eql(u8, lo1[0..lo1n], lo8[0..lo8n]) and std.mem.eql(u8, uo1[0..uo1n], uo8[0..uo8n]);
    const state_equal = d1.state_hash == d8.state_hash;
    std.debug.print(
        "DWELL budget=1 frames={d} loads={d} unloads={d} pending_frames={d} half_built={d} peak={d} order_hash=0x{X} state_hash=0x{X}\n",
        .{ @as(u32, @intCast(fx.DWELL_STATIONS.len)) * fx.DWELL_TICKS, d1.loads, d1.unloads, d1.pending_frames, d1.half_built, d1.peak, d1.order_hash, d1.state_hash },
    );
    std.debug.print(
        "DWELL budget=8 frames={d} loads={d} unloads={d} pending_frames={d} half_built={d} peak={d} order_hash=0x{X} state_hash=0x{X}\n",
        .{ @as(u32, @intCast(fx.DWELL_STATIONS.len)) * fx.DWELL_TICKS, d8.loads, d8.unloads, d8.pending_frames, d8.half_built, d8.peak, d8.order_hash, d8.state_hash },
    );
    std.debug.print(
        "BUDGET order_equal={s} state_equal={s} dwell_load_order={s} dwell_unload_order={s}\n",
        .{ if (order_equal) "true" else "false", if (state_equal) "true" else "false", lo8[0..lo8n], uo8[0..uo8n] },
    );
}
