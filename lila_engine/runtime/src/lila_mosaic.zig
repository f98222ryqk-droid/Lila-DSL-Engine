//! ============================================================================
//! lila_mosaic.zig — v74: THE HOST-ABI BRIDGE FOR THE MOSAIC ANALYTIC PASS
//! ============================================================================
//!
//! THE PROBLEM THIS FILE CLOSES (the "C ABI bridge problem"): MOSAIC (the
//! analytic pass, v70-72) was a standalone module — measured, gated and
//! benched, but "not wired into the VM or any host ABI" (its own Status
//! section, the same integration posture AWF had). GPU hosts embedding
//! liblila_c could reach the 2D stream, the token batches, the sprite
//! draw-list and the mesh draw-list — every feed EXCEPT the analytic one.
//! This bridge is the missing wire: the engine PRODUCES the analytic draw
//! data (the resident table, the per-frame constants, the near-to-far tile
//! walk lists), and the GPU host renders it — the MOSAIC doctrine, now
//! with a host surface to flow through.
//!
//! WHAT A HOST DOES (the full frame contract, four calls + reads):
//!
//!   // once per scene:
//!   lila_mosaic_build(specs, n);            // LilaPrimSpec[n] -> hot/cold
//!   // once per frame:
//!   marks = lila_mosaic_frame(w, h, ut, vt, camx, camy, camz);
//!   lila_mosaic_bins(counts, offsets, flat); // host-sized CSR walk lists
//!   // the GPU consumes: hot_ptr/cold_ptr (upload once per scene),
//!   // prep_ptr (once per frame), the CSR lists (per tile: near-to-far
//!   // u16 ids) — and evaluates the SAME closed-form expression tree the
//!   // module's tracePrim implements (the fixed op tree is small enough
//!   // for any shader language: reject ~8 flops, solve ~45, glow ~12).
//!   // verification + gameplay, CPU-side, exact:
//!   lila_mosaic_render_tile(tx, ty, hits, cap, stats);  // the oracle
//!   lila_mosaic_trace(id, dx, dy, dz, &t, &detail);     // raycast probe
//!   lila_mosaic_normal(id, dx, dy, dz, t, detail, n3);  // hit normal
//!
//! THE MEMORY DOCTRINE (unchanged from the module — the constraint the
//! whole method was built under): the bridge holds ONLY what the module's
//! ledger already accounted for, bounded by the 2K content cap —
//!   resident hot  2048 x 16 B = 32 KB   (upload once per SCENE)
//!   resident cold 2048 x 48 B = 96 KB   (upload once per SCENE)
//!   prep          2048 x 76 B = 152 KB  (one buffer per FRAME)
//!   plan          2048 x 22 B = 45 KB   (one pass per FRAME: order + range)
//!   tile-list scratch 2048 x 2 B = 4 KB (the oracle render's assembly)
//! The BINS ARE THE HOST'S (content-sized CSR: ntx*nty u16 counts, +1 u32
//! offsets, marks u16 ids) — zero engine-side allocation, sized to the
//! frame's actual coverage exactly as buildBinsAlloc would. Nothing
//! derived outlives the frame; untouched BSS pages cost nothing.
//!
//! DETERMINISM BOUNDARY (the texmap/drawlist doctrine, restated):
//!   - the plane lives in module statics OUTSIDE c.mem: never hashed,
//!     never snapshotted, never rolled back. The state hash moves only
//!     through what the GAME draws into the hashed stream — a host scene
//!     is presentation content, exactly like the atlas rect table.
//!   - the bridge ADDS NO MATH: every computation is the module's own fn
//!     (buildTable, prepFrame, planFrameInto, buildBinsPlanned,
//!     renderTilePacked, traceWorld, normalWorld) on the bridge's statics.
//!     The ABI test pins the whole chain byte-for-byte against direct
//!     module calls — if this file ever drifts, test_mosaic_abi fails.
//!   - the tile list the oracle render walks is assembled from the SAME
//!     plan (order + ranges) the bins were filled from — same admission,
//!     same order, byte-identical lists by construction.
//!   - every cart load (lila_init / lila_hot_swap) RESETS the plane — a
//!     new cart means new content (the texmap rule; ids are cart-local).
//!
//! ERROR CONTRACT (the pak discipline — every lie is a NAMED code, and
//! lila_mosaic_error_name speaks it; the failing spec row is a separate
//! query so the code stays one value):
//!    0  OK
//!   -1  MOSAIC_ERR_NOT_BUILT   build() first
//!   -2  MOSAIC_ERR_NO_FRAME    frame() first (prep/plan missing/stale)
//!   -3  MOSAIC_ERR_BAD_SPEC    validation failed — badRow() names the row
//!   -4  MOSAIC_ERR_BAD_COUNT   count > MOSAIC_MAX_PRIMS
//!   -5  MOSAIC_ERR_BAD_CAMERA  w/h == 0 or ut/vt <= 0
//!   -6  MOSAIC_ERR_BAD_INDEX   prim id / tile coords out of range
//!   -7  MOSAIC_ERR_CAP         a host buffer was too small
//!   -8  MOSAIC_ERR_BAD_TILES   counts/offsets lengths wrong for this camera
//!   -9  MOSAIC_ERR_BAD_DETAIL  detail code out of range (normal())
//!
//! WASM POSTURE: the C exports (lila_c.zig) and the wasm exports (wasm.zig)
//! are THIN SKINS over these impl fns — one implementation, two tiers (the
//! v37 tier-parity doctrine; the drawlist feed set the precedent).

const std = @import("std");
const mosaic = @import("mosaic.zig");
const drawlist = @import("drawlist.zig"); // E2: captured mesh instances
const softshadow = @import("softshadow.zig"); // E2: the opt-in all-caster flag

// ---------------- the named error codes (ABI-stable) ----------------

pub const ERR_OK: i32 = 0;
pub const ERR_NOT_BUILT: i32 = -1;
pub const ERR_NO_FRAME: i32 = -2;
pub const ERR_BAD_SPEC: i32 = -3;
pub const ERR_BAD_COUNT: i32 = -4;
pub const ERR_BAD_CAMERA: i32 = -5;
pub const ERR_BAD_INDEX: i32 = -6;
pub const ERR_CAP: i32 = -7;
pub const ERR_BAD_TILES: i32 = -8;
pub const ERR_BAD_DETAIL: i32 = -9;
/// glow prims are EMISSION FIELDS, not surfaces — the closed-form trace has
/// no surface for them (the pixel loop accumulates the kernel without ever
/// calling tracePrim; tracePrim's .glow arm is a loud unreachable). A host
/// raycasting a glow is a host bug: this code names it.
pub const ERR_GLOW: i32 = -10;

/// NUL-terminated name for a code (the pak's loud contract): writes at
/// most cap-1 bytes, returns the full length, -1 when unknown.
pub fn errorName(code: i32, out: []u8) i32 {
    const s: []const u8 = switch (code) {
        ERR_OK => "ok",
        ERR_NOT_BUILT => "not-built",
        ERR_NO_FRAME => "no-frame",
        ERR_BAD_SPEC => "bad-spec",
        ERR_BAD_COUNT => "bad-count",
        ERR_BAD_CAMERA => "bad-camera",
        ERR_BAD_INDEX => "bad-index",
        ERR_CAP => "cap",
        ERR_BAD_TILES => "bad-tiles",
        ERR_BAD_DETAIL => "bad-detail",
        ERR_GLOW => "glow",
        else => return -1,
    };
    if (out.len == 0) return @intCast(s.len);
    const n = @min(s.len, out.len - 1);
    @memcpy(out[0..n], s[0..n]);
    out[n] = 0;
    return @intCast(s.len);
}

// ---------------- the plane (all OUTSIDE c.mem) ----------------

var hot: [mosaic.MOSAIC_MAX_PRIMS]mosaic.HotRow = undefined;
var cold: [mosaic.MOSAIC_MAX_PRIMS]mosaic.ColdRow = undefined;
var prep: [mosaic.MOSAIC_MAX_PRIMS]mosaic.Prep = undefined;
var order: [mosaic.MOSAIC_MAX_PRIMS]u16 = undefined;
var ranges: [mosaic.MOSAIC_MAX_PRIMS]?mosaic.TileRange = undefined;
/// the oracle render's per-tile list assembly (same admission as the bins)
var list_scratch: [mosaic.MOSAIC_MAX_LIST]u16 = undefined;

var n_prims: u32 = 0;
var built: bool = false;
var frame_valid: bool = false;
var cam: mosaic.Camera = .{ .w = 0, .h = 0, .ut = 0, .vt = 0 };
var cam_pos: [3]f32 = .{ 0, 0, 0 };
/// total bin marks of the planned frame (the host sizes `flat` to this)
var marks: u32 = 0;
/// the 0-based spec row that failed the last build (-1 = none)
var bad_row: i32 = -1;

/// v78 STAGED-B: the drawq staging buffer — the plane's rows restaged as
/// ABI-60 PrimSpec rows before the (shared) buildTable packing. Statics,
/// outside c.mem, never hashed (the row->spec law is deterministic: the
/// same rows restage to the same specs bit-for-bit).
var drawq_specs: [mosaic.MOSAIC_MAX_PRIMS]mosaic.PrimSpec = undefined;

fn table() mosaic.PrimTable {
    return .{ .hot = hot[0..n_prims], .cold = cold[0..n_prims] };
}

/// Clear the whole plane. Called by lila_init / lila_hot_swap (the texmap
/// rule: ids are cart-local) and available as lila_mosaic_reset for hosts
/// that swap scenes mid-run.
pub fn reset() void {
    n_prims = 0;
    built = false;
    frame_valid = false;
    cam = .{ .w = 0, .h = 0, .ut = 0, .vt = 0 };
    cam_pos = .{ 0, 0, 0 };
    marks = 0;
    bad_row = -1;
}

/// The failing spec row of the last build (-1 when the last build passed).
pub fn badRow() i32 {
    return bad_row;
}

// ---------------- author side: the spec table ----------------

/// Validate + pack a host spec table into the resident SoA rows. The
/// bounding radius is COMPUTED by buildTable (callers cannot lie about it).
/// Rows are packed one at a time (buildTable is per-row independent), so a
/// BadSpec names its row through badRow() — the same per-row math as a
/// whole-table call, byte for byte. count == 0 is legal (an empty scene).
/// Returns ERR_OK, or a named code.
pub fn build(specs: [*]const mosaic.PrimSpec, n_specs: u32) i32 {
    bad_row = -1;
    if (n_specs > mosaic.MOSAIC_MAX_PRIMS) return ERR_BAD_COUNT;
    // A failed build leaves the plane EMPTY, not frankensteined: rows are
    // packed in place, so a mid-table BadSpec would otherwise leave the
    // first k rows NEW and the rest STALE — a silent mixed scene. Wipe
    // first; the host fixes the row (badRow) and rebuilds.
    n_prims = 0;
    built = false;
    frame_valid = false;
    var i: u32 = 0;
    while (i < n_specs) : (i += 1) {
        // v75: the wire's kind byte is FOREIGN DATA. An out-of-range byte
        // sitting in the extern enum field is UB to even switch on inside
        // buildTable — the v75 wgpu leg's kind=99 refusal TRAPPED the
        // process instead of answering. lila.h promises "0..8, anything
        // else is BadSpec": read the RAW byte first, answer loudly, never
        // trap. (The Zig-side gates construct typed rows, so this hole was
        // never crossed before the GPU leg did.)
        const row_bytes: [*]const u8 = @ptrCast(specs + i);
        const kind_byte = row_bytes[@offsetOf(mosaic.PrimSpec, "kind")];
        if (kind_byte > 8) {
            bad_row = @intCast(i);
            return ERR_BAD_SPEC;
        }
        // slice-of-one: the same expressions, on the same row types — the
        // differential test pins the whole-table equivalence
        mosaic.buildTable(
            specs[i .. i + 1],
            hot[i .. i + 1],
            cold[i .. i + 1],
        ) catch |e| {
            bad_row = @intCast(i);
            return switch (e) {
                error.CountMismatch => ERR_BAD_COUNT,
                error.BadSpec => ERR_BAD_SPEC,
            };
        };
    }
    n_prims = n_specs;
    built = true;
    frame_valid = false; // new content invalidates the frame constants
    return ERR_OK;
}

/// Resident prim count (0 until a successful build).
pub fn count() u32 {
    return if (built) n_prims else 0;
}

// ---------------- v78 STAGED-B: the plane's own feed ----------------

/// The drawq row->spec law (docs/OPT_RENDER.md section 8) — the manifest's
/// per-kind contract, staged into ABI-60 PrimSpec rows then packed by the
/// SAME buildTable the host feed uses (one law, one packer):
///   sphere   (kind 0): a = b = c = r (the solid class)
///   glow     (kind 7): a = sigma = r, c = support R = r (b unused)
///   capsule  (kind 8): a = b = r, token/256 = the Q8.8 half-length hl,
///             z0 = -hl, z1 = +hl — WORLD-Z-ALIGNED (the identity quat;
///             rotated capsules are the ABI-8 host path's)
///   box      (kind 5): a = b = c = r (the uniform cube; non-uniform
///             oriented boxes stay the ABI-8 host path's)
/// Every row carries the identity quat (0,0,0,1) and the row's rgba/token
/// verbatim. The law is BIT-EXACT-pinned by the bridge-truth subtest in
/// test_render_demo.zig (buildTable's own expressions: capsule z0/z1 =
/// -/+hl with rb = |hl| + r; box k0/k1/k2 = 1/r with rb = r*sqrt(3)/... —
/// buildTable computes them, the subtest re-reads them).
pub fn buildFromDrawq() i32 {
    const plane = @import("drawq_plane.zig");
    var n: u32 = 0;
    const total = plane.totalRows();
    // The ROW plane has no ceiling (capacity = the OutArena's rows). The
    // analytic TABLE is a separate, fixed 2K renderer budget; more rows
    // than that render nothing this frame (rows stay streaming in the
    // plane for the host feed) instead of failing the frame.
    if (total > mosaic.MOSAIC_MAX_PRIMS) return build(&drawq_specs, 0);
    var s: u32 = 0;
    const n_slots = plane.slotCount_all();
    while (s < n_slots) : (s += 1) {
        var ri: u32 = 0;
        const nr = plane.slotCount(s);
        while (ri < nr) : (ri += 1) {
            // v93: a 64 B row carries its own kind; the legacy 24 B row
            // uses the slot's declared kind (unchanged). The row kind is
            // mapped to the manifest's wire byte the switch speaks.
            const kind_byte = if (plane.rowBytes() == 64)
                switch (plane.kindAt(s, ri)) {
                    0 => @as(u8, 0), // sphere
                    1 => 7, // glow
                    2 => 5, // box
                    3 => 1, // cylinder
                    4 => 8, // capsule
                    else => plane.slotKind(s), // inherit / mesh
                }
            else
                plane.slotKind(s);
            // v89: the row view (per-slot stride — a folded slot's baked
            // constants re-inject here, a varying field rides the 24 B
            // row; the exact bytes the uniform path would stage)
            const row = plane.rowFullAt(s, ri);
            var sp = mosaic.PrimSpec{
                .cx = row.cx,
                .cy = row.cy,
                .cz = row.cz,
                .qx = 0,
                .qy = 0,
                .qz = 0,
                .qw = 1, // world-z-aligned: the identity quat
                .rgba = row.rgba,
                .token = row.token,
            };
            switch (kind_byte) {
                0 => { // sphere
                    sp.kind = .ellipsoid;
                    sp.a = row.r;
                    sp.b = row.r;
                    sp.c = row.r;
                },
                7 => { // glow: sigma = R = r
                    sp.kind = .glow;
                    sp.a = row.r;
                    sp.b = row.r;
                    sp.c = row.r;
                },
                8 => { // capsule: the token is the Q8.8 half-length
                    const hl: f32 = @as(f32, @floatFromInt(row.token)) / 256.0;
                    sp.kind = .capsule;
                    sp.a = row.r;
                    sp.b = row.r;
                    sp.c = row.r;
                    sp.z0 = -hl;
                    sp.z1 = hl;
                },
                5 => { // box: oriented + non-uniform when the row carries p/q
                    sp.kind = .box;
                    const r64: ?plane.Row64 = if (plane.rowBytes() == 64) plane.row64At(s, ri) else null;
                    if (r64) |qrow| {
                        if (qrow.p0 != 0.0 and qrow.p1 != 0.0 and qrow.p2 != 0.0) {
                            sp.qx = qrow.qx;
                            sp.qy = qrow.qy;
                            sp.qz = qrow.qz;
                            sp.qw = qrow.qw;
                            sp.a = 1.0 / qrow.p0;
                            sp.b = 1.0 / qrow.p1;
                            sp.c = 1.0 / qrow.p2;
                        } else {
                            sp.a = row.r;
                            sp.b = row.r;
                            sp.c = row.r;
                        }
                    } else {
                        sp.a = row.r;
                        sp.b = row.r;
                        sp.c = row.r;
                    }
                },
                9 => continue, // mesh is not analytic (spec: analytic=false) — the row stays in the plane for the host path
                1 => { // cylinder: radius r, z-slab from the Q8.8 token
                    const hl: f32 = @as(f32, @floatFromInt(row.token)) / 256.0;
                    sp.kind = .cylinder;
                    sp.a = row.r;
                    sp.b = row.r;
                    sp.c = row.r;
                    sp.z0 = -hl;
                    sp.z1 = hl;
                },
                else => return ERR_BAD_SPEC, // the loader refuses foreign bytes; a host-side configure is loud here too
            }
            drawq_specs[n] = sp;
            n += 1;
        }
    }
    // E2: the opt-in all-caster path also stages each captured mesh as its
    // TRUE vertex AABB (a box spec). The analytic pass has no triangle solver,
    // so the mesh's visible bound and its shadow bound are the same exact
    // AABB; a rectangular mesh is reproduced exactly, and a non-box mesh is
    // rendered as its bound (the meshlet path remains the triangle renderer).
    if (softshadow.allCastersActive() and drawlist.meshDroppedFrame() == 0) {
        const n_mesh = drawlist.meshCount();
        const inst = drawlist.meshRawPtr();
        var mi: u32 = 0;
        while (mi < n_mesh and n < mosaic.MOSAIC_MAX_PRIMS) : (mi += 1) {
            const b = drawlist.meshBound(mi) orelse continue;
            drawq_specs[n] = .{
                .kind = .box,
                .cx = @as(f32, @floatFromInt(b.cx)) / 256.0,
                .cy = @as(f32, @floatFromInt(b.cy)) / 256.0,
                .cz = @as(f32, @floatFromInt(b.cz)) / 256.0,
                .qx = 0,
                .qy = 0,
                .qz = 0,
                .qw = 1,
                .a = @as(f32, @floatFromInt(b.hx)) / 256.0,
                .b = @as(f32, @floatFromInt(b.hy)) / 256.0,
                .c = @as(f32, @floatFromInt(b.hz)) / 256.0,
                .rgba = inst[mi].rgba,
                .token = 0,
            };
            n += 1;
        }
    }
    // the SHARED packer: validation + rb computation + SoA rows — the same
    // code path as the host feed (a BadSpec row names itself via badRow()).
    return build(&drawq_specs, n);
}

// ---------------- v88 T4: the zero-copy SoA alias ----------------
const c = @import("core.zig");
//
// The generated module's SOA_BINDS surface (the `prim ... from <Entity>`
// binding): the renderer reads the DENSE SoA plane directly through the
// baked binding table — the drawq submission loop for the bound slots is
// GONE (the leaf checks the bound slot list and skips — the ring rows
// never exist), zero VM-side copies, and the prep/plan pipeline runs off
// the aliased rows. The address law: the baked bases are the DEFAULT
// 512-entity/16-type profile's — this comptime cross-check pins them
// against core.zig's own constants (a different engine profile fails the
// BUILD, never silently mis-addresses).
const soa_profile_ok = blk: {
    if (@hasDecl(mosaic, "SOA_ADDR_META")) {
        if (mosaic.SOA_ADDR_META != c.ADDR_META) break :blk false;
        if (mosaic.SOA_ADDR_DENSE != c.ADDR_DENSE) break :blk false;
        if (c.META_STRIDE != 512 * 2 + 8 * 8) break :blk false;
        if (c.DENSE_TYPE_STRIDE != 512 * 64) break :blk false;
        if (c.MAX_ENT != 512) break :blk false;
    }
    break :blk true;
};
comptime {
    if (!soa_profile_ok) {
        @compileError("lila_mosaic: the module's baked SoA addresses were emitted for a different entity profile than core.zig's (re-emit the renderer with the matching profile — a binding must never mis-address the plane)");
    }
}

/// True when the linked module carries SoA bindings (the staged --render
/// tree swaps mosaic.zig for the synthesized module).
pub fn soaBound() bool {
    return @hasDecl(mosaic, "SOA_BINDS");
}

/// True when ring slot `s` is SoA-bound (the drawq leaf's per-call check
/// — the row would be redundant with the plane read; skip it).
pub fn soaSkipSlot(s: u32) bool {
    if (!soaBound()) return false;
    return soaSkipSlotInner(s);
}

fn soaSkipSlotInner(s: u32) bool {
    if (!@hasDecl(mosaic, "SOA_BINDS")) return false;
    for (mosaic.SOA_BINDS) |*b| {
        if (b.slot == s) return true;
    }
    return false;
}

/// Build the plane from the SoA bindings (the ZERO-COPY path): the bound
/// slots' rows come straight from the DENSE plane (the live entities, in
/// ascending index order — the deterministic law the drawq twin
/// reproduces when the game's per-entity draw walks the type in index
/// order); any drawq-staged rows for UNBOUND slots follow through the
/// normal staging (the bound rows come FIRST). Returns ERR_OK or a named
/// code. The read is STRICTLY read-only on c.mem — the 2 MB state hash
/// is untouched by construction (RG-T4 pins it).
pub fn buildFromSoa() i32 {
    if (!@hasDecl(mosaic, "buildFromSoa")) return ERR_NOT_BUILT;
    // the drawq-staged rows for the UNBOUND slots FIRST (the engine's
    // own phase order: draw0 fns stage their rows BEFORE the per-entity
    // draws — the alias's bound rows are the per-entity phase's
    // equivalent, so they land AFTER: the row ORDER matches the twin's
    // draw order and the float accumulation orders stay identical)
    const plane = @import("drawq_plane.zig");
    var k: u32 = 0;
    const n_slots = plane.slotCount_all();
    var s: u32 = 0;
    while (s < n_slots) : (s += 1) {
        if (soaSkipSlot(s)) continue; // the bound slot: its rows are the plane's
        const kind_byte = plane.slotKind(s);
        var ri: u32 = 0;
        const nr = plane.slotCount(s);
        while (ri < nr) : (ri += 1) {
            const row = plane.rowFullAt(s, ri);
            var sp = mosaic.PrimSpec{
                .cx = row.cx,
                .cy = row.cy,
                .cz = row.cz,
                .qx = 0,
                .qy = 0,
                .qz = 0,
                .qw = 1,
                .rgba = row.rgba,
                .token = row.token,
            };
            switch (kind_byte) {
                0 => {
                    sp.kind = .ellipsoid;
                    sp.a = row.r;
                    sp.b = row.r;
                    sp.c = row.r;
                },
                7 => {
                    sp.kind = .glow;
                    sp.a = row.r;
                    sp.b = row.r;
                    sp.c = row.r;
                },
                8 => {
                    const hl: f32 = @as(f32, @floatFromInt(row.token)) / 256.0;
                    sp.kind = .capsule;
                    sp.a = row.r;
                    sp.b = row.r;
                    sp.c = row.r;
                    sp.z0 = -hl;
                    sp.z1 = hl;
                },
                5 => {
                    sp.kind = .box;
                    sp.a = row.r;
                    sp.b = row.r;
                    sp.c = row.r;
                },
                else => return ERR_BAD_SPEC,
            }
            drawq_specs[k] = sp;
            k += 1;
        }
    }
    if (k > 0) {
        const rc = build(&drawq_specs, k);
        if (rc != ERR_OK) return rc;
    } else {
        n_prims = 0;
        built = false;
    }
    // the bound rows land AFTER the staged ones (the per-entity phase's
    // position in the row order — ascending entity index, the
    // deterministic law; RG-T4 pins the rows byte-identical to the twin)
    const n = mosaic.buildFromSoa(c.mem[0..], hot[k..mosaic.MOSAIC_MAX_PRIMS], cold[k..mosaic.MOSAIC_MAX_PRIMS]);
    if (k + n > mosaic.MOSAIC_MAX_PRIMS) return ERR_BAD_COUNT;
    n_prims = k + @as(u32, @intCast(n));
    built = true;
    return ERR_OK;
}

/// The SoA frame: buildFromSoa + the cam3 pinhole (frameFromDrawq's own
/// camera law — position from the cam3 registers, fov 90, square pixels).
pub fn frameFromSoa() i32 {
    if (!soaBound()) return ERR_NOT_BUILT;
    const rc = buildFromSoa();
    if (rc != ERR_OK) return rc;
    const camx: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_X))))) / 256.0;
    const camy: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_Y))))) / 256.0;
    const camz: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_Z))))) / 256.0;
    const w: f32 = @floatFromInt(c.game_w);
    const h: f32 = @floatFromInt(c.game_h);
    return frame(c.game_w, c.game_h, 1.0, h / w, camx, camy, camz);
}

/// The plane's own frame: the pinhole + bins from the cam3 registers —
/// zero host code. The camera law mirrors core.proj3's exactly: fov 90
/// degrees horizontal (focal = game_w/2, so ut = 1.0), square pixels
/// (vt = game_h/game_w — the vertical half-tan scaled by aspect), the
/// position from the cam3 registers (Q24.8 -> f32 by the /256 scale).
/// yaw/pitch are the draw3d pipeline's (the analytic pinhole is the
/// mosaic Camera's — position + the fixed fov law); the demo cart runs
/// yaw = pitch = 0 so both conventions agree.
///
/// CONTRACT: ERR_OK (0) or a NAMED negative code — the mark count rides
/// markCount(), exactly like the ABI host's read of frame()'s return
/// (engine.zig's `rf != ERR_OK` check is the consumer; a marks return
/// here would latch a false overflow on every healthy frame).
pub fn frameFromDrawq() i32 {
    const core = @import("core.zig");
    if (!built) return ERR_NOT_BUILT;
    const camx: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(core.rd32(core.ADDR_CAM3_X))))) / 256.0;
    const camy: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(core.rd32(core.ADDR_CAM3_Y))))) / 256.0;
    const camz: f32 = @as(f32, @floatFromInt(@as(i32, @bitCast(core.rd32(core.ADDR_CAM3_Z))))) / 256.0;
    const w: f32 = @floatFromInt(core.game_w);
    const h: f32 = @floatFromInt(core.game_h);
    if (!(w > 0 and h > 0)) return ERR_BAD_CAMERA;
    const rc = frame(core.game_w, core.game_h, 1.0, h / w, camx, camy, camz);
    return if (rc < 0) rc else ERR_OK; // marks ride markCount()
}

/// The resident rows — the GPU upload (once per scene). NULL before a
/// build. Layouts are ABI-stable (extern, size-pinned in mosaic.zig):
/// hot 16 B/prim, cold 48 B/prim.
pub fn hotPtr() ?[*]const mosaic.HotRow {
    if (!built) return null;
    return &hot;
}

pub fn coldPtr() ?[*]const mosaic.ColdRow {
    if (!built) return null;
    return &cold;
}

// ---------------- per frame: prep + plan ----------------

/// One frame's constants: validates the camera, stores it, fills prep
/// (mosaic.prepFrame) and the plan (mosaic.planFrameInto — the draw order
/// + ONE cached tile range per prim) into the statics, and counts the
/// total bin marks. Returns the MARK COUNT (>= 0 — the host sizes the
/// bins' `flat` to exactly this), or a named error. Strict float inside
/// the module; no allocation anywhere.
pub fn frame(w: u32, h: u32, ut: f32, vt: f32, camx: f32, camy: f32, camz: f32) i32 {
    if (!built) return ERR_NOT_BUILT;
    if (w == 0 or h == 0 or !(ut > 0.0) or !(vt > 0.0)) return ERR_BAD_CAMERA;
    cam = .{ .w = w, .h = h, .ut = ut, .vt = vt };
    cam_pos = .{ camx, camy, camz };
    const tab = table();
    mosaic.prepFrame(&tab, cam_pos, prep[0..n_prims]);
    mosaic.planFrameInto(&tab, prep[0..n_prims], &cam, cam_pos, order[0..n_prims], ranges[0..n_prims]);
    // count the marks (the count pass of buildBinsPlanned, totalled):
    // per-tile admission is capped at MOSAIC_MAX_LIST = MOSAIC_MAX_PRIMS
    // >= n, so the sum of range areas IS the mark count exactly.
    var total: u64 = 0;
    var i: u32 = 0;
    while (i < n_prims) : (i += 1) {
        if (ranges[i]) |r| {
            const dx: u64 = r.tx1 - r.tx0 + 1;
            const dy: u64 = r.ty1 - r.ty0 + 1;
            total += dx * dy;
        }
    }
    if (total > std.math.maxInt(u32)) return ERR_CAP; // > 4G marks: not a scene, a mistake
    marks = @intCast(total);
    frame_valid = true;
    return @bitCast(marks); // u32 marks as the non-negative i32 return
}

/// The current camera's tile grid (call after frame): counts/offsets are
/// sized ntx*nty / ntx*nty + 1.
pub fn tiles(out_ntx: *u32, out_nty: *u32) void {
    out_ntx.* = mosaic.tilesX(cam.w);
    out_nty.* = mosaic.tilesY(cam.h);
}

/// The per-frame prep rows — the GPU's per-frame constant upload (76 B per
/// prim), or the CPU's reject/skip data. NULL before frame().
pub fn prepPtr() ?[*]const mosaic.Prep {
    if (!frame_valid) return null;
    return &prep;
}

/// The frame's draw order (the plan's `order`: near-first, id-stable
/// within a bucket — the record of what the bins admit, in order). NULL
/// before frame(). n_prims u16 entries.
pub fn orderPtr() ?[*]const u16 {
    if (!frame_valid) return null;
    return &order;
}

/// The current mark count (the value frame() returned; 0 before frame()).
pub fn markCount() u32 {
    return if (frame_valid) marks else 0;
}

// ---------------- the bins (host-owned CSR, engine-filled) ----------------

/// Fill the host's CSR walk lists from the plan — the module's
/// buildBinsPlanned verbatim over host memory. The host sizes:
///   counts:  ntx*nty u16  (lila_mosaic_tiles after frame)
///   offsets: ntx*nty + 1 u32
///   flat:    marks u16     (the value frame() returned)
/// Every tile list is the frame's DRAW ORDER (near-to-far — the early-Z
/// walk), identical to what buildBinsAlloc would have produced. Returns
/// ERR_OK or a named code (ERR_CAP when flat_len < the frame's marks).
pub fn bins(
    counts: [*]u16,
    counts_len: u32,
    offsets: [*]u32,
    offsets_len: u32,
    flat: [*]u16,
    flat_len: u32,
) i32 {
    if (!frame_valid) return ERR_NO_FRAME;
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    const nt: u32 = ntx * nty;
    if (counts_len != nt) return ERR_BAD_TILES;
    if (offsets_len != nt + 1) return ERR_BAD_TILES;
    var b = mosaic.Bins{
        .counts = counts[0..counts_len],
        .offsets = offsets[0..offsets_len],
        .flat = flat[0..flat_len],
    };
    var plan = mosaic.DrawPlan{ .order = order[0..n_prims], .ranges = ranges[0..n_prims] };
    mosaic.buildBinsPlanned(&plan, &cam, &b) catch return ERR_CAP;
    return ERR_OK;
}

// ---------------- the CPU oracle render ----------------

/// Render one tile PACKED (npx*npy mosaic.Hit rows, row-major within the
/// tile) through the module's 8-LANE production loop — the oracle a GPU
/// host verifies its shader against (the lila_drawlist_expand doctrine:
/// hosts check their expansion against the engine's own math, byte for
/// byte). v76: this ran the module's SCALAR packed path until the vec
/// loop grew a packed store (renderTilePackedVec) — the v74 oracle was
/// paying 1.26x-2.96x the necessary compute per frame (bench_mosaic_abi
/// K1-vs-K3, this sandbox), streaming the 76 B prep row once per PIXEL
/// instead of once per 8 pixels. The outputs are UNCHANGED — vec is
/// bit-identical to scalar by construction (the analytic gate's packed
/// leg), and A4 cross-checks it through the ABI against the module's
/// own scalar renderTilePacked, byte for byte, every tile.
/// The tile's list is assembled from the SAME plan the bins were filled
/// from (order + ranges; same admission, same order), so oracle and feed
/// cannot disagree. Returns the row count written, or a named code.
/// out_stats (optional) receives the module's counters for profiling
/// (RESET per call — a host summing a frame must add per tile, the v75
/// lesson).
pub fn renderTile(
    tx: u32,
    ty: u32,
    out: [*]mosaic.Hit,
    cap: u32,
    out_stats: ?*mosaic.Stats,
) i32 {
    if (!built) return ERR_NOT_BUILT;
    if (!frame_valid) return ERR_NO_FRAME;
    const ntx = mosaic.tilesX(cam.w);
    const nty = mosaic.tilesY(cam.h);
    if (tx >= ntx or ty >= nty) return ERR_BAD_INDEX;
    const px0 = tx * mosaic.MOSAIC_TILE;
    const py0 = ty * mosaic.MOSAIC_TILE;
    const npx: u32 = @min(mosaic.MOSAIC_TILE, cam.w - px0);
    const npy: u32 = @min(mosaic.MOSAIC_TILE, cam.h - py0);
    const rows: u32 = npx * npy;
    if (cap < rows) return ERR_CAP;
    // assemble the tile's list from the plan — the bins' admission walk
    var n_list: u32 = 0;
    for (order[0..n_prims]) |id| {
        const r = ranges[id] orelse continue;
        if (tx >= r.tx0 and tx <= r.tx1 and ty >= r.ty0 and ty <= r.ty1) {
            list_scratch[n_list] = id;
            n_list += 1;
        }
    }
    if (out_stats) |s| s.* = .{};
    const st: ?*mosaic.Stats = out_stats;
    const tab = table();
    mosaic.renderTilePackedVec(
        &tab,
        prep[0..n_prims],
        &cam,
        tx,
        ty,
        list_scratch[0..n_list],
        out[0..rows],
        st,
    );
    return @intCast(rows);
}

// ---------------- the world-frame ray probes ----------------

/// Exact closed-form raycast against ONE prim (the camera is frame()'s —
/// the ray ORIGIN is the camera position; the dir need not be normalized,
/// t is measured in the given dir's units). Writes out_t + out_detail
/// (see lila.h for the detail codes). Returns 1 hit / 0 miss / < 0 error.
/// This is the analytic pass's unique host service: EXACT hit tests at
/// ~45 flops with no acceleration structure beyond the resident table.
pub fn trace(id: u32, dx: f32, dy: f32, dz: f32, out_t: *f32, out_detail: *u8) i32 {
    if (!built) return ERR_NOT_BUILT;
    if (!frame_valid) return ERR_NO_FRAME;
    if (id >= n_prims) return ERR_BAD_INDEX;
    const tab = table();
    if (tab.cold[id].kind == .glow) return ERR_GLOW; // emission field, not a surface
    const tr = mosaic.traceWorld(&tab, prep[0..n_prims], id, dx, dy, dz) orelse {
        out_t.* = 0.0;
        out_detail.* = 0;
        return 0;
    };
    out_t.* = tr.t;
    out_detail.* = @intFromEnum(tr.detail);
    return 1;
}

/// The world normal of that hit (outward convention) — pass back the
/// (t, detail) trace() returned. out_n receives the unit normal. The
/// gradient is ANALYTIC (no finite differences) and rotates through the
/// same prep rows the pixel loop uses — one code path. Returns 0 / < 0.
pub fn normal(id: u32, dx: f32, dy: f32, dz: f32, t: f32, detail: u8, out_n: *[3]f32) i32 {
    if (!built) return ERR_NOT_BUILT;
    if (!frame_valid) return ERR_NO_FRAME;
    if (id >= n_prims) return ERR_BAD_INDEX;
    if (detail > 10) return ERR_BAD_DETAIL;
    if (table().cold[id].kind == .glow) return ERR_GLOW; // no surface, no normal
    const tr = mosaic.TracePub{ .t = t, .detail = @enumFromInt(detail) };
    const tab = table();
    out_n.* = mosaic.normalWorld(&tab, prep[0..n_prims], id, dx, dy, dz, tr);
    return 0;
}

// ---------------- the module re-exports the skins share ----------------

pub const MOSAIC_MAX_PRIMS = mosaic.MOSAIC_MAX_PRIMS;
pub const MOSAIC_MAX_LIST = mosaic.MOSAIC_MAX_LIST;
pub const MOSAIC_TILE = mosaic.MOSAIC_TILE;
pub const MOSAIC_S_NEAR = mosaic.MOSAIC_S_NEAR;
pub const MOSAIC_S_FAR = mosaic.MOSAIC_S_FAR;

// ---------------- in-module pins (the skins are pinned by their tiers) ----
//
// The FULL differential (bridge vs direct module calls, byte parity over
// every tier of output) lives in test_mosaic_abi.zig — the ABI gate. These
// in-module tests pin the two properties that are THIS file's alone: the
// error-name table and the reset law.

test "error names round-trip, unknown is -1" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqual(@as(i32, 2), errorName(ERR_OK, &buf));
    try std.testing.expectEqualStrings("ok", buf[0..2]);
    try std.testing.expectEqual(@as(i32, 9), errorName(ERR_NOT_BUILT, &buf));
    try std.testing.expectEqualStrings("not-built", buf[0..9]);
    try std.testing.expectEqual(@as(i32, -1), errorName(42, &buf));
    // cap discipline: truncated + always NUL-terminated
    var tiny: [5]u8 = undefined;
    _ = errorName(ERR_BAD_CAMERA, &tiny);
    try std.testing.expectEqualStrings("bad-", tiny[0..4]);
    try std.testing.expectEqual(@as(u8, 0), tiny[4]);
}

test "reset clears the plane; build of a legal spec packs" {
    reset();
    try std.testing.expectEqual(@as(u32, 0), count());
    try std.testing.expectEqual(@as(?[*]const mosaic.HotRow, null), hotPtr());
    // a floor sphere at 10 m — the G2 geometry, hand-checkable
    const specs = [_]mosaic.PrimSpec{.{
        .cx = 0,
        .cy = 0,
        .cz = 10,
        .kind = .ellipsoid,
        .a = 1,
        .b = 1,
        .c = 1,
    }};
    try std.testing.expectEqual(ERR_OK, build(&specs, specs.len));
    try std.testing.expectEqual(@as(u32, 1), count());
    const hp = hotPtr().?;
    try std.testing.expectEqual(@as(f32, 10.0), hp[0].cz);
    try std.testing.expectEqual(@as(f32, 1.0), hp[0].rb); // max(a,b,c): the v71.1 tight bound
    // frame -> the sphere spans the screen center at 320x180
    const m = frame(320, 180, 1.0, 1.0, 0, 0, 0);
    try std.testing.expect(m > 0);
    try std.testing.expect(prepPtr() != null);
    var t: f32 = 0;
    var d: u8 = 0;
    try std.testing.expectEqual(@as(i32, 1), trace(0, 0, 0, 1, &t, &d));
    try std.testing.expectEqual(@as(f32, 9.0), t); // entry at cz - r
    var n3: [3]f32 = undefined;
    try std.testing.expectEqual(@as(i32, 0), normal(0, 0, 0, 1, t, d, &n3));
    try std.testing.expectEqual(@as(f32, 0.0), n3[0]);
    try std.testing.expectEqual(@as(f32, 0.0), n3[1]);
    try std.testing.expectEqual(@as(f32, -1.0), n3[2]);
    // reset wipes it all
    reset();
    try std.testing.expectEqual(@as(u32, 0), count());
    try std.testing.expectEqual(@as(i32, ERR_NOT_BUILT), trace(0, 0, 0, 1, &t, &d));
}

test "bad specs are loud and name their row" {
    reset();
    // row 0 legal, row 1: elliptical capsule (a != b) — BadSpec
    const specs = [_]mosaic.PrimSpec{
        .{ .cz = 10, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 },
        .{ .cz = 5, .kind = .capsule, .a = 0.5, .b = 0.7, .z0 = -1, .z1 = 1 },
    };
    try std.testing.expectEqual(ERR_BAD_SPEC, build(&specs, specs.len));
    try std.testing.expectEqual(@as(i32, 1), badRow());
    try std.testing.expectEqual(@as(u32, 0), count()); // not built on failure
    // count over the cap — rejected before any row is read
    var big: [mosaic.MOSAIC_MAX_PRIMS + 1]mosaic.PrimSpec = undefined;
    try std.testing.expectEqual(ERR_BAD_COUNT, build(&big, mosaic.MOSAIC_MAX_PRIMS + 1));
}

comptime {
    // the module's sizes this bridge's statics depend on — a silent change
    // here would silently change the plane's footprint (the plan ledger:
    // 2 B order + 20 B range per prim)
    if (@sizeOf(?mosaic.TileRange) != 20) @compileError("?TileRange must be 20 bytes");
}
