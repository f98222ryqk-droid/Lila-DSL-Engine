//! ============================================================================
//! turbo_boot.zig — turbo_rush's Mosaic boot (slice 3b: real shading).
//! ============================================================================
//!
//! The frame comes from the game's own mesh draw list (road slabs, ramps,
//! cars, coins, trees). Each captured instance is written as a 64-byte Mosaic
//! row and solved by the MODERN plane that `lilac render` emitted
//! (`turbo_rush_render.zig`, generated — never hand-edited). Slice 3b adds the
//! SHADING, all analytic:
//!
//!   * one soft ground blob per body (sized from its footprint, darker at the
//!     contact point) — no shadow map
//!   * GGX specular + a Schlick rim on the car bodies and the coins, using the
//!     octahedral normal the kernel decodes and the modern kernel's fast
//!     reciprocal square root (historical name `mqFastRsqrtFma`: it is the
//!     WGSL-bit-identical mul/add Newton form, not a fused FMA)
//!   * boost/tail-light bloom: a bright core plus a soft falloff, added after
//!     lighting and before the tone map
//!   * ACES tone map, then the display transfer (gamma 2.0, ties up)
//!
//! WHICH ARM EACH ROW USES (printed every frame):
//!   box      ground slabs, road pieces, bodies that are not round
//!   capsule  wheels (a thin disc becomes a rounded pill, yaw arm)
//!   sphere   coins and the small tail-light cubes (the glow cores)
//!   mesh     the car body (its own 10-byte meshlet; the arm solves the BOUND,
//!            so the silhouette still comes from the body's box rows)
//!
//! No disc prim exists on this path and no pass-through pixel. The old route
//! is refused by name (`legacyRemoved`).

const std = @import("std");
const builtin = @import("builtin");
const c = @import("core.zig");

// The browser host (wasm32-freestanding) imports this renderer, but it has no
// stderr and no process exit. Keep every diagnostic and probe exit exactly as
// it was on native targets; on wasm they are compile-time no-ops/traps so the
// freestanding build does not pull in std.Io.Threaded or std.process.
const is_wasm = builtin.os.tag == .freestanding;
fn dbgPrint(comptime fmt: []const u8, args: anytype) void {
    if (comptime !is_wasm) std.debug.print(fmt, args);
}
fn dbgExit(code: u8) noreturn {
    if (comptime is_wasm) {
        @trap();
    } else {
        std.process.exit(code);
    }
}
const dl = @import("drawlist.zig");
const gen = @import("turbo_rush_render.zig");
// v95: the HUD's glyph table is the ENGINE's one 5x7 font (engine.zig's
// glyph5x7) — this module holds no font of its own.
const eng = @import("engine.zig");
const ent = @import("entity.zig");
const softshadow = @import("softshadow.zig");
const texatlas = @import("texatlas.zig");

pub const BOOT_LINE = "boot: Mosaic modern plane — turbo_rush (3D rows + analytic shading, no discs)";

/// The named refusal for the removed route. Never a silent fallback.
pub fn legacyRemoved() noreturn {
    dbgPrint(
        "E_LEGACY_PATH_REMOVED: turbo_rush boots through Mosaic only; the old pass-through renderer was removed\n",
        .{},
    );
    dbgExit(2);
}

pub fn isTurboCart(path: []const u8) bool {
    if (std.mem.indexOf(u8, path, "turbo_rush") == null) return false;
    // this cart's world is plain draw3d calls: turn their capture ON, so the
    // mesh list holds the real instances (never hashed, never in c.mem)
    dl.capture_plain = true;
    return true;
}

/// The gate's corruption levers.
pub var corrupt_no_hits: bool = false;

/// Q12: THE RAMP PROBE. The cart spawns its first ramp at frame 900 (its own
/// `t % 300 == 0 && dist > 250` gate: dist is 114.62 at frame 300), so the
/// 300-frame gate never contains one. This probe runs on the LAST rendered
/// frame of a longer run, where a ramp exists and is near the camera.
pub var ramp_probe: bool = false;
pub var ramp_probe_frame: u32 = 0;
/// WHICH face the probe measures: the ramp's colour by default, the coin's
/// under `--coin-probe`. One recorder, one law, two objects (Q13).
pub var probe_rgba: u32 = 0xFF9F1CFF;
pub var probe_name: []const u8 = "RAMP";
pub var probe_err: []const u8 = "E_RAMP";
/// 0 = the colour alone names the rows (the ramp); TOK_COIN = only the coin's
/// own rows count, so the 0xFFC93CFF sparks cannot stand in for it.
pub var probe_token: u16 = 0;
/// rows per item that the shape check demands (0 = no shape check): the coin
/// is 16 triangles = 16 rows; a traffic body is a 12-triangle mesh whose array
/// cell count doubles it to 24, and a truck draws more than one body instance,
/// so the car leg only counts.
pub var probe_per: u32 = 0;
/// the probe's verdict: 0 ok, 1 no rows, 2 no pixels, 3 colour. The RUNNER
/// exits with it AFTER the frame's picture is written, so a failure keeps its
/// evidence (.ppm) beside the named error.
pub var ramp_rc: u8 = 0;
/// the gate's lever: drop every ramp instance before any arm sees it, so the
/// ramp rows leave the draw list and the probe fails by name
pub var corrupt_ramp: bool = false;
pub var corrupt_coin: bool = false;
/// Q14: `coin_box` draws the coin's OLD axis-aligned bound row (the shell the
/// disc replaced) so the shape check has teeth; `coin_max` tracks the busiest
/// frame's coin count for the row budget.
pub var coin_box: bool = false;
pub var coin_max: bool = false;
/// Q15 lever: every traffic body skipped before its rows exist.
pub var corrupt_car: bool = false;
/// Q13: print the live entity counts at every 300th frame, so a claim about
/// "never spawned / never drawn" is a number, not a reading of one window.
pub var census: bool = false;

/// Q14: the coins the frame's mesh list holds, by the same colour-and-size test
/// the row builder uses to tag them.
pub fn coinInstances() u32 {
    const n = dl.meshCount();
    const inst = dl.meshRawPtr();
    var k: u32 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const mi = inst[i];
        if (mi.rgba != 0xFFC93CFF) continue;
        const bb = meshAabbOf(mi.v_arr) orelse continue;
        const lh = [3]f32{ (bb[3] - bb[0]) * 0.5, (bb[4] - bb[1]) * 0.5, (bb[5] - bb[2]) * 0.5 };
        const maxe = @max(lh[0], @max(lh[1], lh[2]));
        if (maxe > 0.4 and maxe < 1.0) k += 1;
    }
    return k;
}

/// Q15: the traffic bodies the frame's mesh list holds, by the same is_car shape
/// test the row builder uses to tag them.
pub fn trafficInstances() u32 {
    const n = dl.meshCount();
    const inst = dl.meshRawPtr();
    var k: u32 = 0;
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const mi = inst[i];
        const bb = meshAabbOf(mi.v_arr) orelse continue;
        const lh = [3]f32{ (bb[3] - bb[0]) * 0.5, (bb[4] - bb[1]) * 0.5, (bb[5] - bb[2]) * 0.5 };
        const maxe = @max(lh[0], @max(lh[1], lh[2]));
        const asa = @abs(q88(c.sinA(@intCast(mi.yaw & 0x0FFF))));
        const aca = @abs(q88(c.cosA(@intCast(mi.yaw & 0x0FFF))));
        const hy = asa * lh[0] + aca * lh[1];
        const cx = q88(mi.mx);
        const cy = q88(mi.my);
        const cz = q88(mi.mz);
        if (maxe > 1.1 and maxe < 5.0 and hy < 0.95 and
            distCam(cx, cy, cz) > @sqrt(lh[0] * lh[0] + lh[1] * lh[1] + lh[2] * lh[2]) + 0.25) k += 1;
    }
    return k;
}

/// One line: frame, then the live count of every entity type, in the cart's
/// own declaration order (t5 = Ramp, t6 = Coin).
pub fn printCensus(f: u32) void {
    var tt: u32 = 0;
    dbgPrint("CENSUS f={d}", .{f});
    while (tt < c.n_entities) : (tt += 1) {
        dbgPrint(" t{d}={d}", .{ tt, ent.count(tt) });
    }
    dbgPrint("\n", .{});
}
/// breaks the GGX denominator (the shading law must catch it)
pub var corrupt_shading: bool = false;
pub var dbg: bool = false;
pub var dbg_ids: [512 * 384]u32 = undefined;
pub var dump_near: bool = false;
pub var cur_frame: u32 = 0;
/// `--row-probe-after`: simulate ONE frame, draw it, then shade three real
/// rows (road, grass, car) through this file's law beside an f64 twin of the
/// same law. Fewer than three colour rows is a HARD exit (3), never a quiet
/// pass: a probe that measured nothing must not look like a probe that agreed.
pub var row_probe_after: bool = false;
/// `--corrupt-road-colour`: the gate's lever — shift every road row colour by
/// 8 codes, so the six-point road pixel check must fail by name.
pub var corrupt_road_colour: bool = false;
/// `--dbg-mesh1`: the slice's STEP 1 count. For every captured instance it
/// prints how many triangles the mesh really has (i_arr corners / 3) and how
/// many primitives the arm emits for it. One line per instance, numbers only.
pub var dbg_mesh1: bool = false;
/// `--dbg-mesh-verts <i>`: dump instance i's LOCAL vertices and index triples
/// (the meshlet's real triangle list) so the shapes can be read as numbers.
pub var dbg_mesh_verts: i32 = -1;
/// `--mesh-probe`: after a frame is drawn, measure the DRAWN shape of one
/// coin, one traffic body and one ramp (see meshProbe).
pub var mesh_probe: bool = false;
/// `--corrupt-mesh-bound`: the gate's revert lever. Draw the meshlet's bound
/// sphere again — ONE row per instance, the pre-slice arm — so every triangle
/// check must fail by name.
pub var corrupt_mesh_bound: bool = false;
/// Slice E2: opt-in all-caster shadow rows (runner --all-casters or the
/// cart's shadow_casters(1)). Default false keeps every old cart identical.
pub var all_casters: bool = false;

/// The row token the boot stamps so the probe can find an object's rows.
/// DEBUG ONLY: the token is the kernel's id word and is never hashed.
const TOK_OTHER: u16 = 1;
/// A per-INSTANCE tag: 1024 + the draw-list index. The 16 dashes sit next to
/// each other in the row plane, so a class tag cannot tell them apart (a
/// span walk merged three of them, 128 rows). One tag per instance does, and
/// it is the same tag on the bound row the revert lever emits, so the probe
/// measures the same object on both arms. DEBUG ONLY — never hashed.
const TOK_INST: u16 = 1024;
pub const TOK_TRAFFIC: u16 = 3;
const TOK_RAMP: u16 = 4;
pub const TOK_COIN: u16 = 5;

/// Per-frame counters for the gate.
pub var last_rows: u32 = 0;
pub var last_hits: u32 = 0;
pub var last_box: u32 = 0;
pub var last_capsule: u32 = 0;
pub var last_sphere: u32 = 0;
pub var last_mesh: u32 = 0;

// ---- v95: the HUD's text rows (the modern plane's glyph arm) ----
/// rows the HUD submitted this frame (one per inked glyph) and the glyphs
/// they carry — module statics, never hashed, printed by the runner.
pub var hud_rows: u32 = 0;
pub var hud_glyphs: u32 = 0;
/// the gate's lever: every glyph row is still submitted, with NO ink in its
/// bits, so the text arm must draw nothing and the HUD pixel check must fail.
pub var corrupt_glyph: bool = false;
/// the HUD's colours — the gate checks these exact bytes in the PPM.
pub const HUD_WHITE: u32 = 0xFFFFFFFF;
/// the row's colour packet is 0xRRGGBBAA (the world's rows pack it the same
/// way), so this is the game's own #D23F amber with a full alpha.
pub const HUD_ACCENT: u32 = 0xFFD23FFF;
/// the shading-law probe's last reading (expected vs actual, in codes)
pub var law_worst: u32 = 0;

/// The plane's row ceiling. One row is one TRIANGLE of a mesh now, so a frame
/// with 24-triangle props needs several hundred rows (measured: 606 at frame
/// 299, against 167 rows when a mesh was a single bound).
const MAX_ROWS: usize = 4096;
const AABB_CACHE: usize = 64;
const MAX_BODIES: usize = 256;
const MAX_BLOOM: usize = 8;

const SUN = [3]f32{ 0.41, -0.5, 0.74 };

// ---------------- Q18: ONE SUN, ONE SHADOW MAP (default OFF) --------------
// The pass is a RENDER-TIME buffer: sh_depth lives outside c.mem, so turning
// shadows on moves no hashed byte (measured: seed 7/300 frames is
// 0x10C40DB5022A35A5 both ways). With the flag ON every LIT pixel's direct
// term changes, so the accepted pixel laws (road 154,159,169; grass
// 159,210,158; coin 225,217,149; ramp 226,208,96; car bodies; dash) hold only
// with the flag OFF. That is why the default is off.
pub var shadows: bool = false;

// ---- Slice S3: opt-in full feature set (cart opcodes shadow_casters+shadow_pcss).
pub var s3_no_textures: bool = false;
pub var s3_no_shadows: bool = false;
pub var s3_no_hud: bool = false;
pub var s3_sab_tex: bool = false;
pub var s3_sab_shadow: bool = false;
pub var s3_sab_hud: bool = false;
pub var s3_seen: bool = false;
pub var s3_tex_landed: bool = false;
pub var s3_shadow_landed: bool = false;
pub var s3_hud_landed: bool = false;
pub var s3_tex_samples: u64 = 0;
pub var s3_tex_tiles: u32 = 0;
pub var s3_hud_ink: u64 = 0;
var s3_frame: bool = false;
/// Q20 diagnostic: the camera this frame's rows were built for.
pub var sh_cam: [3]f32 = .{ 0.0, 0.0, 0.0 };
/// The gate's lever: the visibility term is forced to 1 (the map behaves as if
/// it were clear), so a shadowed pixel must come back lit and the leg fails.
pub var corrupt_shadow: bool = false;
/// Diagnostics the runner prints: casters found and texels the pass wrote.
pub var shadow_casters: u32 = 0;
pub var shadow_texels: u32 = 0;

// ---------------- R1: the render bench (default OFF, measurement only) -----
// `--bench-render` (runner) sets `bench_on` AND makes the runner compose EVERY
// frame. Without that flag no clock here runs and no pixel changes. Every stage
// is a pair of `eng.nowNs()` calls — clock_gettime(MONOTONIC), the same clock
// `--timings` uses. All module state, never hashed.
//
// What each stage owns, and what it does NOT:
//   rows       buildRows() whole: the instance pass, the triangle packing and
//              the HUD rows.
//   rows_mesh    of which: writeDiscRows/writeTriRows (one row a triangle).
//   rows_hud     buildHudRows.
//   shadow     buildShadowMap + buildKernelShadow (only with --shadows).
//   kernel     the row loop of one 8-pixel lane group: gen.mqKernel8 for every
//              row, plus the winner pick. `kernel_calls` counts the calls.
//   shade      the lane pass of that same group: the bloom scan, shadeHit (the
//              ground blob, GGX, the vis term), fog, tone map and transfer.
//              bloom/tone map cannot be clocked apart from shadeHit without a
//              pair a LANE (12.3M pairs a frame), so they stay inside it.
//   total      one pair around renderFrame.
// A stage number includes its own clock pair; `clock_pair_ns` prints what one
// pair costs, measured, so the reader can subtract it.
pub const B_ROWS: usize = 0;
pub const B_MESH: usize = 1;
pub const B_HUD: usize = 2;
pub const B_SHADOW: usize = 3;
pub const B_KERNEL: usize = 4;
pub const B_SHADE: usize = 5;
const B_N: usize = 6;
pub var bench_on: bool = false;
var bench_ns: [B_N]u64 = .{0} ** B_N;
var bench_calls: [B_N]u64 = .{0} ** B_N;
var bench_kernel_calls: u64 = 0;
var bench_kind_calls: [8]u64 = .{0} ** 8; // kernel calls a frame, by row kind
// R2: the mesh arm timed on its own. A clock pair a call is 115 ns against a
// mesh call's 1,657, so the pair is 7% of what it measures; the printed
// ns_per_call includes it and the pair cost is printed beside it.
var bench_mesh_ns: u64 = 0;
var bench_mesh_calls: u64 = 0;
/// R2: time the mesh arm on its own. Off by default, because a clock pair a
/// call is 150 ns against a mesh call's 180 and would distort the table.
pub var bench_mesh_time: bool = false;
/// R2 bench lever: drop the mesh rows from the paint loop, so the kernel stage
/// can be measured with and without them. The picture is WRONG with this on.
pub var bench_skip_mesh: bool = false;
/// R4 bench lever: drop ONE row kind from the paint loop, so each arm's share
/// of the kernel stage can be measured by difference (the same method R2 used
/// for the mesh). -1 keeps every row. The picture is WRONG with this on.
pub var bench_skip_arm: i32 = -1;
/// R5 bench lever: split the shade stage by dropping one of its parts a pixel:
/// 1 bloom scan, 2 shadeHit, 3 fog, 4 tone map and transfer, 5 the ground blob,
/// 6 the GGX rim. -1 keeps everything. The picture is WRONG with this on.
pub var bench_skip_shade: i32 = -1;
/// R8 bench lever: skip the winner pick loop after the kernel call, so the box
/// arm's cost splits into the call itself and the loop around it. The picture
/// is WRONG with this on.
pub var bench_skip_winner: bool = false;
/// R5: box calls that took the identity-rotor path and calls that did not.
var bench_box_fast: u64 = 0;
var bench_box_gen: u64 = 0;
var bench_groups: u64 = 0;
var bench_cull_rows: u64 = 0; // rows a frame the box test could vouch for
var bench_culled: u64 = 0; // (row, lane group) pairs the cull skipped
var bench_skip_kind: u64 = 0; // diagnostic: rows rejected by each guard
var bench_skip_rb: u64 = 0;
var bench_skip_fz: u64 = 0;
var bench_dead_point: u64 = 0; // rows a frame with a zero extent
var bench_dead_behind: u64 = 0; // rows a frame entirely behind the eye
var bench_dead: u64 = 0; // (row, lane group) pairs the dead rule skipped
var bench_frames: u64 = 0;
var bench_total_ns: u64 = 0;

inline fn bclock() u64 {
    return if (bench_on) eng.nowNs() else 0;
}
inline fn bstage(stage: usize, t0: u64) void {
    if (bench_on) {
        bench_ns[stage] +%= eng.nowNs() -| t0;
        bench_calls[stage] +%= 1;
    }
}

/// One machine-readable line a stage: `BENCH stage=<name> frames=<n>
/// total_ms=<x> ms_per_frame=<y> calls=<n> ns_per_call=<z>`, then a line with
/// the kernel call count, the lane groups and the measured cost of one clock
/// pair. The pair cost is measured here (1,000 empty pairs) because every stage
/// number carries it.
pub fn printBench() void {
    if (!bench_on or bench_frames == 0) return;
    var k: u32 = 0;
    var pair_ns_total: u64 = 0;
    while (k < 1000) : (k += 1) {
        const a = eng.nowNs();
        const b = eng.nowNs();
        pair_ns_total +%= b -| a;
    }
    const names = [_][]const u8{ "rows", "rows_mesh", "rows_hud", "shadow", "kernel", "shade" };
    const nf: f64 = @floatFromInt(bench_frames);
    for (bench_ns, 0..) |ns, si| {
        const ms_total = @as(f64, @floatFromInt(ns)) / 1e6;
        const calls: f64 = @floatFromInt(@max(bench_calls[si], 1));
        dbgPrint("BENCH stage={s} frames={d} total_ms={d:.3} ms_per_frame={d:.4} calls={d} ns_per_call={d:.1}\n", .{
            names[si], bench_frames, ms_total, ms_total / nf, bench_calls[si],
            @as(f64, @floatFromInt(ns)) / calls,
        });
    }
    const tot_ms = @as(f64, @floatFromInt(bench_total_ns)) / 1e6;
    dbgPrint("BENCH stage=total frames={d} total_ms={d:.3} ms_per_frame={d:.4} calls={d} ns_per_call={d:.1}\n", .{
        bench_frames, tot_ms, tot_ms / nf, bench_frames,
        @as(f64, @floatFromInt(bench_total_ns)) / nf,
    });
    dbgPrint("BENCH kernel_calls={d} lane_groups={d} clock_pair_ns={d:.1} kernels_per_group={d:.1} culled_pairs={d} cullable_rows_per_frame={d:.1}\n", .{
        bench_kernel_calls, bench_groups, @as(f64, @floatFromInt(pair_ns_total)) / 1000.0,
        @as(f64, @floatFromInt(bench_kernel_calls)) / @as(f64, @floatFromInt(@max(bench_groups, 1))),
        bench_culled, @as(f64, @floatFromInt(bench_cull_rows)) / nf,
    });
    dbgPrint("BENCH skips kind={d} rb={d} fz={d} dead_point={d} dead_behind={d} dead_pairs={d} (rows over the run)\n", .{ bench_skip_kind, bench_skip_rb, bench_skip_fz, bench_dead_point, bench_dead_behind, bench_dead });
    dbgPrint("BENCH box paths ident_rotor={d} general={d} (kernel calls over the run)\n", .{ bench_box_fast, bench_box_gen });
    dbgPrint("BENCH occl off={} rejected={d} box={d} mesh={d} (row-group calls over the run)\n", .{ occl_off, occl_rejected, occl_box_rejected, occl_mesh_rejected });
    const bpx: f64 = @floatFromInt(@max(bench_blob_px, 1));
    dbgPrint("BENCH blob grid global={d} cell_entries={d}\n", .{ blob_nglob, blob_entries });
    {
        const rnf: f64 = @floatFromInt(@max(bench_frames, 1));
        const gn: f64 = @floatFromInt(@max(r9_gs_n, 1));
        const gsf: f64 = @floatFromInt(@max(bench_groups, 1));
        dbgPrint("BENCH r9 bloomTiles={d:.4} rowScreen={d:.4} buckets={d:.4} blobGrid={d:.4} tileLoops={d:.4} (ms a frame)\n", .{
            @as(f64, @floatFromInt(r9_ns[0])) / 1e6 / rnf,
            @as(f64, @floatFromInt(r9_ns[1])) / 1e6 / rnf,
            @as(f64, @floatFromInt(r9_ns[2])) / 1e6 / rnf,
            @as(f64, @floatFromInt(r9_ns[3])) / 1e6 / rnf,
            @as(f64, @floatFromInt(r9_ns[4])) / 1e6 / rnf,
        });
        dbgPrint("BENCH r9 groupSetup ns_per_group={d:.1} (1 in 16 sampled, includes the clock pair) ms_per_frame={d:.3} groups={d}\n", .{
            @as(f64, @floatFromInt(r9_gs_ns)) / gn,
            (@as(f64, @floatFromInt(r9_gs_ns)) / gn) * gsf / 1e6 / rnf,
            bench_groups,
        });
    }
    dbgPrint("BENCH blob grid bodies={d:.1} ground_px={d} candidates={d} per_px={d:.2} (the walk before the grid tested every body: {d:.1} a pixel)\n", .{
        @as(f64, @floatFromInt(bench_blob_nb)) / @as(f64, @floatFromInt(@max(bench_blob_frames, 1))),
        bench_blob_px,
        bench_blob_cand,
        @as(f64, @floatFromInt(bench_blob_cand)) / bpx,
        @as(f64, @floatFromInt(bench_blob_nb)) / @as(f64, @floatFromInt(@max(bench_blob_frames, 1))),
    });
    dbgPrint("BENCH kinds sphere={d} glow={d} box={d} capsule={d} mesh={d} text={d} (kernel calls over the run)\n", .{ bench_kind_calls[0], bench_kind_calls[1], bench_kind_calls[2], bench_kind_calls[4], bench_kind_calls[5], bench_kind_calls[6] });
    if (bench_mesh_calls > 0) {
        const mm = @as(f64, @floatFromInt(bench_mesh_ns)) / 1e6;
        dbgPrint("BENCH mesh_arm calls={d} total_ms={d:.3} ms_per_frame={d:.4} ns_per_call={d:.1} (includes one clock pair a call)\n", .{
            bench_mesh_calls, mm, mm / nf, @as(f64, @floatFromInt(bench_mesh_ns)) / @as(f64, @floatFromInt(bench_mesh_calls)),
        });
    }
}

const SHADOW_N: u32 = 256; // texels per side
const SHADOW_FAR: f32 = 1e30;
const SHADOW_BIAS: f32 = 0.08; // world units along the sun
var sh_depth: [SHADOW_N * SHADOW_N]f32 = undefined;
var sh_axis = [3]f32{ 0.0, 1.0, 0.0 }; // from the sun toward the scene
var sh_u = [3]f32{ 1.0, 0.0, 0.0 };
var sh_v = [3]f32{ 0.0, 0.0, 1.0 };
var sh_min_u: f32 = 0.0;
var sh_min_v: f32 = 0.0;
var sh_scale: f32 = 1.0; // texels per world unit
var sh_ready = false;

fn shNorm(a: [3]f32) [3]f32 {
    const l = @sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]);
    if (l <= 1e-9) return .{ 0, 1, 0 };
    return .{ a[0] / l, a[1] / l, a[2] / l };
}
fn shCross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
fn shDot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// A row's world radius: the ellipsoid bound's largest half extent. Mesh rows
/// (kind 5) pack a meshlet id in p0, so their radius comes from the AABB the
/// arm was built from instead — clamped, since a car body is 1..3 units.
fn rowRadius(r: gen.MqRow) f32 {
    if (r.kind == 0 or r.kind == 2 or r.kind == 3) {
        var m: f32 = 0;
        const arr = [3]f32{ r.p0, r.p1, r.p2 };
        for (arr) |v| {
            if (v > 1e-6 and v < 1e6) {
                // the reciprocal convention: a BOX row stores 1/h (a linear
                // slab law), so its half extent is 1/p — a SPHERE row stores
                // 1/r^2 (a quadratic law), so its radius is 1/sqrt(p). Mixing
                // the two is the R3 bug in either direction.
                const hx = if (r.kind == 2) 1.0 / v else 1.0 / @sqrt(v);
                if (hx > m and hx < 40.0) m = hx;
            }
        }
        return wmax(m, 0.12);
    }
    if (r.kind == 5 and all_casters and r.r > 0.0) return r.r; // E2: the triangle's own bound
    return 1.1; // a mesh/tri row: its own AABB, clamped to a car body's size
}

/// E2: a ground/plane row is a receiver, never a caster. The old path used
/// `rad > 4` for this; the opt-in path keeps that test only for low, wide rows
/// so a wide wall (high cz) casts.
fn receiverRow(r: gen.MqRow) bool {
    return r.cz < 0.6 and rowRadius(r) > 4.0;
}

// Per-frame shadow inputs: each row's radius, light-space coordinates and the
// 90-unit camera test. The light basis is fixed for the frame, so every pass
// and every worker reads the same values instead of repeating the dots and
// the radius sqrt/divides.
var row_rad_cache: [MAX_ROWS]f32 = undefined;
var row_su_cache: [MAX_ROWS]f32 = undefined;
var row_sv_cache: [MAX_ROWS]f32 = undefined;
var row_sd_cache: [MAX_ROWS]f32 = undefined;
var row_in90_cache: [MAX_ROWS]bool = undefined;
fn fillShadowCache(nr: u32) void {
    @setFloatMode(.strict);
    const l = shNorm([3]f32{ SUN[0], SUN[1], SUN[2] });
    sh_axis = .{ -l[0], -l[1], -l[2] };
    const helper: [3]f32 = if (@abs(sh_axis[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
    sh_u = shNorm(shCross(helper, sh_axis));
    sh_v = shCross(sh_axis, sh_u);
    var ri: u32 = 0;
    while (ri < nr) : (ri += 1) {
        const r = rows[ri];
        const cc = [3]f32{ r.cx, r.cy, r.cz };
        row_rad_cache[ri] = rowRadius(r);
        row_su_cache[ri] = shDot(cc, sh_u);
        row_sv_cache[ri] = shDot(cc, sh_v);
        row_sd_cache[ri] = shDot(cc, sh_axis);
        if (s3_frame) {
            const ddx = r.cx - sh_cam[0]; const ddy = r.cy - sh_cam[1]; const ddz = r.cz - sh_cam[2];
            row_in90_cache[ri] = !(ddx * ddx + ddy * ddy + ddz * ddz > 90.0 * 90.0);
        } else row_in90_cache[ri] = true;
    }
}

/// Fit a light-space ortho frustum to the frame's casters and rasterize each
/// one as the disc it projects to (a sphere is a disc under an ortho sun).

// ---------------- Q20b: the kernel's own map ----------------
// turbo_rush never uploaded a shadow map, so the kernel's 7th lane word was
// always 1.0 (lit). This builds the kernel's 64x64 map from the SAME casters
// and the SAME light basis as buildShadowMap, in the kernel's own layout:
// a word is the caster depth along `axis` (p . axis), a miss is 1e9, and a tap
// is lit when `pd <= d` — so each caster is written 0.5 * radius in front of
// its centre against the receiver's `pd = p . axis - 0.08`.
//
// The box is 64 units square around the camera, not a fit over every caster:
// a fit over all of them spread 202 units and left 19 of 4,096 texels set
// (3.22 units a texel), which is no shadow at all. At 1.016 units a texel the
// kernel does shadow the same pixels the CPU does, but weaker: a planter is
// about 0.5 units, so the 4-tap PCF averages mostly lit taps. Measured frame
// 299, seed 7: (208,237) on 129,137,152 off 141,149,165 = 12 codes against the
// CPU's 27, and 12,077 differing pixels against the CPU's 14,312.
var gen_sh_words: [65552]u32 = [_]u32{0} ** 65552;
pub var ks_minu: f32 = 0.0;
var ks_minv: f32 = 0.0;
var ks_scale: f32 = 1.0;
var ks_on: bool = false;
fn buildKernelShadow(nr: u32) void {
    const far_bits: u32 = @bitCast(@as(f32, 1.0e9));
    @memset(gen_sh_words[0..65536], far_bits);
    const half: f32 = 32.0;
    const min_u: f32 = shDot(sh_cam, sh_u) - half;
    const min_v: f32 = shDot(sh_cam, sh_v) - half;
    const scale: f32 = 255.0 / (half * 2.0);
    var kwu: [256]f32 = undefined;
    var kwv: [256]f32 = undefined;
    {
        var ti: u32 = 0;
        while (ti < 256) : (ti += 1) {
            const tf: f32 = @floatFromInt(ti);
            kwu[ti] = min_u + (tf + 0.5) / scale;
            kwv[ti] = min_v + (tf + 0.5) / scale;
        }
    }
    var ri: u32 = 0;
    while (ri < nr) : (ri += 1) {
        const r = rows[ri];
        if (r.kind == 4 or r.kind == 6) continue;
        const rad = row_rad_cache[ri];
        if (all_casters) {
            if (r.cz < 0.6 and rad > 4.0) continue;
        } else if (rad > 4.0) continue;
        const cu = row_su_cache[ri];
        const cv = row_sv_cache[ri];
        const cd = row_sd_cache[ri] - rad * 0.5;
        const x0: i32 = @intFromFloat(@floor((cu - rad - min_u) * scale));
        const x1: i32 = @intFromFloat(@ceil((cu + rad - min_u) * scale));
        const y0: i32 = @intFromFloat(@floor((cv - rad - min_v) * scale));
        const y1: i32 = @intFromFloat(@ceil((cv + rad - min_v) * scale));
        const rad2 = rad * rad;
        const ys: i32 = if (y0 < 0) 0 else y0;
        const ye: i32 = if (y1 > 255) 255 else y1;
        const xs: i32 = if (x0 < 0) 0 else x0;
        const xe: i32 = if (x1 > 255) 255 else x1;
        var y: i32 = ys;
        while (y <= ye) : (y += 1) {
            const wv = kwv[@intCast(y)];
            const dv = wv - cv;
            const dv2 = dv * dv;
            const rowi: usize = @as(usize, @intCast(y)) * 256;
            var x: i32 = xs;
            while (x <= xe) : (x += 1) {
                const du = kwu[@intCast(x)] - cu;
                if (du * du + dv2 > rad2) continue;
                const idx: usize = rowi + @as(usize, @intCast(x));
                const cur: f32 = @bitCast(gen_sh_words[idx]);
                if (cd < cur) gen_sh_words[idx] = @bitCast(cd);
            }
        }
    }
    gen_sh_words[65536 + 0] = @bitCast(min_u);
    gen_sh_words[65536 + 1] = @bitCast(min_v);
    gen_sh_words[65536 + 2] = @bitCast(scale);
    gen_sh_words[65536 + 3] = @bitCast(@as(f32, 1.0));
    gen_sh_words[65536 + 4] = @bitCast(sh_axis[0]);
    gen_sh_words[65536 + 5] = @bitCast(sh_axis[1]);
    gen_sh_words[65536 + 6] = @bitCast(sh_axis[2]);
    gen_sh_words[65536 + 7] = @bitCast(sh_u[0]);
    gen_sh_words[65536 + 8] = @bitCast(sh_u[1]);
    gen_sh_words[65536 + 9] = @bitCast(sh_u[2]);
    gen_sh_words[65536 + 10] = @bitCast(sh_v[0]);
    gen_sh_words[65536 + 11] = @bitCast(sh_v[1]);
    gen_sh_words[65536 + 12] = @bitCast(sh_v[2]);
    gen_sh_words[65536 + 13] = @bitCast(@as(f32, 0.08));
    gen_sh_words[65536 + 14] = @bitCast(1.0 / scale);
    gen_sh_words[65536 + 15] = 0;
    ks_minu = min_u;
    ks_minv = min_v;
    ks_scale = scale;
    ks_on = true;
    gen.setShadow(&gen_sh_words);
}

/// gen.mqShadowVisPre, reading the same map words and frustum values, with
/// the 2x2 interior case free of per-tap bounds branches.
inline fn localKernelShadowVis(px: f32, py: f32, pz: f32) f32 {
    @setFloatMode(.strict);
    if (!ks_on) return 1.0;
    const uu = (px * sh_u[0] + py * sh_u[1] + pz * sh_u[2] - ks_minu) * ks_scale;
    const vv = (px * sh_v[0] + py * sh_v[1] + pz * sh_v[2] - ks_minv) * ks_scale;
    const pd = px * sh_axis[0] + py * sh_axis[1] + pz * sh_axis[2] - 0.08;
    const sn: f32 = 256.0;
    if (!(uu >= 0.0) or !(uu < sn) or !(vv >= 0.0) or !(vv < sn)) return 1.0;
    var lit: u32 = 0;
    if (uu >= 0.5 and uu < 255.5 and vv >= 0.5 and vv < 255.5) {
        // uu-0.5 is non-negative and below 255, so truncation equals the floor.
        const x0: i32 = @intFromFloat(uu - 0.5);
        const y0: i32 = @intFromFloat(vv - 0.5);
        const ix: usize = @intCast(x0);
        const iy: usize = @intCast(y0);
        const row0 = iy * 256 + ix;
        const d00: f32 = @bitCast(gen_sh_words[row0]);
        const d10: f32 = @bitCast(gen_sh_words[row0 + 1]);
        const d01: f32 = @bitCast(gen_sh_words[row0 + 256]);
        const d11: f32 = @bitCast(gen_sh_words[row0 + 257]);
        if (pd <= d00) lit += 1;
        if (pd <= d10) lit += 1;
        if (pd <= d01) lit += 1;
        if (pd <= d11) lit += 1;
    } else {
        const x0: i32 = @intFromFloat(@floor(uu - 0.5));
        const y0: i32 = @intFromFloat(@floor(vv - 0.5));
        var i: i32 = 0;
        while (i < 2) : (i += 1) {
            var j: i32 = 0;
            while (j < 2) : (j += 1) {
                const x = x0 + j;
                const y = y0 + i;
                if (x < 0 or y < 0 or x >= 256 or y >= 256) {
                    lit += 1;
                } else {
                    const d: f32 = @bitCast(gen_sh_words[@as(usize, @intCast(y)) * 256 + @as(usize, @intCast(x))]);
                    if (pd <= d) lit += 1;
                }
            }
        }
    }
    return @as(f32, @floatFromInt(lit)) * 0.25;
}

/// FMA render cleanup: one fast reciprocal square root definition, not two.
/// The modern kernel already emits the scalar twin's exact mul/add Newton
/// steps (its historical name is `mqFastRsqrtFma`; it is not a fused op so
/// Zig and WGSL stay bit-identical). Reuse lane 0 of the generated function
/// instead of keeping a second hand-written copy here.
inline fn localFastRsqrt1(x: f32) f32 {
    @setFloatMode(.strict);
    const v = gen.mqFastRsqrtFma(@as(gen.VF8, @splat(x)));
    return v[0];
}
inline fn localConeAliveFast(row: u32, dx: BoxVF8, dy: BoxVF8, dz: BoxVF8, inv_r: BoxVF8) gen.VB8 {
    @setFloatMode(.strict);
    if (row_cone_early[row]) return @splat(true);
    const cos_phi = (dx * boxVf(row_cone_lx[row]) + dy * boxVf(row_cone_ly[row]) + dz * boxVf(row_cone_lz[row])) * boxVf(row_cone_invd[row]) * inv_r;
    return cos_phi >= boxVf(row_cone_cost[row]);
}

fn buildShadowMap(nr: u32) void {
    shadow_casters = 0;
    shadow_texels = 0;
    sh_ready = false;
    if (nr == 0) return;
    fillShadowCache(nr);

    // 1. the casters' extent in light space
    var min_u: f32 = 1e30;
    var max_u: f32 = -1e30;
    var min_v: f32 = 1e30;
    var max_v: f32 = -1e30;
    var ri: u32 = 0;
    while (ri < nr) : (ri += 1) {
        const r = rows[ri];
        if (r.kind == 4 or r.kind == 6) continue; // ramp, HUD glyph: no cast
        if (s3_frame and !row_in90_cache[ri]) continue;
        const rad = row_rad_cache[ri];
        // a road/grass plane is a RECEIVER, never a caster (it would shadow the
        // whole scene under itself): flat (thin y) and wide is the signature
        if (all_casters) {
            if (r.cz < 0.6 and rad > 4.0) continue;
        } else if (rad > 4.0) continue;
        const du = row_su_cache[ri];
        const dv = row_sv_cache[ri];
        if (du - rad < min_u) min_u = du - rad;
        if (du + rad > max_u) max_u = du + rad;
        if (dv - rad < min_v) min_v = dv - rad;
        if (dv + rad > max_v) max_v = dv + rad;
        shadow_casters += 1;
    }
    if (shadow_casters == 0) return;
    const span = wmax(max_u - min_u, max_v - min_v);
    if (!(span > 0.01)) return;
    sh_min_u = min_u;
    sh_min_v = min_v;
    sh_scale = @as(f32, @floatFromInt(SHADOW_N - 1)) / span;

    // 2. clear, then write the front of every caster's disc
    @memset(&sh_depth, SHADOW_FAR);
    ri = 0;
    while (ri < nr) : (ri += 1) {
        const r = rows[ri];
        if (r.kind == 4 or r.kind == 6) continue;
        if (s3_frame and !row_in90_cache[ri]) continue;
        const rad = row_rad_cache[ri];
        if (all_casters) {
            if (r.cz < 0.6 and rad > 4.0) continue;
        } else if (rad > 4.0) continue;
        const cd = row_sd_cache[ri];
        const cu = (row_su_cache[ri] - sh_min_u) * sh_scale;
        const cv = (row_sv_cache[ri] - sh_min_v) * sh_scale;
        const ru = rad * sh_scale;
        const x0: i32 = @intFromFloat(@floor(cu - ru));
        const x1: i32 = @intFromFloat(@ceil(cu + ru));
        const y0: i32 = @intFromFloat(@floor(cv - ru));
        const y1: i32 = @intFromFloat(@ceil(cv + ru));
        const rr = ru * ru;
        const ys: i32 = if (y0 < 0) 0 else y0;
        const ye: i32 = if (y1 > @as(i32, @intCast(SHADOW_N))) @as(i32, @intCast(SHADOW_N - 1)) else y1;
        const xs: i32 = if (x0 < 0) 0 else x0;
        const xe: i32 = if (x1 > @as(i32, @intCast(SHADOW_N))) @as(i32, @intCast(SHADOW_N - 1)) else x1;
        var y = ys;
        while (y <= ye) : (y += 1) {
            const fy = @as(f32, @floatFromInt(y)) + 0.5 - cv;
            const fy2 = fy * fy;
            const rowi: usize = @as(usize, @intCast(y)) * SHADOW_N;
            var x = xs;
            while (x <= xe) : (x += 1) {
                const fx = @as(f32, @floatFromInt(x)) + 0.5 - cu;
                const d2 = fx * fx + fy2;
                if (d2 > rr) continue;
                const inner = @sqrt(rr - d2) / sh_scale;
                const d = cd - inner; // the surface nearest the sun
                const idx: usize = rowi + @as(usize, @intCast(x));
                if (d < sh_depth[idx]) {
                    sh_depth[idx] = d;
                    shadow_texels += 1;
                }
            }
        }
    }
    sh_ready = true;
}

// Parallel shadow build on the persistent worker pool: both maps are split
// into horizontal bands. Each texel belongs to exactly one band, and the
// caster loop inside a band keeps the sequential row order, so the maps and
// the shadow_texels count are bit-identical to the sequential path.
var sp_nr: u32 = 0;
var sp_map_ok: bool = false;
var sp_map_minu: f32 = 0.0;
var sp_map_minv: f32 = 0.0;
var sp_map_scale: f32 = 1.0;
var sp_ks_minu: f32 = 0.0;
var sp_ks_minv: f32 = 0.0;
var sp_ks_scale: f32 = 1.0;
var sp_texels: [MAX_RENDER_THREADS]u32 = .{0} ** MAX_RENDER_THREADS;

fn shadowPoolJob(_: ?*anyopaque, worker: u32, nworkers: u32) void {
    const y0: u32 = @intCast(@as(u64, SHADOW_N) * worker / nworkers);
    const y1: u32 = @intCast(@as(u64, SHADOW_N) * (worker + 1) / nworkers);
    const nr = sp_nr;
    var tex: u32 = 0;
    if (sp_map_ok) {
        @memset(sh_depth[@as(usize, y0) * SHADOW_N .. @as(usize, y1) * SHADOW_N], SHADOW_FAR);
        var ri: u32 = 0;
        while (ri < nr) : (ri += 1) {
            const r = rows[ri];
            if (r.kind == 4 or r.kind == 6) continue;
            if (s3_frame and !row_in90_cache[ri]) continue;
            const rad = row_rad_cache[ri];
            if (all_casters) {
                if (r.cz < 0.6 and rad > 4.0) continue;
            } else if (rad > 4.0) continue;
            const cd = row_sd_cache[ri];
            const cu = (row_su_cache[ri] - sp_map_minu) * sp_map_scale;
            const cv = (row_sv_cache[ri] - sp_map_minv) * sp_map_scale;
            const ru = rad * sp_map_scale;
            const x0: i32 = @intFromFloat(@floor(cu - ru));
            const x1: i32 = @intFromFloat(@ceil(cu + ru));
            const ry0: i32 = @intFromFloat(@floor(cv - ru));
            const ry1: i32 = @intFromFloat(@ceil(cv + ru));
            const rr = ru * ru;
            var y: i32 = @max(ry0, @as(i32, @intCast(y0)));
            const yend: i32 = @min(ry1, @as(i32, @intCast(y1)) - 1);
            const xs: i32 = if (x0 < 0) 0 else x0;
            const xe: i32 = if (x1 > @as(i32, @intCast(SHADOW_N))) @as(i32, @intCast(SHADOW_N - 1)) else x1;
            while (y <= yend) : (y += 1) {
                const yr = @as(usize, @intCast(y));
                const fy = @as(f32, @floatFromInt(y)) + 0.5 - cv;
                const fy2 = fy * fy;
                const rowi: usize = yr * SHADOW_N;
                var x: i32 = xs;
                while (x <= xe) : (x += 1) {
                    const fx = @as(f32, @floatFromInt(x)) + 0.5 - cu;
                    const d2 = fx * fx + fy2;
                    if (d2 > rr) continue;
                    const inner = @sqrt(rr - d2) / sp_map_scale;
                    const d = cd - inner;
                    const idx: usize = rowi + @as(usize, @intCast(x));
                    if (d < sh_depth[idx]) {
                        sh_depth[idx] = d;
                        tex += 1;
                    }
                }
            }
        }
    }
    sp_texels[worker] = tex;
    const far_bits: u32 = @bitCast(@as(f32, 1.0e9));
    @memset(gen_sh_words[@as(usize, y0) * 256 .. @as(usize, y1) * 256], far_bits);
    var ri: u32 = 0;
    while (ri < nr) : (ri += 1) {
        const r = rows[ri];
        if (r.kind == 4 or r.kind == 6) continue;
        const rad = row_rad_cache[ri];
        if (all_casters) {
            if (r.cz < 0.6 and rad > 4.0) continue;
        } else if (rad > 4.0) continue;
        const cu = row_su_cache[ri];
        const cv = row_sv_cache[ri];
        const cd = row_sd_cache[ri] - rad * 0.5;
        const x0: i32 = @intFromFloat(@floor((cu - rad - sp_ks_minu) * sp_ks_scale));
        const x1: i32 = @intFromFloat(@ceil((cu + rad - sp_ks_minu) * sp_ks_scale));
        const ry0: i32 = @intFromFloat(@floor((cv - rad - sp_ks_minv) * sp_ks_scale));
        const ry1: i32 = @intFromFloat(@ceil((cv + rad - sp_ks_minv) * sp_ks_scale));
        const rad2 = rad * rad;
        var y: i32 = @max(ry0, @as(i32, @intCast(y0)));
        const yend: i32 = @min(ry1, @as(i32, @intCast(y1)) - 1);
        const xs: i32 = if (x0 < 0) 0 else x0;
        const xe: i32 = if (x1 > 255) 255 else x1;
        while (y <= yend) : (y += 1) {
            const wv = sp_ks_minv + (@as(f32, @floatFromInt(y)) + 0.5) / sp_ks_scale;
            const dv = wv - cv;
            const dv2 = dv * dv;
            const rowi: usize = @as(usize, @intCast(y)) * 256;
            var x: i32 = xs;
            while (x <= xe) : (x += 1) {
                const wu = sp_ks_minu + (@as(f32, @floatFromInt(x)) + 0.5) / sp_ks_scale;
                const du = wu - cu;
                if (du * du + dv2 > rad2) continue;
                const idx: usize = rowi + @as(usize, @intCast(x));
                const cur: f32 = @bitCast(gen_sh_words[idx]);
                if (cd < cur) gen_sh_words[idx] = @bitCast(cd);
            }
        }
    }
}

fn prepareShadowsPar(nr: u32) bool {
    shadow_casters = 0;
    shadow_texels = 0;
    sh_ready = false;
    if (nr == 0) return false;
    fillShadowCache(nr);
    var min_u: f32 = 1e30;
    var max_u: f32 = -1e30;
    var min_v: f32 = 1e30;
    var max_v: f32 = -1e30;
    var ri: u32 = 0;
    while (ri < nr) : (ri += 1) {
        const r = rows[ri];
        if (r.kind == 4 or r.kind == 6) continue;
        if (s3_frame and !row_in90_cache[ri]) continue;
        const rad = row_rad_cache[ri];
        if (all_casters) {
            if (r.cz < 0.6 and rad > 4.0) continue;
        } else if (rad > 4.0) continue;
        const du = row_su_cache[ri];
        const dv = row_sv_cache[ri];
        if (du - rad < min_u) min_u = du - rad;
        if (du + rad > max_u) max_u = du + rad;
        if (dv - rad < min_v) min_v = dv - rad;
        if (dv + rad > max_v) max_v = dv + rad;
        shadow_casters += 1;
    }
    var map_ok = false;
    if (shadow_casters != 0) {
        const span = wmax(max_u - min_u, max_v - min_v);
        if (span > 0.01) {
            sp_map_minu = min_u;
            sp_map_minv = min_v;
            sp_map_scale = @as(f32, @floatFromInt(SHADOW_N - 1)) / span;
            map_ok = true;
        }
    }
    sp_map_ok = map_ok;
    const half: f32 = 32.0;
    sp_ks_minu = shDot(sh_cam, sh_u) - half;
    sp_ks_minv = shDot(sh_cam, sh_v) - half;
    sp_ks_scale = 255.0 / (half * 2.0);
    sp_nr = nr;
    return map_ok;
}

fn finishShadowsPar(map_ok: bool, nrun: u32) void {
    var sum: u32 = 0;
    var k: usize = 0;
    while (k < nrun and k < MAX_RENDER_THREADS) : (k += 1) sum += sp_texels[k];
    shadow_texels = sum;
    if (map_ok) {
        sh_min_u = sp_map_minu;
        sh_min_v = sp_map_minv;
        sh_scale = sp_map_scale;
        sh_ready = true;
    }
    gen_sh_words[65536 + 0] = @bitCast(sp_ks_minu);
    gen_sh_words[65536 + 1] = @bitCast(sp_ks_minv);
    gen_sh_words[65536 + 2] = @bitCast(sp_ks_scale);
    gen_sh_words[65536 + 3] = @bitCast(@as(f32, 1.0));
    gen_sh_words[65536 + 4] = @bitCast(sh_axis[0]);
    gen_sh_words[65536 + 5] = @bitCast(sh_axis[1]);
    gen_sh_words[65536 + 6] = @bitCast(sh_axis[2]);
    gen_sh_words[65536 + 7] = @bitCast(sh_u[0]);
    gen_sh_words[65536 + 8] = @bitCast(sh_u[1]);
    gen_sh_words[65536 + 9] = @bitCast(sh_u[2]);
    gen_sh_words[65536 + 10] = @bitCast(sh_v[0]);
    gen_sh_words[65536 + 11] = @bitCast(sh_v[1]);
    gen_sh_words[65536 + 12] = @bitCast(sh_v[2]);
    gen_sh_words[65536 + 13] = @bitCast(@as(f32, 0.08));
    gen_sh_words[65536 + 14] = @bitCast(1.0 / sp_ks_scale);
    gen_sh_words[65536 + 15] = 0;
    ks_minu = sp_ks_minu;
    ks_minv = sp_ks_minv;
    ks_scale = sp_ks_scale;
    ks_on = true;
    gen.setShadow(&gen_sh_words);
}

fn buildShadowsPar(nr: u32) void {
    const map_ok = prepareShadowsPar(nr);
    const nrun = poolRun(null, shadowPoolJob, renderThreadCount());
    finishShadowsPar(map_ok, nrun);
}

fn shadowWorkersJob(_: ?*anyopaque, worker: u32, nworkers: u32) void {
    shadowPoolJob(null, worker - 1, nworkers);
}

/// 4-tap PCF against the map. p is the hit position in the plane's own
/// (camera-relative) world space. 1 = fully lit, 0 = in shadow.
var sh_rt: f32 = 0.75;
var sh_diag: f32 = 0.0;
// Precomputed 8-tap coordinate offsets for the current sh_rt, built once per
// frame so the per-hit query does no multiply per tap.
var sh_offx: [8]f32 = .{0.0} ** 8;
var sh_offy: [8]f32 = .{0.0} ** 8;
inline fn shadowUpdateOffsets() void {
    @setFloatMode(.strict);
    const rt = sh_rt;
    const rtd = rt * 0.62;
    sh_diag = 0.7071 * rtd;
    const offs = [8][2]f32{
        .{ 1.0, 0.0 }, .{ -1.0, 0.0 }, .{ 0.0, 1.0 }, .{ 0.0, -1.0 },
        .{ 0.7071, 0.7071 }, .{ -0.7071, 0.7071 }, .{ 0.7071, -0.7071 }, .{ -0.7071, -0.7071 },
    };
    var ox: [8]f32 = undefined;
    var oy: [8]f32 = undefined;
    inline for (offs, 0..) |o, k| {
        const rr = if (k < 4) rt else rtd;
        ox[k] = o[0] * rr;
        oy[k] = o[1] * rr;
    }
    sh_offx = ox;
    sh_offy = oy;
}
inline fn shadowVisS3(p: [3]f32) f32 {
    const u = (shDot(p, sh_u) - sh_min_u) * sh_scale;
    const v = (shDot(p, sh_v) - sh_min_v) * sh_scale;
    var lit: u32 = 0;
    const sn: f32 = @floatFromInt(SHADOW_N);
    const upx = u + sh_offx[0];
    const umx = u + sh_offx[1];
    const upy = v + sh_offy[2];
    const umy = v + sh_offy[3];
    // Every tap lies beyond one side of the map: all are clamped-out and lit,
    // so the query is exactly 1.0 before any tap index work.
    if (upx < 0.0 or umx >= sn or upy < 0.0 or umy >= sn) return 1.0;
    const pd = shDot(p, sh_axis) - SHADOW_BIAS;
    if (comptime builtin.cpu.arch.isWasm()) {
        const diag = sh_diag;
        const ux1 = u + diag;
        const ux0 = u - diag;
        const vy1 = v + diag;
        const vy0 = v - diag;
        if (umx >= 0.0 and upx < sn and umy >= 0.0 and upy < sn) {
            const sN: i32 = SHADOW_N;
            const i_upx: i32 = @intFromFloat(upx);
            const i_umx: i32 = @intFromFloat(umx);
            const i_u: i32 = @intFromFloat(u);
            const i_v: i32 = @intFromFloat(v);
            const i_upy: i32 = @intFromFloat(upy);
            const i_umy: i32 = @intFromFloat(umy);
            const i_ux1: i32 = @intFromFloat(ux1);
            const i_ux0: i32 = @intFromFloat(ux0);
            const i_vy1: i32 = @intFromFloat(vy1);
            const i_vy0: i32 = @intFromFloat(vy0);
            const rv: i32 = i_v * sN;
            const rvy1: i32 = i_vy1 * sN;
            const rvy0: i32 = i_vy0 * sN;
            const rupy: i32 = i_upy * sN;
            const rumy: i32 = i_umy * sN;
            lit += @intFromBool(pd <= sh_depth[@intCast(rv + i_upx)]);
            lit += @intFromBool(pd <= sh_depth[@intCast(rv + i_umx)]);
            lit += @intFromBool(pd <= sh_depth[@intCast(rupy + i_u)]);
            lit += @intFromBool(pd <= sh_depth[@intCast(rumy + i_u)]);
            lit += @intFromBool(pd <= sh_depth[@intCast(rvy1 + i_ux1)]);
            lit += @intFromBool(pd <= sh_depth[@intCast(rvy1 + i_ux0)]);
            lit += @intFromBool(pd <= sh_depth[@intCast(rvy0 + i_ux1)]);
            lit += @intFromBool(pd <= sh_depth[@intCast(rvy0 + i_ux0)]);
        } else {
            const xs = [8]f32{ upx, umx, u, u, ux1, ux0, ux1, ux0 };
            const ys = [8]f32{ v, v, upy, umy, vy1, vy1, vy0, vy0 };
            inline for (0..8) |kk| {
                const ix: i32 = @intFromFloat(@floor(xs[kk]));
                const iy: i32 = @intFromFloat(@floor(ys[kk]));
                const inb = ix >= 0 and ix < SHADOW_N and iy >= 0 and iy < SHADOW_N;
                const cx: i32 = @max(@min(ix, SHADOW_N - 1), 0);
                const cy: i32 = @max(@min(iy, SHADOW_N - 1), 0);
                const idx: usize = @intCast(cy * SHADOW_N + cx);
                const l: u32 = @intFromBool(pd <= sh_depth[idx]);
                lit += if (inb) l else 1;
            }
        }
    } else {
        const offs = [8][2]f32{
            .{ 1.0, 0.0 }, .{ -1.0, 0.0 }, .{ 0.0, 1.0 }, .{ 0.0, -1.0 },
            .{ 0.7071, 0.7071 }, .{ -0.7071, 0.7071 }, .{ 0.7071, -0.7071 }, .{ -0.7071, -0.7071 },
        };
        if (umx >= 0.0 and upx < sn and umy >= 0.0 and upy < sn) {
            // every tap is inside the map: no per-tap bounds branch, and the
            // 8 tap coordinates, truncations and indices are done in one vector
            // (all coordinates are non-negative, so truncation is the floor).
            const V8f = @Vector(8, f32);
            const V8i = @Vector(8, i32);
            const V8u = @Vector(8, u32);
            const xs: V8f = @as(V8f, @splat(u)) + @as(V8f, sh_offx);
            const ys: V8f = @as(V8f, @splat(v)) + @as(V8f, sh_offy);
            const ixs: V8i = @intFromFloat(xs);
            const iys: V8i = @intFromFloat(ys);
            const rows_v: V8i = iys * @as(V8i, @splat(SHADOW_N));
            const idxv: V8u = @as(V8u, @bitCast(rows_v)) + @as(V8u, @bitCast(ixs));
            var litv: V8u = @splat(0);
            inline for (0..8) |k| {
                const idx: usize = idxv[k];
                litv[k] = @intFromBool(pd <= sh_depth[idx]);
            }
            lit = @reduce(.Add, litv);
        } else {
            const V8f = @Vector(8, f32);
            const V8i = @Vector(8, i32);
            const V8u = @Vector(8, u32);
            const V8b = @Vector(8, bool);
            const xs: V8f = @as(V8f, @splat(u)) + @as(V8f, sh_offx);
            const ys: V8f = @as(V8f, @splat(v)) + @as(V8f, sh_offy);
            const ixs: V8i = @intFromFloat(@floor(xs));
            const iys: V8i = @intFromFloat(@floor(ys));
            const lo: V8i = @splat(0);
            const hi: V8i = @splat(SHADOW_N);
            const inb: V8b = (ixs >= lo) & (ixs < hi) & (iys >= lo) & (iys < hi);
            const cxs: V8i = @max(@min(ixs, hi - @as(V8i, @splat(1))), lo);
            const cys: V8i = @max(@min(iys, hi - @as(V8i, @splat(1))), lo);
            const rows_v: V8i = cys * @as(V8i, @splat(SHADOW_N));
            const idxv: V8u = @as(V8u, @bitCast(rows_v)) + @as(V8u, @bitCast(cxs));
            var litv: V8u = @splat(0);
            inline for (0..8) |k| {
                const idx: usize = idxv[k];
                const l: u32 = @intFromBool(pd <= sh_depth[idx]);
                litv[k] = if (inb[k]) l else 1;
            }
            lit = @reduce(.Add, litv);
            _ = offs;
        }
    }
    return @as(f32, @floatFromInt(lit)) * 0.125;
}

fn shadowVis(p: [3]f32) f32 {
    if (corrupt_shadow) return 1.0; // the teeth
    if (!sh_ready) return 1.0;
    const u = (shDot(p, sh_u) - sh_min_u) * sh_scale;
    const v = (shDot(p, sh_v) - sh_min_v) * sh_scale;
    if (u < 0.0 or v < 0.0) return 1.0;
    const x0: i32 = @intFromFloat(@floor(u - 0.5));
    const y0: i32 = @intFromFloat(@floor(v - 0.5));
    const pd = shDot(p, sh_axis) - SHADOW_BIAS;
    var lit: u32 = 0;
    var dy: i32 = 0;
    while (dy < 2) : (dy += 1) {
        var dx: i32 = 0;
        while (dx < 2) : (dx += 1) {
            const x = x0 + dx;
            const y = y0 + dy;
            if (x < 0 or y < 0 or x >= @as(i32, @intCast(SHADOW_N)) or y >= @as(i32, @intCast(SHADOW_N))) {
                lit += 1;
                continue;
            }
            const idx: usize = @as(usize, @intCast(y)) * SHADOW_N + @as(usize, @intCast(x));
            if (pd <= sh_depth[idx]) lit += 1;
        }
    }
    return @as(f32, @floatFromInt(lit)) * 0.25;
}
const SKY = [3]f32{ 0.62, 0.86, 0.97 };

var rows: [MAX_ROWS]gen.MqRow = undefined;
var row_box_nrm: [MAX_ROWS][3]f32 = undefined;
var row_boxfast: [MAX_ROWS]bool = undefined;
var row_bnx: [MAX_ROWS]f32 = undefined;
var row_topfast: [MAX_ROWS]bool = undefined;
var row_topaxis: [MAX_ROWS]u8 = undefined;
var row_top_ox: [MAX_ROWS]f32 = undefined;
var row_top_oy: [MAX_ROWS]f32 = undefined;
var row_top_oz: [MAX_ROWS]f32 = undefined;
var row_topside: [MAX_ROWS]bool = undefined;
var row_ts_iaxis: [MAX_ROWS]u8 = undefined;
var row_ts_kv: [MAX_ROWS]f32 = undefined;
var row_ts_ov: [MAX_ROWS]f32 = undefined;
var row_ts_ki: [MAX_ROWS]f32 = undefined;
var row_ts_oi: [MAX_ROWS]f32 = undefined;
var row_ts_ks: [MAX_ROWS]f32 = undefined;
var row_ts_os: [MAX_ROWS]f32 = undefined;
var row_bny: [MAX_ROWS]f32 = undefined;
var row_bnz: [MAX_ROWS]f32 = undefined;
var row_cone_early: [MAX_ROWS]bool = undefined;
var row_cone_lx: [MAX_ROWS]f32 = undefined;
var row_cone_ly: [MAX_ROWS]f32 = undefined;
var row_cone_lz: [MAX_ROWS]f32 = undefined;
var row_cone_invd: [MAX_ROWS]f32 = undefined;
var row_cone_cost: [MAX_ROWS]f32 = undefined;
var frame_has_text: bool = false;
var aabb: [AABB_CACHE][6]f32 = undefined;
var aabb_ok: [AABB_CACHE]bool = [_]bool{false} ** AABB_CACHE;

const Body = struct { cx: f32, cz: f32, rx: f32, rz: f32, y: f32 };

// ---------------- R5: the shade stage, made cheaper without moving a bit ----
/// The unit sun. It was computed INSIDE shadeHit, so every hit pixel paid one
/// sqrt and three divides for a value that never changes. The same f32 ops run
/// once here, so every caller gets exactly the bits it used to get.
const sun_dir_cache: [3]f32 = .{
    @bitCast(@as(u32, 0x3ed59d90)),
    @bitCast(@as(u32, 0xbf0240db)),
    @bitCast(@as(u32, 0x3f40c663)),
};
inline fn sunDir() [3]f32 {
    @setFloatMode(.strict);
    return sun_dir_cache;
}

/// `channel / 255.0`, the operation the shade loop ran three times a pixel,
/// tabulated once with the SAME f32 division so a table read cannot differ from
/// the divide it replaces.
const alb_tab: [256]f32 = blk: {
    var t: [256]f32 = undefined;
    var i: u32 = 0;
    while (i < 256) : (i += 1) t[i] = @as(f32, @floatFromInt(i)) / 255.0;
    break :blk t;
};
inline fn albTab(v: u8) f32 {
    @setFloatMode(.strict);
    return alb_tab[v];
}

/// R5: which bloom points can reach a 32x32 tile. The bloom scan used to run
/// its eight points for EVERY pixel (1.57M iterations a frame); a bloom's test
/// is `d2 < 25`, so it can only touch a pixel within five of its centre, and a
/// bloom enters at most four tiles. The tile list is therefore a SUPERSET of
/// the blooms that can contribute, built in point order, so the accumulation
/// sees the same points in the same order.
/// R7: the ground blob's grid. The blob walk tested every body for every ground
/// pixel; a body's blob is an ellipse around its centre, so only the bodies in
/// the pixel's own XZ cell (plus the ones too big for a cell) can contribute.
/// The cell is 8 units and the grid covers +-256 around the origin; a body whose
/// footprint spans more than 4 cells, or falls outside the grid, goes in the
/// global list, so the structure cannot blow up. The list is a SUPERSET (the
/// footprint is rounded outward) and it is built in body order, so the walk
/// tests the same bodies in the same order — which matters, because `sh` is
/// accumulated with `*=`, and a product is order-dependent.
/// R8 teeth: half the box extents in the corner screen box, with the arm and the
/// boxes left exact. Rows that can paint a group go missing from it, so pixels
/// must move.
pub var corrupt_exact_box: bool = false;
const BLOB_CELL: f32 = 1.0;
const BLOB_N: u32 = 512; // 512 x 512 cells of 1 unit = 512 units a side
const BLOB_MAXENT: usize = 60000;
const BLOB_EMPTY: u16 = 0xFFFF;
// Packed cell stamp: high 16 bits are the generation, low 16 bits the head
// node. One load per pixel instead of two, and half the cache footprint.
var blob_cell_packed: [BLOB_N * BLOB_N]u32 = [_]u32{0} ** (BLOB_N * BLOB_N);
var blob_cell_tail: [BLOB_N * BLOB_N]u16 = undefined;
var cur_blob_gen: u32 = 1;
// One packed node link: low 16 bits are the body row, high 16 bits the next
// node. One load gives both, instead of two arrays per node step.
var blink_pack: [BLOB_MAXENT]u32 = undefined;
var blob_global: [MAX_BODIES]u16 = undefined;
var blob_nglob: u32 = 0;
var blob_entries: u32 = 0;
// A frame-fitted grid: the origin is the centre of the bodies' union box
// minus half a grid, so the whole track population fits near the centre.
var blob_ox: f32 = -256.0;
var blob_oz: f32 = -256.0;
var blob_minx: f32 = 0.0;
var blob_maxx: f32 = 0.0;
var blob_minz: f32 = 0.0;
var blob_maxz: f32 = 0.0;
const BlobBody = struct {
    cx: f32,
    cz: f32,
    rxx: f32,
    rzz: f32,
    arxx: f32,
    arzz: f32,
    irxx: f32,
    irzz: f32,
};
var blob_bodies: [MAX_BODIES]BlobBody = undefined;
// Per-entry copies of the body fields: the cell-list walk reads them in
// node order without a second random lookup through blink_pack/blob_bodies.
// One struct per node keeps all eight fields in one 32-byte block.
var blob_ent: [BLOB_MAXENT]BlobBody = undefined;
/// false until a frame builds the grid: every other caller (the probe and the
/// gate's own shade tests) takes the full walk, exactly as before.
var blob_ok: bool = false;
pub var corrupt_blob_grid: bool = false;
var bench_blob_cand: u64 = 0;
var bench_blob_px: u64 = 0;
var bench_blob_nb: u64 = 0;
var bench_blob_frames: u64 = 0;
// R9: the parts of a frame that are OUTSIDE the timed stages. One clock pair a
// frame each; the group setup is sampled one group in 16 (a pair a group would
// be 115 ns against a 213 ns setup and would measure itself).
var r9_ns: [5]u64 = .{0} ** 5; // bloomTiles+positions, rowScreen, buckets, blobGrid, tileLoops
var r9_gs_ns: u64 = 0;
var r9_gs_n: u64 = 0;
var r9_gcount: u64 = 0;


const MAX_TILES: usize = 4096;
var btile_n: [MAX_TILES]u8 = undefined;
var btile_ids: [MAX_TILES * MAX_BLOOM]u8 = undefined;
var btile_ntx: u32 = 0;
var btile_off: bool = true;
var bodies: [MAX_BODIES]Body = undefined;
var nb: usize = 0;

const BloomPt = struct { wx: f32, wy: f32, wz: f32, r: f32, g: f32, b: f32 };
var bloom: [MAX_BLOOM]BloomPt = undefined;
var nbl: usize = 0;

fn q88(v: i32) f32 {
    return @as(f32, @floatFromInt(v)) * (1.0 / 256.0);
}

fn meshAabbOf(v_arr: u16) ?[6]f32 {
    if (v_arr >= AABB_CACHE or v_arr >= c.n_arrs) return null;
    if (aabb_ok[v_arr]) return aabb[v_arr];
    const base = c.arr_base[v_arr];
    const nv = c.arr_cap[v_arr] / 3;
    if (nv == 0) return null;
    var mn = [3]f32{ 1e30, 1e30, 1e30 };
    var mx = [3]f32{ -1e30, -1e30, -1e30 };
    var i: u32 = 0;
    while (i < nv) : (i += 1) {
        const x = q88(@bitCast(c.rd32(base + i * 12)));
        const y = q88(@bitCast(c.rd32(base + i * 12 + 4)));
        const z = q88(@bitCast(c.rd32(base + i * 12 + 8)));
        if (x < mn[0]) mn[0] = x;
        if (y < mn[1]) mn[1] = y;
        if (z < mn[2]) mn[2] = z;
        if (x > mx[0]) mx[0] = x;
        if (y > mx[1]) mx[1] = y;
        if (z > mx[2]) mx[2] = z;
    }
    if (mx[0] <= mn[0] or mx[1] <= mn[1] or mx[2] <= mn[2]) return null;
    aabb[v_arr] = .{ mn[0], mn[1], mn[2], mx[0], mx[1], mx[2] };
    aabb_ok[v_arr] = true;
    return aabb[v_arr];
}

/// Q15: the shape test buildRows uses for `is_car`, available as a predicate.
fn is_car_shape(mi: dl.MeshInstance) bool {
    const bb = meshAabbOf(mi.v_arr) orelse return false;
    const lh = [3]f32{ (bb[3] - bb[0]) * 0.5, (bb[4] - bb[1]) * 0.5, (bb[5] - bb[2]) * 0.5 };
    const maxe = @max(lh[0], @max(lh[1], lh[2]));
    const asa = @abs(q88(c.sinA(@intCast(mi.yaw & 0x0FFF))));
    const aca = @abs(q88(c.cosA(@intCast(mi.yaw & 0x0FFF))));
    const hy = asa * lh[0] + aca * lh[1];
    return maxe > 1.1 and maxe < 5.0 and hy < 0.95 and
        distCam(q88(mi.mx), q88(mi.my), q88(mi.mz)) > @sqrt(lh[0] * lh[0] + lh[1] * lh[1] + lh[2] * lh[2]) + 0.25;
}

fn meshletWord(center: f32, radius: f32) [3]u32 {
    _ = center;
    _ = radius;
    return .{ 0, 0, 0 };
}

/// Emit ONE ROW PER TRIANGLE for an instance. The cart draws unindexed: the
/// mesh's vertex list holds THREE VERTICES PER TRIANGLE, so triangle k is
/// vertices 3k, 3k+1, 3k+2. Each triangle is transformed to world space here
/// (yaw about Z, then the instance's translate, the same law the bound rows
/// use) and written as one 64-byte mesh row:
///   cx,cy,cz = v0    p0,p1,p2 = e1 = v1 - v0    qx,qy,qz = e2 = v2 - v0
///   p3 = the FACE normal, octa16x2 (a mesh row has no rotor, so the kernel
///        uses that normal as world space)
///   r  = max(|e1|,|e2|) — the bound around v0, used ONLY by the cone reject
/// Write ONE triangle row from three world-space vertices: e1/e2, the face
/// normal faced at the eye, the snorm16x2 octa pair in p3, and the bound r.
fn pushTriRow(w0: [3]f32, w1: [3]f32, w2: [3]f32, rgba: u32, token: u16, nr: *u32) void {
    if (nr.* >= MAX_ROWS) return;
    const w = [3][3]f32{ w0, w1, w2 };
    const e1 = [3]f32{ w[1][0] - w[0][0], w[1][1] - w[0][1], w[1][2] - w[0][2] };
    const e2 = [3]f32{ w[2][0] - w[0][0], w[2][1] - w[0][1], w[2][2] - w[0][2] };
    var n = [3]f32{
        e1[1] * e2[2] - e1[2] * e2[1],
        e1[2] * e2[0] - e1[0] * e2[2],
        e1[0] * e2[1] - e1[1] * e2[0],
    };
    // TWO-SIDED: face the normal at the eye, or a back face shades black
    const tx = cam_pos[0] - w[0][0];
    const ty = cam_pos[1] - w[0][1];
    const tz = cam_pos[2] - w[0][2];
    if (n[0] * tx + n[1] * ty + n[2] * tz < 0.0) {
        n[0] = -n[0];
        n[1] = -n[1];
        n[2] = -n[2];
    }
    // Q12 THE NORMAL WIRE FORM. p3 carries the face normal as the kernel's
    // snorm16x2 octa pair (mqOctaDecode: x/32767, fold, normalize) — the exact
    // inverse, never octa_normal.zig's unsigned 0..255 cell codec.
    var ou = n[0];
    var ov = n[1];
    const l1n = @abs(n[0]) + @abs(n[1]) + @abs(n[2]);
    if (l1n > 0.0) {
        ou = n[0] / l1n;
        ov = n[1] / l1n;
    }
    if (n[2] < 0.0) {
        const su = if (ou < 0.0) -@as(f32, 1.0) else 1.0;
        const sv = if (ov < 0.0) -@as(f32, 1.0) else 1.0;
        const fu = (1.0 - @abs(ov)) * su;
        const fv = (1.0 - @abs(ou)) * sv;
        ou = fu;
        ov = fv;
    }
    ou = @min(@max(ou, -1.0), 1.0);
    ov = @min(@max(ov, -1.0), 1.0);
    const nx: i16 = @intFromFloat(@round(ou * 32767.0));
    const ny: i16 = @intFromFloat(@round(ov * 32767.0));
    const code: u32 = @as(u16, @bitCast(nx)) | (@as(u32, @as(u16, @bitCast(ny))) << 16);
    const la = @sqrt(e1[0] * e1[0] + e1[1] * e1[1] + e1[2] * e1[2]);
    const lb = @sqrt(e2[0] * e2[0] + e2[1] * e2[1] + e2[2] * e2[2]);
    rows[nr.*] = .{
        .cx = w[0][0],
        .cy = w[0][1],
        .cz = w[0][2],
        .r = @max(la, lb),
        .rgba = rgba,
        .token = token,
        .kind = 5,
        .flags = 0,
        .qx = e2[0],
        .qy = e2[1],
        .qz = e2[2],
        .qw = 1.0,
        .p0 = e1[0],
        .p1 = e1[1],
        .p2 = e1[2],
        .p3 = @bitCast(code),
        ._reserved = [_]u8{0} ** 8,
    };
    nr.* += 1;
}

/// Q14: THE COIN'S DISC. The cart cannot carry a disc mesh: its own draw call
/// is part of the state image, so any cart edit moves the pinned seed-7 hash
/// (measured: 0x402F778178BA3CE1 adding a mesh declaration, 0x6BF35AE146349E5C
/// changing one number). The row builder therefore makes the disc itself from
/// the instance's own AABB — radius = the x half extent, half thickness = the y
/// half extent — in the coin's own frame (yaw about z). 16 triangles (an 8-gon
/// lens, front and back), ONE row each.
fn writeDiscRows(mi: dl.MeshInstance, ca: f32, sa: f32, token: u16, lh: [3]f32, nr: *u32) void {
    const R = lh[0];
    const T = lh[1];
    if (!(R > 0.05) or !(T > 0.005)) return;
    const mx = q88(mi.mx);
    const my = q88(mi.my);
    const mz = q88(mi.mz);
    var rim: [8][3]f32 = undefined;
    var k: u32 = 0;
    while (k < 8) : (k += 1) {
        const a = @as(f32, @floatFromInt(k)) * (std.math.pi / 4.0);
        const lx = R * @cos(a);
        const lz = R * @sin(a);
        rim[k] = .{ mx + ca * lx, my + sa * lx, mz + lz };
    }
    const front = [3]f32{ mx - sa * T, my + ca * T, mz };
    const back = [3]f32{ mx + sa * T, my - ca * T, mz };
    k = 0;
    while (k < 8) : (k += 1) {
        const a = rim[k];
        const b = rim[(k + 1) % 8];
        pushTriRow(front, b, a, mi.rgba, token, nr);
        pushTriRow(back, a, b, mi.rgba, token, nr);
    }
}

/// Emit ONE ROW PER TRIANGLE for an instance from the cart's own vertex array.
fn writeTriRows(mi: dl.MeshInstance, ca: f32, sa: f32, token: u16, nr: *u32) void {
    const nv: u32 = if (mi.v_arr < c.n_arrs) @as(u32, c.arr_cap[mi.v_arr]) / 3 else 0;
    const base = c.arr_base[mi.v_arr];
    const mx = q88(mi.mx);
    const my = q88(mi.my);
    const mz = q88(mi.mz);
    var k: u32 = 0;
    while (k + 2 < nv and nr.* < MAX_ROWS) : (k += 3) {
        var w: [3][3]f32 = undefined;
        var j: usize = 0;
        while (j < 3) : (j += 1) {
            const b = base + (k + @as(u32, @intCast(j))) * 12;
            const vx = q88(@bitCast(c.rd32(b)));
            const vy = q88(@bitCast(c.rd32(b + 4)));
            const vz = q88(@bitCast(c.rd32(b + 8)));
            w[j] = .{ mx + ca * vx - sa * vy, my + sa * vx + ca * vy, mz + vz };
        }
        pushTriRow(w[0], w[1], w[2], mi.rgba, token, nr);
    }
}

fn dumpMeshVerts(mi: dl.MeshInstance, frame: u32) void {
    const vbase = c.arr_base[mi.v_arr];
    const nv: u32 = @as(u32, c.arr_cap[mi.v_arr]) / 3;
    const ibase = c.arr_base[mi.i_arr];
    const ni: u32 = c.arr_cap[mi.i_arr];
    dbgPrint("MVERT f={d} v_arr={d} i_arr={d} nv={d} nidx={d} ntri={d}\n", .{ frame, mi.v_arr, mi.i_arr, nv, ni, ni / 3 });
    var k: u32 = 0;
    while (k < nv and k < 200) : (k += 1) {
        const x = q88(@bitCast(c.rd32(vbase + k * 12)));
        const y = q88(@bitCast(c.rd32(vbase + k * 12 + 4)));
        const z = q88(@bitCast(c.rd32(vbase + k * 12 + 8)));
        dbgPrint("MV v{d}={d:.4},{d:.4},{d:.4}\n", .{ k, x, y, z });
    }
    k = 0;
    while (k < ni and k < 24) : (k += 1) {
        dbgPrint("MI i{d}={d}\n", .{ k, c.rd32(ibase + k * 4) });
    }
}

var cam_pos: [3]f32 = .{ 0, 0, 0 };

fn distCam(x: f32, y: f32, z: f32) f32 {
    const dx = x - cam_pos[0];
    const dy = y - cam_pos[1];
    const dz = z - cam_pos[2];
    return @sqrt(dx * dx + dy * dy + dz * dz);
}

// ---------------------------------------------------------------------------
// v95 — THE HUD'S TEXT ROWS (the modern plane's glyph arm)
// ---------------------------------------------------------------------------

/// One glyph as 35 bits: bit (row*5 + col) set means ink, col counted from
/// the left. The table is the ENGINE's 5x7 font (engine.zig's glyph5x7, the
/// same table the UI labels and the PPM writer already use) — there is no
/// second font in this file, and no font in the emitted kernel.
fn glyphBits(ch: u8) u64 {
    const g = eng.glyph5x7(ch) orelse return 0;
    var bits: u64 = 0;
    var r: usize = 0;
    while (r < 7) : (r += 1) {
        var col: usize = 0;
        while (col < 5) : (col += 1) {
            if ((g[r] & (@as(u8, 1) << @intCast(4 - col))) != 0) {
                bits |= @as(u64, 1) << @intCast(r * 5 + col);
            }
        }
    }
    return bits;
}

/// Append ONE glyph row (kind 6). The row carries the cell's top-left corner
/// in screen pixels (cx, cy), the scale in pixels per font pixel (cz), the
/// colour (rgba) and the 35 glyph bits (p0 = bits 0..31, p1's low 3 bits =
/// bits 32..34). A blank glyph is not a row.
fn pushGlyphRow(nr: *u32, ch: u8, x: f32, y: f32, s: f32, rgba: u32) void {
    var bits = glyphBits(ch);
    if (bits == 0 and !corrupt_glyph) return; // a space draws nothing
    if (corrupt_glyph) bits = 0; // the lever: the row lands, its ink does not
    if (nr.* >= MAX_ROWS) return;
    var row: gen.MqRow = std.mem.zeroes(gen.MqRow);
    row.kind = 6;
    row.cx = x;
    row.cy = y;
    row.cz = s;
    row.rgba = rgba;
    row.p0 = @bitCast(@as(u32, @truncate(bits)));
    row.p1 = @bitCast(@as(u32, @truncate(bits >> 32)) & 0x7);
    rows[nr.*] = row;
    nr.* += 1;
    hud_glyphs += 1;
}

fn hudLine(nr: *u32, text: []const u8, x: f32, y: f32, s: f32, rgba: u32) void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        pushGlyphRow(nr, text[i], x + @as(f32, @floatFromInt(i)) * 6.0 * s, y, s, rgba);
    }
}

fn firstGlobalTf() u32 {
    var tf: u32 = 0;
    while (tf < c.n_tfs) : (tf += 1) {
        if (c.tfEnt(tf) == 0xFF) return tf;
    }
    return 0;
}

/// The speed the HUD prints: the sim's own `spdK` global (km/h), read by
/// DECLARATION ORDER — turbo_rush_sim.lila's `global {}` block declares
/// state, score, coinsGot, dist, topSpeed, best, t, roadScroll, spdU, spdK
/// (spdK is the 10th). The boot prints the value it read (HUDG), so a drifted
/// ordinal is visible, never silent.
/// The global is Q24.8 `fixed`, so the printed number is the raw value / 256
/// (e.g. f150 reads 30495 -> "KPH 119").
fn hudSpeed() i32 {
    return @divTrunc(ent.globalLoad(firstGlobalTf() + 9), 256);
}

/// The HUD: the frame number and the speed, top left, two lines.
fn s3Active() bool {
    return softshadow.cart_casters and softshadow.cart_pcss;
}

fn s3TileFor(rgba: u32, ground: bool) u8 {
    if (ground and rgba == 0x4A4F5CFF) return 0;
    if (rgba == 0xF8F8F0FF or rgba == 0xF6F6EFFF) return 1;
    if (rgba == 0xFF4B3EFF or rgba == 0xE06050FF or rgba == 0x29364EFF) return 2;
    if (rgba == 0x2A2E38FF or rgba == 0xE8ECF2FF or rgba == 0x4A5568FF or rgba == 0x8C98A8FF) return 3;
    if (rgba == 0xFF9F1CFF) return 4;
    if (ground) return 5;
    if (rgba == 0x20242EFF or rgba == 0x202020FF) return 6;
    if (rgba == 0xFF8A3DFF or rgba == 0x4DA8FFFF or rgba == 0xB78BFFFF or rgba == 0x57D9A3FF or rgba == 0xF96BA8FF or rgba == 0xFFD23FFF) return 7;
    return 255;
}

fn buildHudRows(nr0: u32) u32 {
    var nr = nr0;
    hud_glyphs = 0;
    const s: f32 = 2.0;
    const x0: f32 = 6.0;
    var line: [24]u8 = undefined;
    const l1 = std.fmt.bufPrint(&line, "FRAME {d}", .{cur_frame}) catch "FRAME";
    hudLine(&nr, l1, x0, 6.0, s, HUD_WHITE);
    const l2 = std.fmt.bufPrint(&line, "KPH {d}", .{hudSpeed()}) catch "KPH";
    hudLine(&nr, l2, x0, 26.0, s, HUD_ACCENT);
    return nr;
}

/// Build the frame's 64-byte rows. Each instance picks its arm from its own
/// AABB shape: small and round -> sphere, thin disc -> capsule, wide flat body
/// -> mesh, everything else -> box. Bodies also feed the ground-shadow list,
/// and the small red tail lights feed the bloom list.
fn buildRows() u32 {
    const n = dl.meshCount();
    if (n == 0) return 0;
    const inst = dl.meshRawPtr();
    var nr: u32 = 0;
    frame_has_text = false;
    nb = 0;
    nbl = 0;
    last_box = 0;
    last_capsule = 0;
    last_sphere = 0;
    last_mesh = 0;
    var i: u32 = 0;
    var tri_total: u32 = 0;
    while (i < n and nr < MAX_ROWS) : (i += 1) {
        const nr0: u32 = nr;
        const mi = inst[i];
        // Q13 lever: the coin's rows never reach the list (the probe must fail)
        if (corrupt_coin and mi.rgba == 0xFFC93CFF) {
            dbgPrint("CORRUPT coin rows suppressed f={d} i={d}\n", .{ cur_frame, i });
            continue;
        }
        // Q12 lever: the ramp's rows never reach the list (the probe must fail)
        if (corrupt_car and is_car_shape(mi)) {
            dbgPrint("CORRUPT car rows suppressed f={d} i={d}\n", .{ cur_frame, i });
            continue;
        }
        if (corrupt_ramp and mi.rgba == 0xFF9F1CFF) {
            dbgPrint("CORRUPT ramp rows suppressed f={d} i={d}\n", .{ cur_frame, i });
            continue;
        }
        const bb = meshAabbOf(mi.v_arr) orelse continue;
        const lc = [3]f32{ (bb[0] + bb[3]) * 0.5, (bb[1] + bb[4]) * 0.5, (bb[2] + bb[5]) * 0.5 };
        const lh = [3]f32{ (bb[3] - bb[0]) * 0.5, (bb[4] - bb[1]) * 0.5, (bb[5] - bb[2]) * 0.5 };
        const ang = @as(i32, mi.yaw & 0x0FFF);
        const sa = q88(c.sinA(ang));
        const ca = q88(c.cosA(ang));
        const asa = @abs(sa);
        const aca = @abs(ca);
        // THE WORLD IS Z-UP and the meshes match it: local x is width, local
        // y is DEPTH, local z is HEIGHT. The draw call agrees (my = depth,
        // mz = height, and the camera's own mz is 3.4 = its height). 3b read
        // this as Y-up, so the road stood as a 60-unit wall.
        const hx = aca * lh[0] + asa * lh[1]; // width
        const hy = asa * lh[0] + aca * lh[1]; // depth
        const hz = lh[2]; // height
        if (!(hx > 1e-4) or !(hy > 1e-4) or !(hz > 1e-4)) continue;
        const cx = q88(mi.mx) + ca * lc[0] - sa * lc[1];
        const cy = q88(mi.my) + sa * lc[0] + ca * lc[1]; // depth
        var cz = q88(mi.mz) + lc[2]; // height, from the mesh's own z
        const maxe = @max(hx, @max(hy, hz));
        const mine = @min(hx, @min(hy, hz));
        const is_ground = (cz < 0.6 and maxe > 20.0);
        const red = ((mi.rgba >> 24) & 0xFF) > 180 and ((mi.rgba >> 16) & 0xFF) < 120;
        const rr = (mi.rgba >> 24) & 0xFF;
        const gg = (mi.rgba >> 16) & 0xFF;
        const bbc = (mi.rgba >> 8) & 0xFF;
        const grey = (@max(rr, @max(gg, bbc)) - @min(rr, @min(gg, bbc))) < 24;

        // R5: the rotor this row really carries. The builder writes the
        // identity, so the arm's fast path is valid; the teeth writes a real
        // 0.5 rad z rotor and clears the flag, to prove the general path still
        // runs and still matters.
        const rqz: f32 = if (corrupt_ident_rotor) @sin(0.25) else 0.0;
        const rqw: f32 = if (corrupt_ident_rotor) @cos(0.25) else 1.0;
        if (corrupt_ident_rotor and !corrupt_r5_printed) {
            dbgPrint("CORRUPT ident rotor: every box row now carries a 0.5 rad z rotor and no identity bit\n", .{});
            corrupt_r5_printed = true;
        }
        var row = gen.MqRow{
            .cx = cx,
            .cy = cy,
            .cz = cz,
            .r = @sqrt(hx * hx + hy * hy + hz * hz),
            .rgba = mi.rgba,
            .token = 1,
            .kind = 2,
            // R5: this row's rotor is the identity, so the box arm can skip the
            // nine-entry matrix (bit test, never a float compare). A rotated
            // box writes 0 here and takes the general path.
            .flags = if (corrupt_ident_rotor) 0 else gen.MQ_FLAG_IDENT_ROTOR,
            .qx = 0,
            .qy = 0,
            .qz = rqz,
            .qw = rqw,
            // THE RECIPROCAL CONVENTION, exactly one law a kind:
            //   a BOX row stores 1/h  (h = the half extent) because the box
            //     arm's slab test is |local * k| <= 1 — a LINEAR law, so k
            //     must be 1/h;
            //   a SPHERE row stores 1/r^2 (line 1028) because the sphere arm
            //     solves k*|local|^2 - 1 = 0 — a QUADRATIC law.
            // Writing 1/h^2 for a box (the R3 bug) makes the slab test bound
            // |local| <= h^2, and every box is solved h^2 wide.
            .p0 = 1.0 / hx,
            .p1 = 1.0 / hy,
            .p2 = 1.0 / hz,
            .p3 = 0,
            ._reserved = [_]u8{0} ** 8,
        };

        if (is_ground and grey) {
            // the road is coplanar with the grass: lift it 3 cm so the road
            // wins the depth test at every camera height
            cz += 0.35;
            row.cz = cz;
            if (corrupt_road_colour) {
                // the gate's lever: every road row colour moves 8 codes up,
                // so the road pixel check has to catch it (saturating)
                const nr8: u32 = @min(@as(u32, rr) + 8, 255);
                const ng8: u32 = @min(@as(u32, gg) + 8, 255);
                const nb8: u32 = @min(@as(u32, bbc) + 8, 255);
                row.rgba = (nr8 << 24) | (ng8 << 16) | (nb8 << 8) | (@as(u32, mi.rgba) & 0xFF);
            }
        }
        // WHICH INSTANCES GET THE TRIANGLE PATH: the coin plate, the ramps (a
        // wedge is 12 triangles) and the traffic bodies. Everything else keeps
        // its AABB arm, which is exact for a box and cheaper than 24 rows.
        const is_car = maxe > 1.1 and maxe < 5.0 and hy < 0.95 and
            distCam(cx, cy, cz) > @sqrt(hx * hx + hy * hy + hz * hz) + 0.25;
        const ntri: u32 = if (mi.v_arr < c.n_arrs) @as(u32, c.arr_cap[mi.v_arr]) / 9 else 0;
        var tag: u16 = 0;
        if (!is_ground and ntri > 0) {
            if (mi.rgba == 0xF6F6EFFF and maxe < 0.45) {
                // the road dash: the plate of this world (the coin's own shape
                // is 8 corners and this seed never draws it)
                tag = TOK_INST + @as(u16, @intCast(i % 1024));
            } else if (!corrupt_mesh_bound and mi.rgba == 0xFF9F1CFF and maxe < 5.0) {
                tag = TOK_RAMP; // the wedge — the ramp's own colour
            } else if (!corrupt_mesh_bound and mi.rgba == 0xFFC93CFF and maxe > 0.4 and maxe < 1.0) {
                // Q13: the coin. Its three colour keys (dash, ramp, traffic)
                // never named it, so the frame drew its BOUNDING BOX — one
                // axis-aligned row per coin — and the spinning plate the cart
                // asks for (12 triangles, yaw t*41) was never on screen. The
                // size window keeps the 0xFFC93CFF sparks (maxe 0.1) out.
                tag = TOK_COIN;
                if (coin_box) dbgPrint("CORRUPT coin box arm f={d} i={d}\n", .{ cur_frame, i });
            } else if (!corrupt_mesh_bound and is_car) {
                tag = TOK_TRAFFIC; // the traffic body
            }
        }
        // the revert lever keeps the TAG and the single bound row, so the
        // probe has real rows to compare on both arms
        const use_tri = tag != 0 and !corrupt_mesh_bound and !(coin_box and tag == TOK_COIN);
        if (tag != 0) row.token = tag;
        if (use_tri) {
            row.kind = 5;
            last_mesh += 1;
        } else if (is_ground) {
            row.kind = 2;
            last_box += 1;
        } else if (coin_box and tag == TOK_COIN) {
            // Q14 lever: the coin's OLD bound, one axis-aligned row
            row.kind = 2;
            last_box += 1;
        } else if (maxe < 0.45) {
            // a coin or a tail light: a SPHERE (translate arm), whose k is
            // 1/r^2 because the sphere arm solves a quadratic (see the box
            // row's reciprocal note above: a box stores 1/h, linearly)
            row.kind = 0;
            row.r = maxe;
            row.p0 = 1.0 / (maxe * maxe);
            last_sphere += 1;
        } else if (mine < 0.45 * maxe and maxe < 1.4) {
            // a thin disc (a wheel): a CAPSULE along its own z (yaw arm)
            row.kind = 4;
            row.r = mine;
            row.p0 = -hz;
            row.p1 = hz;
            row.p2 = 0;
            last_capsule += 1;
        } else if (is_car) {
            // ONLY the revert lever reaches this: the pre-slice bound row, one
            // per instance, with the meshlet's 10-byte word in p0..p2.
            row.kind = 5;
            const qx: i16 = @intFromFloat(@max(-127.0, @min(127.0, @round(lc[0] / 0.25))));
            const qy: i16 = @intFromFloat(@max(-127.0, @min(127.0, @round(lc[1] / 0.25))));
            const qz: i16 = @intFromFloat(@max(-127.0, @min(127.0, @round(lc[2] / 0.25))));
            const qr: u32 = @intFromFloat(@min(255.0, @ceil(row.r / 0.25)));
            row.p0 = 0; // id | vert_first (unused by the bound solve)
            row.p1 = @bitCast(@as(u32, 0) | (@as(u32, @intCast(@as(u8, @bitCast(@as(i8, @intCast(qx)))))) << 16) | (@as(u32, @intCast(@as(u8, @bitCast(@as(i8, @intCast(qy)))))) << 24));
            row.p2 = @bitCast(@as(u32, @intCast(@as(u8, @bitCast(@as(i8, @intCast(qz)))))) | (qr << 8));
            last_mesh += 1;
        } else {
            row.kind = 2;
            last_box += 1;
        }

        // bodies and lights feed the shading lists (ground rows do not)
        if (!is_ground) {
            if (nb < MAX_BODIES) {
                bodies[nb] = .{ .cx = cx, .cz = cz, .rx = hx, .rz = hy, .y = cz - hz };
                nb += 1;
            }
            if (red and maxe < 0.45 and nbl < MAX_BLOOM) {
                bloom[nbl] = .{
                    .wx = cx,
                    .wy = cy,
                    .wz = cz,
                    .r = 1.0,
                    .g = 0.32,
                    .b = 0.18,
                };
                nbl += 1;
            }
        }
        if (dump_near) {
            const dd = distCam(cx, cy, cz);
            if (dd < 1.6 or dd < row.r) {
                dbgPrint("NEAR f={d} i={d} arm={d} arr={d} c=({d:.2},{d:.2},{d:.2}) h=({d:.2},{d:.2},{d:.2}) r={d:.2} d={d:.2} rgba=0x{X:0>8}\n", .{
                    cur_frame, i, row.kind, mi.v_arr, cx, cy, cz, hx, hy, hz, row.r, dd, mi.rgba,
                });
            }
        }
        if (use_tri) {
            // ONE ROW PER TRIANGLE of this meshlet (the row is the triangle)
            const t_m = bclock();
            if (tag == TOK_COIN) writeDiscRows(mi, ca, sa, tag, lh, &nr) else writeTriRows(mi, ca, sa, tag, &nr);
            bstage(B_MESH, t_m);
        } else {
            rows[nr] = row;
            nr += 1;
        }
        if (s3_frame) {
            const tile_sel = s3TileFor(mi.rgba, is_ground);
            var rk: u32 = nr0;
            while (rk < nr) : (rk += 1) rows[rk]._reserved[0] = tile_sel;
        }
        if (dbg_mesh_verts >= 0 and @as(u32, @intCast(dbg_mesh_verts)) == i) {
            dumpMeshVerts(mi, cur_frame);
        }
        if (dbg_mesh1) {
            // STEP 1: what the mesh really is, and what the arm emits for it.
            // The mesh's triangles are the index buffer's corners / 3; the
            // arm today emits ONE row per instance — the meshlet's bound.
            // the cart draws unindexed: three vertices per triangle
            const nv: u32 = if (mi.v_arr < c.n_arrs) @as(u32, c.arr_cap[mi.v_arr]) / 3 else 0;
            tri_total += ntri;
            dbgPrint("MESH1 f={d} i={d} v_arr={d} i_arr={d} v={d} tri={d} arm={d} rows={d} rgba=0x{X:0>8} c=({d:.2},{d:.2},{d:.2}) h=({d:.2},{d:.2},{d:.2})\n", .{
                cur_frame, i, mi.v_arr, mi.i_arr, nv, ntri, row.kind, nr - nr0, mi.rgba, cx, cy, cz, hx, hy, hz,
            });
        }
    }
    if (dbg_mesh1) {
        dbgPrint("MESH1 TOTAL inst={d} rows={d} tris={d} box={d} capsule={d} sphere={d} mesh={d}\n", .{
            n, nr, tri_total, last_box, last_capsule, last_sphere, last_mesh,
        });
    }
    // v95: the HUD — a frame number and the speed, top-left, one row per
    // inked glyph, solved by the modern plane's glyph arm.
    const nr_world = nr;
    const t_hud = bclock();
    if (!s3_frame) nr = buildHudRows(nr);
    bstage(B_HUD, t_hud);
    hud_rows = nr - nr_world;
    frame_has_text = hud_rows > 0;
    return nr;
}

/// Colour match in codes.
fn sameColour(a: [3]u8, b: [3]u8, tol: i32) bool {
    const dr = @as(i32, a[0]) - @as(i32, b[0]);
    const dg = @as(i32, a[1]) - @as(i32, b[1]);
    const db = @as(i32, a[2]) - @as(i32, b[2]);
    return @abs(dr) <= tol and @abs(dg) <= tol and @abs(db) <= tol;
}

/// The run of same-coloured pixels from (x, y) one step at a time.
fn runLen(out: []const u8, w: u32, h: u32, x: u32, y: u32, c0: [3]u8, dx: i32, dy: i32, tol: i32) u32 {
    var n: u32 = 0;
    var px: i32 = @as(i32, @intCast(x)) + dx;
    var py: i32 = @as(i32, @intCast(y)) + dy;
    while (px >= 0 and py >= 0 and px < @as(i32, @intCast(w)) and py < @as(i32, @intCast(h))) {
        const o = (@as(usize, @intCast(py)) * w + @as(usize, @intCast(px))) * 4;
        if (!sameColour(.{ out[o], out[o + 1], out[o + 2] }, c0, tol)) break;
        n += 1;
        px += dx;
        py += dy;
    }
    return n;
}

/// Orange-ish (the ramp's own hue): red clearly above green, green above blue.
fn orangeish(c0: [3]u8) bool {
    return c0[0] > 120 and @as(i32, c0[0]) > @as(i32, c0[1]) + 30 and c0[1] > c0[2];
}

/// A saturated colour (not sky, not road grey, not grass): the object is in
/// front of us at that pixel.
fn satur(c0: [3]u8) bool {
    const mx = @max(c0[0], @max(c0[1], c0[2]));
    const mn = @min(c0[0], @min(c0[1], c0[2]));
    return @as(i32, mx) - @as(i32, mn) > 40;
}

/// The centre of a tagged object: the mean of its triangle centres (the mesh
/// build) or the mean of the row centres (the bound build, one row).
fn groupCentre(tok: u16, nr: u32, bound: bool) ?[3]f32 {
    var n: u32 = 0;
    var sx: f32 = 0;
    var sy: f32 = 0;
    var sz: f32 = 0;
    var i: u32 = 0;
    while (i < nr) : (i += 1) {
        const r0 = rows[i];
        if (r0.token != tok) continue;
        // ONE object, not the mean of every car on the road: two cars 40 units
        // apart average to the empty sky between them (measured: 216,226,229).
        if (n == 24) break;
        if (bound) {
            sx += r0.cx;
            sy += r0.cy;
            sz += r0.cz;
        } else {
            sx += r0.cx + (r0.p0 + r0.qx) / 3.0;
            sy += r0.cy + (r0.p1 + r0.qy) / 3.0;
            sz += r0.cz + (r0.p2 + r0.qz) / 3.0;
        }
        n += 1;
    }
    if (n == 0) return null;
    const f = 1.0 / @as(f32, @floatFromInt(n));
    return .{ sx * f, sy * f, sz * f };
}

/// The DRAWN shape of the road dash, measured on the frame that was just
/// drawn. The dash is the cart's 24-triangle PLATE (the coin's own shape),
/// and it is the object this seed actually draws, so it proves the arm draws
/// real triangles:
///   colour  — the pixel at the dash's centre against the frame's own law for
///             a flat top face (the same f64 twin the road probe uses).
///   shape   — the run of same-coloured pixels across that centre: a bound
///             sphere is 1:1, a flat plate is far wider than tall.
///   corners — the FOUR CORNERS of the dash's own screen rectangle: a bound
///             rectangle fills them, a receding plate does not.
fn meshProbe(
    cam: [3]f32,
    fwd: [3]f32,
    right: [3]f32,
    up: [3]f32,
    tan_hw: f32,
    tan_hh: f32,
    w: u32,
    h: u32,
    out: []const u8,
    nr: u32,
) void {
    const bound = corrupt_mesh_bound;
    // ONE dash: find a row whose own face reads the dash colour, then measure
    // that dash's whole row span (24 triangles, or the single bound row).
    const sl: f64 = @sqrt(0.41 * 0.41 + 0.5 * 0.5 + 0.74 * 0.74);
    const ndl: f64 = 0.74 / sl;
    var pick: u32 = 0xFFFFFFFF;
    var px: u32 = 0;
    var py: u32 = 0;
    var pcol: [3]u8 = .{ 0, 0, 0 };
    var prgba: u32 = 0;
    // the NEAREST on-screen dash: a far one is fog-blended to the horizon
    // colour, which passed a 20-code test against the dash's own white
    var best_d: f32 = 1e30;
    var i: u32 = 0;
    while (i < nr) : (i += 1) {
        const r0 = rows[i];
        if (r0.token < TOK_INST) continue;
        const ctr = if (bound)
            [3]f32{ r0.cx, r0.cy, r0.cz }
        else
            [3]f32{ r0.cx + (r0.p0 + r0.qx) / 3.0, r0.cy + (r0.p1 + r0.qy) / 3.0, r0.cz + (r0.p2 + r0.qz) / 3.0 };
        const pp = projectPt(cam, fwd, right, up, tan_hw, tan_hh, w, h, ctr) orelse continue;
        const x: u32 = @intFromFloat(pp[0]);
        const y: u32 = @intFromFloat(pp[1]);
        if (x < 2 or y < 2 or x + 2 >= w or y + 2 >= h) continue;
        const o = (@as(usize, y) * w + x) * 4;
        const c0 = [3]u8{ out[o], out[o + 1], out[o + 2] };
        var want: [3]u8 = undefined;
        var ch: usize = 0;
        while (ch < 3) : (ch += 1) {
            const shift: u5 = @intCast(24 - 8 * ch);
            const albv = @as(f64, @floatFromInt((r0.rgba >> shift) & 0xFF)) / 255.0;
            want[ch] = expectByte(albv, ndl);
        }
        if (!sameColour(c0, want, 10)) continue; // hidden, or fogged to the sky
        const dxq = ctr[0] - cam[0];
        const dyq = ctr[1] - cam[1];
        const dzq = ctr[2] - cam[2];
        const dq = @sqrt(dxq * dxq + dyq * dyq + dzq * dzq);
        if (dq > 30.0 or dq >= best_d) continue;
        best_d = dq;
        pick = i;
        px = x;
        py = y;
        pcol = c0;
        prgba = r0.rgba;
    }
    if (pick == 0xFFFFFFFF) {
        dbgPrint("MPROBE obj=dash f={d} rows=0 face=hidden\n", .{cur_frame});
        return;
    }
    // the span of that dash
    var s0: u32 = pick;
    while (s0 > 0 and rows[s0 - 1].token == rows[pick].token and pick - s0 < 64) s0 -= 1;
    var e0: u32 = pick + 1;
    while (e0 < nr and rows[e0].token == rows[pick].token and e0 - pick < 64) e0 += 1;
    var minx: f32 = 1e30;
    var maxx: f32 = -1e30;
    var miny: f32 = 1e30;
    var maxy: f32 = -1e30;
    var sx: f32 = 0;
    var sy: f32 = 0;
    var sz: f32 = 0;
    var r0: u32 = s0;
    while (r0 < e0) : (r0 += 1) {
        const rw0 = rows[r0];
        sx += rw0.cx + (rw0.p0 + rw0.qx) / 3.0;
        sy += rw0.cy + (rw0.p1 + rw0.qy) / 3.0;
        sz += rw0.cz + (rw0.p2 + rw0.qz) / 3.0;
        var pts: [4][3]f32 = undefined;
        if (bound) {
            const hx = if (rw0.p0 > 0) 1.0 / @sqrt(rw0.p0) else rw0.r;
            const hy = if (rw0.p1 > 0) 1.0 / @sqrt(rw0.p1) else rw0.r;
            const hz = if (rw0.p2 > 0) 1.0 / @sqrt(rw0.p2) else rw0.r;
            pts = .{
                .{ rw0.cx - hx, rw0.cy - hy, rw0.cz - hz },
                .{ rw0.cx + hx, rw0.cy - hy, rw0.cz - hz },
                .{ rw0.cx - hx, rw0.cy + hy, rw0.cz + hz },
                .{ rw0.cx + hx, rw0.cy + hy, rw0.cz + hz },
            };
        } else {
            pts = .{
                .{ rw0.cx, rw0.cy, rw0.cz },
                .{ rw0.cx + rw0.p0, rw0.cy + rw0.p1, rw0.cz + rw0.p2 },
                .{ rw0.cx + rw0.qx, rw0.cy + rw0.qy, rw0.cz + rw0.qz },
                .{ rw0.cx + rw0.p0 + rw0.qx, rw0.cy + rw0.p1 + rw0.qy, rw0.cz + rw0.p2 + rw0.qz },
            };
        }
        for (pts) |pt| {
            if (projectPt(cam, fwd, right, up, tan_hw, tan_hh, w, h, pt)) |q| {
                minx = @min(minx, q[0]);
                maxx = @max(maxx, q[0]);
                miny = @min(miny, q[1]);
                maxy = @max(maxy, q[1]);
            }
        }
    }
    const n = @as(f32, @floatFromInt(e0 - s0));
    const ctr2 = [3]f32{ sx / n, sy / n, sz / n };
    var dmax: i32 = 0;
    var cxy = [2]u32{ px, py };
    if (projectPt(cam, fwd, right, up, tan_hw, tan_hh, w, h, ctr2)) |q| {
        const x: u32 = @intFromFloat(q[0]);
        const y: u32 = @intFromFloat(q[1]);
        if (x < 2 or y < 2 or x + 2 >= w or y + 2 >= h) {
            dbgPrint("MPROBE obj=dash f={d} rows={d} scr=out\n", .{ cur_frame, e0 - s0 });
            return;
        }
        const o = (@as(usize, y) * w + x) * 4;
        pcol = .{ out[o], out[o + 1], out[o + 2] };
        cxy = .{ x, y };
    }
    // the dash's own colour, through the frame's law for a flat top face
    var want: [3]u8 = undefined;
    var ch: usize = 0;
    while (ch < 3) : (ch += 1) {
        const shift: u5 = @intCast(24 - 8 * ch);
        const albv = @as(f64, @floatFromInt((prgba >> shift) & 0xFF)) / 255.0;
        want[ch] = expectByte(albv, ndl);
        const d = @as(i32, pcol[ch]) - @as(i32, want[ch]);
        const a: i32 = @intCast(@abs(d));
        if (a > dmax) dmax = a;
    }
    const rw = 1 + runLen(out, w, h, cxy[0], cxy[1], pcol, -1, 0, 10) + runLen(out, w, h, cxy[0], cxy[1], pcol, 1, 0, 10);
    const rh = 1 + runLen(out, w, h, cxy[0], cxy[1], pcol, 0, -1, 10) + runLen(out, w, h, cxy[0], cxy[1], pcol, 0, 1, 10);
    var close: u32 = 0;
    if (maxx > minx and maxy > miny) {
        const xs = [2]u32{ @intFromFloat(@max(0.0, minx)), @intFromFloat(@min(@as(f32, @floatFromInt(w - 1)), maxx)) };
        const ys = [2]u32{ @intFromFloat(@max(0.0, miny)), @intFromFloat(@min(@as(f32, @floatFromInt(h - 1)), maxy)) };
        for (ys) |yy| {
            for (xs) |xx| {
                const oc = (@as(usize, yy) * w + xx) * 4;
                if (sameColour(.{ out[oc], out[oc + 1], out[oc + 2] }, pcol, 12)) close += 1;
            }
        }
    }
    dbgPrint("MPROBE obj=dash f={d} rows={d} scr=({d},{d}) c={d},{d},{d} want={d},{d},{d} d={d} w={d} h={d} box=({d:.0},{d:.0})-({d:.0},{d:.0}) corners={d}\n", .{
        cur_frame, e0 - s0, cxy[0], cxy[1], pcol[0], pcol[1], pcol[2], want[0], want[1], want[2], dmax, rw, rh, minx, miny, maxx, maxy, close,
    });
}

/// Float max/min for the hot wasm path: strict @max/@min lower to a slow
/// NaN-aware helper on wasm, while the operands here are finite and ordered
/// compares give the same result. Native keeps the hardware @max/@min.
inline fn wmax(a: f32, b: f32) f32 {
    if (comptime builtin.cpu.arch.isWasm()) {
        return if (b > a) b else a;
    }
    return @max(a, b);
}
inline fn wmin(a: f32, b: f32) f32 {
    if (comptime builtin.cpu.arch.isWasm()) {
        return if (b < a) b else a;
    }
    return @min(a, b);
}

/// ACES, one rational per channel (the tree's fit).
inline fn aces(x_in: f32) f32 {
    const x = @max(x_in, 0.0);
    const num = x * (2.51 * x + 0.03);
    const den = x * (2.43 * x + 0.59) + 0.14;
    return @min(num / den, 1.0);
}

/// The display transfer: gamma 2.0, then the nearest code (ties up).
inline fn transferByte(x: f32) u8 {
    const c01 = @min(@max(x, 0.0), 1.0);
    return @intFromFloat(@sqrt(c01) * 255.0 + 0.5);
}
inline fn toneByte(x_in: f32) u8 {
    const x = x_in;
    const num = x * (2.51 * x + 0.03);
    const den = x * (2.43 * x + 0.59) + 0.14;
    const a = wmin(num / den, 1.0);
    return @intFromFloat(@sqrt(a) * 255.0 + 0.5);
}

const Vec4f = @Vector(4, f32);
inline fn aces3(x_in: [3]f32) [3]f32 {
    @setFloatMode(.strict);
    const xv: Vec4f = .{ x_in[0], x_in[1], x_in[2], 0.0 };
    const zero: Vec4f = @splat(0.0);
    const one: Vec4f = @splat(1.0);
    const x = @max(xv, zero);
    const num = x * (@as(Vec4f, @splat(2.51)) * x + @as(Vec4f, @splat(0.03)));
    const den = x * (@as(Vec4f, @splat(2.43)) * x + @as(Vec4f, @splat(0.59))) + @as(Vec4f, @splat(0.14));
    const r = @min(@max(num / den, zero), one);
    return .{ r[0], r[1], r[2] };
}
inline fn transferBytes3(x: Vec4f) [3]u8 {
    @setFloatMode(.strict);
    const c01 = @min(@max(x, @as(Vec4f, @splat(0.0))), @as(Vec4f, @splat(1.0)));
    const v = @floor(@sqrt(c01) * @as(Vec4f, @splat(255.0)) + @as(Vec4f, @splat(0.5)));
    const iv: @Vector(4, u32) = @intFromFloat(v);
    return .{ @truncate(iv[0]), @truncate(iv[1]), @truncate(iv[2]) };
}

inline fn acesVec4(xv: Vec4f) Vec4f {
    @setFloatMode(.strict);
    const zero: Vec4f = @splat(0.0);
    const one: Vec4f = @splat(1.0);
    const x = @max(xv, zero);
    const num = x * (@as(Vec4f, @splat(2.51)) * x + @as(Vec4f, @splat(0.03)));
    const den = x * (@as(Vec4f, @splat(2.43)) * x + @as(Vec4f, @splat(0.59))) + @as(Vec4f, @splat(0.14));
    return @min(@max(num / den, zero), one);
}

inline fn transferVec4(x: Vec4f) @Vector(4, u8) {
    @setFloatMode(.strict);
    const c01 = @min(@max(x, @as(Vec4f, @splat(0.0))), @as(Vec4f, @splat(1.0)));
    const v = @floor(@sqrt(c01) * @as(Vec4f, @splat(255.0)) + @as(Vec4f, @splat(0.5)));
    const iv: @Vector(4, u32) = @intFromFloat(v);
    return @truncate(iv);
}

/// 1/sqrt via the emitted fast reciprocal square root (one bit estimate plus
/// two mul/add Newton steps, no fused FMA) — the exact lanes the modern kernel
/// uses.
fn rsqrtFast(x: f32) f32 {
    return localFastRsqrt1(wmax(x, 1e-12));
}

/// The full shading law for one hit. Returns the final ACES colour, before
/// the transfer. `rough` > 0 turns the specular on (car bodies, coins).
inline fn shadeHit(
    alb: [3]f32,
    n: [3]f32,
    view: [3]f32,
    dist: f32,
    ground: bool,
    rough: f32,
    /// Q20b: the kernel's own `vis` for this lane (its 7th word). The kernel
    /// casts the ray, so its answer paints; the CPU PCF stays only for callers
    /// with no kernel word (1.0 = lit).
    vis_in: f32,
    sh_on: bool,
    blob_bench: ?*BlobBench,
) [3]f32 {
    @setFloatMode(.strict);
    const l = sunDir(); // R5: one sqrt and three divides a FRAME, not a pixel
    const ndl = wmax(0.0, n[0] * l[0] + n[1] * l[1] + n[2] * l[2]);
    // Q18: the sun's direct term wears the visibility (default 1 = off). The
    // hit is p = view * dist in the plane's camera-relative world space, the
    // same point the ground blob uses.
    const vis: f32 = if (sh_on) vis_in else 1.0;
    const litk = 0.34 + 0.66 * ndl * vis;
    var r = alb[0] * litk;
    var g = alb[1] * litk;
    var b = alb[2] * litk;

    // the ground blob: a soft ellipse under each body, darker at the contact
    if (ground and !corrupt_shading and bench_skip_shade != 5) {
        var sh: f32 = 1.0;
        // R5: the hit point does not depend on the body, so it is formed once
        // instead of twice a body
        const px = view[0] * dist;
        const pz = view[2] * dist;
        var tested: u32 = 0;
        if (blob_ok and blob_nglob == 0) {
            const gxf = px - blob_ox;
            const gzf = pz - blob_oz;
            const ng: f32 = @floatFromInt(BLOB_N);
            var node0: u32 = BLOB_EMPTY;
            if (gxf >= 0.0 and gzf >= 0.0 and gxf < ng and gzf < ng) {
                const cell: usize = @as(usize, @intFromFloat(gzf)) * BLOB_N + @as(usize, @intFromFloat(gxf));
                const packed_cell = blob_cell_packed[cell];
                if ((packed_cell >> 16) == cur_blob_gen) node0 = @intCast(packed_cell & 0xFFFF);
            }
            while (node0 != BLOB_EMPTY) {
                const pk = blink_pack[node0];
                const be = &blob_ent[node0];
                node0 = @intCast(pk >> 16);
                tested += 1;
                const ex = px - be.cx;
                const ez = pz - be.cz;
                if (@abs(ex) > be.arxx or @abs(ez) > be.arzz) continue;
                const adx = @abs(ex) * be.irxx;
                const adz = @abs(ez) * be.irzz;
                if (adx * adx + adz * adz > 1.0001) continue;
                const dx = ex / be.rxx;
                const dz = ez / be.rzz;
                const d2 = dx * dx + dz * dz;
                if (d2 < 1.0) {
                    const f = 1.0 - d2;
                    sh *= 1.0 - 0.62 * f * f;
                }
            }
        } else {
        // R7: which bodies can reach this point. Without a grid (a probe, the
        // gate's shade tests) every body is a candidate, as before.
        var full = true;
        var skip_all = false;
        var node: u32 = BLOB_EMPTY;
        var gi: u32 = 0;
        var gend: u32 = 0;
        if (blob_ok) {
            const in_union = blob_nglob == 0 or !(px < blob_minx or px > blob_maxx or pz < blob_minz or pz > blob_maxz);
            if (!in_union) {
                skip_all = true;
                full = false;
            } else {
                const gxf = px - blob_ox;
                const gzf = pz - blob_oz;
                const ng: f32 = @floatFromInt(BLOB_N);
                full = false;
                if (gxf >= 0.0 and gzf >= 0.0 and gxf < ng and gzf < ng) {
                    const cell: usize = @as(usize, @intFromFloat(gzf)) * BLOB_N + @as(usize, @intFromFloat(gxf));
                    const packed_cell = blob_cell_packed[cell];
                    if ((packed_cell >> 16) == cur_blob_gen) node = @intCast(packed_cell & 0xFFFF);
                }
                // Outside the grid (but inside the union box) only the global
                // bodies can reach: bodies with a cell footprint lie wholly
                // inside the grid, so they cannot touch a point outside it.
                gend = blob_nglob;
            }
        }
        if (skip_all) {
            // no body's support contains this point: sh stays 1.0
        } else if (full) {
            while (tested < nb) : (tested += 1) {
                const bi = tested;
                const bb = &bodies[bi];
                const ex = px - bb.cx;
                const ez = pz - bb.cz;
                const rxx = bb.rx * 1.55;
                const rzz = bb.rz * 1.55;
                if (@abs(ex) > @abs(rxx) or @abs(ez) > @abs(rzz)) continue;
                const dx = ex / rxx;
                const dz = ez / rzz;
                const d2 = dx * dx + dz * dz;
                if (d2 < 1.0) {
                    const f = 1.0 - d2;
                    sh *= 1.0 - 0.62 * f * f;
                }
            }
        } else if (blob_nglob == 0) {
            while (node != BLOB_EMPTY) {
                const pk = blink_pack[node];
                const next: u16 = @intCast(pk >> 16);
                const be = &blob_ent[node];
                tested += 1;
                const ex = px - be.cx;
                const ez = pz - be.cz;
                if (@abs(ex) > be.arxx or @abs(ez) > be.arzz) {
                    node = next;
                    continue;
                }
                // a conservative reject before the exact divides: margin 1e-3
                // is far above f32 rounding, so a real hit always reaches the
                // exact d2 test and the same float operations.
                const adx = @abs(ex) * be.irxx;
                const adz = @abs(ez) * be.irzz;
                if (adx * adx + adz * adz > 1.0001) {
                    node = next;
                    continue;
                }
                const dx = ex / be.rxx;
                const dz = ez / be.rzz;
                const d2 = dx * dx + dz * dz;
                if (d2 < 1.0) {
                    const f = 1.0 - d2;
                    sh *= 1.0 - 0.62 * f * f;
                }
                node = next;
            }
        } else {
            while (node != BLOB_EMPTY or gi < gend) {
                var bi: u32 = undefined;
                if (node != BLOB_EMPTY and (gi >= gend or @as(u32, blink_pack[node] & 0xFFFF) < blob_global[gi])) {
                    const pk = blink_pack[node];
                    bi = pk & 0xFFFF;
                    node = @intCast(pk >> 16);
                } else {
                    bi = blob_global[gi];
                    gi += 1;
                }
                tested += 1;
                const bb = &blob_bodies[bi];
                const ex = px - bb.cx;
                const ez = pz - bb.cz;
                if (@abs(ex) > bb.arxx or @abs(ez) > bb.arzz) continue;
                // a conservative reject before the exact divides: margin 1e-3
                // is far above f32 rounding, so a real hit always reaches the
                // exact d2 test and the same float operations.
                const adx = @abs(ex) * bb.irxx;
                const adz = @abs(ez) * bb.irzz;
                if (adx * adx + adz * adz > 1.0001) continue;
                const dx = ex / bb.rxx;
                const dz = ez / bb.rzz;
                const d2 = dx * dx + dz * dz;
                if (d2 < 1.0) {
                    const f = 1.0 - d2;
                    sh *= 1.0 - 0.62 * f * f;
                }
            }
        }
        }
        if (bench_on) {
            if (blob_bench) |bb| {
                bb.cand += tested;
                bb.px += 1;
            } else {
                bench_blob_cand += tested;
                bench_blob_px += 1;
            }
        }
        r *= sh;
        g *= sh;
        b *= sh;
    }

    // GGX + Schlick rim on the shiny bodies
    if (rough > 0.0 and bench_skip_shade != 6) {
        const a = rough * rough;
        const a2 = a * a;
        const ndv = wmax(0.02, -(n[0] * view[0] + n[1] * view[1] + n[2] * view[2]));
        var h = [3]f32{ l[0] + view[0], l[1] + view[1], l[2] + view[2] };
        const hl = @sqrt(h[0] * h[0] + h[1] * h[1] + h[2] * h[2]);
        h[0] /= hl;
        h[1] /= hl;
        h[2] /= hl;
        const ndh = wmax(0.0, n[0] * h[0] + n[1] * h[1] + n[2] * h[2]);
        const t = ndh * ndh * (a2 - 1.0) + 1.0;
        var den = 3.14159265 * t * t;
        if (corrupt_shading) den = den * 1e6; // the gate's broken denominator
        const dd = a2 / den;
        const vg = 0.5 * rsqrtFast(ndv * ndv * (1.0 - a2) + a2);
        const spec = dd * vg * ndl * 0.55;
        r += spec * alb[0] * 2.2;
        g += spec * alb[1] * 2.2;
        b += spec * alb[2] * 2.2;
        const rim = wmin(1.0, 0.65 * (1.0 - ndv) * (1.0 - ndv) * (1.0 - ndv));
        r += rim * 0.45;
        g += rim * 0.5;
        b += rim * 0.6;
    }
    return .{ r, g, b };
}

/// The expected colour, computed a SECOND time in f64 from the same law.
fn expectByte(alb: f64, ndl: f64) u8 {
    const lin = alb * (0.34 + 0.66 * ndl);
    const x = @max(lin, 0.0);
    const num = x * (2.51 * x + 0.03);
    const den = x * (2.43 * x + 0.59) + 0.14;
    const tm = @min(@max(num / den, 0.0), 1.0);
    return @intFromFloat(@floor(@sqrt(tm) * 255.0 + 0.5));
}

/// Q18 proof tool: name the row that paints one pixel, its world hit and its
/// ndl — the same basis and the same kernel call the picture uses, for ONE
/// pixel. Prints PIXEL ... so the gate can name the row and the position.
pub fn probePixelAt(px: u32, py: u32, w: u32, h: u32) void {
    const nr = buildRows();
    if (nr == 0) {
        dbgPrint("PIXEL scr=({d},{d}) no rows\n", .{ px, py });
        return;
    }
    const mi = dl.meshRawPtr()[0];
    const cam = [3]f32{ q88(mi.camx), q88(mi.camy), q88(mi.camz) };
    sh_cam = cam;
    const vyaw = q88(c.sinA(mi.camyaw));
    const cyaw = q88(c.cosA(mi.camyaw));
    const vpitch = q88(c.sinA(mi.campitch));
    const cpitch = q88(c.cosA(mi.campitch));
    const fwd = [3]f32{ vyaw * cpitch, cyaw * cpitch, vpitch };
    const right = [3]f32{ cyaw, -vyaw, 0.0 };
    const up = [3]f32{ -vyaw * vpitch, -cyaw * vpitch, cpitch };
    const tan_hw: f32 = 1.0;
    const tan_hh: f32 = tan_hw * (@as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w)));
    const u = (2.0 * (@as(f32, @floatFromInt(px)) + 0.5) / @as(f32, @floatFromInt(w)) - 1.0) * tan_hw;
    const v = (1.0 - 2.0 * (@as(f32, @floatFromInt(py)) + 0.5) / @as(f32, @floatFromInt(h))) * tan_hh;
    var d = [3]f32{ fwd[0] + right[0] * u + up[0] * v, fwd[1] + right[1] * u + up[1] * v, fwd[2] + right[2] * u + up[2] * v };
    const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
    d = .{ d[0] / len, d[1] / len, d[2] / len };
    var dirs: [gen.MQ_LANES][3]f32 = undefined;
    var pixs: [gen.MQ_LANES][2]f32 = undefined;
    for (&dirs) |*dd| dd.* = d;
    for (&pixs) |*pp| pp.* = .{ @as(f32, @floatFromInt(px)) + 0.5, @as(f32, @floatFromInt(py)) + 0.5 };
    var words: [gen.MQ_OUT_WORDS]u32 = undefined;
    var best_t: f32 = 1e30;
    var best_row: u32 = 0xFFFFFFFF;
    var best_n = [3]f32{ 0, 0, 1 };
    var best_c: u32 = 0;
    var ri: u32 = 0;
    while (ri < nr) : (ri += 1) {
        gen.mqKernel8(&rows[ri], cam, dirs, pixs, &words);
        const t: f32 = @bitCast(words[0]);
        const id = words[1];
        if (id == 0xFFFFFFFF or !(t > 0.0)) continue;
        if (t < best_t) {
            best_t = t;
            best_row = ri;
            best_n = .{ @bitCast(words[2]), @bitCast(words[3]), @bitCast(words[4]) };
            best_c = words[5];
        }
    }
    const sun = [3]f32{ SUN[0], SUN[1], SUN[2] };
    const sl = @sqrt(sun[0] * sun[0] + sun[1] * sun[1] + sun[2] * sun[2]);
    const l = [3]f32{ sun[0] / sl, sun[1] / sl, sun[2] / sl };
    const ndl = @max(0.0, best_n[0] * l[0] + best_n[1] * l[1] + best_n[2] * l[2]);
    // Q20: the map is world space, so the shade point is cam + d*t — the same
    // point the paint loop shades and the kernel's `cam + dir*t` gives.
    const p = [3]f32{ sh_cam[0] + d[0] * best_t, sh_cam[1] + d[1] * best_t, sh_cam[2] + d[2] * best_t };
    const vis = shadowVis(p);
    if (best_row == 0xFFFFFFFF) {
        dbgPrint("PIXEL f={d} scr=({d},{d}) miss (sky)\n", .{ cur_frame, px, py });
        return;
    }
    dbgPrint("PIXEL f={d} scr=({d},{d}) row={d} kind={d} rgba=0x{X:0>8} t={d:.2} w=({d:.2},{d:.2},{d:.2}) ndl={d:.3} vis={d:.2}\n", .{
        cur_frame, px, py, best_row, rows[best_row].kind, rows[best_row].rgba, best_t, p[0], p[1], p[2], ndl, vis,
    });
    // Q20: the kernel's hit is cam + dir*t; the CPU shade point is view*dist.
    // Both are printed so the two spaces can be compared before any wiring.
    dbgPrint("KPT scr=({d},{d}) cam=({d:.3},{d:.3},{d:.3}) view_dist=({d:.3},{d:.3},{d:.3}) kernel=({d:.3},{d:.3},{d:.3}) delta=({d:.3},{d:.3},{d:.3})\n", .{
        px, py, cam[0], cam[1], cam[2], p[0], p[1], p[2], cam[0] + p[0], cam[1] + p[1], cam[2] + p[2], cam[0] + p[0] - p[0], cam[1] + p[1] - p[1], cam[2] + p[2] - p[2],
    });
}

/// The shading-law probe. Two cases, each checked against a SECOND, f64
/// implementation of the same law (so the check is not self-referential):
///   law  — a flat floor, no specular: lambert + ACES + the transfer
///   spec — a shiny panel: the GGX term and the Schlick rim are added
/// The gate needs both worsts <= 1. Breaking the GGX denominator (or the
/// shadow term) must push them over 1 — that is the corruption leg.
pub fn shadeProbe() u32 {
    const alb = [3]f32{ 0.62, 0.86, 0.97 };
    const n = [3]f32{ 0.0, 0.0, 1.0 };
    const view = [3]f32{ 0.0, 0.0, -1.0 };
    const sl = @sqrt(0.41 * 0.41 + 0.5 * 0.5 + 0.74 * 0.74);
    const lz: f64 = 0.74 / @as(f64, sl); // the sun's height
    const ndl: f64 = @max(0.0, lz);

    // 1. the flat floor
    const got = shadeHit(alb, n, view, 40.0, false, 0.0, 1.0, shadows, null); // n is +z (up)
    var worst: u32 = 0;
    var exp_flat: [3]u8 = undefined;
    var act_flat: [3]u8 = undefined;
    var ch: usize = 0;
    while (ch < 3) : (ch += 1) {
        exp_flat[ch] = expectByte(@as(f64, alb[ch]), ndl);
        act_flat[ch] = toneByte(got[ch]);
        const d: u32 = if (act_flat[ch] > exp_flat[ch]) act_flat[ch] - exp_flat[ch] else exp_flat[ch] - act_flat[ch];
        if (d > worst) worst = d;
    }
    dbgPrint("SHADE law expected={d},{d},{d} actual={d},{d},{d} worst={d}\n", .{
        exp_flat[0], exp_flat[1], exp_flat[2], act_flat[0], act_flat[1], act_flat[2], worst,
    });

    // 2. the shiny panel: the GGX term and the Schlick rim, in f64
    const got2 = shadeHit(alb, n, view, 12.0, false, 0.42, 1.0, shadows, null);
    const ndv: f64 = 1.0; // n . -view, clamped
    const a2 = (0.42 * 0.42) * (0.42 * 0.42);
    var hh = [3]f64{ 0.41 / @as(f64, sl), 0.5 / @as(f64, sl), 0.74 / @as(f64, sl) - 1.0 }; // L + view
    const hl = @sqrt(hh[0] * hh[0] + hh[1] * hh[1] + hh[2] * hh[2]);
    hh[0] /= hl;
    hh[1] /= hl;
    hh[2] /= hl;
    const ndh = @max(0.0, hh[2]);
    const t = ndh * ndh * (a2 - 1.0) + 1.0;
    const den = 3.14159265 * t * t;
    const dd = a2 / den;
    const vg = 0.5 / @sqrt(@max(ndv * ndv * (1.0 - a2) + a2, 1e-9));
    const rim = @min(1.0, 0.65 * (1.0 - ndv) * (1.0 - ndv) * (1.0 - ndv));
    var spec_worst: u32 = 0;
    var exp_spec: [3]u8 = undefined;
    var act_spec: [3]u8 = undefined;
    ch = 0;
    while (ch < 3) : (ch += 1) {
        const alb64: f64 = @as(f64, alb[ch]);
        const spec = dd * vg * ndl * 0.55;
        const lin = alb64 * (0.34 + 0.66 * ndl) + spec * alb64 * 2.2 + rim * 0.45;
        const x = @max(lin, 0.0);
        const num = x * (2.51 * x + 0.03);
        const deno = x * (2.43 * x + 0.59) + 0.14;
        const tm = @min(@max(num / deno, 0.0), 1.0);
        exp_spec[ch] = @intFromFloat(@floor(@sqrt(tm) * 255.0 + 0.5));
        act_spec[ch] = toneByte(got2[ch]);
        const d: u32 = if (act_spec[ch] > exp_spec[ch]) act_spec[ch] - exp_spec[ch] else exp_spec[ch] - act_spec[ch];
        if (d > spec_worst) spec_worst = d;
    }
    dbgPrint("SHADE spec expected={d},{d},{d} actual={d},{d},{d} worst={d}\n", .{
        exp_spec[0], exp_spec[1], exp_spec[2], act_spec[0], act_spec[1], act_spec[2], spec_worst,
    });
    // 3. the ground blob: the contact point must be darker than a far point
    const saved_nb = nb;
    const saved0 = bodies[0];
    bodies[0] = .{ .cx = 0.0, .cz = -40.0, .rx = 0.6, .rz = 1.4, .y = 0.0 };
    nb = 1;
    const down = [3]f32{ 0.0, 0.0, -1.0 }; // straight down in a Z-up world
    const near = shadeHit(alb, n, down, 40.0, true, 0.0, 1.0, shadows, null);
    bodies[0].cz = 400.0;
    const far = shadeHit(alb, n, down, 40.0, true, 0.0, 1.0, shadows, null);
    nb = saved_nb;
    bodies[0] = saved0;
    const cn = toneByte(near[0]);
    const cf = toneByte(far[0]);
    const darker: u32 = if (cf > cn) cf - cn else 0;
    dbgPrint("SHADE shadow contact={d} away={d} darker={d}\n", .{ cn, cf, darker });

    const all = @max(@max(worst, spec_worst), 40 - @min(40, darker));
    law_worst = all;
    return all;
}

/// Project a world point through the frame's camera. Returns sx, sy and the
/// view depth; null when the point is behind the eye or off the frame.
fn projectPt(
    cam: [3]f32,
    fwd: [3]f32,
    right: [3]f32,
    up: [3]f32,
    tan_hw: f32,
    tan_hh: f32,
    w: u32,
    h: u32,
    p: [3]f32,
) ?[3]f32 {
    const dx = p[0] - cam[0];
    const dy = p[1] - cam[1];
    const dz = p[2] - cam[2];
    const fz = dx * fwd[0] + dy * fwd[1] + dz * fwd[2];
    if (fz <= 0.5) return null;
    const rx = dx * right[0] + dy * right[1] + dz * right[2];
    const ux = dx * up[0] + dy * up[1] + dz * up[2];
    const sx = (0.5 + 0.5 * (rx / fz) / tan_hw) * @as(f32, @floatFromInt(w));
    const sy = (0.5 - 0.5 * (ux / fz) / tan_hh) * @as(f32, @floatFromInt(h));
    if (!(sx >= 0.0) or !(sy >= 0.0)) return null;
    if (sx >= @as(f32, @floatFromInt(w)) or sy >= @as(f32, @floatFromInt(h))) return null;
    return .{ sx, sy, fz };
}

/// ONE row through the real law, beside a SECOND (f64) implementation of the
/// same law, printed as `ROWPROBE row=<name> ... worst=<codes>`. The view is
/// straight down with the row's own albedo, so the GGX and rim terms are 0 and
/// the f64 twin is exactly `expectByte`: the check compares the pipeline's own
/// ACES + transfer against that twin, not against a constant in the gate.
fn probeRow(tag: []const u8, rgba: u32, rough: f32) u32 {
    const alb = [3]f32{
        @as(f32, @floatFromInt((rgba >> 24) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((rgba >> 16) & 0xFF)) / 255.0,
        @as(f32, @floatFromInt((rgba >> 8) & 0xFF)) / 255.0,
    };
    const n = [3]f32{ 0.0, 0.0, 1.0 };
    const view = [3]f32{ 0.0, 0.0, -1.0 };
    const got = shadeHit(alb, n, view, 40.0, false, rough, 1.0, shadows, null);
    const sl: f64 = @sqrt(0.41 * 0.41 + 0.5 * 0.5 + 0.74 * 0.74);
    const ndl: f64 = @max(0.0, 0.74 / sl);
    var worst: u32 = 0;
    var exp: [3]u8 = undefined;
    var act: [3]u8 = undefined;
    var ch: usize = 0;
    while (ch < 3) : (ch += 1) {
        exp[ch] = expectByte(@as(f64, alb[ch]), ndl);
        act[ch] = toneByte(got[ch]);
        const d: u32 = if (act[ch] > exp[ch]) act[ch] - exp[ch] else exp[ch] - act[ch];
        if (d > worst) worst = d;
    }
    dbgPrint("ROWPROBE row={s} rgba=0x{X:0>8} expected={d},{d},{d} actual={d},{d},{d} worst={d}\n", .{
        tag, rgba, exp[0], exp[1], exp[2], act[0], act[1], act[2], worst,
    });
    return worst;
}

/// Q12: the pixels the frame's ramp rows actually painted. The winner loop
/// records them under `--ramp-probe` only (module state, never hashed), so the
/// probe compares a pixel with the row that PAINTED it — no projection guess.
var ramp_hits: u32 = 0;
var ramp_hx: [64]u32 = undefined;
var ramp_hy: [64]u32 = undefined;
var ramp_hrow: [64]u32 = undefined;

/// Q12: THE RAMP PIXEL PROBE. Counts the draw list's ramp rows (kind 5 with the
/// cart's own ramp colour 0xFF9F1C) and checks the pixels those rows painted.
/// For each recorded pixel it re-derives the frame's OWN law: the ray through
/// the pixel meets the row's triangle plane at t, and shadeHit runs with the
/// triangle's normal (e1 x e2, faced at the eye), the eye direction, the same
/// ground test, the same 0.42 sheen, then the same fog, bloom, tone map and
/// transfer. The bar is 2 codes per channel — the bar the row probe holds.
fn rampProbe(
    cam: [3]f32,
    fwd: [3]f32,
    right: [3]f32,
    up: [3]f32,
    tan_hw: f32,
    tan_hh: f32,
    w: u32,
    h: u32,
    out: []const u8,
    nr: u32,
) void {
    var bsx: [MAX_BLOOM]f32 = undefined;
    var bsy: [MAX_BLOOM]f32 = undefined;
    var bi: usize = 0;
    while (bi < nbl) : (bi += 1) {
        const p = bloom[bi];
        const dx = p.wx - cam[0];
        const dy = p.wy - cam[1];
        const dz = p.wz - cam[2];
        const fz = dx * fwd[0] + dy * fwd[1] + dz * fwd[2];
        const rx = dx * right[0] + dy * right[1] + dz * right[2];
        const ux = dx * up[0] + dy * up[1] + dz * up[2];
        if (fz <= 0.05) {
            bsx[bi] = -1.0;
            bsy[bi] = -1.0;
        } else {
            bsx[bi] = (0.5 + 0.5 * (rx / fz) / tan_hw) * @as(f32, @floatFromInt(w));
            bsy[bi] = (0.5 - 0.5 * (ux / fz) / tan_hh) * @as(f32, @floatFromInt(h));
        }
    }
    var rows_count: u32 = 0;
    var i: u32 = 0;
    while (i < nr) : (i += 1) {
        const r0 = rows[i];
        if (probe_rgba != 0 and r0.rgba != probe_rgba) continue;
        if (probe_token != 0 and r0.token != probe_token) continue;
        rows_count += 1;
    }
    if (rows_count == 0) {
        if (probe_rgba == 0) {
            dbgPrint("{s}_ABSENT: 0 draw-list rows with token {d} at frame {d} (any colour)\n", .{ probe_err, probe_token, cur_frame });
        } else {
            dbgPrint("{s}_ABSENT: 0 draw-list rows of the colour 0x{X:0>8} at frame {d} (corrupt_ramp={})\n", .{ probe_err, probe_rgba, cur_frame, corrupt_ramp });
        }
        ramp_rc = 1;
        return;
    }
    // Q14 SHAPE (not colour): one draw3d per coin, one row per triangle, and the
    // disc is 16 triangles -> 16 rows per coin. The old 12-triangle plate gave
    // 24 rows and the axis-aligned bound arm gives 1: the count names the shape.
    if (probe_token != 0) {
        const coins = if (probe_token == TOK_COIN) coinInstances() else trafficInstances();
        const per: u32 = if (coins == 0) 0 else rows_count / coins;
        dbgPrint("{s}SHAPE items={d} rows={d} per={d} want={d} total={d} of {d}\n", .{ probe_name, coins, rows_count, per, probe_per, nr, MAX_ROWS });
        if (probe_per == 0) {
            // the car leg counts; its bodies come in more than one piece
        } else if (coins == 0 or rows_count != coins * probe_per) {
            dbgPrint("{s}_SHAPE: {d} rows for {d} items = {d} rows each, not {d}\n", .{ probe_err, rows_count, coins, per, probe_per });
            ramp_rc = 4;
            return;
        }
    }
    if (ramp_hits == 0) {
        dbgPrint("{s}_NO_PIXELS: {d} rows of that colour, but not one pixel of the frame is theirs at frame {d}\n", .{ probe_err, rows_count, cur_frame });
        ramp_rc = 2;
        return;
    }
    // the nearest painted pixel that matches the law wins; a near miss is the
    // number the failure prints
    var best_worst: u32 = 0xFFFFFFFF;
    var best_t: f32 = 0;
    var bx: u32 = 0;
    var by: u32 = 0;
    var brow: u32 = 0;
    var got: [3]u8 = .{ 0, 0, 0 };
    var want: [3]u8 = .{ 0, 0, 0 };
    var k: u32 = 0;
    while (k < ramp_hits) : (k += 1) {
        const x = ramp_hx[k];
        const y = ramp_hy[k];
        const r0 = rows[ramp_hrow[k]];
        const e1 = [3]f32{ r0.p0, r0.p1, r0.p2 };
        const e2 = [3]f32{ r0.qx, r0.qy, r0.qz };
        var n = [3]f32{
            e1[1] * e2[2] - e1[2] * e2[1],
            e1[2] * e2[0] - e1[0] * e2[2],
            e1[0] * e2[1] - e1[1] * e2[0],
        };
        const nl = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (!(nl > 0.0)) continue;
        n = .{ n[0] / nl, n[1] / nl, n[2] / nl };
        if (n[0] * (cam[0] - r0.cx) + n[1] * (cam[1] - r0.cy) + n[2] * (cam[2] - r0.cz) < 0.0) {
            n = .{ -n[0], -n[1], -n[2] };
        }
        // the pixel's own ray, exactly as renderFrame built it
        const u = (2.0 * (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w)) - 1.0) * tan_hw;
        const v = (1.0 - 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h))) * tan_hh;
        var d = [3]f32{
            fwd[0] + right[0] * u + up[0] * v,
            fwd[1] + right[1] * u + up[1] * v,
            fwd[2] + right[2] * u + up[2] * v,
        };
        const dlen = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        d = .{ d[0] / dlen, d[1] / dlen, d[2] / dlen };
        const den = n[0] * d[0] + n[1] * d[1] + n[2] * d[2];
        if (!(@abs(den) > 1e-6)) continue;
        const t = (n[0] * (r0.cx - cam[0]) + n[1] * (r0.cy - cam[1]) + n[2] * (r0.cz - cam[2])) / den;
        if (!(t > 0.5)) continue;
        const alb = [3]f32{
            @as(f32, @floatFromInt((r0.rgba >> 24) & 0xFF)) / 255.0,
            @as(f32, @floatFromInt((r0.rgba >> 16) & 0xFF)) / 255.0,
            @as(f32, @floatFromInt((r0.rgba >> 8) & 0xFF)) / 255.0,
        };
        const ground = n[2] > 0.7 and t > 3.0;
        const sh = shadeHit(alb, n, d, t, ground, 0.42, 1.0, shadows, null);
        var f = (t - 130.0) / (470.0 - 130.0);
        f = @min(@max(f, 0.0), 1.0);
        var br = sh[0] + (SKY[0] - sh[0]) * f;
        var bg = sh[1] + (SKY[1] - sh[1]) * f;
        var bb = sh[2] + (SKY[2] - sh[2]) * f;
        var q: usize = 0;
        while (q < nbl) : (q += 1) {
            if (bsx[q] < 0) continue;
            const dxp = @as(f32, @floatFromInt(x)) - bsx[q];
            const dyp = @as(f32, @floatFromInt(y)) - bsy[q];
            const d2 = dxp * dxp + dyp * dyp;
            if (d2 < 25.0) {
                const core = 1.0 - @sqrt(d2) / 5.0;
                if (core > 0) {
                    const cf = core * core * core * 1.1 + core * 0.28;
                    const pt = bloom[q];
                    br += pt.r * cf;
                    bg += pt.g * cf;
                    bb += pt.b * cf;
                }
            }
        }
        const wv = [3]u8{ toneByte(br), toneByte(bg), toneByte(bb) };
        const o = (@as(usize, y) * w + x) * 4;
        const g0 = [3]u8{ out[o], out[o + 1], out[o + 2] };
        var worst: u32 = 0;
        var ch: usize = 0;
        while (ch < 3) : (ch += 1) {
            const dd: u32 = if (g0[ch] > wv[ch]) g0[ch] - wv[ch] else wv[ch] - g0[ch];
            if (dd > worst) worst = dd;
        }
        if (worst < best_worst) {
            best_worst = worst;
            best_t = t;
            bx = x;
            by = y;
            brow = ramp_hrow[k];
            got = g0;
            want = wv;
        }
    }
    dbgPrint("{s} rows={d} pixels={d} row={d} scr=({d},{d}) d={d:.1} got={d},{d},{d} want={d},{d},{d} worst={d} tol=2\n", .{
        probe_name, rows_count, ramp_hits, brow, bx, by, best_t, got[0], got[1], got[2], want[0], want[1], want[2], best_worst,
    });
    if (best_worst > 2) {
        dbgPrint("{s}_COLOUR: the {s}'s own pixel is {d} codes off the frame's law (bar 2)\n", .{ probe_err, probe_name, best_worst });
        ramp_rc = 3;
        return;
    }
    ramp_rc = 0;
}

/// The three-colour row probe, run AFTER a frame has built its rows (before
/// frame 0 the captured mesh list is empty, so an earlier placement measured
/// nothing at all). Road = a lifted grey ground row, grass = a wide green
/// ground row, car = the MESH arm row. Under three rows is exit 3.
fn rowColourProbe(nr: u32) void {
    var found: u32 = 0;
    var worst: u32 = 0;
    var seen_road = false;
    var seen_grass = false;
    var seen_car = false;
    var i: u32 = 0;
    while (i < nr and found < 3) : (i += 1) {
        const r = rows[i];
        const rr = (r.rgba >> 24) & 0xFF;
        const gg = (r.rgba >> 16) & 0xFF;
        const bb = (r.rgba >> 8) & 0xFF;
        const vmax = @max(rr, @max(gg, bb));
        const vmin = @min(rr, @min(gg, bb));
        if (!seen_car and r.kind == 5) {
            seen_car = true;
            found += 1;
            const w0 = probeRow("car", r.rgba, 0.42);
            if (w0 > worst) worst = w0;
            continue;
        }
        if (r.kind != 2 or !(r.p0 > 0.0) or !(r.p2 > 0.0)) continue;
        // a BOX row stores 1/h, so the half extent is 1/p here (a sphere row
        // would need 1/sqrt(p); this probe only reads box rows)
        const hx = 1.0 / r.p0;
        const hz = 1.0 / r.p2;
        // the road ribbon: grey, 8.76 wide, 1 thick, lifted so its top sits
        // above the field. Its CENTRE is below zero (the slab is 1 thick), so
        // the test is cz < 0.5, the same test the row dump uses.
        if (!seen_road and hx > 1.0 and hx < 10.0 and hz < 3.0 and
            r.cz < 0.5 and (vmax - vmin) < 24)
        {
            seen_road = true;
            found += 1;
            const w0 = probeRow("road", r.rgba, 0.0);
            if (w0 > worst) worst = w0;
        } else if (!seen_grass and hx > 20.0 and r.cz < 0.2 and
            gg > rr + 20 and gg > bb + 20)
        {
            seen_grass = true;
            found += 1;
            const w0 = probeRow("grass", r.rgba, 0.0);
            if (w0 > worst) worst = w0;
        }
    }
    dbgPrint("ROWPROBE rows={d} worst={d}\n", .{ found, worst });
    if (found < 3) {
        dbgPrint("E_ROW_PROBE_SHORT: only {d} of 3 colour rows found after frame 0 (need road, grass, car) — the probe measured nothing\n", .{found});
        dbgExit(3);
    }
    dbgExit(0);
}

/// One frame through the MODERN plane. `out` is w*h*4 RGBA.
// ---------------- R1b: one screen box a row, once a frame ----------------
// The paint loop calls gen.mqKernel8 for every row in every 8-pixel lane group,
// and the kernel has no cull of its own: 17.8M full eight-lane solves a frame.
// A row whose bound cannot cover the group's eight pixel columns or its pixel
// row cannot put a hit in any of those lanes, so the call is skipped and every
// winner is unchanged (`bt`/`bid` keep their previous values, exactly as on a
// miss).
//
// The box is the row's own bounding sphere projected to screen and padded by 2
// pixels. The radius is exactly the bound the kernel's own arm tests with: the
// row's `r` for a sphere, a box and a triangle (max(|e1|,|e2|) around v0), and
// `max(|p0|,|p1|) + r` for a capsule, whose `r` is the body radius, not the
// extent. A row the test cannot vouch for is NEVER
// culled: behind the near plane, too close for the projection to be safe
// (fz <= 1.05 * r), a non-finite bound, or a glyph row (kind 6 keeps its own
// exact cell test).
/// The R1b levers. `cull_off` renders the same frame with every row kept — the
/// identity arm: the culled picture must equal it, pixel for pixel.
/// `corrupt_cull` halves each box, so rows that CAN paint a pixel are skipped —
/// the teeth: the picture must move, or the identity arm proves nothing.
pub var cull_off: bool = false;
pub var corrupt_cull: bool = false;
/// R4 teeth: shrink every group rect by one group on each side, so rows that
/// CAN paint a group are missing from its bucket. The boxes stay exact, so this
/// corrupts the bucket alone — the leg that proves the bucket is load-bearing.
pub var corrupt_bucket: bool = false;
/// R5 teeth: write a REAL rotor into every box row and clear the identity bit.
/// The box must then be solved rotated (the general path), so the picture must
/// move. If the general path had been deleted, the boxes would draw unrotated
/// and this leg would see no change — which is exactly what it checks.
pub var corrupt_ident_rotor: bool = false;
/// R5 teeth: half the bloom points never enter a tile, so their glow is gone.
pub var corrupt_bloom_tiles: bool = false;
var corrupt_r5_printed: bool = false;
var row_cull: [MAX_ROWS]bool = [_]bool{false} ** MAX_ROWS;
var row_dead: [MAX_ROWS]bool = [_]bool{false} ** MAX_ROWS;
var row_bx0: [MAX_ROWS]f32 = undefined;
const HULL_PAD: f32 = 4.0;
const HULL_MAX_V: usize = 16;
const HULL_POOL: usize = 128;
var row_hull_idx: [MAX_ROWS]i16 = [_]i16{-1} ** MAX_ROWS;
var hull_count: usize = 0;
var hull_nedge: [HULL_POOL]u8 = [_]u8{0} ** HULL_POOL;
var hull_vx: [HULL_POOL][HULL_MAX_V]f32 = undefined;
var hull_vy: [HULL_POOL][HULL_MAX_V]f32 = undefined;
var row_bx1: [MAX_ROWS]f32 = undefined;
var row_by0: [MAX_ROWS]f32 = undefined;
var row_by1: [MAX_ROWS]f32 = undefined;
/// Horizon occlusion: a conservative lower bound on the ray distance to any
/// hit of this row. Rows whose bound is farther than every lane's current
/// nearest hit cannot win any lane (strict >, so the tie law is unchanged).
var row_min_t: [MAX_ROWS]f32 = [_]f32{0.0} ** MAX_ROWS;
/// `--corrupt-occlusion`: disable the horizon occlusion step (gate teeth).
pub var occl_off: bool = false;
var occl_landed: bool = false;
pub var occl_rejected: u64 = 0;
pub var occl_box_rejected: u64 = 0;
pub var occl_mesh_rejected: u64 = 0;

/// Conservative Euclidean lower bound on the ray parameter t of any hit of a
/// row. Rays are normalized, so t equals the distance from the camera to the
/// hit point. Only proven bounds are filled; every other row keeps 0 (never
/// rejected). The margin absorbs f32 rounding and normalization (|dir| ~ 1).
fn rowMinT(r: gen.MqRow) f32 {
    const dx = r.cx - cam_pos[0];
    const dy = r.cy - cam_pos[1];
    const dz = r.cz - cam_pos[2];
    const margin: f32 = 0.01;
    if (r.kind == 2 and (r.flags & gen.MQ_FLAG_IDENT_ROTOR) != 0 and r.p0 > 0.0 and r.p1 > 0.0 and r.p2 > 0.0) {
        const hx = 1.0 / r.p0;
        const hy = 1.0 / r.p1;
        const hz = 1.0 / r.p2;
        const ax = @max(@abs(dx) - hx, 0.0);
        const ay = @max(@abs(dy) - hy, 0.0);
        const az = @max(@abs(dz) - hz, 0.0);
        const d = @sqrt(ax * ax + ay * ay + az * az);
        return @max(d - margin, 0.0);
    }
    if (r.kind == 2) {
        const d = @sqrt(dx * dx + dy * dy + dz * dz) - r.r - margin;
        return @max(d, 0.0);
    }
    if (r.kind == 5) {
        // triangle row: all triangle points are inside the sphere around v0
        // of radius max(|e1|, |e2|) = r.r
        const d = @sqrt(dx * dx + dy * dy + dz * dz) - r.r - margin;
        return @max(d, 0.0);
    }
    if (r.kind == 0) {
        const d = @sqrt(dx * dx + dy * dy + dz * dz) - r.r - margin;
        return @max(d, 0.0);
    }
    if (r.kind == 4) {
        const half = @max(@abs(r.p0), @abs(r.p1)) + r.r;
        const d = @sqrt(dx * dx + dy * dy + dz * dz) - half - margin;
        return @max(d, 0.0);
    }
    return 0.0;
}

fn rowBoundRadius(r: gen.MqRow) f32 {
    // The bound is read from the SAME numbers the arm solves with, not from the
    // stored `r`: a sphere's is 1/sqrt(p0); a capsule's is the far pole,
    // max|p| + r (its `r` is the body radius, not the extent); a box's is
    // sqrt((1/p0)^2 + (1/p1)^2 + (1/p2)^2) — see the box arm's note below. A
    // triangle's `r` IS its bound (max(|e1|,|e2|) around v0), so it stays.
    switch (r.kind) {
        0 => {
            if (r.p0 > 0.0) return 1.0 / @sqrt(r.p0);
            return r.r;
        },
        2 => {
            // mqArmBox's slab test is |local * k| <= 1, so a box's half extent
            // along an axis is 1/k — NOT 1/sqrt(k). The row builder writes
            // 1/h^2, so the box the kernel really solves is h^2 wide (measured:
            // row 55 at frame 150 is a 400x60x1 road slab written as
            // p = (2.5e-5, 1.12e-3, 4.0) and solved as 40,000 x 894 x 0.25).
            // The bound must follow the SOLVE, or a road row looks small and
            // the cull drops it (measured: 53,650 pixels at frame 150).
            if (r.p0 > 0.0 and r.p1 > 0.0 and r.p2 > 0.0) {
                const hx = 1.0 / r.p0;
                const hy = 1.0 / r.p1;
                const hz = 1.0 / r.p2;
                return @sqrt(hx * hx + hy * hy + hz * hz);
            }
            return r.r;
        },
        4 => return @max(@abs(r.p0), @abs(r.p1)) + r.r,
        else => return r.r,
    }
}

fn buildRowScreen(nr: u32, cam: [3]f32, fwd: [3]f32, right: [3]f32, up: [3]f32, tan_hw: f32, tan_hh: f32, w: u32, h: u32) void {
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    if (comptime is_wasm) {
        @memset(row_hull_idx[0..nr], -1);
        hull_count = 0;
    }
    if (corrupt_cull) dbgPrint("CORRUPT cull f={d} every row box halved\n", .{cur_frame});
    var i: u32 = 0;
    while (i < nr) : (i += 1) {
        row_cull[i] = false;
        row_dead[i] = false;
        if (cull_off) continue;
        const r = rows[i];
        if (r.kind == 6) {
            if (bench_on) bench_skip_kind += 1;
            const gs = r.cz;
            row_bx0[i] = r.cx;
            row_bx1[i] = r.cx + 5.0 * gs;
            row_by0[i] = r.cy;
            row_by1[i] = r.cy + 7.0 * gs;
            if (gs > 0.0 and gs < 1e6) {
                row_cull[i] = true;
                if (bench_on) bench_cull_rows += 1;
            }
            continue; // the glyph cell test is exact and cheaper
        }
        const rb = rowBoundRadius(r);
        // R1b-1: a triangle row whose three vertices coincide (r = max(|e1|,
        // |e2|) = 0) has det = e1 . (dir x e2) = 0, so mqArmMesh's
        // `det != 0` test can never pass: it cannot paint, in any lane.
        if (r.kind == 5 and r.r == 0.0) {
            row_dead[i] = true;
            if (bench_on) bench_dead_point += 1;
            continue;
        }
        if (!(rb > 0.0) or !(rb < 1e6)) {
            if (bench_on) bench_skip_rb += 1;
            continue;
        }
        const dx = r.cx - cam[0];
        const dy = r.cy - cam[1];
        const dz = r.cz - cam[2];
        const fz = dx * fwd[0] + dy * fwd[1] + dz * fwd[2];
        // R8: a BOX row's screen box is the box itself, not its circumsphere.
        // The road slab is 400 x 60 x 1: its sphere is 202 units wide, so its
        // screen box covered the frame and the row was tested in EVERY group.
        // The box's image is the convex hull of its eight projected corners
        // (a projective map keeps a convex set convex while it stays in front
        // of the eye), so the min/max over the corners is EXACT, and the call
        // is skipped for every group the box really misses. A row with a
        // corner behind the eye falls back to the sphere bound below.
        var uxu0: f32 = undefined;
        var uxu1: f32 = undefined;
        var uyu0: f32 = undefined;
        var uyu1: f32 = undefined;
        var exact_box = false;
        if (r.kind == 2 and r.p0 > 0.0 and r.p1 > 0.0 and r.p2 > 0.0) {
            const bscale: f32 = if (corrupt_exact_box) 0.5 else 1.0;
            const bhx = bscale / r.p0;
            const bhy = bscale / r.p1;
            const bhz = bscale / r.p2;
            if (corrupt_exact_box and !corrupt_r5_printed) {
                dbgPrint("CORRUPT exact box: every box screen box is built from half extents\n", .{});
                corrupt_r5_printed = true;
            }
            const m = gen.mqRotorMatrix(r.qx, r.qy, r.qz, r.qw);
            // The kernel discards every hit at t <= MOSAIC_S_NEAR, and a screen
            // ray's dot with fwd is at least 1/sqrt(1+tan_hw^2+tan_hh^2).
            // Any point that can paint therefore has cf > this clip plane.
            // Clip the box to cf >= clip and project the clipped polytope.
            const min_dot = 1.0 / @sqrt(1.0 + tan_hw * tan_hw + tan_hh * tan_hh);
            const cf_clip = gen.MOSAIC_S_NEAR * min_dot * 0.5;
            var cfs: [8]f32 = undefined;
            var crs: [8]f32 = undefined;
            var cus: [8]f32 = undefined;
            var max_cf: f32 = -1e30;
            var ci: u32 = 0;
            while (ci < 8) : (ci += 1) {
                const sx: f32 = if ((ci & 1) != 0) 1.0 else -1.0;
                const sy: f32 = if ((ci & 2) != 0) 1.0 else -1.0;
                const sz: f32 = if ((ci & 4) != 0) 1.0 else -1.0;
                // the corner in world space: centre + m^T (s * h), since m maps
                // world to the body frame
                const wx = m[0] * sx * bhx + m[3] * sy * bhy + m[6] * sz * bhz;
                const wy = m[1] * sx * bhx + m[4] * sy * bhy + m[7] * sz * bhz;
                const wz = m[2] * sx * bhx + m[5] * sy * bhy + m[8] * sz * bhz;
                const qx2 = dx + wx;
                const qy2 = dy + wy;
                const qz2 = dz + wz;
                const cf = qx2 * fwd[0] + qy2 * fwd[1] + qz2 * fwd[2];
                cfs[ci] = cf;
                crs[ci] = qx2 * right[0] + qy2 * right[1] + qz2 * right[2];
                cus[ci] = qx2 * up[0] + qy2 * up[1] + qz2 * up[2];
                max_cf = wmax(max_cf, cf);
            }
            if (!(max_cf > cf_clip)) {
                // no point of the box is in front of the near clip plane
                row_dead[i] = true;
                if (bench_on) bench_dead_behind += 1;
                continue;
            }
            var cu0: f32 = 1e30;
            var cu1: f32 = -1e30;
            var cv0: f32 = 1e30;
            var cv1: f32 = -1e30;
            var ok = true;
            var pts: [20][2]f32 = undefined;
            var pn: usize = 0;
            ci = 0;
            while (ci < 8) : (ci += 1) {
                if (cfs[ci] >= cf_clip) {
                    const tu = crs[ci] / cfs[ci];
                    const tv = cus[ci] / cfs[ci];
                    cu0 = wmin(cu0, tu);
                    cu1 = wmax(cu1, tu);
                    cv0 = wmin(cv0, tv);
                    cv1 = wmax(cv1, tv);
                    pts[pn] = .{ tu, tv };
                    pn += 1;
                }
            }
            const edges = [12][2]u3{
                .{ 0, 1 }, .{ 2, 3 }, .{ 4, 5 }, .{ 6, 7 },
                .{ 0, 2 }, .{ 1, 3 }, .{ 4, 6 }, .{ 5, 7 },
                .{ 0, 4 }, .{ 1, 5 }, .{ 2, 6 }, .{ 3, 7 },
            };
            for (edges) |e| {
                const a = e[0];
                const b = e[1];
                const fa = cfs[a] - cf_clip;
                const fb = cfs[b] - cf_clip;
                if ((fa >= 0.0) == (fb >= 0.0)) continue;
                const t = fa / (fa - fb);
                const cf = cf_clip;
                const cr = crs[a] + (crs[b] - crs[a]) * t;
                const cu = cus[a] + (cus[b] - cus[a]) * t;
                const tu = cr / cf;
                const tv = cu / cf;
                if (!(tu == tu) or !(tv == tv)) {
                    ok = false;
                    break;
                }
                pts[pn] = .{ tu, tv };
                pn += 1;
                cu0 = wmin(cu0, tu);
                cu1 = wmax(cu1, tu);
                cv0 = wmin(cv0, tv);
                cv1 = wmax(cv1, tv);
            }
            if (ok and cu1 >= cu0 and cv1 >= cv0 and cu0 > -1e30 and cu1 < 1e30 and cv0 > -1e30 and cv1 < 1e30) {
                uxu0 = cu0;
                uxu1 = cu1;
                uyu0 = cv0;
                uyu1 = cv1;
                exact_box = true;
                if (comptime is_wasm) {
                    if (row_boxfast[i]) buildRowHull(i, pts[0..pn], tan_hw, tan_hh, wf, hf);
                }
            }
        }
        if (!exact_box) {
            // R1b-2: the whole bound is behind the eye. Every lane ray is
            // `(fwd + right*u + up*v)` normalized, so its dot with fwd is 1/len > 0
            // and a hit at t > 0 has a POSITIVE depth; a bound whose deepest point
            // (fz + rb) is behind the camera plane cannot be hit by any of them.
            if (fz + rb < 0.0) {
                row_dead[i] = true;
                if (bench_on) bench_dead_behind += 1;
                continue;
            }
            if (!(fz > rb * 1.05)) {
                if (bench_on) bench_skip_fz += 1;
                continue; // the projected radius blows up here
            }
            const rx = dx * right[0] + dy * right[1] + dz * right[2];
            const ux = dx * up[0] + dy * up[1] + dz * up[2];
        // The EXACT screen extent of the bound, in the renderer's own ray
        // coordinates. A lane's ray is (fwd + right*u + up*v), so its column is
        // fixed by u alone. For a point Q inside the bound write Q = centre + w
        // with |w| <= rb: then u(Q) = (rx + wr) / (fz + wf) with |wr| <= rb and
        // |wf| <= rb, which is smallest at (rx - rb)/(fz + rb) and largest at
        // (rx + rb)/(fz - rb). No angle, no tangent: the box holds at the frame
        // edges and corners too (an angular radius is up to sqrt(2) too small
        // there — measured 11,146 pixels at frame 150 when the box was built
        // from one).
        // The extremes are NOT (rx - rb)/(fz + rb) and (rx + rb)/(fz - rb): a
        // negative numerator grows when the denominator shrinks, so the true
        // interval is the min/max over all four combinations. (Taking the two
        // corners alone inverted the interval for every row whose centre sits
        // off to one side — measured: 53,650 pixels at frame 150.)
            const ua = (rx - rb) / (fz + rb);
            const ub = (rx - rb) / (fz - rb);
            const uc = (rx + rb) / (fz + rb);
            const ud = (rx + rb) / (fz - rb);
            uxu0 = wmin(wmin(ua, ub), wmin(uc, ud));
            uxu1 = wmax(wmax(ua, ub), wmax(uc, ud));
            const va = (ux - rb) / (fz + rb);
            const vb = (ux - rb) / (fz - rb);
            const vc = (ux + rb) / (fz + rb);
            const vd = (ux + rb) / (fz - rb);
            uyu0 = wmin(wmin(va, vb), wmin(vc, vd));
            uyu1 = wmax(wmax(va, vb), wmax(vc, vd));
        }
        const k: f32 = if (corrupt_cull) 0.5 else 1.0;
        row_bx0[i] = (0.5 + 0.5 * uxu0 / tan_hw) * wf - 2.0;
        row_bx1[i] = (0.5 + 0.5 * uxu1 / tan_hw) * wf + 2.0;
        row_by0[i] = (0.5 - 0.5 * uyu1 / tan_hh) * hf - 2.0;
        row_by1[i] = (0.5 - 0.5 * uyu0 / tan_hh) * hf + 2.0;
        if (corrupt_cull) {
            // the teeth: shrink each box toward its centre
            const mx = (row_bx0[i] + row_bx1[i]) * 0.5;
            const my = (row_by0[i] + row_by1[i]) * 0.5;
            row_bx0[i] = mx + (row_bx0[i] - mx) * k;
            row_bx1[i] = mx + (row_bx1[i] - mx) * k;
            row_by0[i] = my + (row_by0[i] - my) * k;
            row_by1[i] = my + (row_by1[i] - my) * k;
        }
        row_cull[i] = true;
        if (bench_on) bench_cull_rows += 1;
    }
}


fn buildRowHull(i: u32, pts: []const [2]f32, tan_hw: f32, tan_hh: f32, wf: f32, hf: f32) void {
    if (hull_count >= HULL_POOL) return;
    var sx: [20]f32 = undefined;
    var sy: [20]f32 = undefined;
    var n: usize = 0;
    for (pts) |pt| {
        const px = (0.5 + 0.5 * pt[0] / tan_hw) * wf;
        const py = (0.5 - 0.5 * pt[1] / tan_hh) * hf;
        if (!(px == px) or !(py == py) or px < -1e6 or px > 1e6 or py < -1e6 or py > 1e6) return;
        sx[n] = px;
        sy[n] = py;
        n += 1;
    }
    if (n < 3) return;
    var a: usize = 1;
    while (a < n) : (a += 1) {
        const x = sx[a];
        const y = sy[a];
        var b = a;
        while (b > 0 and (sx[b - 1] > x or (sx[b - 1] == x and sy[b - 1] > y))) : (b -= 1) {
            sx[b] = sx[b - 1];
            sy[b] = sy[b - 1];
        }
        sx[b] = x;
        sy[b] = y;
    }
    var m: usize = 0;
    var j: usize = 0;
    while (j < n) : (j += 1) {
        if (m == 0 or sx[j] != sx[m - 1] or sy[j] != sy[m - 1]) {
            sx[m] = sx[j];
            sy[m] = sy[j];
            m += 1;
        }
    }
    if (m < 3) return;
    var hx: [40]f32 = undefined;
    var hy: [40]f32 = undefined;
    var k: usize = 0;
    j = 0;
    while (j < m) : (j += 1) {
        while (k >= 2) {
            const cr = (hx[k - 1] - hx[k - 2]) * (sy[j] - hy[k - 2]) - (hy[k - 1] - hy[k - 2]) * (sx[j] - hx[k - 2]);
            if (cr > 0.0) break;
            k -= 1;
        }
        hx[k] = sx[j];
        hy[k] = sy[j];
        k += 1;
    }
    const t = k + 1;
    var idx: usize = m - 1;
    while (idx > 0) : (idx -= 1) {
        const px = sx[idx - 1];
        const py = sy[idx - 1];
        while (k >= t) {
            const cr = (hx[k - 1] - hx[k - 2]) * (py - hy[k - 2]) - (hy[k - 1] - hy[k - 2]) * (px - hx[k - 2]);
            if (cr > 0.0) break;
            k -= 1;
        }
        hx[k] = px;
        hy[k] = py;
        k += 1;
    }
    if (k < 4) return;
    const hv = k - 1;
    if (hv < 3 or hv > HULL_MAX_V) return;
    const slot = hull_count;
    hull_count += 1;
    row_hull_idx[i] = @intCast(slot);
    hull_nedge[slot] = @intCast(hv);
    var e: usize = 0;
    while (e < hv) : (e += 1) {
        hull_vx[slot][e] = hx[e];
        hull_vy[slot][e] = hy[e];
    }
}

const GySpan = struct { gx0: u32, gx1: u32, any: bool };
fn hullRowSpan(hidx: usize, gy: u32, ngx: u32) GySpan {
    const y0: f32 = @as(f32, @floatFromInt(gy)) - HULL_PAD;
    const y1: f32 = @as(f32, @floatFromInt(gy)) + 1.0 + HULL_PAD;
    var xmin: f32 = 1e30;
    var xmax: f32 = -1e30;
    const hv: usize = hull_nedge[hidx];
    var e: usize = 0;
    while (e < hv) : (e += 1) {
        const ax = hull_vx[hidx][e];
        const ay = hull_vy[hidx][e];
        const b2 = if (e + 1 == hv) 0 else e + 1;
        const bx = hull_vx[hidx][b2];
        const by = hull_vy[hidx][b2];
        if (ay >= y0 and ay <= y1) {
            if (ax < xmin) xmin = ax;
            if (ax > xmax) xmax = ax;
        }
        if ((ay < y0) != (by < y0)) {
            const tt = (y0 - ay) / (by - ay);
            const xx = ax + (bx - ax) * tt;
            if (xx < xmin) xmin = xx;
            if (xx > xmax) xmax = xx;
        }
        if ((ay < y1) != (by < y1)) {
            const tt = (y1 - ay) / (by - ay);
            const xx = ax + (bx - ax) * tt;
            if (xx < xmin) xmin = xx;
            if (xx > xmax) xmax = xx;
        }
    }
    if (!(xmax >= xmin)) return .{ .gx0 = 0, .gx1 = 0, .any = false };
    const ngxf: f32 = @floatFromInt(ngx);
    const xlo = xmin - HULL_PAD;
    const xhi = xmax + HULL_PAD;
    const gx0f = wmax(0.0, wmin(ngxf, @ceil((xlo - 8.0) / 8.0)));
    const gx1f = wmax(0.0, wmin(ngxf, @floor(xhi / 8.0) + 1.0));
    const gx0: u32 = @intFromFloat(gx0f);
    const gx1: u32 = @intFromFloat(gx1f);
    if (gx0 >= gx1) return .{ .gx0 = 0, .gx1 = 0, .any = false };
    return .{ .gx0 = gx0, .gx1 = gx1, .any = true };
}

// R4: THE PER-GROUP ROW BUCKETS. The paint loop used to walk all 736 rows for
// every one of the 24,576 groups (18.1M tests a frame) and reject 92% of them
// with the screen box. That walk was ~30 ms of the kernel stage — more than the
// mesh arm. So the frame now builds, once, the list of rows each group can
// possibly paint, and the group walks only that list.
//
// The bucket is a SUPERSET: a row goes into every group whose pixel rect its
// screen box touches, rounded OUTWARD, and the group loop still runs the exact
// screen-box test on every entry. So the bucket can only add work, never change
// a result — the picture is identical by construction, not by luck. Rows are
// appended in row order, so each bucket is in row order and the winner law
// (strict <, first-listed wins ties) sees the same order it always did.
//
// A row with no screen box (a glyph row, or one the guards could not bound) is
// "always" tested, as before: it goes in a second list that the group loop
// merges with the bucket by row id.
const MAX_GROUPS: usize = 65536;
const MAX_BUCKET: usize = 900_000;
var bucket_count: [MAX_GROUPS]u32 = undefined;
var bucket_cursor: [MAX_GROUPS]u32 = undefined;
var bucket_start: [MAX_GROUPS + 1]u32 = undefined;
var bucket_rows: [MAX_BUCKET]u16 = undefined;
var always_rows: [MAX_ROWS]u16 = undefined;
var n_always: u32 = 0;
var bucket_ngx: u32 = 0;
var row_order: [MAX_ROWS]u16 = undefined;
var row_rank: [MAX_ROWS]u16 = undefined;
var row_sort_key: [MAX_ROWS]f32 = undefined;
fn buildRowOrder(nr: u32) void {
    var i: u32 = 0;
    while (i < nr) : (i += 1) {
        row_order[i] = @intCast(i);
        const r = rows[i];
        const dx = r.cx - cam_pos[0];
        const dy = r.cy - cam_pos[1];
        const dz = r.cz - cam_pos[2];
        row_sort_key[i] = dx * dx + dy * dy + dz * dz;
    }
    if (comptime is_wasm) {
        var gap: u32 = nr / 2;
        while (gap > 0) : (gap /= 2) {
            var ii: u32 = gap;
            while (ii < nr) : (ii += 1) {
                const v = row_order[ii];
                const kv = row_sort_key[v];
                var j: u32 = ii;
                while (j >= gap and row_sort_key[row_order[j - gap]] > kv) {
                    row_order[j] = row_order[j - gap];
                    j -= gap;
                }
                row_order[j] = v;
            }
        }
    }
    i = 0;
    while (i < nr) : (i += 1) row_rank[row_order[i]] = @intCast(i);
}

const GroupRect = struct { gx0: u32, gx1: u32, gy0: u32, gy1: u32, any: bool };
var row_group_rect: [MAX_ROWS]GroupRect = undefined;

/// The groups a row's screen box touches, rounded OUTWARD (so a superset).
/// Group gx covers pixels [8gx, 8gx+8); the exact test keeps a row when
/// bx1 >= 8gx and bx0 <= 8gx+8, which is gx >= (bx0-8)/8 and gx <= bx1/8.
fn rowGroupRect(i: u32, ngx: u32, h: u32) GroupRect {
    const bx0 = row_bx0[i];
    const bx1 = row_bx1[i];
    const by0 = row_by0[i];
    const by1 = row_by1[i];
    const ngxf: f32 = @floatFromInt(ngx);
    const hf: f32 = @floatFromInt(h);
    // a non-finite or fully off-screen box touches nothing (the `!(x >= 0)`
    // form also catches NaN)
    if (!(bx1 >= 0.0) or !(bx0 <= ngxf * 8.0) or !(by1 >= 0.0) or !(by0 <= hf))
        return .{ .gx0 = 0, .gx1 = 0, .gy0 = 0, .gy1 = 0, .any = false };
    const gx0f = wmax(0.0, wmin(ngxf, @ceil((bx0 - 8.0) / 8.0)));
    const gx1f = wmax(0.0, wmin(ngxf, @floor(bx1 / 8.0) + 1.0));
    const gy0f = wmax(0.0, wmin(hf, @ceil(by0 - 1.0)));
    const gy1f = wmax(0.0, wmin(hf, @floor(by1) + 1.0));
    const gx0: u32 = @intFromFloat(gx0f);
    const gx1: u32 = @intFromFloat(gx1f);
    const gy0: u32 = @intFromFloat(gy0f);
    const gy1: u32 = @intFromFloat(gy1f);
    if (gx0 >= gx1 or gy0 >= gy1)
        return .{ .gx0 = 0, .gx1 = 0, .gy0 = 0, .gy1 = 0, .any = false };
    if (corrupt_bucket) {
        // the teeth: one group off each side, so a row that can paint the
        // group is not in its bucket
        if (gx1 - gx0 <= 2 or gy1 - gy0 <= 2)
            return .{ .gx0 = 0, .gx1 = 0, .gy0 = 0, .gy1 = 0, .any = false };
        return .{ .gx0 = gx0 + 1, .gx1 = gx1 - 1, .gy0 = gy0 + 1, .gy1 = gy1 - 1, .any = true };
    }
    return .{ .gx0 = gx0, .gx1 = gx1, .gy0 = gy0, .gy1 = gy1, .any = true };
}

fn buildGroupBuckets(nr: u32, ngx: u32, h: u32) void {
    const ngroups: usize = @as(usize, ngx) * @as(usize, h);
    if (corrupt_bucket) dbgPrint("CORRUPT bucket f={d} every group rect shrunk by one group\n", .{cur_frame});
    n_always = 0;
    bucket_ngx = ngx;
    if (ngroups > MAX_GROUPS) {
        // too big a frame for the buckets: every row is "always" tested, which
        // is exactly the pre-R4 behaviour
        var oii: u32 = 0;
        while (oii < nr) : (oii += 1) {
            const i = row_order[oii];
            if (row_dead[i]) continue;
            always_rows[n_always] = @intCast(i);
            n_always += 1;
        }
        @memset(bucket_start[0 .. ngroups + 1], 0);
        return;
    }
    @memset(bucket_count[0..ngroups], 0);
    var oi: u32 = 0;
    while (oi < nr) : (oi += 1) {
        const i = row_order[oi];
        if (row_dead[i]) continue;
        if (!row_cull[i]) {
            always_rows[n_always] = @intCast(i);
            n_always += 1;
            continue;
        }
        const rc = rowGroupRect(i, ngx, h);
        row_group_rect[i] = rc;
        if (!rc.any) continue;
        const hi16 = if (comptime is_wasm) row_hull_idx[i] else -1;
        var gy = rc.gy0;
        while (gy < rc.gy1) : (gy += 1) {
            var gx0 = rc.gx0;
            var gx1 = rc.gx1;
            if (hi16 >= 0) {
                const sp = hullRowSpan(@intCast(hi16), gy, ngx);
                if (!sp.any) continue;
                if (sp.gx0 > gx0) gx0 = sp.gx0;
                if (sp.gx1 < gx1) gx1 = sp.gx1;
                if (gx0 >= gx1) continue;
            }
            var gx = gx0;
            while (gx < gx1) : (gx += 1) bucket_count[@as(usize, gy) * ngx + gx] += 1;
        }
    }
    var acc: u32 = 0;
    var g: usize = 0;
    while (g < ngroups) : (g += 1) {
        bucket_start[g] = acc;
        acc += bucket_count[g];
    }
    bucket_start[ngroups] = acc;
    if (acc > MAX_BUCKET) {
        // the bucket would not fit: fall back to testing every row everywhere
        n_always = 0;
        oi = 0;
        while (oi < nr) : (oi += 1) {
            const i = row_order[oi];
            if (row_dead[i]) continue;
            always_rows[n_always] = @intCast(i);
            n_always += 1;
        }
        @memset(bucket_start[0 .. ngroups + 1], 0);
        return;
    }
    // the diagnostic the old per-group walk reported: the (row, group) pairs
    // the bucket removed before the exact test ever ran
    if (bench_on) bench_culled +%= @as(u64, nr) * ngroups - acc - @as(u64, n_always) * ngroups;
    @memcpy(bucket_cursor[0..ngroups], bucket_start[0..ngroups]);
    oi = 0;
    while (oi < nr) : (oi += 1) {
        const i = row_order[oi];
        if (row_dead[i] or !row_cull[i]) continue;
        const rc = row_group_rect[i];
        if (!rc.any) continue;
        const hi16 = if (comptime is_wasm) row_hull_idx[i] else -1;
        var gy = rc.gy0;
        while (gy < rc.gy1) : (gy += 1) {
            var gx0 = rc.gx0;
            var gx1 = rc.gx1;
            if (hi16 >= 0) {
                const sp = hullRowSpan(@intCast(hi16), gy, ngx);
                if (!sp.any) continue;
                if (sp.gx0 > gx0) gx0 = sp.gx0;
                if (sp.gx1 < gx1) gx1 = sp.gx1;
                if (gx0 >= gx1) continue;
            }
            var gx = gx0;
            while (gx < gx1) : (gx += 1) {
                const gi = @as(usize, gy) * ngx + gx;
                bucket_rows[bucket_cursor[gi]] = @intCast(i);
                bucket_cursor[gi] += 1;
            }
        }
    }
}

const BlobRect = struct { x0: u16, x1: u16, z0: u16, z1: u16, mode: u8 }; // 0 skip, 1 cells, 2 global
var blob_rect: [MAX_BODIES]BlobRect = undefined;

fn buildBlobGrid(nbodies: usize) void {
    blob_ok = false;
    if (nbodies == 0) return;
    const ng: f32 = @floatFromInt(BLOB_N);
    if (corrupt_blob_grid and !corrupt_r5_printed) {
        dbgPrint("CORRUPT blob grid: every footprint loses one cell on each side\n", .{});
        corrupt_r5_printed = true;
    }
    // 0. the union box of every body's expanded footprint (an exact reject:
    // a point outside it is outside every body's support)
    var ux0: f32 = 1e30;
    var ux1: f32 = -1e30;
    var uz0: f32 = 1e30;
    var uz1: f32 = -1e30;
    var bi: usize = 0;
    while (bi < nbodies) : (bi += 1) {
        const bd = bodies[bi];
        const rxx = bd.rx * 1.55;
        const rzz = bd.rz * 1.55;
        blob_bodies[bi] = .{
            .cx = bd.cx,
            .cz = bd.cz,
            .rxx = rxx,
            .rzz = rzz,
            .arxx = @abs(rxx),
            .arzz = @abs(rzz),
            .irxx = 1.0 / rxx,
            .irzz = 1.0 / rzz,
        };
        const ax = bd.cx - rxx;
        const bx = bd.cx + rxx;
        const az = bd.cz - rzz;
        const bz = bd.cz + rzz;
        if (ax < ux0) ux0 = ax;
        if (bx > ux1) ux1 = bx;
        if (az < uz0) uz0 = az;
        if (bz > uz1) uz1 = bz;
    }
    blob_minx = ux0;
    blob_maxx = ux1;
    blob_minz = uz0;
    blob_maxz = uz1;
    const midx = 0.5 * (ux0 + ux1);
    const midz = 0.5 * (uz0 + uz1);
    blob_ox = midx - 0.5 * @as(f32, @floatFromInt(BLOB_N)) * BLOB_CELL;
    blob_oz = midz - 0.5 * @as(f32, @floatFromInt(BLOB_N)) * BLOB_CELL;
    // 1. the footprint of every body, rounded OUTWARD to a cell rect. A body
    // that does not fit wholly inside the grid (or is too wide) goes global.
    bi = 0;
    while (bi < nbodies) : (bi += 1) {
        const bb = blob_bodies[bi];
        const x0f = (bb.cx - bb.rxx - blob_ox) / BLOB_CELL;
        const x1f = (bb.cx + bb.rxx - blob_ox) / BLOB_CELL;
        const z0f = (bb.cz - bb.rzz - blob_oz) / BLOB_CELL;
        const z1f = (bb.cz + bb.rzz - blob_oz) / BLOB_CELL;
        if (x0f < 0.0 or z0f < 0.0 or x1f >= ng or z1f >= ng) {
            blob_rect[bi] = .{ .x0 = 0, .x1 = 0, .z0 = 0, .z1 = 0, .mode = 2 };
            continue;
        }
        var x0: u32 = @intFromFloat(@floor(x0f));
        var x1: u32 = @intFromFloat(@floor(x1f));
        var z0: u32 = @intFromFloat(@floor(z0f));
        var z1: u32 = @intFromFloat(@floor(z1f));
        if (x1 < x0 or z1 < z0) {
            blob_rect[bi] = .{ .x0 = 0, .x1 = 0, .z0 = 0, .z1 = 0, .mode = 0 };
            continue;
        }
        if (corrupt_blob_grid) {
            // the teeth: one cell off each side, so a body near a cell edge is
            // missing from a cell its blob reaches
            if (x1 - x0 <= 1 or z1 - z0 <= 1) {
                blob_rect[bi] = .{ .x0 = 0, .x1 = 0, .z0 = 0, .z1 = 0, .mode = 0 };
                continue;
            }
            x0 += 1;
            x1 -= 1;
            z0 += 1;
            z1 -= 1;
        }
        blob_rect[bi] = .{ .x0 = @intCast(x0), .x1 = @intCast(x1), .z0 = @intCast(z0), .z1 = @intCast(z1), .mode = 1 };
    }
    // 2. per-cell linked lists built in body order. Generation stamps make
    // empty cells free to detect, so the frame only touches the cells a body
    // covers instead of clearing and prefixing the whole 256x256 grid.
    cur_blob_gen +%= 1;
    if (cur_blob_gen >= 65536) {
        @memset(&blob_cell_packed, 0);
        cur_blob_gen = 1;
    }
    const bgen: u32 = cur_blob_gen;
    blob_nglob = 0;
    var entry: u32 = 0;
    bi = 0;
    while (bi < nbodies) : (bi += 1) {
        const rc = blob_rect[bi];
        if (rc.mode == 2) {
            blob_global[blob_nglob] = @intCast(bi);
            blob_nglob += 1;
            continue;
        }
        if (rc.mode != 1) continue;
        const bb = blob_bodies[bi];
        var gz: u32 = rc.z0;
        while (gz <= rc.z1) : (gz += 1) {
            const z0f: f32 = blob_oz + @as(f32, @floatFromInt(gz)) * BLOB_CELL;
            const z1f: f32 = z0f + BLOB_CELL;
            const dzmin: f32 = if (bb.cz < z0f) z0f - bb.cz else if (bb.cz > z1f) bb.cz - z1f else 0.0;
            const adz = @abs(dzmin) * bb.irzz;
            const adz2 = adz * adz;
            if (adz2 > 1.0001) continue;
            var gx: u32 = rc.x0;
            while (gx <= rc.x1) : (gx += 1) {
                const x0f: f32 = blob_ox + @as(f32, @floatFromInt(gx)) * BLOB_CELL;
                const x1f: f32 = x0f + BLOB_CELL;
                const dxmin: f32 = if (bb.cx < x0f) x0f - bb.cx else if (bb.cx > x1f) bb.cx - x1f else 0.0;
                const adx = @abs(dxmin) * bb.irxx;
                // conservative cell/ellipse reject (same margin as the shade
                // precheck): a cell this far outside cannot hold a hit
                if (adx * adx + adz2 > 1.0001) continue;
                if (entry >= BLOB_MAXENT) return; // too many cells to hold: every pixel walks all
                const cell = @as(usize, gz) * BLOB_N + gx;
                const node: u16 = @intCast(entry);
                blink_pack[entry] = @as(u32, @intCast(bi)) | (@as(u32, BLOB_EMPTY) << 16);
                blob_ent[entry] = bb;
                if ((blob_cell_packed[cell] >> 16) != bgen) {
                    blob_cell_packed[cell] = (bgen << 16) | @as(u32, node);
                    blob_cell_tail[cell] = node;
                } else {
                    const tail = blob_cell_tail[cell];
                    blink_pack[tail] = (blink_pack[tail] & 0xFFFF) | (@as(u32, node) << 16);
                    blob_cell_tail[cell] = node;
                }
                entry += 1;
            }
        }
    }
    blob_ok = true;
    blob_entries = entry;
    if (bench_on) {
        bench_blob_nb += nbodies;
        bench_blob_frames += 1;
    }
}

fn buildBloomTiles(bsx: []const f32, bsy: []const f32, w: u32, h: u32) void {
    const ntx: u32 = (w + 31) / 32;
    const nty: u32 = (h + 31) / 32;
    btile_ntx = ntx;
    const ntiles: usize = @as(usize, ntx) * @as(usize, nty);
    if (ntiles > MAX_TILES) {
        btile_off = true; // a frame this big keeps the full per-pixel scan
        return;
    }
    btile_off = false;
    @memset(btile_n[0..ntiles], 0);
    if (corrupt_bloom_tiles and !corrupt_r5_printed) {
        dbgPrint("CORRUPT bloom tiles: half the bloom points never enter a tile\n", .{});
        corrupt_r5_printed = true;
    }
    var q: usize = 0;
    while (q < bsx.len) : (q += 1) {
        if (corrupt_bloom_tiles and (q % 2) == 1) continue; // the teeth
        const sx = bsx[q];
        const sy = bsy[q];
        if (!(sx >= 0.0) or !(sy >= 0.0)) continue; // the sentinel: behind the eye
        // a contributing pixel is within five of the centre (d2 < 25)
        const tx0f = wmax(0.0, @floor((sx - 5.0) / 32.0));
        const tx1f = wmin(@as(f32, @floatFromInt(ntx)), @floor((sx + 5.0) / 32.0) + 1.0);
        const ty0f = wmax(0.0, @floor((sy - 5.0) / 32.0));
        const ty1f = wmin(@as(f32, @floatFromInt(nty)), @floor((sy + 5.0) / 32.0) + 1.0);
        if (!(tx1f > tx0f) or !(ty1f > ty0f)) continue;
        const tx0: u32 = @intFromFloat(tx0f);
        const tx1: u32 = @intFromFloat(tx1f);
        const ty0: u32 = @intFromFloat(ty0f);
        const ty1: u32 = @intFromFloat(ty1f);
        var ty = ty0;
        while (ty < ty1) : (ty += 1) {
            var tx = tx0;
            while (tx < tx1) : (tx += 1) {
                const t = @as(usize, ty) * ntx + tx;
                const n = btile_n[t];
                if (n < MAX_BLOOM) {
                    btile_ids[t * MAX_BLOOM + n] = @intCast(q);
                    btile_n[t] = n + 1;
                }
            }
        }
    }
}

// ---------------- R10: the stable-quadratic probe (measurement only) -------
// Runs both root forms on the frame's REAL rows and rays:
//   stable : q = -(h + copysign(sqrt(disc), h)), roots q/A and C/q
//   naive  : roots (h - s)/A and (h + s)/A   (the cancellation form; it is what
//            the dead mqSphereT still uses)
// Counts pairs, roots that differ in any bit, roots that differ only in the last
// mantissa bit, and the largest ulp gap. Never in the shipping path.
pub var probe_quad: bool = false;
pub var probe_quad_same: bool = false;
var nr_pq: u32 = 0;
var pq_cam: [3]f32 = .{ 0, 0, 0 };
var pq_fwd: [3]f32 = .{ 0, 0, 1 };
var pq_right: [3]f32 = .{ 1, 0, 0 };
var pq_up: [3]f32 = .{ 0, 1, 0 };
var pq_tan_hw: f32 = 1;
var pq_tan_hh: f32 = 0.5625;
var pq_w: u32 = 0;
var pq_h: u32 = 0;

fn pqUlp(a: f32, b: f32) u32 {
    const ia: i32 = @bitCast(a);
    const ib: i32 = @bitCast(b);
    const oa: i64 = if (ia < 0) @as(i64, 0x80000000) - @as(i64, ia) else @as(i64, 0x80000000) + @as(i64, ia);
    const ob: i64 = if (ib < 0) @as(i64, 0x80000000) - @as(i64, ib) else @as(i64, 0x80000000) + @as(i64, ib);
    const d = oa - ob;
    return @intCast(if (d < 0) -d else d);
}

const PqCount = struct { pairs: u64 = 0, roots: u64 = 0, differ: u64 = 0, lastbit: u64 = 0, maxulp: u32 = 0, nohit: u64 = 0 };

fn pqCompare(cnt: *PqCount, A: f32, h: f32, C: f32) void {
    if (A == 0.0) return;
    const disc = h * h - A * C;
    if (disc < 0.0) return;
    const s = @sqrt(disc);
    // stable
    const q = -(h + std.math.copysign(s, h));
    if (q == 0.0) return;
    var st0 = q / A;
    var st1 = C / q;
    if (st0 > st1) { const t = st0; st0 = st1; st1 = t; }
    // naive, same equation (A t^2 + 2h t + C): roots (-h -+ s)/A
    var nv0 = (-h - s) / A;
    var nv1 = (-h + s) / A;
    if (nv0 > nv1) { const t = nv0; nv0 = nv1; nv1 = t; }
    if (probe_quad_same) { nv0 = st0; nv1 = st1; } // teeth: force the two forms equal
    cnt.pairs += 1;
    const sa = [2]f32{ st0, st1 };
    const na = [2]f32{ nv0, nv1 };
    var k: usize = 0;
    while (k < 2) : (k += 1) {
        cnt.roots += 1;
        if (@as(u32, @bitCast(sa[k])) != @as(u32, @bitCast(na[k]))) {
            cnt.differ += 1;
            const d = pqUlp(sa[k], na[k]);
            if (d == 1) cnt.lastbit += 1;
            if (d > cnt.maxulp) cnt.maxulp = d;
        }
    }
}

pub fn probeQuadFrame() void {
    var sph = PqCount{};
    var cap = PqCount{};
    var rsph: u32 = 0;
    var rcap: u32 = 0;
    var ri: u32 = 0;
    while (ri < nr_pq) : (ri += 1) {
        const cl = rows[ri];
        if (cl.kind != 0 and cl.kind != 4) continue;
        if (cl.kind == 0) rsph += 1 else rcap += 1;
        var y: u32 = 0;
        while (y < pq_h) : (y += 1) {
            const v = (1.0 - 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(pq_h))) * pq_tan_hh;
            var x: u32 = 0;
            while (x < pq_w) : (x += 1) {
                const u = (2.0 * (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(pq_w)) - 1.0) * pq_tan_hw;
                var d = [3]f32{
                    pq_fwd[0] + pq_right[0] * u + pq_up[0] * v,
                    pq_fwd[1] + pq_right[1] * u + pq_up[1] * v,
                    pq_fwd[2] + pq_right[2] * u + pq_up[2] * v,
                };
                const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
                d[0] /= len;
                d[1] /= len;
                d[2] /= len;
                if (cl.kind == 0) {
                    const lx = pq_cam[0] - cl.cx;
                    const ly = pq_cam[1] - cl.cy;
                    const lz = pq_cam[2] - cl.cz;
                    const k = 1.0 / (cl.r * cl.r);
                    const A = k * (d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
                    const h = k * (lx * d[0] + ly * d[1] + lz * d[2]);
                    const C = k * (lx * lx + ly * ly + lz * lz) - 1.0;
                    pqCompare(&sph, A, h, C);
                } else {
                    const nx = pq_cam[0] - cl.cx;
                    const ny = pq_cam[1] - cl.cy;
                    const nz = pq_cam[2] - cl.cz;
                    const cc = 1.0 - 2.0 * (cl.qz * cl.qz);
                    const ss = 2.0 * (cl.qz * cl.qw);
                    const lx = nx * cc + ny * ss;
                    const ly = -nx * ss + ny * cc;
                    const lz = nz;
                    const ldx = d[0] * cc + d[1] * ss;
                    const ldy = -d[0] * ss + d[1] * cc;
                    const ldz = d[2];
                    const kv = 1.0 / (cl.r * cl.r);
                    // the cylinder piece
                    pqCompare(&cap, kv * (ldx * ldx + ldy * ldy), kv * (lx * ldx + ly * ldy), kv * (lx * lx + ly * ly) - 1.0);
                    // the two cap spheres
                    const Ad = kv * (ldx * ldx + ldy * ldy + ldz * ldz);
                    const oz0 = lz - cl.p0;
                    pqCompare(&cap, Ad, kv * (lx * ldx + ly * ldy + oz0 * ldz), kv * (lx * lx + ly * ly + oz0 * oz0) - 1.0);
                    const oz1 = lz - cl.p1;
                    pqCompare(&cap, Ad, kv * (lx * ldx + ly * ldy + oz1 * ldz), kv * (lx * lx + ly * ly + oz1 * oz1) - 1.0);
                }
            }
        }
    }
    dbgPrint("QUAD f={d} shadows={} sphere_rows={d} pairs={d} roots={d} differ={d} lastbit={d} maxulp={d}\n", .{ cur_frame, shadows, rsph, sph.pairs, sph.roots, sph.differ, sph.lastbit, sph.maxulp });
    dbgPrint("QUAD f={d} shadows={} capsule_rows={d} pairs={d} roots={d} differ={d} lastbit={d} maxulp={d}\n", .{ cur_frame, shadows, rcap, cap.pairs, cap.roots, cap.differ, cap.lastbit, cap.maxulp });
}

/// A worker's own render counters and shared frame parameters. Pixels are
/// independent, and every counter is merged after the workers join, so the
/// image and the telemetry are the same whatever order the scanlines land in.
const BlobBench = struct {
    cand: u64 = 0,
    px: u64 = 0,
};

const RenderCtx = struct {
    cam: [3]f32,
    fwd: [3]f32,
    right: [3]f32,
    up: [3]f32,
    tan_hw: f32,
    tan_hh: f32,
    w: u32,
    h: u32,
    ngx: u32,
    out: []u8,
    bsx: []const f32,
    bsy: []const f32,
    bench_ns: [B_N]u64 = .{0} ** B_N,
    bench_calls: [B_N]u64 = .{0} ** B_N,
    bench_kernel_calls: u64 = 0,
    bench_kind_calls: [8]u64 = .{0} ** 8,
    bench_groups: u64 = 0,
    bench_box_fast: u64 = 0,
    bench_box_gen: u64 = 0,
    bench_dead: u64 = 0,
    bench_culled: u64 = 0,
    bench_mesh_ns: u64 = 0,
    bench_mesh_calls: u64 = 0,
    blob_bench: BlobBench = .{},
    r9_gs_ns: u64 = 0,
    r9_gs_n: u64 = 0,
    r9_gcount: u64 = 0,
    last_hits: u32 = 0,
    s3_tex_samples: u64 = 0,
    s3_tex_tiles: u32 = 0,
    s3_tex_landed: bool = false,
    s3_shadow_landed: bool = false,
    occl_rej: u64 = 0,
    occl_box: u64 = 0,
    occl_mesh: u64 = 0,
};

inline fn stageAdd(ctx: *RenderCtx, stage: usize, t0: u64) void {
    if (bench_on) {
        ctx.bench_ns[stage] +%= eng.nowNs() -| t0;
        ctx.bench_calls[stage] +%= 1;
    }
}

fn makeRenderCtx(
    cam: [3]f32,
    fwd: [3]f32,
    right: [3]f32,
    up: [3]f32,
    tan_hw: f32,
    tan_hh: f32,
    w: u32,
    h: u32,
    ngx: u32,
    out: []u8,
    bsx: []const f32,
    bsy: []const f32,
) RenderCtx {
    return .{
        .cam = cam,
        .fwd = fwd,
        .right = right,
        .up = up,
        .tan_hw = tan_hw,
        .tan_hh = tan_hh,
        .w = w,
        .h = h,
        .ngx = ngx,
        .out = out,
        .bsx = bsx,
        .bsy = bsy,
    };
}

const MAX_COL_PRE: usize = 4096;
var col_bx: [MAX_COL_PRE]f32 align(32) = undefined;
var col_by: [MAX_COL_PRE]f32 align(32) = undefined;
var col_bz: [MAX_COL_PRE]f32 align(32) = undefined;
var col_px: [MAX_COL_PRE]f32 = undefined;
var col_pre_full: bool = false;

const BoxVF8 = gen.VF8;
inline fn boxVf(x: f32) BoxVF8 {
    return @splat(x);
}
/// The identity-rotor box slab solve, bit-for-bit the emitter's boxTraceVec.
inline fn localBoxTraceVec(
    k0: f32,
    k1: f32,
    k2: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    ldx: BoxVF8,
    ldy: BoxVF8,
    ldz: BoxVF8,
) BoxVF8 {
    @setFloatMode(.strict);
    const NEG_INF = boxVf(-std.math.inf(f32));
    const POS_INF = boxVf(std.math.inf(f32));
    const NEAR = boxVf(gen.MOSAIC_S_NEAR);
    const FAR = boxVf(gen.MOSAIC_S_FAR);
    const zero = boxVf(0.0);
    const one = boxVf(1.0);
    var miss: gen.VB8 = @splat(false);
    var lo = NEG_INF;
    var hi = POS_INF;
    {
        const ox = lx * k0;
        const d = ldx * boxVf(k0);
        const din = d == zero;
        const oin = ox >= -1.0 and ox <= 1.0;
        miss = miss | (din & @as(gen.VB8, @splat(!oin)));
        const rcp = one / d;
        const ta = @select(f32, din, NEG_INF, boxVf(-1.0 - ox) * rcp);
        const tb = @select(f32, din, POS_INF, boxVf(1.0 - ox) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    {
        const oy = ly * k1;
        const d = ldy * boxVf(k1);
        const din = d == zero;
        const oin = oy >= -1.0 and oy <= 1.0;
        miss = miss | (din & @as(gen.VB8, @splat(!oin)));
        const rcp = one / d;
        const ta = @select(f32, din, NEG_INF, boxVf(-1.0 - oy) * rcp);
        const tb = @select(f32, din, POS_INF, boxVf(1.0 - oy) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    {
        const oz = lz * k2;
        const d = ldz * boxVf(k2);
        const din = d == zero;
        const oin = oz >= -1.0 and oz <= 1.0;
        miss = miss | (din & @as(gen.VB8, @splat(!oin)));
        const rcp = one / d;
        const ta = @select(f32, din, NEG_INF, boxVf(-1.0 - oz) * rcp);
        const tb = @select(f32, din, POS_INF, boxVf(1.0 - oz) * rcp);
        lo = @max(lo, @min(ta, tb));
        hi = @min(hi, @max(ta, tb));
    }
    const overlap = (lo <= hi) & (~miss);
    const behind = hi <= NEAR;
    const entry = (~behind) & (lo > NEAR) & (lo <= FAR);
    const exit = (~behind) & (~entry) & (hi <= FAR);
    const t = @select(f32, lo > NEAR, lo, hi);
    return @select(f32, overlap & (~behind) & (entry | exit), t, NEG_INF);
}

inline fn localBoxTraceTopSide(
    kv: f32,
    ov: f32,
    ki: f32,
    oi: f32,
    ks: f32,
    os: f32,
    dv: f32,
    di: f32,
    ds: f32,
    limit: f32,
) f32 {
    @setFloatMode(.strict);
    const FAR: f32 = gen.MOSAIC_S_FAR;
    const Dv = dv * kv;
    if (!(Dv < 0.0)) return 0.0;
    const Ds = ds * ks;
    if (!(Ds < 0.0)) return 0.0;
    const rcpv = 1.0 / Dv;
    const tv = (1.0 - ov) * rcpv;
    if (tv > FAR or tv >= limit) return 0.0;
    const Di = di * ki;
    const ps = os + Ds * tv;
    const pi = oi + Di * tv;
    if (@abs(ps) < 0.999 and @abs(pi) < 0.999) return tv;
    if (ps < -1.001) return 0.0;
    if (@abs(pi) > 1.001) return 0.0;
    if (ps > 1.001) {
        const rcps = 1.0 / Ds;
        const ts = (1.0 - os) * rcps;
        if (ts > FAR or ts >= limit) return 0.0;
        const pvs = ov + Dv * ts;
        const pis = oi + Di * ts;
        if (@abs(pvs) < 0.999 and @abs(pis) < 0.999) return ts;
        if (@abs(pvs) > 1.001 or @abs(pis) > 1.001) return 0.0;
    }
    return -1.0;
}

inline fn localBoxTraceTopFast(
    kv: f32,
    ov: f32,
    ks0: f32,
    os0: f32,
    ks1: f32,
    os1: f32,
    dv: f32,
    d0: f32,
    d1: f32,
    limit: f32,
) f32 {
    @setFloatMode(.strict);
    const FAR: f32 = gen.MOSAIC_S_FAR;
    const dd = dv * kv;
    if (!(dd < 0.0)) return 0.0;
    const rcp = 1.0 / dd;
    const tb = (1.0 - ov) * rcp;
    if (tb > FAR or tb >= limit) return 0.0;
    const p0 = os0 + (d0 * ks0) * tb;
    const p1 = os1 + (d1 * ks1) * tb;
    const m0 = @abs(p0);
    const m1 = @abs(p1);
    if (m0 < 0.999 and m1 < 0.999) return tb;
    if (m0 > 1.001 or m1 > 1.001) return 0.0;
    return -1.0;
}

/// Scalar twin of localBoxTraceVec for wasm, where the 8-lane vector spills
/// on the non-SIMD target. Same strict operations and order per lane.
inline fn localBoxTraceScalar(
    k0: f32,
    k1: f32,
    k2: f32,
    lx: f32,
    ly: f32,
    lz: f32,
    dx: f32,
    dy: f32,
    dz: f32,
    limit: f32,
) f32 {
    @setFloatMode(.strict);
    const NEG_INF = -std.math.inf(f32);
    const POS_INF = std.math.inf(f32);
    const NEAR: f32 = gen.MOSAIC_S_NEAR;
    const FAR: f32 = gen.MOSAIC_S_FAR;
    var lo = NEG_INF;
    var hi = POS_INF;
    {
        const o = lx * k0;
        const dd = dx * k0;
        if (dd > 0.0) {
            const rcp = 1.0 / dd;
            lo = (-1.0 - o) * rcp;
            hi = (1.0 - o) * rcp;
        } else if (dd < 0.0) {
            const rcp = 1.0 / dd;
            lo = (1.0 - o) * rcp;
            hi = (-1.0 - o) * rcp;
        } else if (!(o >= -1.0 and o <= 1.0)) {
            return 0.0;
        }
        if (hi <= NEAR or lo > FAR or lo >= limit) return 0.0;
    }
    {
        const o = lz * k2;
        const dd = dz * k2;
        if (dd > 0.0) {
            const rcp = 1.0 / dd;
            const ta = (-1.0 - o) * rcp;
            const tb = (1.0 - o) * rcp;
            if (ta > lo) lo = ta;
            if (tb < hi) hi = tb;
        } else if (dd < 0.0) {
            const rcp = 1.0 / dd;
            const ta = (-1.0 - o) * rcp;
            const tb = (1.0 - o) * rcp;
            if (tb > lo) lo = tb;
            if (ta < hi) hi = ta;
        } else if (!(o >= -1.0 and o <= 1.0)) {
            return 0.0;
        }
        if (!(lo <= hi) or hi <= NEAR or lo > FAR or lo >= limit) return 0.0;
    }
    {
        const o = ly * k1;
        const dd = dy * k1;
        if (dd > 0.0) {
            const rcp = 1.0 / dd;
            const ta = (-1.0 - o) * rcp;
            const tb = (1.0 - o) * rcp;
            if (ta > lo) lo = ta;
            if (tb < hi) hi = tb;
        } else if (dd < 0.0) {
            const rcp = 1.0 / dd;
            const ta = (-1.0 - o) * rcp;
            const tb = (1.0 - o) * rcp;
            if (tb > lo) lo = tb;
            if (ta < hi) hi = ta;
        } else if (!(o >= -1.0 and o <= 1.0)) {
            return 0.0;
        }
        if (!(lo <= hi) or hi <= NEAR or lo > FAR or lo >= limit) return 0.0;
    }
    if (lo > NEAR) return lo;
    return if (hi <= FAR) hi else NEG_INF;
}

fn prepareColumns(fwd: [3]f32, right: [3]f32, tan_hw: f32, w: u32) void {
    col_pre_full = false;
    if (w > MAX_COL_PRE) return;
    const wf: f32 = @floatFromInt(w);
    const wpad: u32 = (w + 7) & ~@as(u32, 7);
    var x: u32 = 0;
    while (x < wpad) : (x += 1) {
        const xx = @min(x, w - 1);
        const xf: f32 = @floatFromInt(xx);
        const u = (2.0 * (xf + 0.5) / wf - 1.0) * tan_hw;
        col_bx[x] = fwd[0] + right[0] * u;
        col_by[x] = fwd[1] + right[1] * u;
        col_bz[x] = fwd[2] + right[2] * u;
        col_px[x] = xf + 0.5;
    }
    col_pre_full = true;
}

/// A group whose bucket is empty and that has no always-tested rows cannot
/// hit any row. Its picture is the sky plus tile bloom, so build no rays and
/// run no kernel: shade the bloom and tone-map the sky directly.
fn renderEmptySkyGroup(ctx: *RenderCtx, x0: u32, y: u32) void {
    const w = ctx.w;
    const h = ctx.h;
    const out = ctx.out.ptr;
    const btx: usize = @as(usize, y / 32) * btile_ntx + x0 / 32;
    const bcnt: usize = if (btile_off) nbl else btile_n[btx];
    const bbase: usize = btx * MAX_BLOOM;
    const skyk: f32 = 1.15 - 0.25 * (@as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(h)));
    var bloom_reach = false;
    if (bcnt != 0) {
        const xlo_f: f32 = @floatFromInt(x0);
        const xhi_f: f32 = @floatFromInt(@min(x0 + @as(u32, gen.MQ_LANES - 1), w - 1));
        const yf: f32 = @floatFromInt(y);
        var qj: usize = 0;
        while (qj < bcnt) : (qj += 1) {
            const q: usize = if (btile_off) qj else btile_ids[bbase + qj];
            const bx = ctx.bsx[q];
            if (bx < 0) continue;
            const by = ctx.bsy[q];
            if (bx >= xlo_f - 5.0 and bx <= xhi_f + 5.0 and by >= yf - 5.0 and by <= yf + 5.0) {
                bloom_reach = true;
                break;
            }
        }
    }
    if (!bloom_reach) {
        var sb: [3]u8 = undefined;
        if (comptime builtin.cpu.arch.isWasm()) {
            sb = scan_sky;
        } else {
            const skyv: Vec4f = .{ SKY[0] * skyk, SKY[1] * skyk, SKY[2] * skyk, 0.0 };
            const sv = transferVec4(acesVec4(skyv));
            sb = .{ sv[0], sv[1], sv[2] };
        }
        var ls: usize = 0;
        while (ls < gen.MQ_LANES) : (ls += 1) {
            const x = x0 + @as(u32, @intCast(ls));
            if (x >= w) break;
            const o = (@as(usize, y) * w + x) * 4;
            out[o + 0] = sb[0];
            out[o + 1] = sb[1];
            out[o + 2] = sb[2];
            out[o + 3] = 255;
        }
        return;
    }
    var tone_r: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var tone_g: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var tone_b: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var l2: usize = 0;
    while (l2 < gen.MQ_LANES) : (l2 += 1) {
        const x = x0 + @as(u32, @intCast(l2));
        if (x >= w) break;
        var br: f32 = 0;
        var bg: f32 = 0;
        var bb: f32 = 0;
        var qi: usize = 0;
        while (qi < bcnt) : (qi += 1) {
            const q: usize = if (btile_off) qi else btile_ids[bbase + qi];
            if (ctx.bsx[q] < 0) continue;
            const dxp = @as(f32, @floatFromInt(x)) - ctx.bsx[q];
            const dyp = @as(f32, @floatFromInt(y)) - ctx.bsy[q];
            const d2 = dxp * dxp + dyp * dyp;
            if (d2 < 25.0) {
                const core = 1.0 - @sqrt(d2) / 5.0;
                if (core > 0) {
                    const f = core * core * core * 1.1 + core * 0.28;
                    const pt = bloom[q];
                    br += pt.r * f;
                    bg += pt.g * f;
                    bb += pt.b * f;
                }
            }
        }
        br += SKY[0] * skyk;
        bg += SKY[1] * skyk;
        bb += SKY[2] * skyk;
        if (comptime builtin.cpu.arch.isWasm()) {
            const o = (@as(usize, y) * w + x) * 4;
            out[o + 0] = toneByte(br);
            out[o + 1] = toneByte(bg);
            out[o + 2] = toneByte(bb);
            out[o + 3] = 255;
        } else {
            tone_r[l2] = br;
            tone_g[l2] = bg;
            tone_b[l2] = bb;
        }
    }
    if (comptime builtin.cpu.arch.isWasm()) {
    } else {
    var lv: usize = 0;
    while (lv < gen.MQ_LANES) : (lv += 4) {
        const rv: Vec4f = .{ tone_r[lv], tone_r[lv + 1], tone_r[lv + 2], tone_r[lv + 3] };
        const gv: Vec4f = .{ tone_g[lv], tone_g[lv + 1], tone_g[lv + 2], tone_g[lv + 3] };
        const bv4: Vec4f = .{ tone_b[lv], tone_b[lv + 1], tone_b[lv + 2], tone_b[lv + 3] };
        const hr = transferVec4(acesVec4(rv));
        const hg = transferVec4(acesVec4(gv));
        const hb = transferVec4(acesVec4(bv4));
        inline for (0..4) |k| {
            const x = x0 + @as(u32, @intCast(lv + k));
            if (x < w) {
                const o = (@as(usize, y) * w + x) * 4;
                out[o + 0] = hr[k];
                out[o + 1] = hg[k];
                out[o + 2] = hb[k];
                out[o + 3] = 255;
            }
        }
    }
    }
}

fn renderGroup(ctx: *RenderCtx, x0: u32, y: u32, upv: [3]f32) void {
    const cam = ctx.cam;
    const fwd = ctx.fwd;
    const right = ctx.right;
    const tan_hw = ctx.tan_hw;
    const w = ctx.w;
    const h = ctx.h;
    const ngx = ctx.ngx;
    const out = ctx.out.ptr;
    const bsx = ctx.bsx;
    const bsy = ctx.bsy;
    // A group with an empty bucket and no always rows cannot hit a row.
    // Skip ray setup and the kernel entirely; shade only the sky and bloom.
    if (bench_skip_shade == -1 and !dbg) {
        const egidx: usize = @as(usize, y) * ngx + x0 / 8;
        if (bucket_start[egidx] == bucket_start[egidx + 1] and n_always == 0) {
            const t_sky = bclock();
            renderEmptySkyGroup(ctx, x0, y);
            stageAdd(ctx, B_SHADE, t_sky);
            return;
        }
    }
    var words: [gen.MQ_OUT_WORDS]u32 = undefined;
    const r9_s0: u64 = if (bench_on and (ctx.r9_gcount & 15) == 0) eng.nowNs() else 0;
    // R2: the same eight rays in lane order, built once a
    // group instead of once a row inside the kernel
    var dxs: [gen.MQ_LANES]f32 = undefined;
    var dys: [gen.MQ_LANES]f32 = undefined;
    var dzs: [gen.MQ_LANES]f32 = undefined;
    var dxv: gen.VF8 = undefined;
    var dyv: gen.VF8 = undefined;
    var dzv: gen.VF8 = undefined;
    if (col_pre_full) {
        const bxv: gen.VF8 = @as(*align(32) const gen.VF8, @alignCast(@ptrCast(&col_bx[x0]))).*;
        const byv: gen.VF8 = @as(*align(32) const gen.VF8, @alignCast(@ptrCast(&col_by[x0]))).*;
        const bzv: gen.VF8 = @as(*align(32) const gen.VF8, @alignCast(@ptrCast(&col_bz[x0]))).*;
        dxv = bxv + @as(gen.VF8, @splat(upv[0]));
        dyv = byv + @as(gen.VF8, @splat(upv[1]));
        dzv = bzv + @as(gen.VF8, @splat(upv[2]));
        const lenv = @sqrt((dxv * dxv + dyv * dyv) + dzv * dzv);
        dxv = dxv / lenv;
        dyv = dyv / lenv;
        dzv = dzv / lenv;
        dxs = dxv;
        dys = dyv;
        dzs = dzv;
    } else {
        var lane: usize = 0;
        while (lane < gen.MQ_LANES) : (lane += 1) {
            const x = @min(x0 + @as(u32, @intCast(lane)), w - 1);
            const u = (2.0 * (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w)) - 1.0) * tan_hw;
            var d: [3]f32 = .{
                fwd[0] + right[0] * u + upv[0],
                fwd[1] + right[1] * u + upv[1],
                fwd[2] + right[2] * u + upv[2],
            };
            const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
            d[0] /= len;
            d[1] /= len;
            d[2] /= len;
            dxs[lane] = d[0];
            dys[lane] = d[1];
            dzs[lane] = d[2];
        }
        dxv = dxs;
        dyv = dys;
        dzv = dzs;
    }
    var bt: [gen.MQ_LANES]f32 = undefined;
    var bv: [gen.MQ_LANES]f32 = undefined;
    var bn: [gen.MQ_LANES][3]f32 = undefined;
    var bc: [gen.MQ_LANES]u32 = undefined;
    var bk: [gen.MQ_LANES]u8 = undefined;
    var bri: [gen.MQ_LANES]u32 = undefined;
    var box_pending: [gen.MQ_LANES]bool = undefined;
    bt = @as([gen.MQ_LANES]f32, @splat(1e30));
    bri = @as([gen.MQ_LANES]u32, @splat(0xFFFFFFFF));
    box_pending = @as([gen.MQ_LANES]bool, @splat(false));
    var l2: usize = 0;
    var btv: BoxVF8 = @splat(1e30);
    // v95: the lanes' own pixel centres — the TEXT arm
    // tests the glyph cell against these, not the ray.
    var pixs: [gen.MQ_LANES][2]f32 = undefined;
    if (frame_has_text) {
        const yc = @as(f32, @floatFromInt(y)) + 0.5;
        l2 = 0;
        while (l2 < gen.MQ_LANES) : (l2 += 1) {
            const xx = @min(x0 + @as(u32, @intCast(l2)), w - 1);
            pixs[l2] = .{ if (col_pre_full) col_px[xx] else @as(f32, @floatFromInt(xx)) + 0.5, yc };
        }
    }
    if (bench_on) {
        if ((ctx.r9_gcount & 15) == 0) {
            ctx.r9_gs_ns +%= eng.nowNs() -| r9_s0;
            ctx.r9_gs_n += 1;
        }
        ctx.r9_gcount += 1;
    }
    const t_k = bclock();
    if (bench_on) ctx.bench_groups += 1;
    // R1b: this group's eight columns and its one pixel row
    const xlo: f32 = @floatFromInt(x0);
    const xhi: f32 = @as(f32, @floatFromInt(@min(x0 + @as(u32, gen.MQ_LANES - 1), w - 1))) + 1.0;
    const ylo: f32 = @floatFromInt(y);
    const yhi: f32 = ylo + 1.0;
    // R4: only the rows this group's bucket holds, merged with
    // the always-tested rows by row id so the order (and so
    // the tie-break) is the one the full walk gave
    const gidx: usize = @as(usize, y) * ngx + x0 / 8;
    var acur: u32 = 0;
    var bcur: u32 = bucket_start[gidx];
    const bendx: u32 = bucket_start[gidx + 1];
    const no_always = n_always == 0;
    var cone_inv_r: BoxVF8 = undefined;
    var cone_inv_ra: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var cone_inv_r_ok: bool = false;
    while (acur < n_always or bcur < bendx) {
        var ri: u32 = undefined;
        if (no_always) {
            ri = bucket_rows[bcur];
            bcur += 1;
        } else if (bcur >= bendx or (acur < n_always and row_rank[always_rows[acur]] < row_rank[bucket_rows[bcur]])) {
            ri = always_rows[acur];
            acur += 1;
        } else {
            ri = bucket_rows[bcur];
            bcur += 1;
        }
        if (comptime !builtin.cpu.arch.isWasm()) {
            if (row_cull[ri] and (row_bx1[ri] < xlo or row_bx0[ri] > xhi or row_by1[ri] < ylo or row_by0[ri] > yhi)) {
                if (bench_on) ctx.bench_culled += 1;
                continue;
            }
        }
        // a glyph row misses every lane outside its cell rect,
        // so the call is skipped there (the same result, no
        // wasted work on the 15 HUD rows of every group)
        if (rows[ri].kind == 6) {
            const ghx = row_bx1[ri];
            const ghy = row_by1[ri];
            const gcx = row_bx0[ri];
            const gcy = row_by0[ri];
            const lane_hi: u32 = @min(x0 + @as(u32, gen.MQ_LANES - 1), w - 1);
            if (@as(f32, @floatFromInt(x0)) >= ghx or
                @as(f32, @floatFromInt(lane_hi)) + 1.0 <= gcx or
                @as(f32, @floatFromInt(y)) + 1.0 <= gcy or
                @as(f32, @floatFromInt(y)) >= ghy) continue; // zig fmt: keep
        }
        // Horizon occlusion: if every lane already has a strictly nearer hit
        // than this row's conservative minimum distance, the row cannot win
        // any lane (the winner law is strict <, ties keep the earlier row).
        if (!occl_off) {
            const mt = row_min_t[ri];
            if (mt > 0.0) {
                var max_bt: f32 = bt[0];
                inline for (1..gen.MQ_LANES) |ln| {
                    if (bt[ln] > max_bt) max_bt = bt[ln];
                }
                if (mt > max_bt) {
                    ctx.occl_rej += 1;
                    if (rows[ri].kind == 5) {
                        ctx.occl_mesh += 1;
                    } else {
                        ctx.occl_box += 1;
                    }
                    continue;
                }
            }
        }
        if (bench_skip_mesh and rows[ri].kind == 5) continue;
        if (bench_skip_arm >= 0 and @as(i32, rows[ri].kind) == bench_skip_arm) continue;
        const kk = rows[ri].kind;
        if (row_boxfast[ri]) {
            if (bench_on) {
                ctx.bench_kernel_calls += 1;
                if (kk < 8) ctx.bench_kind_calls[kk] += 1;
                ctx.bench_box_fast += 1;
            }
            const cl = &rows[ri];
            const nx = row_bnx[ri];
            const ny = row_bny[ri];
            const nz = row_bnz[ri];
            if (!cone_inv_r_ok) {
                cone_inv_r = gen.mqFastRsqrtFma(dxv * dxv + dyv * dyv + dzv * dzv);
                cone_inv_ra = cone_inv_r;
                cone_inv_r_ok = true;
            }
            if (comptime builtin.cpu.arch.isWasm()) {
                const nrm = row_box_nrm[ri];
                const take_winner = !bench_skip_winner and !corrupt_no_hits;
                var lane: usize = 0;
                if (row_topfast[ri]) {
                    const k0 = cl.p0;
                    const k1 = cl.p1;
                    const k2 = cl.p2;
                    const ox = row_top_ox[ri];
                    const oy = row_top_oy[ri];
                    const oz = row_top_oz[ri];
                    const ax = row_topaxis[ri];
                    if (ax == 2) {
                        while (lane < gen.MQ_LANES) : (lane += 1) {
                            const lim = bt[lane];
                            var t0 = localBoxTraceTopFast(k2, oz, k0, ox, k1, oy, dzs[lane], dxs[lane], dys[lane], lim);
                            if (t0 < 0.0) t0 = localBoxTraceScalar(k0, k1, k2, nx, ny, nz, dxs[lane], dys[lane], dzs[lane], lim);
                            if (t0 > 0.0 and take_winner and (t0 < lim or (t0 == lim and ri < bri[lane]))) {
                                bt[lane] = t0;
                                bn[lane] = nrm;
                                bri[lane] = ri;
                                box_pending[lane] = true;
                            }
                        }
                    } else if (ax == 1) {
                        while (lane < gen.MQ_LANES) : (lane += 1) {
                            const lim = bt[lane];
                            var t0 = localBoxTraceTopFast(k1, oy, k0, ox, k2, oz, dys[lane], dxs[lane], dzs[lane], lim);
                            if (t0 < 0.0) t0 = localBoxTraceScalar(k0, k1, k2, nx, ny, nz, dxs[lane], dys[lane], dzs[lane], lim);
                            if (t0 > 0.0 and take_winner and (t0 < lim or (t0 == lim and ri < bri[lane]))) {
                                bt[lane] = t0;
                                bn[lane] = nrm;
                                bri[lane] = ri;
                                box_pending[lane] = true;
                            }
                        }
                    } else {
                        while (lane < gen.MQ_LANES) : (lane += 1) {
                            const lim = bt[lane];
                            var t0 = localBoxTraceTopFast(k0, ox, k1, oy, k2, oz, dxs[lane], dys[lane], dzs[lane], lim);
                            if (t0 < 0.0) t0 = localBoxTraceScalar(k0, k1, k2, nx, ny, nz, dxs[lane], dys[lane], dzs[lane], lim);
                            if (t0 > 0.0 and take_winner and (t0 < lim or (t0 == lim and ri < bri[lane]))) {
                                bt[lane] = t0;
                                bn[lane] = nrm;
                                bri[lane] = ri;
                                box_pending[lane] = true;
                            }
                        }
                    }
                } else if (row_topside[ri]) {
                    const kv = row_ts_kv[ri];
                    const ov = row_ts_ov[ri];
                    const ki = row_ts_ki[ri];
                    const oi = row_ts_oi[ri];
                    const ks = row_ts_ks[ri];
                    const osv = row_ts_os[ri];
                    if (row_ts_iaxis[ri] == 0) {
                        while (lane < gen.MQ_LANES) : (lane += 1) {
                            const lim = bt[lane];
                            var t0 = localBoxTraceTopSide(kv, ov, ki, oi, ks, osv, dzs[lane], dxs[lane], dys[lane], lim);
                            if (t0 < 0.0) t0 = localBoxTraceScalar(cl.p0, cl.p1, cl.p2, nx, ny, nz, dxs[lane], dys[lane], dzs[lane], lim);
                            if (t0 > 0.0 and take_winner and (t0 < lim or (t0 == lim and ri < bri[lane]))) {
                                bt[lane] = t0;
                                bn[lane] = nrm;
                                bri[lane] = ri;
                                box_pending[lane] = true;
                            }
                        }
                    } else {
                        while (lane < gen.MQ_LANES) : (lane += 1) {
                            const lim = bt[lane];
                            var t0 = localBoxTraceTopSide(kv, ov, ki, oi, ks, osv, dzs[lane], dys[lane], dxs[lane], lim);
                            if (t0 < 0.0) t0 = localBoxTraceScalar(cl.p0, cl.p1, cl.p2, nx, ny, nz, dxs[lane], dys[lane], dzs[lane], lim);
                            if (t0 > 0.0 and take_winner and (t0 < lim or (t0 == lim and ri < bri[lane]))) {
                                bt[lane] = t0;
                                bn[lane] = nrm;
                                bri[lane] = ri;
                                box_pending[lane] = true;
                            }
                        }
                    }
                } else {
                    while (lane < gen.MQ_LANES) : (lane += 1) {
                        const lim = bt[lane];
                        const t0 = localBoxTraceScalar(cl.p0, cl.p1, cl.p2, nx, ny, nz, dxs[lane], dys[lane], dzs[lane], lim);
                        if (t0 > 0.0 and take_winner and (t0 < lim or (t0 == lim and ri < bri[lane]))) {
                            bt[lane] = t0;
                            bn[lane] = nrm;
                            bri[lane] = ri;
                            box_pending[lane] = true;
                        }
                    }
                }
                continue;
            }
            const alive = localConeAliveFast(ri, dxv, dyv, dzv, cone_inv_r);
            if (!@reduce(.Or, alive)) continue;
            const t0 = localBoxTraceVec(cl.p0, cl.p1, cl.p2, nx, ny, nz, dxv, dyv, dzv);
            var tv = @select(f32, alive, t0, boxVf(gen.MQ_MISS));
            tv = @select(f32, tv > boxVf(gen.MQ_MISS), tv, boxVf(gen.MQ_MISS));
            const nrm = row_box_nrm[ri];
            const nxv = boxVf(nrm[0]);
            const nyv = boxVf(nrm[1]);
            const nzv = boxVf(nrm[2]);
            if (!bench_skip_winner and !corrupt_no_hits) {
                const hitmask = (tv > boxVf(0.0)) & (tv < btv);
                if (!@reduce(.Or, hitmask)) continue;
                inline for (0..gen.MQ_LANES) |lane| {
                    if (hitmask[lane]) {
                        const t = tv[lane];
                        bt[lane] = t;
                        bn[lane] = .{ nxv[lane], nyv[lane], nzv[lane] };
                        bc[lane] = cl.rgba;
                        bk[lane] = kk;
                        bri[lane] = ri;
                        box_pending[lane] = true;
                    }
                }
                btv = @select(f32, hitmask, tv, btv);
            }
            continue;
        }
        const t_m = if (bench_mesh_time and kk == 5) bclock() else 0;
        gen.mqKernel8SoA(&rows[ri], cam, dxv, dyv, dzv, pixs, &words);
        if (bench_mesh_time and kk == 5) {
            ctx.bench_mesh_ns +%= eng.nowNs() -| t_m;
            ctx.bench_mesh_calls += 1;
        }
        if (bench_on) {
            ctx.bench_kernel_calls += 1;
            if (kk < 8) ctx.bench_kind_calls[kk] += 1;
            // R5: which box path this call took
            if (kk == 2) {
                if ((rows[ri].flags & gen.MQ_FLAG_IDENT_ROTOR) != 0) ctx.bench_box_fast += 1 else ctx.bench_box_gen += 1;
            }
        }
        l2 = 0;
        while (bench_skip_winner == false and l2 < gen.MQ_LANES) : (l2 += 1) {
            const o = @as(usize, l2) * gen.MQ_WORDS_PER_LANE;
            const t: f32 = @bitCast(words[o + 0]);
            const id = words[o + 1];
            if (id == 0xFFFFFFFF) continue;
            if (corrupt_no_hits) continue;
            if (t > 0.0 and (t < bt[l2] or (t == bt[l2] and ri < bri[l2]))) {
                bt[l2] = t;
                bn[l2] = .{ @bitCast(words[o + 2]), @bitCast(words[o + 3]), @bitCast(words[o + 4]) };
                bc[l2] = words[o + 5];
                bk[l2] = kk;
                bri[l2] = ri;
                box_pending[l2] = false;
                // The gate's lever now breaks the KERNEL's vis: with
                // the flag on, the map behaves as if it were clear.
                bv[l2] = if (corrupt_shadow) 1.0 else @as(f32, @bitCast(words[o + 6]));
            }
        }
        btv = .{ bt[0], bt[1], bt[2], bt[3], bt[4], bt[5], bt[6], bt[7] };
    }
    if (!corrupt_shadow) {
        var any_box = true;
        if (comptime !builtin.cpu.arch.isWasm()) {
            any_box = false;
            inline for (0..gen.MQ_LANES) |ln| {
                if (box_pending[ln] and bt[ln] < 1e29) any_box = true;
            }
        }
        if (any_box) {
        if (comptime builtin.cpu.arch.isWasm()) {
            l2 = 0;
            while (l2 < gen.MQ_LANES) : (l2 += 1) {
                if (box_pending[l2] and bt[l2] < 1e29) {
                    const hit = bt[l2];
                    const px = cam[0] + dxs[l2] * hit;
                    const py = cam[1] + dys[l2] * hit;
                    const pz = cam[2] + dzs[l2] * hit;
                    const uu = ((px * sh_u[0] + py * sh_u[1]) + pz * sh_u[2] - ks_minu) * ks_scale;
                    const vv = ((px * sh_v[0] + py * sh_v[1]) + pz * sh_v[2] - ks_minv) * ks_scale;
                    const pd = (px * sh_axis[0] + py * sh_axis[1]) + pz * sh_axis[2] - 0.08;
                    if (uu >= 0.5 and uu < 255.5 and vv >= 0.5 and vv < 255.5) {
                        const kx0: i32 = @intFromFloat(uu - 0.5);
                        const ky0: i32 = @intFromFloat(vv - 0.5);
                        const ix: usize = @intCast(kx0);
                        const iy: usize = @intCast(ky0);
                        const row0 = iy * 256 + ix;
                        var lit: u32 = 0;
                        if (pd <= @as(f32, @bitCast(gen_sh_words[row0]))) lit += 1;
                        if (pd <= @as(f32, @bitCast(gen_sh_words[row0 + 1]))) lit += 1;
                        if (pd <= @as(f32, @bitCast(gen_sh_words[row0 + 256]))) lit += 1;
                        if (pd <= @as(f32, @bitCast(gen_sh_words[row0 + 257]))) lit += 1;
                        bv[l2] = @as(f32, @floatFromInt(lit)) * 0.25;
                    } else if (!(uu >= 0.0) or !(uu < 256.0) or !(vv >= 0.0) or !(vv < 256.0)) {
                        bv[l2] = 1.0;
                    } else {
                        bv[l2] = localKernelShadowVis(px, py, pz);
                    }
                }
            }
        } else {
        // Vectorise the shared part of the kernel shadow query for all 8
        // lanes: position, map coordinates, projection and the interior tap
        // offsets. Border lanes keep the exact scalar leaf.
        const U0: BoxVF8 = boxVf(sh_u[0]);
        const U1: BoxVF8 = boxVf(sh_u[1]);
        const U2: BoxVF8 = boxVf(sh_u[2]);
        const V0: BoxVF8 = boxVf(sh_v[0]);
        const V1: BoxVF8 = boxVf(sh_v[1]);
        const V2: BoxVF8 = boxVf(sh_v[2]);
        const A0: BoxVF8 = boxVf(sh_axis[0]);
        const A1: BoxVF8 = boxVf(sh_axis[1]);
        const A2: BoxVF8 = boxVf(sh_axis[2]);
        const cu: BoxVF8 = boxVf(cam[0]);
        const cv: BoxVF8 = boxVf(cam[1]);
        const cw: BoxVF8 = boxVf(cam[2]);
        var hitv: BoxVF8 = undefined;
        inline for (0..gen.MQ_LANES) |ln| {
            hitv[ln] = if (box_pending[ln] and bt[ln] < 1e29) bt[ln] else 0.0;
        }
        const pxv = cu + dxv * hitv;
        const pyv = cv + dyv * hitv;
        const pzv = cw + dzv * hitv;
        const uuv = (pxv * U0 + pyv * U1 + pzv * U2 - boxVf(ks_minu)) * boxVf(ks_scale);
        const vvv = (pxv * V0 + pyv * V1 + pzv * V2 - boxVf(ks_minv)) * boxVf(ks_scale);
        const pdv = pxv * A0 + pyv * A1 + pzv * A2 - boxVf(0.08);
        const uua: [gen.MQ_LANES]f32 = uuv;
        const vva: [gen.MQ_LANES]f32 = vvv;
        const pda: [gen.MQ_LANES]f32 = pdv;
        l2 = 0;
        while (l2 < gen.MQ_LANES) : (l2 += 1) {
            if (box_pending[l2] and bt[l2] < 1e29) {
                const uu = uua[l2];
                const vv = vva[l2];
                const pd = pda[l2];
                if (uu >= 0.5 and uu < 255.5 and vv >= 0.5 and vv < 255.5) {
                    const kx0: i32 = @intFromFloat(uu - 0.5);
                    const ky0: i32 = @intFromFloat(vv - 0.5);
                    const ix: usize = @intCast(kx0);
                    const iy: usize = @intCast(ky0);
                    const row0 = iy * 256 + ix;
                    var lit: u32 = 0;
                    if (pd <= @as(f32, @bitCast(gen_sh_words[row0]))) lit += 1;
                    if (pd <= @as(f32, @bitCast(gen_sh_words[row0 + 1]))) lit += 1;
                    if (pd <= @as(f32, @bitCast(gen_sh_words[row0 + 256]))) lit += 1;
                    if (pd <= @as(f32, @bitCast(gen_sh_words[row0 + 257]))) lit += 1;
                    bv[l2] = @as(f32, @floatFromInt(lit)) * 0.25;
                } else if (!(uu >= 0.0) or !(uu < 256.0) or !(vv >= 0.0) or !(vv < 256.0)) {
                    bv[l2] = 1.0;
                } else {
                    const hit = bt[l2];
                    bv[l2] = localKernelShadowVis(cam[0] + dxs[l2] * hit, cam[1] + dys[l2] * hit, cam[2] + dzs[l2] * hit);
                }
            }
        }
        }
        }
    } else {
        l2 = 0;
        while (l2 < gen.MQ_LANES) : (l2 += 1) {
            if (box_pending[l2]) bv[l2] = 1.0;
        }
    }
    stageAdd(ctx, B_KERNEL, t_k);
    const t_s = bclock();
    const btx: usize = @as(usize, y / 32) * btile_ntx + x0 / 32;
    const bcnt: usize = if (bench_skip_shade == 1) 0 else if (btile_off) nbl else btile_n[btx];
    const bbase: usize = btx * MAX_BLOOM;
    const skyk: f32 = 1.15 - 0.25 * (@as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(h)));
    var tone_r: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var tone_g: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var tone_b: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var need_tone: [gen.MQ_LANES]bool = .{false} ** gen.MQ_LANES;
    var hit_r: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var hit_g: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var hit_b: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var hit_dist: [gen.MQ_LANES]f32 = .{0.0} ** gen.MQ_LANES;
    var has_hit: [gen.MQ_LANES]bool = .{false} ** gen.MQ_LANES;
    // Fast path: a whole group of pure sky with no bloom in its tile has one
    // colour for all lanes. Tone map it once (RGB packed in one vector) and
    // store it eight times instead of running the lane loop and tone block.
    var sky_only = bench_skip_shade == -1 and !dbg;
    const lane_xhi: f32 = @floatFromInt(@min(x0 + @as(u32, gen.MQ_LANES - 1), w - 1));
    const yf: f32 = @floatFromInt(y);
    if (sky_only and bcnt != 0) {
        const xlo_f: f32 = @floatFromInt(x0);
        var qj: usize = 0;
        while (qj < bcnt) : (qj += 1) {
            const q: usize = if (btile_off) qj else btile_ids[bbase + qj];
            const bx = bsx[q];
            if (bx < 0) continue;
            const by = bsy[q];
            // conservative: outside this expanded box no lane can be within
            // 5 pixels, so this bloom point contributes zero to the group.
            if (bx >= xlo_f - 5.0 and bx <= lane_xhi + 5.0 and by >= yf - 5.0 and by <= yf + 5.0) {
                sky_only = false;
                break;
            }
        }
    }
    if (sky_only) {
        l2 = 0;
        while (l2 < gen.MQ_LANES) : (l2 += 1) {
            if (x0 + @as(u32, @intCast(l2)) >= w) break;
            if (bt[l2] < 1e29) {
                sky_only = false;
                break;
            }
        }
    }
    if (sky_only) {
        var sb: [3]u8 = undefined;
        if (comptime builtin.cpu.arch.isWasm()) {
            sb = scan_sky;
        } else {
            const skyv: Vec4f = .{ SKY[0] * skyk, SKY[1] * skyk, SKY[2] * skyk, 0.0 };
            const sv = transferVec4(acesVec4(skyv));
            sb = .{ sv[0], sv[1], sv[2] };
        }
        l2 = 0;
        while (l2 < gen.MQ_LANES) : (l2 += 1) {
            const x = x0 + @as(u32, @intCast(l2));
            if (x >= w) break;
            const o = (@as(usize, y) * w + x) * 4;
            out[o + 0] = sb[0];
            out[o + 1] = sb[1];
            out[o + 2] = sb[2];
            out[o + 3] = 255;
        }
        stageAdd(ctx, B_SHADE, t_s);
        return;
    }
    const s3f = s3_frame;
    const sh_apply = shadows;
    const shadow_on = shadows and sh_ready;
    const y_f_pix: f32 = @floatFromInt(y);
    var grp_hits: u32 = 0;
    var grp_tex_samples: u64 = 0;
    var grp_tex_tiles: u32 = 0;
    var grp_tex_landed = false;
    var grp_shadow_landed = false;
    l2 = 0;
    while (l2 < gen.MQ_LANES) : (l2 += 1) {
        const x = x0 + @as(u32, @intCast(l2));
        if (x >= w) break;
        const o = (@as(usize, y) * w + x) * 4;
        // R7 lever: the lane loop and its store ALONE, so the
        // rest of the lane body can be priced by difference
        if (bench_skip_shade == 7) {
            out[o + 0] = 0;
            out[o + 1] = 0;
            out[o + 2] = 0;
            out[o + 3] = 255;
            continue;
        }
        // bloom: a bright core plus a soft falloff, screen space
        var br: f32 = 0;
        var bg: f32 = 0;
        var bb: f32 = 0;
        const xf_pix: f32 = @floatFromInt(x);
        // R5: only the blooms this pixel's tile can reach (the group lies
        // wholly inside one 32-pixel tile, so its tile and list are hoisted)
        var qi: usize = 0;
        while (qi < bcnt) : (qi += 1) {
            const q: usize = if (btile_off) qi else btile_ids[bbase + qi];
            if (bsx[q] < 0) continue;
            const dxp = xf_pix - bsx[q];
            const dyp = y_f_pix - bsy[q];
            const d2 = dxp * dxp + dyp * dyp;
            if (d2 < 25.0) {
                const core = 1.0 - @sqrt(d2) / 5.0;
                if (core > 0) {
                    const f = core * core * core * 1.1 + core * 0.28;
                    const pt = bloom[q];
                    br += pt.r * f;
                    bg += pt.g * f;
                    bb += pt.b * f;
                }
            }
        }
        if (dbg and x < 512 and y < 384) dbg_ids[@as(usize, y) * 512 + x] = bri[l2];
        // v95: a GLYPH hit is the HUD's colour, exactly —
        // no shading, no fog, no tone map (a HUD is not a lit
        // surface, and the gate names the exact bytes).
        if (bt[l2] < 1e29 and rows[bri[l2]].kind == 6) {
            const gcol = rows[bri[l2]].rgba;
            out[o + 0] = @truncate(gcol >> 24);
            out[o + 1] = @truncate(gcol >> 16);
            out[o + 2] = @truncate(gcol >> 8);
            out[o + 3] = 255;
            continue;
        }
        if (bt[l2] >= 1e29) {
            if (comptime builtin.cpu.arch.isWasm()) {
                if (br == 0.0 and bg == 0.0 and bb == 0.0) {
                    out[o + 0] = scan_sky[0];
                    out[o + 1] = scan_sky[1];
                    out[o + 2] = scan_sky[2];
                    out[o + 3] = 255;
                    continue;
                }
            }
            br += SKY[0] * skyk;
            bg += SKY[1] * skyk;
            bb += SKY[2] * skyk;
        } else {
            grp_hits += 1;
            if (ramp_probe and ramp_hits < ramp_hx.len and (probe_rgba == 0 or rows[bri[l2]].rgba == probe_rgba) and (probe_token == 0 or rows[bri[l2]].token == probe_token)) {
                ramp_hx[ramp_hits] = x;
                ramp_hy[ramp_hits] = y;
                ramp_hrow[ramp_hits] = bri[l2];
                ramp_hits += 1;
            }
            const row_hit = &rows[bri[l2]];
            const col = row_hit.rgba;
            var alb: [3]f32 = undefined;
            var alb_set = false;
            const vdir = [3]f32{ dxs[l2], dys[l2], dzs[l2] };
            var vis_use = bv[l2];
            const hp = [3]f32{
                sh_cam[0] + vdir[0] * bt[l2],
                sh_cam[1] + vdir[1] * bt[l2],
                sh_cam[2] + vdir[2] * bt[l2],
            };
            if (s3f) {
                const tile_sel = row_hit._reserved[0];
                if (s3_sab_tex and tile_sel < 8) grp_tex_landed = true;
                if (tile_sel < 8 and !s3_no_textures and !s3_sab_tex) {
                    const ground_tile = tile_sel == 0 or tile_sel == 1 or tile_sel == 5;
                    const uv_scale: f32 = if (ground_tile) 64.0 else 128.0;
                    const uq: i64 = @intFromFloat(hp[0] * uv_scale);
                    const vcoord: f32 = if (ground_tile) hp[1] else hp[2] + hp[1] * 0.5;
                    const vq: i64 = @intFromFloat(vcoord * uv_scale);
                    var level: u32 = 0;
                    if (ground_tile) {
                        const xlod = wmax(bt[l2] * 0.06, 1.0);
                        if (xlod < 128.0) {
                            const bits: u32 = @bitCast(xlod);
                            // floor(log2(x)) is the unbiased exponent for
                            // every positive normal float in [1, 128).
                            level = (bits >> 23) - 127;
                        } else {
                            level = 7;
                        }
                    }
                    const smp = texatlas.sampleBilinearRepeatFastRGB(@intCast(tile_sel), uq, vq, level);
                    alb = .{
                        albTab(@truncate(smp >> 24)),
                        albTab(@truncate(smp >> 16)),
                        albTab(@truncate(smp >> 8)),
                    };
                    alb_set = true;
                    grp_tex_samples += 1;
                    grp_tex_tiles |= @as(u32, 1) << @intCast(tile_sel);
                }
                if (s3_no_shadows or s3_sab_shadow or corrupt_shadow) {
                    if (s3_sab_shadow) grp_shadow_landed = true;
                    vis_use = 1.0;
                } else if (shadow_on) {
                    if (bv[l2] <= 0.0) {
                        vis_use = 0.0;
                    } else {
                        const soft = shadowVisS3(hp);
                        vis_use = wmin(bv[l2], soft);
                    }
                }
            }
            if (!alb_set) {
                alb = if (bench_skip_shade == 8) [3]f32{ 0.5, 0.5, 0.5 } else [3]f32{
                    albTab(@truncate(col >> 24)),
                    albTab(@truncate(col >> 16)),
                    albTab(@truncate(col >> 8)),
                };
            }
            // the ground carries the blob shadows; bodies with
            // a big flat AABB are shadow receivers too
            const is_ground = bn[l2][2] > 0.7 and bt[l2] > 3.0;
            const shiny: f32 = switch (row_hit.kind) {
                5 => 0.42, // mesh (car body)
                0 => 0.30, // sphere (coin / light)
                else => 0.0,
            };
            const sh = if (bench_skip_shade == 2) alb else shadeHit(alb, bn[l2], vdir, bt[l2], is_ground, shiny, vis_use, sh_apply, &ctx.blob_bench);
            if (builtin.cpu.arch.isWasm() and bench_skip_shade == -1) {
                if (bt[l2] <= 130.0) {
                    br += sh[0];
                    bg += sh[1];
                    bb += sh[2];
                } else {
                    var f: f32 = (bt[l2] - 130.0) / (470.0 - 130.0);
                    f = wmax(f, 0.0);
                    f = wmin(f, 1.0);
                    br += sh[0] + (SKY[0] - sh[0]) * f;
                    bg += sh[1] + (SKY[1] - sh[1]) * f;
                    bb += sh[2] + (SKY[2] - sh[2]) * f;
                }
            } else if (bench_skip_shade == 3) {
                br += sh[0];
                bg += sh[1];
                bb += sh[2];
            } else if (bench_skip_shade == 4) {
                var f = (bt[l2] - 130.0) / (470.0 - 130.0);
                f = @min(@max(f, 0.0), 1.0);
                br += sh[0] + (SKY[0] - sh[0]) * f;
                bg += sh[1] + (SKY[1] - sh[1]) * f;
                bb += sh[2] + (SKY[2] - sh[2]) * f;
            } else {
                hit_r[l2] = sh[0];
                hit_g[l2] = sh[1];
                hit_b[l2] = sh[2];
                hit_dist[l2] = bt[l2];
                has_hit[l2] = true;
            }
        }
        if (bench_skip_shade == 4) {
            out[o + 0] = @truncate(@as(u32, @intFromFloat(@min(@max(br * 255.0, 0.0), 255.0))));
            out[o + 1] = @truncate(@as(u32, @intFromFloat(@min(@max(bg * 255.0, 0.0), 255.0))));
            out[o + 2] = @truncate(@as(u32, @intFromFloat(@min(@max(bb * 255.0, 0.0), 255.0))));
            out[o + 3] = 255;
        } else {
            if (builtin.cpu.arch.isWasm() and bench_skip_shade == -1) {
                const rb: u32 = @bitCast(br);
                const gb: u32 = @bitCast(bg);
                const bb2: u32 = @bitCast(bb);
                var pix4: u32 = undefined;
                if (rb >= tc_lo0 and rb < tc_hi0 and gb >= tc_lo1 and gb < tc_hi1 and bb2 >= tc_lo2 and bb2 < tc_hi2) {
                    pix4 = tc_pix;
                } else {
                    const rr = toneByte(br);
                    const gg = toneByte(bg);
                    const b2 = toneByte(bb);
                    pix4 = @as(u32, rr) | (@as(u32, gg) << 8) | (@as(u32, b2) << 16) | 0xFF000000;
                    if (rb < 0x447A0000 and gb < 0x447A0000 and bb2 < 0x447A0000) {
                        tc_lo0 = tone_lo[rr];
                        tc_hi0 = tone_hi[rr];
                        tc_lo1 = tone_lo[gg];
                        tc_hi1 = tone_hi[gg];
                        tc_lo2 = tone_lo[b2];
                        tc_hi2 = tone_hi[b2];
                        tc_pix = pix4;
                    } else {
                        tc_hi0 = 0;
                        tc_hi1 = 0;
                        tc_hi2 = 0;
                    }
                }
                @as(*align(1) u32, @ptrCast(out + o)).* = pix4;
            } else {
                tone_r[l2] = br;
                tone_g[l2] = bg;
                tone_b[l2] = bb;
                need_tone[l2] = true;
            }
        }
    }
    ctx.last_hits += grp_hits;
    ctx.s3_tex_samples += grp_tex_samples;
    ctx.s3_tex_tiles |= grp_tex_tiles;
    if (grp_tex_landed) ctx.s3_tex_landed = true;
    if (grp_shadow_landed) ctx.s3_shadow_landed = true;
    if (comptime builtin.cpu.arch.isWasm()) {
        if (bench_skip_shade != -1) {
        var wi: usize = 0;
        while (wi < gen.MQ_LANES) : (wi += 1) {
            if (!need_tone[wi]) continue;
            if (bench_skip_shade != 3 and has_hit[wi]) {
                var f: f32 = (hit_dist[wi] - 130.0) / (470.0 - 130.0);
                f = @min(@max(f, 0.0), 1.0);
                tone_r[wi] += hit_r[wi] + (SKY[0] - hit_r[wi]) * f;
                tone_g[wi] += hit_g[wi] + (SKY[1] - hit_g[wi]) * f;
                tone_b[wi] += hit_b[wi] + (SKY[2] - hit_b[wi]) * f;
            }
            const x = x0 + @as(u32, @intCast(wi));
            const o = (@as(usize, y) * w + x) * 4;
            out[o + 0] = toneByte(tone_r[wi]);
            out[o + 1] = toneByte(tone_g[wi]);
            out[o + 2] = toneByte(tone_b[wi]);
            out[o + 3] = 255;
        }
        }
    } else {
    // 4 lanes at a time: fog, then the same ACES + transfer operations, one
    // channel across four pixels per vector.
    var lv: usize = 0;
    while (lv < gen.MQ_LANES) : (lv += 4) {
        if (bench_skip_shade != 3) {
            const distv: Vec4f = .{ hit_dist[lv], hit_dist[lv + 1], hit_dist[lv + 2], hit_dist[lv + 3] };
            const zero4: Vec4f = @splat(0.0);
            const one4: Vec4f = @splat(1.0);
            const fv = @min(@max((distv - @as(Vec4f, @splat(130.0))) / @as(Vec4f, @splat(470.0 - 130.0)), zero4), one4);
            const shr: Vec4f = .{ hit_r[lv], hit_r[lv + 1], hit_r[lv + 2], hit_r[lv + 3] };
            const shg: Vec4f = .{ hit_g[lv], hit_g[lv + 1], hit_g[lv + 2], hit_g[lv + 3] };
            const shb: Vec4f = .{ hit_b[lv], hit_b[lv + 1], hit_b[lv + 2], hit_b[lv + 3] };
            const fr = shr + (@as(Vec4f, @splat(SKY[0])) - shr) * fv;
            const fg = shg + (@as(Vec4f, @splat(SKY[1])) - shg) * fv;
            const fb = shb + (@as(Vec4f, @splat(SKY[2])) - shb) * fv;
            inline for (0..4) |k| {
                if (has_hit[lv + k]) {
                    tone_r[lv + k] += fr[k];
                    tone_g[lv + k] += fg[k];
                    tone_b[lv + k] += fb[k];
                }
            }
        }
        const rv: Vec4f = .{ tone_r[lv], tone_r[lv + 1], tone_r[lv + 2], tone_r[lv + 3] };
        const gv: Vec4f = .{ tone_g[lv], tone_g[lv + 1], tone_g[lv + 2], tone_g[lv + 3] };
        const bv4: Vec4f = .{ tone_b[lv], tone_b[lv + 1], tone_b[lv + 2], tone_b[lv + 3] };
        const hr = transferVec4(acesVec4(rv));
        const hg = transferVec4(acesVec4(gv));
        const hb = transferVec4(acesVec4(bv4));
        inline for (0..4) |k| {
            if (need_tone[lv + k]) {
                const x = x0 + @as(u32, @intCast(lv + k));
                const o = (@as(usize, y) * w + x) * 4;
                out[o + 0] = hr[k];
                out[o + 1] = hg[k];
                out[o + 2] = hb[k];
                out[o + 3] = 255;
            }
        }
    }
    }
    stageAdd(ctx, B_SHADE, t_s);
}

var scan_sky: [3]u8 = .{ 0, 0, 0 };
var tone_lo: [256]u32 = undefined;
var tone_hi: [256]u32 = undefined;
var tone_bounds_ready: bool = false;
var tc_lo0: u32 = 0;
var tc_hi0: u32 = 0;
var tc_lo1: u32 = 0;
var tc_hi1: u32 = 0;
var tc_lo2: u32 = 0;
var tc_hi2: u32 = 0;
var tc_pix: u32 = 0;
fn initToneBounds() void {
    @setFloatMode(.strict);
    const hi_lim: u32 = 0x447A0000;
    tone_lo[0] = 0;
    var k: u32 = 1;
    while (k <= 255) : (k += 1) {
        var lo: u32 = 0;
        var hi: u32 = hi_lim;
        while (lo < hi) {
            const mid = lo + ((hi - lo) >> 1);
            const y = toneByte(@as(f32, @bitCast(mid)));
            if (@as(u32, y) >= k) hi = mid else lo = mid + 1;
        }
        tone_lo[k] = lo;
    }
    var b: u32 = 0;
    while (b < 255) : (b += 1) tone_hi[b] = tone_lo[b + 1];
    tone_hi[255] = hi_lim;
}
fn renderScanline(ctx: *RenderCtx, y: u32) void {
    if (comptime builtin.cpu.arch.isWasm()) {
        const skyk = 1.15 - 0.25 * (@as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(ctx.h)));
        scan_sky = .{
            toneByte(SKY[0] * skyk),
            toneByte(SKY[1] * skyk),
            toneByte(SKY[2] * skyk),
        };
    }
    const v = (1.0 - 2.0 * (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(ctx.h))) * ctx.tan_hh;
    const upv = [3]f32{ ctx.up[0] * v, ctx.up[1] * v, ctx.up[2] * v };
    var x0: u32 = 0;
    while (x0 < ctx.w) : (x0 += 8) renderGroup(ctx, x0, y, upv);
}

const MAX_RENDER_THREADS: usize = 8;

// A small persistent worker pool: native frames reuse the same threads for
// shadow build and render instead of spawning them every frame. wasm and
// --threads 1 never start it. Jobs are barriers: the main thread runs worker
// 0, then waits for every other worker to finish the same generation.
const PoolJob = *const fn (?*anyopaque, u32, u32) void;
var pool_inited: bool = false;
var pool_n: u32 = 0;
var pool_epoch = std.atomic.Value(u32).init(0);
var pool_done = std.atomic.Value(u32).init(0);
var pool_fn: ?PoolJob = null;
var pool_ctx: ?*anyopaque = null;
var pool_job_n: u32 = 0;
var pool_active: u32 = 0;

inline fn poolFutexWait(addr: *std.atomic.Value(u32), expected: u32) void {
    const linux = std.os.linux;
    const op = linux.FUTEX_OP{ .cmd = .WAIT, .private = true };
    _ = linux.futex_4arg(addr, op, expected, null);
}

inline fn poolFutexWakeAll(addr: *std.atomic.Value(u32)) void {
    const linux = std.os.linux;
    const op = linux.FUTEX_OP{ .cmd = .WAKE, .private = true };
    _ = linux.futex_3arg(addr, op, 128);
}

fn poolWorker(idx: u32) void {
    var seen: u32 = 0;
    while (true) {
        const cur = pool_epoch.load(.acquire);
        if (cur == seen) {
            poolFutexWait(&pool_epoch, cur);
            continue;
        }
        seen = cur;
        const fnp = pool_fn.?;
        const ctx = pool_ctx;
        const ntot = pool_job_n;
        fnp(ctx, idx, ntot);
        const prev = pool_done.fetchAdd(1, .acq_rel);
        if (prev + 1 == pool_active) poolFutexWakeAll(&pool_done);
    }
}

fn poolEnsure(want: u32) u32 {
    if (comptime is_wasm) return 1;
    if (want <= 1) return 1;
    if (!pool_inited) {
        pool_inited = true;
        var spawned: u32 = 0;
        var i: u32 = 1;
        while (i < want) : (i += 1) {
            if (std.Thread.spawn(.{}, poolWorker, .{i})) |th| {
                th.detach();
                spawned += 1;
            } else |_| break;
        }
        pool_n = spawned + 1;
    }
    return pool_n;
}

fn poolRun(ctx: ?*anyopaque, fnp: PoolJob, want: u32) u32 {
    if (comptime is_wasm) {
        fnp(ctx, 0, 1);
        return 1;
    }
    if (want <= 1) {
        fnp(ctx, 0, 1);
        return 1;
    }
    if (poolEnsure(want) != want) {
        fnp(ctx, 0, 1);
        return 1;
    }
    pool_done.store(0, .release);
    pool_fn = fnp;
    pool_ctx = ctx;
    pool_job_n = want;
    pool_active = want - 1;
    _ = pool_epoch.fetchAdd(1, .acq_rel);
    poolFutexWakeAll(&pool_epoch);
    fnp(ctx, 0, want);
    const target = want - 1;
    while (true) {
        const d = pool_done.load(.acquire);
        if (d >= target) break;
        poolFutexWait(&pool_done, d);
    }
    return want;
}

/// Start a pool job on the spawned workers only, leaving the main thread free
/// to do other work until poolWaitWorkers().
fn poolStartWorkers(fnp: PoolJob, ctx: ?*anyopaque) u32 {
    if (comptime is_wasm) return 0;
    const pn = poolEnsure(renderThreadCount());
    if (pn < 2) return 0;
    pool_done.store(0, .release);
    pool_fn = fnp;
    pool_ctx = ctx;
    pool_job_n = pn - 1;
    pool_active = pn - 1;
    _ = pool_epoch.fetchAdd(1, .acq_rel);
    poolFutexWakeAll(&pool_epoch);
    return pn - 1;
}

fn poolWaitWorkers() void {
    const target = pool_active;
    while (true) {
        const d = pool_done.load(.acquire);
        if (d >= target) break;
        poolFutexWait(&pool_done, d);
    }
}

const RenderQueue = struct {
    next: std.atomic.Value(u32),
};

const RenderPoolCtx = struct {
    q: *RenderQueue,
    ctxs: [*]RenderCtx,
};

fn renderPoolJob(raw: ?*anyopaque, worker: u32, _: u32) void {
    const rc: *RenderPoolCtx = @ptrCast(@alignCast(raw.?));
    renderWorker(rc.q, &rc.ctxs[worker]);
}

fn renderWorker(q: *RenderQueue, ctx: *RenderCtx) void {
    while (true) {
        const y = q.next.fetchAdd(1, .monotonic);
        if (y >= ctx.h) break;
        renderScanline(ctx, y);
    }
}

fn mergeRenderCtx(ctxs: []RenderCtx, n_active: u32) void {
    const div: u64 = @intCast(@max(n_active, 1));
    for (ctxs) |*cc| {
        last_hits += cc.last_hits;
        s3_tex_samples += cc.s3_tex_samples;
        s3_tex_tiles |= cc.s3_tex_tiles;
        if (cc.s3_tex_landed) s3_tex_landed = true;
        if (cc.s3_shadow_landed) s3_shadow_landed = true;
        occl_rejected += cc.occl_rej;
        occl_box_rejected += cc.occl_box;
        occl_mesh_rejected += cc.occl_mesh;
        if (bench_on) {
            for ([2]usize{ B_KERNEL, B_SHADE }) |st| {
                bench_ns[st] +%= cc.bench_ns[st] / div;
                bench_calls[st] +%= cc.bench_calls[st];
            }
            bench_kernel_calls += cc.bench_kernel_calls;
            for (0..8) |k| bench_kind_calls[k] += cc.bench_kind_calls[k];
            bench_groups += cc.bench_groups;
            bench_box_fast += cc.bench_box_fast;
            bench_box_gen += cc.bench_box_gen;
            bench_dead += cc.bench_dead;
            bench_culled += cc.bench_culled;
            bench_mesh_ns +%= cc.bench_mesh_ns / div;
            bench_mesh_calls += cc.bench_mesh_calls;
            bench_blob_cand += cc.blob_bench.cand;
            bench_blob_px += cc.blob_bench.px;
            r9_gs_ns +%= cc.r9_gs_ns / div;
            r9_gs_n += cc.r9_gs_n;
            r9_gcount += cc.r9_gcount;
        }
    }
}

fn renderThreadCount() u32 {
    if (comptime is_wasm) return 1;
    if (!eng.threads_enabled) return 1;
    if (ramp_probe or dbg or mesh_probe or row_probe_after or probe_quad or dump_near) return 1;
    if (std.c.getenv("LILA_NO_THREADS") != null) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    return @intCast(@max(1, @min(cpus, MAX_RENDER_THREADS)));
}

fn renderPixelsNative(
    cam: [3]f32,
    fwd: [3]f32,
    right: [3]f32,
    up: [3]f32,
    tan_hw: f32,
    tan_hh: f32,
    w: u32,
    h: u32,
    ngx: u32,
    out: []u8,
    bsx: []const f32,
    bsy: []const f32,
) void {
    const nctx: usize = @intCast(renderThreadCount());
    const base = makeRenderCtx(cam, fwd, right, up, tan_hw, tan_hh, w, h, ngx, out, bsx, bsy);
    var ctxs: [MAX_RENDER_THREADS]RenderCtx = undefined;
    var i: usize = 0;
    while (i < nctx) : (i += 1) ctxs[i] = base;
    var q = RenderQueue{ .next = std.atomic.Value(u32).init(0) };
    var rq = RenderPoolCtx{ .q = &q, .ctxs = ctxs[0..].ptr };
    const nrun = poolRun(&rq, renderPoolJob, @intCast(nctx));
    mergeRenderCtx(ctxs[0..@intCast(nrun)], nrun);
}

fn renderPixels(
    cam: [3]f32,
    fwd: [3]f32,
    right: [3]f32,
    up: [3]f32,
    tan_hw: f32,
    tan_hh: f32,
    w: u32,
    h: u32,
    ngx: u32,
    out: []u8,
    bsx: []const f32,
    bsy: []const f32,
) void {
    // texatlas.ensure() builds the shared mip chain once; every worker then
    // only reads it.
    if (s3_frame and !s3_no_textures and !s3_sab_tex) texatlas.ensure();
    prepareColumns(fwd, right, tan_hw, w);
    if (comptime is_wasm) {
        var ctxs: [1]RenderCtx = .{makeRenderCtx(cam, fwd, right, up, tan_hw, tan_hh, w, h, ngx, out, bsx, bsy)};
        if (!tone_bounds_ready) {
            initToneBounds();
            tone_bounds_ready = true;
        }
        var y: u32 = 0;
        while (y < h) : (y += 1) renderScanline(&ctxs[0], y);
        mergeRenderCtx(ctxs[0..1], 1);
        return;
    }
    renderPixelsNative(cam, fwd, right, up, tan_hw, tan_hh, w, h, ngx, out, bsx, bsy);
}

pub fn renderFrame(_: std.mem.Allocator, w: u32, h: u32, out: []u8) !u32 {
    // R1: one clock pair a frame for the TOTAL. Off unless the runner asked, so
    // the shipping path runs no clock at all.
    const bench_frame_t0: u64 = if (bench_on) eng.nowNs() else 0;
    defer {
        if (bench_on) {
            bench_total_ns +%= eng.nowNs() -| bench_frame_t0;
            bench_frames += 1;
        }
    }
    if (dl.meshCount() > 0) {
        const ci0 = dl.meshRawPtr()[0];
        cam_pos = .{ q88(ci0.camx), q88(ci0.camy), q88(ci0.camz) };
    }
    s3_frame = s3Active();
    if (s3_frame) {
        s3_seen = true;
        const alpha = @as(f32, @floatFromInt(softshadow.cart_radius_raw)) / 256.0;
        sh_rt = @min(@max(alpha * 40.0, 0.75), 12.0);
        shadowUpdateOffsets();
        sh_cam = cam_pos;
        all_casters = all_casters or softshadow.allCastersActive();
        if (!s3_no_shadows and !s3_sab_shadow) shadows = true;
    }
    if (dump_near) {
        dbgPrint("NEARCAM f={d} cam=({d:.2},{d:.2},{d:.2}) n={d}\n", .{ cur_frame, cam_pos[0], cam_pos[1], cam_pos[2], dl.meshCount() });
    }
    ramp_hits = 0;
    const t_rows = bclock();
    const nr = buildRows();
    bstage(B_ROWS, t_rows);
    last_rows = nr;
    last_hits = 0;
    if (nr == 0) return 0;
    // identity-rotor box normals are constant for the frame: decode once
    // a row instead of once a (row, group) call in the kernel loop
    {
        var ri_n: u32 = 0;
        while (ri_n < nr) : (ri_n += 1) {
            const r = &rows[ri_n];
            const is_bf = r.kind == 2 and (r.flags & gen.MQ_FLAG_IDENT_ROTOR) != 0 and r.qx == 0.0 and r.qy == 0.0 and r.qz == 0.0;
            row_boxfast[ri_n] = is_bf;
            if (comptime is_wasm) {
                row_topfast[ri_n] = false;
                row_topside[ri_n] = false;
            }
            if (is_bf) {
                row_bnx[ri_n] = cam_pos[0] - r.cx;
                row_bny[ri_n] = cam_pos[1] - r.cy;
                row_bnz[ri_n] = cam_pos[2] - r.cz;
                const code_x: i16 = @bitCast(@as(u16, @intCast(@as(u32, @bitCast(r.p3)) & 0xFFFF)));
                const code_y: i16 = @bitCast(@as(u16, @intCast((@as(u32, @bitCast(r.p3)) >> 16) & 0xFFFF)));
                row_box_nrm[ri_n] = gen.mqOctaDecode(code_x, code_y);
                const lx = r.cx - cam_pos[0];
                const ly = r.cy - cam_pos[1];
                const lz = r.cz - cam_pos[2];
                if (comptime is_wasm) {
                    if (r.p0 > 0.0 and r.p1 > 0.0 and r.p2 > 0.0) {
                        const ox = row_bnx[ri_n] * r.p0;
                        const oy = row_bny[ri_n] * r.p1;
                        const oz = row_bnz[ri_n] * r.p2;
                        var axis: i32 = -1;
                        var clear: f32 = 0.0;
                        if (ox > 1.0 and oy > -1.0 and oy < 1.0 and oz > -1.0 and oz < 1.0) {
                            axis = 0;
                            clear = (ox - 1.0) / r.p0;
                        } else if (oy > 1.0 and ox > -1.0 and ox < 1.0 and oz > -1.0 and oz < 1.0) {
                            axis = 1;
                            clear = (oy - 1.0) / r.p1;
                        } else if (oz > 1.0 and ox > -1.0 and ox < 1.0 and oy > -1.0 and oy < 1.0) {
                            axis = 2;
                            clear = (oz - 1.0) / r.p2;
                        }
                        if (axis >= 0 and clear > 0.6) {
                            row_topfast[ri_n] = true;
                            row_topaxis[ri_n] = @intCast(axis);
                            row_top_ox[ri_n] = ox;
                            row_top_oy[ri_n] = oy;
                            row_top_oz[ri_n] = oz;
                        } else if (r.p2 > 0.0) {
                            const az = @abs(oz);
                            if (az > 1.0 and (az - 1.0) / r.p2 > 0.6) {
                                const signv: f32 = if (oz > 0.0) 1.0 else -1.0;
                                if (ox > -1.0 and ox < 1.0 and (oy > 1.0 or oy < -1.0)) {
                                    const signs: f32 = if (oy > 0.0) 1.0 else -1.0;
                                    row_topside[ri_n] = true;
                                    row_ts_iaxis[ri_n] = 0;
                                    row_ts_kv[ri_n] = signv * r.p2;
                                    row_ts_ov[ri_n] = az;
                                    row_ts_ki[ri_n] = r.p0;
                                    row_ts_oi[ri_n] = ox;
                                    row_ts_ks[ri_n] = signs * r.p1;
                                    row_ts_os[ri_n] = @abs(oy);
                                } else if (oy > -1.0 and oy < 1.0 and (ox > 1.0 or ox < -1.0)) {
                                    const signs: f32 = if (ox > 0.0) 1.0 else -1.0;
                                    row_topside[ri_n] = true;
                                    row_ts_iaxis[ri_n] = 1;
                                    row_ts_kv[ri_n] = signv * r.p2;
                                    row_ts_ov[ri_n] = az;
                                    row_ts_ki[ri_n] = r.p1;
                                    row_ts_oi[ri_n] = oy;
                                    row_ts_ks[ri_n] = signs * r.p0;
                                    row_ts_os[ri_n] = @abs(ox);
                                }
                            }
                        }
                    }
                }
                const d2 = lx * lx + ly * ly + lz * lz;
                if (!(d2 > 0.0) or r.r * r.r >= d2) {
                    row_cone_early[ri_n] = true;
                } else {
                    row_cone_early[ri_n] = false;
                    const inv_d = localFastRsqrt1(d2);
                    row_cone_lx[ri_n] = lx;
                    row_cone_ly[ri_n] = ly;
                    row_cone_lz[ri_n] = lz;
                    row_cone_invd[ri_n] = inv_d;
                    row_cone_cost[ri_n] = 1.0 - r.r * inv_d;
                }
            }
        }
    }
    const inst = dl.meshRawPtr();
    const mi = inst[0];
    const cam = [3]f32{ q88(mi.camx), q88(mi.camy), q88(mi.camz) };
    sh_cam = cam;
    const vyaw = q88(c.sinA(mi.camyaw));
    const cyaw = q88(c.cosA(mi.camyaw));
    const vpitch = q88(c.sinA(mi.campitch));
    const cpitch = q88(c.cosA(mi.campitch));
    const fwd = [3]f32{ vyaw * cpitch, cyaw * cpitch, vpitch };
    const right = [3]f32{ cyaw, -vyaw, 0.0 };
    const up = [3]f32{ -vyaw * vpitch, -cyaw * vpitch, cpitch };
    const aspect = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w));
    const tan_hw: f32 = 1.0;
    const tan_hh: f32 = tan_hw * aspect;

    var sh_t0: u64 = 0;
    var shadow_async: u32 = 0;
    var shadow_map_ok = false;
    if (shadows) {
        sh_t0 = bclock();
        if (comptime is_wasm) {
            buildShadowMap(nr);
            buildKernelShadow(nr);
            bstage(B_SHADOW, sh_t0);
        } else if (renderThreadCount() > 1) {
            shadow_map_ok = prepareShadowsPar(nr);
            shadow_async = poolStartWorkers(shadowWorkersJob, null);
            if (shadow_async == 0) {
                buildShadowsPar(nr);
                bstage(B_SHADOW, sh_t0);
            }
        } else {
            buildShadowMap(nr);
            buildKernelShadow(nr);
            bstage(B_SHADOW, sh_t0);
        }
    }

    // the bloom points in screen space, once per frame
    var bsx: [MAX_BLOOM]f32 = undefined;
    var bsy: [MAX_BLOOM]f32 = undefined;
    var bi: usize = 0;
    while (bi < nbl) : (bi += 1) {
        const p = bloom[bi];
        const dx = p.wx - cam[0];
        const dy = p.wy - cam[1];
        const dz = p.wz - cam[2];
        const fz = dx * fwd[0] + dy * fwd[1] + dz * fwd[2];
        const rx = dx * right[0] + dy * right[1] + dz * right[2];
        const ux = dx * up[0] + dy * up[1] + dz * up[2];
        if (fz <= 0.05) {
            bsx[bi] = -1.0;
            bsy[bi] = -1.0;
        } else {
            bsx[bi] = (0.5 + 0.5 * (rx / fz) / tan_hw) * @as(f32, @floatFromInt(w));
            bsy[bi] = (0.5 - 0.5 * (ux / fz) / tan_hh) * @as(f32, @floatFromInt(h));
        }
    }

    if (probe_quad) {
        pq_cam = cam;
        pq_fwd = fwd;
        pq_right = right;
        pq_up = up;
        pq_tan_hw = tan_hw;
        pq_tan_hh = tan_hh;
        pq_w = w;
        pq_h = h;
        nr_pq = nr;
    }
    // R5: which bloom points can reach which 32x32 tile
    const r9_t0: u64 = if (bench_on) eng.nowNs() else 0;
    buildBloomTiles(bsx[0..nbl], bsy[0..nbl], w, h);
    if (bench_on) r9_ns[0] +%= eng.nowNs() -| r9_t0;
    // R7: which bodies can reach which 8-unit XZ cell
    const r9_t3: u64 = if (bench_on) eng.nowNs() else 0;
    buildBlobGrid(nb);
    if (bench_on) r9_ns[3] +%= eng.nowNs() -| r9_t3;
    // Horizon occlusion: per-row distance lower bound for this frame's camera.
    {
        var oi_n: u32 = 0;
        while (oi_n < nr) : (oi_n += 1) {
            row_min_t[oi_n] = if (occl_off) 0.0 else rowMinT(rows[oi_n]);
        }
        if (occl_off and !occl_landed) {
            dbgPrint("CORRUPT occlusion: horizon depth occlusion disabled (every row_min_t = 0)\n", .{});
            occl_landed = true;
        }
    }
    // R1b: the frame's per-row screen boxes (one a row, not one a group)
    const r9_t1: u64 = if (bench_on) eng.nowNs() else 0;
    buildRowScreen(nr, cam, fwd, right, up, tan_hw, tan_hh, w, h);
    if (bench_on) r9_ns[1] +%= eng.nowNs() -| r9_t1;
    // R4: and the per-group lists of rows those boxes can reach
    const ngx: u32 = (w + 7) / 8;
    const r9_t2: u64 = if (bench_on) eng.nowNs() else 0;
    buildRowOrder(nr);
    buildGroupBuckets(nr, ngx, h);
    if (bench_on) r9_ns[2] +%= eng.nowNs() -| r9_t2;
    if (comptime !is_wasm) {
        if (shadow_async != 0) {
            poolWaitWorkers();
            finishShadowsPar(shadow_map_ok, shadow_async);
            bstage(B_SHADOW, sh_t0);
        }
    }
    const r9_tl: u64 = if (bench_on) eng.nowNs() else 0;
    renderPixels(cam, fwd, right, up, tan_hw, tan_hh, w, h, ngx, out, bsx[0..MAX_BLOOM], bsy[0..MAX_BLOOM]);
    if (bench_on) r9_ns[4] +%= eng.nowNs() -| r9_tl;
    if (dbg) {
        // the road rows' real extent, and the screen point of each centre
        var gi: u32 = 0;
        var printed: u32 = 0;
        var sampled = false;
        while (gi < nr) : (gi += 1) {
            const r0 = rows[gi];
            if (r0.kind != 2 or r0.p0 <= 0 or r0.p2 <= 0) continue;
            // a BOX row stores 1/h (linear slab law), so 1/p is the half
            // extent; a sphere row would need 1/sqrt(p) instead
            const hx0 = 1.0 / r0.p0;
            const hz0 = 1.0 / r0.p2;
            if (hx0 > 10.0 or hz0 > 3.0 or r0.cz > 0.5) continue; // the road ribbon
            if (printed == 0) dbgPrint("ROADEXT f={d} grey={} x=[{d:.2},{d:.2}] y=[{d:.2},{d:.2}] z=[{d:.2},{d:.2}]\n", .{
                cur_frame, r0.cz > 0.2, r0.cx - hx0, r0.cx + hx0, r0.cy - 1.0 / r0.p1, r0.cy + 1.0 / r0.p1, r0.cz - hz0, r0.cz + hz0,
            });
            printed += 1;
            // project the centre
            const dx = r0.cx - cam[0];
            const dy = r0.cy - cam[1];
            const dz = r0.cz - cam[2];
            const fz = dx * fwd[0] + dy * fwd[1] + dz * fwd[2];
            if (fz > 0.5) {
                const rx = dx * right[0] + dy * right[1] + dz * right[2];
                const ux = dx * up[0] + dy * up[1] + dz * up[2];
                const sx = (0.5 + 0.5 * (rx / fz) / tan_hw) * @as(f32, @floatFromInt(w));
                const sy = (0.5 - 0.5 * (ux / fz) / tan_hh) * @as(f32, @floatFromInt(h));
                if (sx >= 0 and sy >= 0 and sx < @as(f32, @floatFromInt(w)) and sy < @as(f32, @floatFromInt(h))) {
                    const ix: u32 = @intFromFloat(sx);
                    const iy: u32 = @intFromFloat(sy);
                    const id2 = dbg_ids[@as(usize, iy) * 512 + ix];
                    const tag = if (id2 != 0xFFFFFFFF and id2 < nr) blk: {
                        const rr = rows[id2];
                        // kind 2 is a box: 1/p is its half extent (a sphere
                        // row would be 1/sqrt(p) — see the builder's note)
                        break :blk if (rr.kind == 2 and rr.p0 > 0 and 1.0 / rr.p0 < 10.0 and rr.cz < 0.5) "ROAD" else "OTHER";
                    } else "MISS";
                    dbgPrint("ROADPT f={d} i={d} scr=({d},{d}) t={d:.2} win={s} rgba=0x{X:0>8}\n", .{ cur_frame, gi, ix, iy, fz, tag, if (id2 != 0xFFFFFFFF and id2 < nr) rows[id2].rgba else 0 });
                }
            }
            // THE ROAD PIXEL CHECK's points: 0.3, 0.5 and 0.7 of THIS row's
            // half width across x. The two outer-edge points used before hit a
            // ramp or a field tile that sits in front of the road — correct
            // behaviour, so the sample moves inward rather than the check
            // getting weaker. The first road row whose three points all land
            // in the frame is the one measured.
            if (!sampled) {
                const fracs = [3]f32{ 0.3, 0.5, 0.7 };
                var pts: [3][2]u32 = undefined;
                var all_in = true;
                var k: usize = 0;
                while (k < 3) : (k += 1) {
                    const wx = r0.cx + (fracs[k] * 2.0 - 1.0) * hx0;
                    const pp = projectPt(cam, fwd, right, up, tan_hw, tan_hh, w, h, .{ wx, r0.cy, r0.cz });
                    if (pp == null) {
                        all_in = false;
                        break;
                    }
                    const q = pp.?;
                    pts[k] = .{ @intFromFloat(q[0]), @intFromFloat(q[1]) };
                }
                if (all_in) {
                    const sl0: f64 = @sqrt(0.41 * 0.41 + 0.5 * 0.5 + 0.74 * 0.74);
                    const ndl0: f64 = 0.74 / sl0;
                    var want: [3]u8 = undefined;
                    var ch2: usize = 0;
                    while (ch2 < 3) : (ch2 += 1) {
                        const shift: u5 = @intCast(24 - 8 * ch2);
                        const albv = @as(f64, @floatFromInt((r0.rgba >> shift) & 0xFF)) / 255.0;
                        want[ch2] = expectByte(albv, ndl0);
                    }
                    k = 0;
                    while (k < 3) : (k += 1) {
                        const ix = pts[k][0];
                        const iy = pts[k][1];
                        if (ix >= w or iy >= h) continue;
                        const o2 = (@as(usize, iy) * w + ix) * 4;
                        const got = [3]u8{ out[o2], out[o2 + 1], out[o2 + 2] };
                        const id2 = dbg_ids[@as(usize, iy) * 512 + ix];
                        var worst3: u32 = 0;
                        var ch3: usize = 0;
                        while (ch3 < 3) : (ch3 += 1) {
                            const d3: u32 = if (got[ch3] > want[ch3]) got[ch3] - want[ch3] else want[ch3] - got[ch3];
                            if (d3 > worst3) worst3 = d3;
                        }
                        dbgPrint("ROADPX f={d} i={d} frac={d:.2} scr=({d},{d}) got={d},{d},{d} want={d},{d},{d} d={d} win={d}\n", .{
                            cur_frame, gi, fracs[k], ix, iy, got[0], got[1], got[2], want[0], want[1], want[2], worst3, id2,
                        });
                    }
                    sampled = true;
                }
            }
        }
    }
    if (mesh_probe) meshProbe(cam, fwd, right, up, tan_hw, tan_hh, w, h, out, nr);
    if (ramp_probe and cur_frame == ramp_probe_frame) rampProbe(cam, fwd, right, up, tan_hw, tan_hh, w, h, out, nr);
    if (row_probe_after and cur_frame == 0) rowColourProbe(nr);
    if (dbg) {
        dbgPrint("HUDG f={d} rows={d} glyphs={d} spdK={d} corrupt={} cell=({d},{d}) scale={d}\n", .{
            cur_frame, hud_rows, hud_glyphs, hudSpeed(), corrupt_glyph, @as(u32, 6), @as(u32, 6), @as(u32, 2),
        });
    }
    drawHud(w, h, out);
    if (s3_frame) {
        if (s3_sab_hud) s3_hud_landed = true;
        if (!s3_no_hud and !s3_sab_hud) overlayS3Hud(w, h, out);
    }
    return nr;
}

/// R3: the kind byte of a row, so a caller outside this module can say which
/// arm won a pixel (2 = box) without a copy of the table.
pub fn rowKind(i: usize) u8 {
    return rows[i].kind;
}

/// The HUD as geometry (the modern plane draws no text): a speed bar at the
/// bottom left, a coin count as small boxes at the top right, and a thin
/// border. Screen space, drawn last, outside the state hash.
fn overlayS3Hud(w: u32, h: u32, out: []u8) void {
    const tw = @min(eng.ui_px_w, w);
    const th = @min(eng.ui_px_h, h);
    var yy: u32 = 0;
    while (yy < th) : (yy += 1) {
        var xx: u32 = 0;
        while (xx < tw) : (xx += 1) {
            if (eng.ui_text_px[@as(usize, yy) * eng.ui_px_w + xx] != 0) {
                setPx(w, h, out, xx, yy, 255, 255, 255);
                if (yy < 96 and xx < 256) s3_hud_ink += 1;
            }
        }
    }
}

pub fn printS3() void {
    dbgPrint("S3 features=textures,shadows,audio,hud tex_samples={d} tex_tiles=0x{X} hud_ink={d} shadow_pcss={} light_radius_raw={d} shadow_casters={d}\n", .{
        s3_tex_samples, s3_tex_tiles, s3_hud_ink, softshadow.cart_pcss, softshadow.cart_radius_raw, shadow_casters,
    });
}

fn drawHud(w: u32, h: u32, out: []u8) void {
    const bar_w: u32 = w / 3;
    const bar_h: u32 = @max(6, h / 48);
    const x0: u32 = w / 24;
    const y0: u32 = h - h / 16;
    // the frame border, 2 px
    var x: u32 = 0;
    while (x < w) : (x += 1) {
        var k: u32 = 0;
        while (k < 2) : (k += 1) {
            setPx(w, h, out, x, k, 24, 24, 30);
            setPx(w, h, out, x, h - 1 - k, 24, 24, 30);
        }
    }
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        var k: u32 = 0;
        while (k < 2) : (k += 1) {
            setPx(w, h, out, k, y, 24, 24, 30);
            setPx(w, h, out, w - 1 - k, y, 24, 24, 30);
        }
    }
    // the bar's track, then its fill (a fixed 62% for this slice)
    var yy: u32 = 0;
    while (yy < bar_h) : (yy += 1) {
        var xx: u32 = 0;
        while (xx < bar_w) : (xx += 1) {
            setPx(w, h, out, x0 + xx, y0 + yy, 30, 30, 36);
        }
    }
    const fill = bar_w * 62 / 100;
    yy = 0;
    while (yy < bar_h) : (yy += 1) {
        var xx: u32 = 0;
        while (xx < fill) : (xx += 1) {
            const t = @as(f32, @floatFromInt(xx)) / @as(f32, @floatFromInt(bar_w));
            setPx(w, h, out, x0 + xx, y0 + yy, @intCast(@as(u32, @intFromFloat(255.0 * (1.0 - t)))), @intCast(@as(u32, @intFromFloat(120.0 + 90.0 * t))), 40);
        }
    }
    // the coin count: one small box per coin, up to 12
    var ci: u32 = 0;
    while (ci < 7) : (ci += 1) {
        var by: u32 = 0;
        while (by < 10) : (by += 1) {
            var bx: u32 = 0;
            while (bx < 10) : (bx += 1) {
                setPx(w, h, out, w - w / 24 - ci * 13 - bx, h / 24 + by, 250, 205, 70);
            }
        }
    }
}

fn setPx(w: u32, h: u32, out: []u8, x: u32, y: u32, r: u8, g: u8, b: u8) void {
    if (x >= w or y >= h) return;
    const o = (@as(usize, y) * w + x) * 4;
    out[o + 0] = r;
    out[o + 1] = g;
    out[o + 2] = b;
    out[o + 3] = 255;
}
