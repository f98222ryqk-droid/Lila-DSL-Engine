//! probe_world_stream_wire.zig — C7b proof for the chunk-stream runtime wire.
//!
//! Drives the REAL engine VM (`engine.init` / `engine.frame`) with the
//! shipped `world_stream_runtime.zig` configured from:
//!   1. a real `.lilapak` (built here with the LPAK1 layout, verified by
//!      `pak.load`) carrying two `CHNK` regions: index 0 = lowest-id default,
//!      index 1 = nearest-first priority;
//!   2. the asset plane (`asset.load` + `configureFromAsset(0)`), and an
//!      offset blob inside the plane (`configureFromAsset(32)`).
//!
//! For each run the probe compares the runtime manager that `engine.frame()`
//! ticks against an independent shadow `world_stream.Manager` fed the same
//! f64 camera path, checks placeholder honesty, and checks that `c.mem`
//! state hashes equal the run with the stream never configured (streaming is
//! outside the timeline). The nearest run also checks every new build pick
//! against an independent nearest-chunk search.
//!
//! Usage: probe_world_stream_wire <cart.libyte>

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const tt = @import("timetravel.zig");
const vm = @import("vm.zig");
const ws = @import("world_stream.zig");
const fx = @import("world_stream_fixture.zig");
const rt = @import("world_stream_runtime.zig");
const pak = @import("pak.zig");
const asset = @import("asset.zig");

const FRAMES: u32 = 240;

var pak_buf: [70000]u8 align(16) = undefined;
var blob_low: [fx.N_CHUNKS * rt.RECORD_BYTES + rt.BLOB_HEADER]u8 = undefined;
var blob_near: [fx.N_CHUNKS * rt.RECORD_BYTES + rt.BLOB_HEADER]u8 = undefined;

fn putU32(b: []u8, o: usize, v: u32) void {
    std.mem.writeInt(u32, b[o..][0..4], v, .little);
}
fn putF32(b: []u8, o: usize, v: f32) void {
    putU32(b, o, @bitCast(v));
}
fn putVisible(b: []u8, o: usize, v: ws.VisibleChunk) void {
    putU32(b, o, v.terrain);
    putU32(b, o + 4, v.rgba);
    putU32(b, o + 8, v.flags);
    putF32(b, o + 12, v.height);
    var fi: usize = 0;
    while (fi < 4) : (fi += 1) {
        const fo = o + 16 + fi * 16;
        putF32(b, fo, v.features[fi].x);
        putF32(b, fo + 4, v.features[fi].y);
        putU32(b, fo + 8, v.features[fi].kind);
        putU32(b, fo + 12, v.features[fi].param);
    }
}

fn buildBlob(out: []u8, prio: ws.Priority) usize {
    const o = ws.Options{
        .world_w = fx.options.world_w,
        .world_h = fx.options.world_h,
        .chunk_size = fx.options.chunk_size,
        .load_radius = fx.options.load_radius,
        .unload_radius = fx.options.unload_radius,
        .frame_budget = fx.options.frame_budget,
        .max_resident = fx.options.max_resident,
    };
    @memcpy(out[0..4], "LWCH");
    putU32(out, 4, rt.BLOB_VERSION);
    putU32(out, 8, fx.N_CHUNKS);
    putF32(out, 12, o.world_w);
    putF32(out, 16, o.world_h);
    putF32(out, 20, o.chunk_size);
    putF32(out, 24, o.load_radius);
    putF32(out, 28, o.unload_radius);
    putU32(out, 32, o.frame_budget);
    putU32(out, 36, o.max_resident);
    putU32(out, 40, @intFromEnum(prio));
    putU32(out, 44, 0);
    var i: usize = 0;
    while (i < fx.N_CHUNKS) : (i += 1) {
        const ro = rt.BLOB_HEADER + i * rt.RECORD_BYTES;
        putU32(out, ro, fx.specs[i].id);
        putU32(out, ro + 4, fx.specs[i].build_cost);
        putVisible(out, ro + 8, fx.specs[i].placeholder);
        putVisible(out, ro + 88, fx.specs[i].content);
    }
    return rt.BLOB_HEADER + fx.N_CHUNKS * rt.RECORD_BYTES;
}

fn align16(x: usize) usize {
    return (x + 15) & ~@as(usize, 15);
}

/// Build a valid LPAK1 into `out`: region 0 "LMAN", then the two CHNK blobs.
fn buildPak(out: []u8, blobs: [2][]const u8) usize {
    const lman = "{\"c7b\":1}";
    const n: u32 = 3;
    const toc_off: usize = 48;
    const toc_len: usize = @as(usize, n) * 48;
    @memcpy(out[0..4], "LPAK");
    std.mem.writeInt(u16, out[4..6], 1, .little);
    std.mem.writeInt(u16, out[6..8], 0, .little);
    putU32(out, 8, n);
    putU32(out, 12, @intCast(toc_off));

    var off = align16(toc_off + toc_len);
    const tags = [_][4]u8{ "LMAN".*, "CHNK".*, "CHNK".* };
    const idxs = [_]u32{ 0, 0, 1 };
    const pays = [_][]const u8{ lman, blobs[0], blobs[1] };
    var k: usize = 0;
    while (k < 3) : (k += 1) {
        const e = toc_off + k * 48;
        @memcpy(out[e..][0..4], &tags[k]);
        putU32(out, e + 4, idxs[k]);
        putU32(out, e + 8, @intCast(off));
        putU32(out, e + 12, @intCast(pays[k].len));
        @memcpy(out[off..][0..pays[k].len], pays[k]);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(pays[k], &digest, .{});
        @memcpy(out[e + 16 ..][0..32], &digest);
        off = align16(off + pays[k].len);
    }
    var toc_digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out[toc_off..][0..toc_len], &toc_digest, .{});
    @memcpy(out[16..48], &toc_digest);
    return off;
}

fn inputFor(frame: u32) u32 {
    var m: u32 = 0;
    if (frame % 16 < 6) m |= 1 << 0;
    if ((frame / 7) % 2 == 0) m |= 1 << 1;
    if (frame % 23 == 0) m |= 1 << 3;
    return m;
}

fn eqlVisible(a: ws.VisibleChunk, b: ws.VisibleChunk) bool {
    if (a.terrain != b.terrain or a.rgba != b.rgba or a.flags != b.flags or a.height != b.height) return false;
    for (a.features, b.features) |x, y| {
        if (x.x != y.x or x.y != y.y or x.kind != y.kind or x.param != y.param) return false;
    }
    return true;
}

const Run = struct {
    loads: u32 = 0,
    unloads: u32 = 0,
    ticks: u64 = 0,
    mismatches: u32 = 0,
    half_built: u32 = 0,
    pending: u32 = 0,
    peak: u32 = 0,
    order_hash: u64 = 14695981039346656037,
    unload_hash: u64 = 14695981039346656037,
    final_visible: u64 = 0,
    state_hash: u64 = 0,
    nearest_checks: u32 = 0,
    nearest_mismatch: u32 = 0,
    nearest_differs: u32 = 0,
    last_status: i32 = 0,
};

fn runConfigured(shadow: *ws.Manager, prio: ws.Priority) Run {
    var st: Run = .{};
    var cam = fx.CircleCamera{};
    var f: u32 = 0;
    while (f < FRAMES) : (f += 1) {
        const p = cam.next();

        // independent nearest-pick expectation for the priority leg
        var expect_pick: u32 = ws.NO_CHUNK;
        var lowest_pick: u32 = ws.NO_CHUNK;
        if (prio == .nearest and shadow.active_id == ws.NO_CHUNK) {
            const lr2 = fx.options.load_radius * fx.options.load_radius;
            var best: f32 = 0;
            var id: u32 = 0;
            while (id < fx.N_CHUNKS) : (id += 1) {
                if (ws.isResident(shadow, id)) continue;
                const cen = ws.chunkCenter(shadow, id);
                const dx = cen[0] - p[0];
                const dy = cen[1] - p[1];
                const d2 = dx * dx + dy * dy;
                if (d2 <= lr2) {
                    if (lowest_pick == ws.NO_CHUNK) lowest_pick = id;
                    if (expect_pick == ws.NO_CHUNK or d2 < best) {
                        expect_pick = id;
                        best = d2;
                    }
                }
            }
        }

        var evbuf: [ws.MAX_EVENTS_PER_TICK]ws.Event = undefined;
        const sr = ws.tick(shadow, p[0], p[1], &evbuf);
        if (sr.status != ws.ERR_OK) st.mismatches += 1;

        rt.setCamera(p[0], p[1]);
        c.wr32(c.ADDR_INPUT, inputFor(f));
        engine.frame();
        if (vm.luaErrorPending()) {
            std.debug.print("WIRE_ERROR lua error at frame {d}\n", .{f});
            std.process.exit(2);
        }

        // The pick made this tick must be the independent nearest choice.
        if (prio == .nearest and expect_pick != ws.NO_CHUNK) {
            const active_now = shadow.active_id != ws.NO_CHUNK;
            var loaded_now = false;
            var ei: u32 = 0;
            while (ei < sr.n_events) : (ei += 1) {
                if (evbuf[ei].kind == .load) loaded_now = true;
            }
            if (active_now or loaded_now) {
                st.nearest_checks += 1;
                const picked = if (active_now) shadow.active_id else blk: {
                    var j: u32 = 0;
                    while (j < sr.n_events) : (j += 1) {
                        if (evbuf[j].kind == .load) break :blk evbuf[j].id;
                    }
                    break :blk ws.NO_CHUNK;
                };
                if (picked != expect_pick) st.nearest_mismatch += 1;
                if (expect_pick != lowest_pick) st.nearest_differs += 1;
            }
        }

        // runtime manager ticked exactly once by engine.frame()
        if (rt.tickCount() != @as(u64, f) + 1) st.mismatches += 1;
        st.last_status = rt.lastStatus();
        if (st.last_status != ws.ERR_OK) st.mismatches += 1;

        // visible frame hash of the runtime manager == shadow manager
        const rh = ws.frameHash(&rt.manager, p[0], p[1], f);
        const sh = ws.frameHash(shadow, p[0], p[1], f);
        if (rh != sh) st.mismatches += 1;

        // placeholder honesty on the runtime manager
        var any_loading = false;
        var id: u32 = 0;
        while (id < fx.N_CHUNKS) : (id += 1) {
            const vis = ws.visible(&rt.manager, id);
            const sp = fx.specs[id];
            const state = ws.chunkState(&rt.manager, id);
            if (state) |s| {
                if (s == .loaded) {
                    if (!eqlVisible(vis, sp.content)) st.half_built += 1;
                } else {
                    any_loading = true;
                    if (!eqlVisible(vis, sp.placeholder)) st.half_built += 1;
                }
            } else {
                if (!eqlVisible(vis, sp.placeholder)) st.half_built += 1;
            }
        }
        if (any_loading) st.pending += 1;
    }
    const evs = rt.eventSlice();
    for (evs) |ev| {
        if (ev.kind == .load) {
            st.loads += 1;
            st.order_hash = (st.order_hash ^ ev.id) *% 1099511628211;
        } else {
            st.unloads += 1;
            st.unload_hash = (st.unload_hash ^ ev.id) *% 1099511628211;
        }
    }
    st.ticks = rt.tickCount();
    if (st.loads != rt.loadCount() or st.unloads != rt.unloadCount()) st.mismatches += 1;
    st.peak = rt.manager.peak_resident;
    st.final_visible = ws.frameHash(&rt.manager, 0.0, 0.0, FRAMES);
    st.state_hash = tt.stateHash(FRAMES - 1);
    return st;
}

fn failLine(what: []const u8) void {
    std.debug.print("WIRE_FAIL {s}\n", .{what});
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 2) {
        std.debug.print("usage: probe_world_stream_wire <cart.libyte>\n", .{});
        std.process.exit(2);
    }
    const cart = std.Io.Dir.cwd().readFileAlloc(init.io, args[1], alloc, .limited(16 * 1024 * 1024)) catch {
        failLine("cannot read cart");
        std.process.exit(2);
    };

    const low_len = buildBlob(&blob_low, .lowest_id);
    const near_len = buildBlob(&blob_near, .nearest);
    const pak_len = buildPak(&pak_buf, .{ blob_low[0..low_len], blob_near[0..near_len] });

    // 1. baseline engine run with the stream never configured
    if (engine.init(cart) != c.ERR_OK) {
        failLine("engine.init baseline");
        std.process.exit(2);
    }
    if (rt.enabled() or rt.tickCount() != 0) failLine("baseline: runtime configured after init");
    var f: u32 = 0;
    while (f < FRAMES) : (f += 1) {
        c.wr32(c.ADDR_INPUT, inputFor(f));
        engine.frame();
        if (vm.luaErrorPending()) {
            failLine("baseline lua error");
            std.process.exit(2);
        }
    }
    const base_hash = tt.stateHash(FRAMES - 1);
    if (rt.tickCount() != 0) failLine("baseline: runtime ticked while unconfigured");

    // 2. real .lilapak verification through the shipped pak plane
    pak.reset();
    const plc = pak.load(pak_buf[0..pak_len]);
    if (plc != 3) {
        std.debug.print("WIRE_FAIL pak.load rc={d}\n", .{plc});
        std.process.exit(2);
    }
    std.debug.print("PAK regions={d} bytes={d}\n", .{ plc, pak_len });

    // 3. pak CHNK index 0: lowest_id priority
    if (engine.init(cart) != c.ERR_OK) {
        failLine("engine.init pak0");
        std.process.exit(2);
    }
    const pak_load = pak.load(pak_buf[0..pak_len]);
    if (pak_load != 3) {
        failLine("second pak.load failed");
        std.process.exit(2);
    }
    const rc_low = rt.configureFromPak(0);
    if (rc_low != rt.ERR_OK) {
        std.debug.print("WIRE_FAIL configureFromPak(0) rc={d} {s}\n", .{ rc_low, rt.errorName(rc_low) });
        std.process.exit(2);
    }
    var shadow_low: ws.Manager = .{};
    const shadow_rc_low = ws.init(&shadow_low, fx.options, fx.specs[0..]);
    if (shadow_rc_low != ws.ERR_OK) failLine("shadow init low");
    shadow_low.priority = .lowest_id;
    const st_low = runConfigured(&shadow_low, .lowest_id);

    // 4. pak CHNK index 1: nearest priority
    if (engine.init(cart) != c.ERR_OK) {
        failLine("engine.init pak1");
        std.process.exit(2);
    }
    const pak_load2 = pak.load(pak_buf[0..pak_len]);
    if (pak_load2 != 3) failLine("third pak.load failed");
    const rc_near = rt.configureFromPak(1);
    if (rc_near != rt.ERR_OK) {
        std.debug.print("WIRE_FAIL configureFromPak(1) rc={d} {s}\n", .{ rc_near, rt.errorName(rc_near) });
        std.process.exit(2);
    }
    var shadow_near: ws.Manager = .{};
    const near_opts = ws.Options{
        .world_w = fx.options.world_w,
        .world_h = fx.options.world_h,
        .chunk_size = fx.options.chunk_size,
        .load_radius = fx.options.load_radius,
        .unload_radius = fx.options.unload_radius,
        .frame_budget = fx.options.frame_budget,
        .max_resident = fx.options.max_resident,
    };
    const shadow_rc_near = ws.init(&shadow_near, near_opts, fx.specs[0..]);
    if (shadow_rc_near != ws.ERR_OK) failLine("shadow init near");
    shadow_near.priority = .nearest;
    const st_near = runConfigured(&shadow_near, .nearest);

    // 5. asset plane: blob at offset 0 (lowest), then at offset 32 (nearest).
    // engine.init runs loader.load, which clears the planes, so the host-fed
    // asset blob is installed AFTER init and BEFORE the first frame.
    if (engine.init(cart) != c.ERR_OK) failLine("engine.init asset0");
    if (asset.load(blob_low[0..low_len]) != 0) failLine("asset.load low");
    const rc_a0 = rt.configureFromAsset(0);
    if (rc_a0 != rt.ERR_OK) {
        std.debug.print("WIRE_FAIL configureFromAsset(0) rc={d} {s}\n", .{ rc_a0, rt.errorName(rc_a0) });
        std.process.exit(2);
    }
    var shadow_a0: ws.Manager = .{};
    _ = ws.init(&shadow_a0, fx.options, fx.specs[0..]);
    shadow_a0.priority = .lowest_id;
    const st_a0 = runConfigured(&shadow_a0, .lowest_id);

    if (engine.init(cart) != c.ERR_OK) failLine("engine.init asset32");
    @memset(asset.plane[0..32], 0xA5);
    @memcpy(asset.plane[32..][0..near_len], blob_near[0..near_len]);
    asset.n_bytes = @intCast(32 + near_len);
    const rc_a32 = rt.configureFromAsset(32);
    if (rc_a32 != rt.ERR_OK) {
        std.debug.print("WIRE_FAIL configureFromAsset(32) rc={d} {s}\n", .{ rc_a32, rt.errorName(rc_a32) });
        std.process.exit(2);
    }
    var shadow_a32: ws.Manager = .{};
    _ = ws.init(&shadow_a32, near_opts, fx.specs[0..]);
    shadow_a32.priority = .nearest;
    const st_a32 = runConfigured(&shadow_a32, .nearest);

    // 6. reset contract: a fresh cart load clears the wire
    if (engine.init(cart) != c.ERR_OK) failLine("engine.init reset check");
    const reset_ok = !rt.enabled() and rt.tickCount() == 0;
    rt.frameTick();
    const inert_ok = rt.tickCount() == 0;

    // 7. named error codes
    var err_ok: u32 = 0;
    var err_total: u32 = 0;
    const ea = struct {
        fn check(got: i32, want: i32, okc: *u32, tot: *u32, label: []const u8) void {
            tot.* += 1;
            if (got == want) {
                okc.* += 1;
            } else {
                std.debug.print("WIRE_ERRFAIL {s} got={d} want={d}\n", .{ label, got, want });
            }
        }
    };
    // no pak loaded
    pak.reset();
    ea.check(rt.configureFromPak(0), rt.ERR_PAK_NOT_LOADED, &err_ok, &err_total, "pak-not-loaded");
    // pak loaded, unknown index
    _ = pak.load(pak_buf[0..pak_len]);
    ea.check(rt.configureFromPak(9), rt.ERR_PAK_REGION, &err_ok, &err_total, "pak-region");
    // bad blobs (parse directly)
    var tmp: [rt.BLOB_HEADER]u8 = undefined;
    @memcpy(tmp[0..4], "XXXX");
    ea.check(rt.parseBlob(tmp[0..]), rt.ERR_BAD_SOURCE, &err_ok, &err_total, "bad-magic");
    var bad = blob_low;
    putU32(&bad, 4, 2);
    ea.check(rt.parseBlob(bad[0..low_len]), rt.ERR_BAD_SOURCE, &err_ok, &err_total, "bad-version");
    ea.check(rt.parseBlob(blob_low[0 .. low_len - 1]), rt.ERR_BAD_SOURCE, &err_ok, &err_total, "trailing");
    bad = blob_low;
    putU32(&bad, 44, 1);
    ea.check(rt.parseBlob(bad[0..low_len]), rt.ERR_BAD_SOURCE, &err_ok, &err_total, "reserved");
    bad = blob_low;
    putU32(&bad, 40, 7);
    ea.check(rt.parseBlob(bad[0..low_len]), rt.ERR_BAD_PRIORITY, &err_ok, &err_total, "priority");
    bad = blob_low;
    putU32(&bad, 8, 0);
    ea.check(rt.parseBlob(bad[0..rt.BLOB_HEADER]), rt.ERR_CHUNK_COUNT, &err_ok, &err_total, "zero-chunks");
    bad = blob_low;
    putU32(&bad, 8, 300);
    ea.check(rt.parseBlob(bad[0..low_len]), rt.ERR_CHUNK_COUNT, &err_ok, &err_total, "too-many-chunks");
    bad = blob_low;
    putF32(&bad, 28, 1.0); // unload_radius < load_radius
    ea.check(rt.parseBlob(bad[0..low_len]), ws.ERR_BAD_OPTIONS, &err_ok, &err_total, "bad-options");
    bad = blob_low;
    putU32(&bad, rt.BLOB_HEADER, 3); // wrong chunk id
    ea.check(rt.parseBlob(bad[0..low_len]), ws.ERR_SPEC_MISMATCH, &err_ok, &err_total, "spec-mismatch");
    // asset offset past extent
    @memset(asset.plane[0..16], 0);
    asset.n_bytes = 16;
    ea.check(rt.configureFromAsset(16), rt.ERR_BAD_SOURCE, &err_ok, &err_total, "asset-past-end");
    // failed configure leaves the wire unconfigured
    const off_ok = !rt.enabled();
    rt.frameTick();
    const off_tick = rt.tickCount() == 0;

    const line = struct {
        fn print(name: []const u8, s: Run, extra: []const u8) void {
            std.debug.print(
                "WIRE {s} loads={d} unloads={d} ticks={d} mismatches={d} half_built={d} pending={d} peak={d} " ++
                    "order=0x{x} unload_order=0x{x} final_visible=0x{x} state=0x{x} last_status={d} {s}\n",
                .{ name, s.loads, s.unloads, s.ticks, s.mismatches, s.half_built, s.pending, s.peak, s.order_hash, s.unload_hash, s.final_visible, s.state_hash, s.last_status, extra },
            );
        }
    };
    line.print("pak_lowest", st_low, "");
    line.print("asset_offset0_lowest", st_a0, "");
    line.print("pak_nearest", st_near, "");
    line.print("asset_offset32_nearest", st_a32, "");

    std.debug.print("BASELINE state=0x{x} runtime_reset={s} inert={s} errors_ok={d} errors_total={d} off_after_fail={s} off_tick={s}\n", .{
        base_hash,
        if (reset_ok) "YES" else "NO",
        if (inert_ok) "YES" else "NO",
        err_ok,
        err_total,
        if (off_ok) "YES" else "NO",
        if (off_tick) "YES" else "NO",
    });
    std.debug.print(
        "NEAREST checks={d} mismatch={d} differs_from_lowest={d} low_vs_near_order_differs={s} asset0_matches_paklow={s} asset32_matches_paknear={s}\n",
        .{
            st_near.nearest_checks,
            st_near.nearest_mismatch,
            st_near.nearest_differs,
            if (st_low.order_hash != st_near.order_hash) "YES" else "NO",
            if (st_a0.order_hash == st_low.order_hash and st_a0.unload_hash == st_low.unload_hash) "YES" else "NO",
            if (st_a32.order_hash == st_near.order_hash and st_a32.unload_hash == st_near.unload_hash) "YES" else "NO",
        },
    );

    const states_ok = st_low.state_hash == base_hash and st_near.state_hash == base_hash and
        st_a0.state_hash == base_hash and st_a32.state_hash == base_hash;
    std.debug.print("TIMELINE state_unchanged={s}\n", .{if (states_ok) "YES" else "NO"});

    var failed = false;
    if (st_low.mismatches != 0 or st_low.half_built != 0) failed = true;
    if (st_near.mismatches != 0 or st_near.half_built != 0 or st_near.nearest_mismatch != 0 or st_near.nearest_differs == 0) failed = true;
    if (st_a0.mismatches != 0 or st_a0.half_built != 0) failed = true;
    if (st_a32.mismatches != 0 or st_a32.half_built != 0) failed = true;
    if (!states_ok or !reset_ok or !inert_ok or !off_ok or !off_tick) failed = true;
    if (err_ok != err_total) failed = true;
    if (st_low.order_hash == st_near.order_hash) failed = true;
    if (st_a0.order_hash != st_low.order_hash or st_a32.order_hash != st_near.order_hash) failed = true;
    if (failed) std.process.exit(3);
}
