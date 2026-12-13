//! ============================================================================
//! pak.zig — v49 THE PACK PLANE (P26.1): .lilapak region manifests +
//! FGM1's runtime consumer
//! ============================================================================
//!
//! THE RUNG THIS MODULE CLOSES: until v49 the forge's only shippable
//! artifacts were TWO LOOSE FILES (game.forgepack + game.lilamanifest)
//! and the only FGM1 readers were the Unity/Unreal importers — every
//! host re-implementing the section walk, nothing verifying integrity at
//! load. The .lilapak (compiler/src/forge/pak.rs builds it; the LPAK1
//! layout is documented there) seals the manifest + every section into
//! ONE digest-locked container, and THIS module is its runtime consumer:
//! verify, then serve — the wgpu host and the editor ask the ENGINE and
//! never parse a byte.
//!
//! THE DOCTRINE (the plane rules, inherited from asset.zig/texmap.zig):
//!   * OUTSIDE c.mem — static, never hashed, never snapshotted, never on
//!     the wire. stateHash cannot see it; content is a load-time
//!     constant, not timeline state.
//!   * POINTER-OVERLAY (the v23 doctrine): the engine never copies the
//!     pack — `lila_pak_load` borrows the HOST's buffer, verifies every
//!     digest, and serves ZERO-COPY views into it. The buffer must be
//!     16-byte aligned (malloc'd blocks and mapped files qualify — the
//!     served u32/struct views are aligned casts) and stay valid until
//!     lila_pak_clear / the next load / the next cart init.
//!   * LOUD AT THE DOOR: every lie fires a NAMED code
//!     (lila_pak_error_name) — a failed load installs NOTHING (there is
//!     no half-verified pak).
//!   * RESET ON CART LOAD (the texmap rule): the pak's manifest pins a
//!     libyte sha256; a new cart invalidates the pairing, so the loader
//!     clears the plane on every load. Installs belong AFTER lila_init,
//!     BEFORE the first frame — the tables contract.
//!
//! THE LOCK CHAIN, verified at load, in order (shallow first — a tamper
//! that fails a shallow layer never reaches the deep checks, and the
//! negtest constructs corruptions that PASS the shallow layers so the
//! deep fires are the ones proven):
//!   header (magic/version/flags/toc_off)
//!     -> TOC extent fits, region count within cap
//!       -> toc_sha256 (header) over the TOC bytes
//!         -> per region: 16-alignment, bounds (checked-add), overlap
//!           -> per region: sha256 over the payload bytes
//!             -> MESH regions: the FGM1 contract below
//!               -> RIG1 regions: the RIG1 contract below (v63 — the
//!                 typed rig views; the pairing law joins them to the
//!                 MESH table BY TAG INDEX, so the RIG1 pass runs after
//!                 the whole MESH table is built)
//!
//! THE FGM1 CONTRACT (the runtime half of mesh.rs::emit — the writer's
//! layout, the reader's loud validation; all extent math in u64 so a
//! hostile count cannot wrap on wasm32's 32-bit usize):
//!   "FGM1", u32 n_verts, u32 n_tris, f32 bb_min[3], f32 bb_extent[3],
//!   n_verts x 12B packed rows (i16x3 pos + i8x2 octa normal + u16x2 uv),
//!   n_tris x 3 u32 indices (meshlet-grouped), u32 n_meshlets,
//!   n_meshlets x 32B rows (tri_first, tri_count, vert_first, vert_count,
//!   center f32[3], radius f32), u32 n_lods,
//!   per LOD: u32 n_ids, ids x u32, max_error f32, center f32[3], radius.
//! The 32B meshlet row IS `MeshletView` byte-for-byte (extern struct,
//! no padding) — the table serves zero-copy. The LOD rows are
//! variable-length, so they repack into fixed `LodView` rows + a flat id
//! arena (static, capped, loud; ids appended in FILE order — the
//! ladder's cluster composition is the forge's merge order).
//! Validated: empty, non-finite bbox, index >= n_verts, meshlet ranges
//! out of bounds, meshlet TRI ranges must tile [0, n_tris) exactly and
//! VERT ranges [0, n_verts) exactly (the writer partitions the streams —
//! a gap or overlap is a tamper signature), non-finite meshlet bounds,
//! LOD ids out of range or duplicated, non-finite LOD bounds, and the
//! whole extent must land EXACTLY on the region end (a trailing byte is
//! a lie). The DEQUANTIZATION recipe (pos = bb_min + q/32767 * bb_extent,
//! octahedral i8x2 normals, u16 UVs) stays a HOST concern — presentation
//! is the host's business (the manifest doctrine); the engine serves
//! verified bytes + the bbox, and the probes prove the recipe replicable.
//!
//! THE RIG1 CONTRACT (v63 — the runtime half of mesh.rs::emit_rig; the
//! "decoded views for non-MESH sections" backlog item closed): a skinned
//! import rides TWO regions at the SAME TAG INDEX — MESH#i (the bind-pose
//! FGM1 above) + RIG1#i (the rig; forge/mod.rs pushes both with the mesh's
//! own ordinal). Until v63 the engine parsed MESH regions only and RIG1
//! rode as a sealed region served RAW (lila_pak_region/_ptr — hosts
//! hand-decoded it; the Unity importer's DecodeRig was the reference).
//! NOW the engine parses RIG1 at load exactly like the FGM1 half and
//! serves TYPED VIEWS zero-copy into the borrowed buffer:
//!   "RIG1", u32 joint_count, u32 vert_count, then the chassis —
//!   joint_count x (i32 parent, 16 f32 IBM column-major, 3 f32 rest-tr,
//!   4 f32 rest-rq xyzw) — then vert_count x 12B influence rows
//!   (4 u8 joint slots + 4 u16 Q0.8-of-256 weight cells).
//! Validated, shallow first: magic; joint_count in 1..=256 (the u8 slot
//! space is a FORMAT law, not a profile); THE PAIRING LAW (RIG1#t
//! completes exactly one MESH#t — an unpaired rig, a duplicated RIG1
//! index, or an ambiguous duplicated MESH index all fire); the extent
//! must land EXACTLY on the region end (a trailing byte is a lie);
//! THE CROSS-SECTION LAW (vert_count == the paired MESH's own n_verts);
//! parents in [-1, joint_count) and PARENTS-FIRST (parent slot < child
//! slot — the writer's reorder law); every chassis cell finite; every
//! influence joint slot < joint_count; every influence row summing to 256
//! EXACT (the quant law — quant_weights_q8 on the writer's side). The
//! WEIGHTS->TRANSFORMS decode stays a HOST concern (the manifest
//! doctrine): the engine serves verified views, and the host skins.
//! A static-only pak keeps its exact pre-v63 behavior (rig_count == 0;
//! every mesh reads rig == -1 — the mixed-file law's runtime face: a
//! skinless mesh in a rigged world is the prop beside the rigs).

const std = @import("std");
const c = @import("core.zig");

// ---------------- caps (static, loud when exceeded) ----------------

pub const MAX_REGIONS: u32 = 256;
pub const MAX_MESHES: u32 = 64;
pub const MAX_MESHLETS: u32 = 8192;
pub const MAX_LOD_ROWS: u32 = 1024;
pub const MAX_LOD_IDS: u32 = 8192;
/// v63: the RIG1 joint cap is a FORMAT law — the influence rows address
/// joints by u8 slot, so the slot space itself bounds joint_count at 256
/// (the importer's own ">256 joints" fire is the same law at its door).
pub const MAX_RIG_JOINTS: u32 = 256;

// ---------------- error codes (the loud contract, by name) ----------------

pub const ERR_NOT_LOADED: i32 = -1;
pub const ERR_BAD_MAGIC: i32 = -2;
pub const ERR_VERSION: i32 = -3;
pub const ERR_TRUNCATED: i32 = -4;
pub const ERR_REGION_CAP: i32 = -5;
pub const ERR_TOC_DIGEST: i32 = -6;
pub const ERR_REGION_BOUNDS: i32 = -7;
pub const ERR_REGION_DIGEST: i32 = -8;
pub const ERR_REGION_OVERLAP: i32 = -9;
pub const ERR_REGION_ALIGN: i32 = -10;
pub const ERR_FGM1_MAGIC: i32 = -11;
pub const ERR_FGM1_TRUNCATED: i32 = -12;
pub const ERR_FGM1_EMPTY: i32 = -13;
pub const ERR_FGM1_BBOX: i32 = -14;
pub const ERR_FGM1_INDEX: i32 = -15;
pub const ERR_FGM1_ML_RANGE: i32 = -16;
pub const ERR_FGM1_ML_TRI_TILE: i32 = -17;
pub const ERR_FGM1_ML_VERT_TILE: i32 = -18;
pub const ERR_FGM1_ML_BOUND: i32 = -19;
pub const ERR_FGM1_LOD_ID: i32 = -20;
pub const ERR_FGM1_LOD_UNIQUE: i32 = -21;
pub const ERR_FGM1_LOD_BOUND: i32 = -22;
pub const ERR_MESH_CAP: i32 = -23;
pub const ERR_MESHLET_CAP: i32 = -24;
pub const ERR_LOD_CAP: i32 = -25;
pub const ERR_LOD_ID_CAP: i32 = -26;
pub const ERR_BUFFER_ALIGN: i32 = -27;
// ---- v63: the RIG1 contract (the typed rig views) ----
pub const ERR_RIG1_MAGIC: i32 = -28;
pub const ERR_RIG1_TRUNCATED: i32 = -29;
pub const ERR_RIG1_JOINTS: i32 = -30;
pub const ERR_RIG1_PAIR: i32 = -31;
pub const ERR_RIG1_CROSS: i32 = -32;
pub const ERR_RIG1_PARENT: i32 = -33;
pub const ERR_RIG1_JOINT_RANGE: i32 = -34;
pub const ERR_RIG1_WEIGHT_SUM: i32 = -35;
pub const ERR_RIG1_NONFINITE: i32 = -36;

const ERR_NAMES = [_][]const u8{
    "pak: not loaded", // -1
    "pak: bad magic (not LPAK)", // -2
    "pak: unsupported version/flags/layout", // -3
    "pak: truncated header or TOC", // -4
    "pak: region count exceeds the manifest cap (256)", // -5
    "pak: TOC digest mismatch (tampered region manifest)", // -6
    "pak: region out of bounds (offset+len past the pack)", // -7
    "pak: region digest mismatch (tampered payload)", // -8
    "pak: regions overlap (the builder never emits overlaps)", // -9
    "pak: region offset not 16-byte aligned", // -10
    "pak: FGM1 bad magic", // -11
    "pak: FGM1 truncated (length arithmetic lies)", // -12
    "pak: FGM1 empty (no verts or no tris)", // -13
    "pak: FGM1 non-finite bbox", // -14
    "pak: FGM1 index out of range", // -15
    "pak: FGM1 meshlet range out of bounds", // -16
    "pak: FGM1 meshlet tri ranges do not tile the index stream", // -17
    "pak: FGM1 meshlet vert ranges do not tile the vertex buffer", // -18
    "pak: FGM1 non-finite meshlet bound", // -19
    "pak: FGM1 LOD id out of range", // -20
    "pak: FGM1 LOD ids not unique within the level", // -21
    "pak: FGM1 non-finite LOD bound", // -22
    "pak: mesh table exceeds the runtime cap (64)", // -23
    "pak: meshlet table exceeds the runtime cap (8192)", // -24
    "pak: LOD table exceeds the runtime cap (1024)", // -25
    "pak: LOD id list exceeds the runtime cap (8192)", // -26
    "pak: buffer not 16-byte aligned (malloc'd blocks qualify)", // -27
    "pak: RIG1 bad magic", // -28
    "pak: RIG1 truncated (length arithmetic lies)", // -29
    "pak: RIG1 joint count out of range (0 or past the 256-slot u8 space)", // -30
    "pak: RIG1/MESH pairing violated (RIG1#i completes exactly one MESH#i)", // -31
    "pak: RIG1 vert count != the paired MESH's (the cross-section law)", // -32
    "pak: RIG1 parent out of range or not parents-first", // -33
    "pak: RIG1 influence joint slot out of range", // -34
    "pak: RIG1 influence row does not sum to 256 (the quant law)", // -35
    "pak: RIG1 non-finite IBM or rest TR/RQ cell", // -36
};

/// Copy the named text for a code into out (NUL-terminated, at most
/// cap-1 bytes); returns the full length or -1 for an unknown code.
pub fn errorName(code: i32, out: []u8) i32 {
    if (code > -1 or code < -@as(i32, @intCast(ERR_NAMES.len))) return -1;
    const name = ERR_NAMES[@intCast(-code - 1)];
    if (out.len == 0) return @intCast(name.len);
    const n = @min(name.len, out.len - 1);
    @memcpy(out[0..n], name[0..n]);
    out[n] = 0;
    return @intCast(name.len);
}

// ---------------- the view types (host ABI) ----------------

/// The FGM1 meshlet row, byte-for-byte (extern struct, no padding — the
/// zero-copy table IS the region's bytes at a 4-aligned offset).
pub const MeshletView = extern struct {
    tri_first: u32,
    tri_count: u32,
    vert_first: u32,
    vert_count: u32,
    center: [3]f32,
    radius: f32,
};

/// One LOD level, repacked from the variable-length FGM1 row at load.
/// `first_id` indexes the mesh's flat id list (`lila_pak_mesh_lod_ids`).
/// 28 bytes: (u32, u32, f32, f32[3], f32) — naturally aligned, no pad.
pub const LodView = extern struct {
    first_id: u32,
    n_ids: u32,
    max_error: f32,
    center: [3]f32,
    radius: f32,
};

/// v63: one RIG1 influence row, byte-for-byte (extern struct — the
/// zero-copy table IS the region's bytes). Row i pairs with MESH vert i
/// of the rig's paired mesh: 4 u8 joint slots (the parents-first slot
/// space) + 4 u16 Q0.8-of-256 weight cells; every row sums to 256 EXACT
/// (validated at load — the quant law, the writer's quant_weights_q8).
pub const RigInfluence = extern struct {
    joints: [4]u8,
    weights: [4]u16,
};

comptime {
    if (@sizeOf(MeshletView) != 32) @compileError("MeshletView must be 32 bytes (FGM1 row identity)");
    if (@sizeOf(LodView) != 28) @compileError("LodView must be 28 bytes (host ABI)");
    if (@sizeOf(RigInfluence) != 12) @compileError("RigInfluence must be 12 bytes (RIG1 row identity)");
}

// ---------------- the plane (static, outside c.mem) ----------------

const Region = struct {
    tag: [4]u8,
    index: u32,
    off: u32,
    len: u32,
};

const MeshRec = struct {
    region: u32,
    /// the TAG INDEX this MESH region rides (== its LMAN meshes[i]
    /// binding; v63: the RIG1 pairing joins BY THIS, never by position —
    /// a crafted TOC may list regions out of tag order)
    tag_index: u32,
    n_verts: u32,
    n_tris: u32,
    verts: [*]const u8,
    indices: [*]const u32,
    meshlets: [*]const MeshletView,
    n_meshlets: u32,
    /// this mesh's rows in the global lod_rows arena
    lod_first: u32,
    n_lods: u32,
    /// this mesh's id list starts here in the global lod_ids arena
    lod_id_first: u32,
    bb_min: [3]f32,
    bb_extent: [3]f32,
    /// v63: the rig ordinal completing this mesh (-1 = STATIC — the
    /// mixed-file law's runtime face; set when the RIG1 pass lands its
    /// rig, and the duplicate-RIG1-index detector rides the same field)
    rig: i32,
};

/// v63: one parsed + validated RIG1 region (all views zero-copy into
/// the borrowed buffer — the plane doctrine; nothing is copied or
/// repacked, the whole section is fixed-layout).
const RigRec = struct {
    region: u32,
    /// the paired mesh's ORDINAL in the mesh table (the join the host
    /// wants both ways; the pairing itself is by tag index)
    mesh: u32,
    /// the TAG INDEX this rig rides (== the paired MESH's — the law)
    tag_index: u32,
    joint_count: u32,
    /// == the paired mesh's n_verts (the cross-section law, re-served)
    vert_count: u32,
    /// joint_count rows, i32; -1 = no parent in this skin; PARENTS-FIRST
    parents: [*]const i32,
    /// joint_count x 16 f32, column-major (the LILA m4 order AND
    /// Unity's Matrix4x4 — no transpose anywhere)
    ibms: [*]const f32,
    /// joint_count x 3 f32 (the rest translation)
    rest_tr: [*]const f32,
    /// joint_count x 4 f32, xyzw (the glTF order IS Unity's)
    rest_rq: [*]const f32,
    /// vert_count rows of 12 B (row i pairs with MESH vert i)
    jw: [*]const RigInfluence,
};

var pak_ptr: ?[*]const u8 = null;
var regions: [MAX_REGIONS]Region = undefined;
var n_regions: u32 = 0;
var meshes: [MAX_MESHES]MeshRec = undefined;
var n_meshes: u32 = 0;
var lod_rows: [MAX_LOD_ROWS]LodView = undefined;
var n_lod_rows: u32 = 0;
var lod_ids: [MAX_LOD_IDS]u32 = undefined;
var n_lod_ids: u32 = 0;
/// v63: the rig table — bounded by the pairing law itself (each rig
/// consumes a DISTINCT mesh tag index, and meshes are capped at 64),
/// with a defensive fire should that proof ever slip.
var rigs: [MAX_MESHES]RigRec = undefined;
var n_rigs: u32 = 0;

/// sort scratch for the tiling checks (first,count) pairs
var tile_scratch: [MAX_MESHLETS][2]u32 = undefined;
/// sort scratch for the LOD uniqueness check
var id_scratch: [MAX_LOD_IDS]u32 = undefined;

/// Loader hook: every cart load clears the plane (the texmap rule — the
/// pak's manifest pins the PREVIOUS cart's libyte sha256; ids and views
/// are meaningless across loads). Called from loader.loadInner.
pub fn reset() void {
    pak_ptr = null;
    n_regions = 0;
    n_meshes = 0;
    n_lod_rows = 0;
    n_lod_ids = 0;
    n_rigs = 0;
}

fn u32at(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}
fn f32at(bytes: []const u8, off: usize) f32 {
    return @as(f32, @bitCast(u32at(bytes, off)));
}
fn finite3(bytes: []const u8, off: usize) bool {
    var v: [3]f32 = undefined;
    for (0..3) |k| v[k] = f32at(bytes, off + k * 4);
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]);
}

// ---------------- the load: verify, then serve ----------------

/// Verify + install a .lilapak (zero-copy — the buffer is BORROWED, the
/// pointer-overlay doctrine). Returns the region count, or a negative
/// named code (lila_pak_error_name). A failed load installs NOTHING.
pub fn load(bytes: []const u8) i32 {
    reset();
    // the pointer contract: views are u32/extern-struct casts into the
    // host's buffer, so the buffer itself must be 16-aligned (malloc'd
    // blocks and mapped files qualify; a byte-offset slice may not).
    if (@intFromPtr(bytes.ptr) % 16 != 0) return ERR_BUFFER_ALIGN;

    // ---- header ----
    if (bytes.len < 48) return ERR_TRUNCATED;
    if (!std.mem.eql(u8, bytes[0..4], "LPAK")) return ERR_BAD_MAGIC;
    const version = std.mem.readInt(u16, bytes[4..6], .little);
    const flags = std.mem.readInt(u16, bytes[6..8], .little);
    if (version != 1 or flags != 0) return ERR_VERSION;
    const toc_off = u32at(bytes, 12);
    if (toc_off != 48) return ERR_VERSION; // v1 layout is fixed
    const n = u32at(bytes, 8);
    if (n == 0) return ERR_REGION_CAP; // LMAN always rides: a pak has >= 1
    if (n > MAX_REGIONS) return ERR_REGION_CAP;
    const toc_len: u64 = @as(u64, n) * 48;
    if (@as(u64, toc_off) + toc_len > bytes.len) return ERR_TRUNCATED;
    if (bytes.len > std.math.maxInt(u32)) return ERR_REGION_BOUNDS; // offsets are u32

    // ---- the TOC digest (locks offsets/lens/digests) ----
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[toc_off..][0..@intCast(toc_len)], &digest, .{});
    if (!std.mem.eql(u8, &digest, bytes[16..48])) return ERR_TOC_DIGEST;

    // ---- region extent checks (bounds, alignment, overlap) ----
    // overlap: O(n^2) on <= 256 rows — cheap, and the builder never emits
    // one, so a hit is a tamper signature.
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const e = toc_off + @as(usize, i) * 48;
        const off = u32at(bytes, e + 8);
        const len = u32at(bytes, e + 12);
        if (off % 16 != 0) return ERR_REGION_ALIGN;
        const end = @as(u64, off) + @as(u64, len);
        if (end > bytes.len) return ERR_REGION_BOUNDS;
        var j: u32 = 0;
        while (j < i) : (j += 1) {
            const eo = regions[j].off;
            const el = regions[j].len;
            const disjoint = end <= @as(u64, eo) or @as(u64, eo + el) <= off;
            if (!disjoint) return ERR_REGION_OVERLAP;
        }
        regions[i] = .{
            .tag = .{ bytes[e], bytes[e + 1], bytes[e + 2], bytes[e + 3] },
            .index = u32at(bytes, e + 4),
            .off = off,
            .len = len,
        };
    }

    // ---- per-region sha256 (the payload lock) ----
    i = 0;
    while (i < n) : (i += 1) {
        const r = regions[i];
        std.crypto.hash.sha2.Sha256.hash(bytes[r.off..][0..r.len], &digest, .{});
        const e = toc_off + @as(usize, i) * 48;
        if (!std.mem.eql(u8, &digest, bytes[e + 16 ..][0..32])) return ERR_REGION_DIGEST;
    }

    // ---- MESH regions: the FGM1 contract ----
    i = 0;
    while (i < n) : (i += 1) {
        const r = regions[i];
        if (!std.mem.eql(u8, &r.tag, "MESH")) continue;
        if (n_meshes >= MAX_MESHES) return ERR_MESH_CAP;
        const rc = loadMesh(bytes, i);
        if (rc != 0) return rc;
    }

    // ---- RIG1 regions: the typed rig views (v63) ----
    // AFTER the whole MESH table is built — the pairing joins BY TAG
    // INDEX (the law), so it needs every MESH region parsed first and is
    // robust to a crafted TOC that lists regions out of tag order.
    i = 0;
    while (i < n) : (i += 1) {
        const r = regions[i];
        if (!std.mem.eql(u8, &r.tag, "RIG1")) continue;
        // the pairing law bounds the table (one rig per DISTINCT mesh tag
        // index, meshes capped at 64); the guard is insurance should that
        // proof ever slip — it cannot fire on a lawful pak
        if (n_rigs >= MAX_MESHES) return ERR_RIG1_PAIR;
        const rc = loadRig(bytes, i);
        if (rc != 0) return rc;
    }

    // ---- commit ----
    pak_ptr = bytes.ptr;
    n_regions = n;
    return @intCast(n);
}

/// Parse + validate one MESH region into `meshes[n_meshes]` (the caller
/// checked the cap). Returns 0 or a negative FGM1 code. All extent math
/// in u64: a hostile count must not wrap on wasm32's 32-bit usize.
fn loadMesh(bytes: []const u8, region_i: u32) i32 {
    const r = regions[region_i];
    const f = bytes[r.off..][0..r.len];
    if (f.len < 36) return ERR_FGM1_TRUNCATED;
    if (!std.mem.eql(u8, f[0..4], "FGM1")) return ERR_FGM1_MAGIC;
    const nv = u32at(f, 4);
    const nt = u32at(f, 8);
    if (nv == 0 or nt == 0) return ERR_FGM1_EMPTY;
    if (!finite3(f, 12)) return ERR_FGM1_BBOX; // bb_min
    if (!finite3(f, 24)) return ERR_FGM1_BBOX; // bb_extent
    var extent: [3]f32 = undefined;
    for (0..3) |k| extent[k] = f32at(f, 24 + k * 4);
    if (extent[0] <= 0 or extent[1] <= 0 or extent[2] <= 0) return ERR_FGM1_BBOX;

    // ---- extents (u64 arithmetic; must land EXACTLY on the region end) ----
    const verts_off: u64 = 36;
    const idx_off: u64 = verts_off + @as(u64, nv) * 12;
    const ml_off: u64 = idx_off + @as(u64, nt) * 12;
    if (ml_off + 4 > f.len) return ERR_FGM1_TRUNCATED;
    const nml = u32at(f, @intCast(ml_off));
    if (nml == 0) return ERR_FGM1_EMPTY; // the forge always meshlets >= 1
    if (nml > MAX_MESHLETS) return ERR_MESHLET_CAP;
    const ml_tbl: u64 = ml_off + 4;
    const lod_off: u64 = ml_tbl + @as(u64, nml) * 32;
    if (lod_off + 4 > f.len) return ERR_FGM1_TRUNCATED;
    const nlod = u32at(f, @intCast(lod_off));

    // ---- the meshlet table (zero-copy: the 32B row IS MeshletView) ----
    // (usize cast: the extent math is u64 so hostile counts cannot wrap on
    // wasm32's 32-bit usize; by HERE every offset is bounds-proven < f.len,
    // which the load door capped at u32 — the cast cannot truncate a lie)
    const mlp: [*]const MeshletView = @ptrCast(@alignCast(f.ptr + @as(usize, @intCast(ml_tbl))));

    // ranges in bounds + finite bounds
    var ml: u32 = 0;
    while (ml < nml) : (ml += 1) {
        const v = mlp[ml];
        if (@as(u64, v.tri_first) + v.tri_count > nt) return ERR_FGM1_ML_RANGE;
        if (@as(u64, v.vert_first) + v.vert_count > nv) return ERR_FGM1_ML_RANGE;
        if (!std.math.isFinite(v.center[0]) or !std.math.isFinite(v.center[1]) or
            !std.math.isFinite(v.center[2]) or !std.math.isFinite(v.radius))
            return ERR_FGM1_ML_BOUND;
        if (v.radius < 0) return ERR_FGM1_ML_BOUND;
        tile_scratch[ml] = .{ v.tri_first, v.tri_count };
    }

    // tri tiling: sort (first,count) pairs, must cover [0, nt) exactly
    std.mem.sort([2]u32, tile_scratch[0..nml], {}, struct {
        fn lt(_: void, a: [2]u32, b: [2]u32) bool {
            return a[0] < b[0];
        }
    }.lt);
    var acc: u64 = 0;
    ml = 0;
    while (ml < nml) : (ml += 1) {
        if (tile_scratch[ml][0] != acc) return ERR_FGM1_ML_TRI_TILE;
        acc += tile_scratch[ml][1];
    }
    if (acc != nt) return ERR_FGM1_ML_TRI_TILE;

    // vert tiling: same walk over (vert_first, vert_count)
    ml = 0;
    while (ml < nml) : (ml += 1) tile_scratch[ml] = .{ mlp[ml].vert_first, mlp[ml].vert_count };
    std.mem.sort([2]u32, tile_scratch[0..nml], {}, struct {
        fn lt(_: void, a: [2]u32, b: [2]u32) bool {
            return a[0] < b[0];
        }
    }.lt);
    acc = 0;
    ml = 0;
    while (ml < nml) : (ml += 1) {
        if (tile_scratch[ml][0] != acc) return ERR_FGM1_ML_VERT_TILE;
        acc += tile_scratch[ml][1];
    }
    if (acc != nv) return ERR_FGM1_ML_VERT_TILE;

    // ---- indices: every index < n_verts (the lie a tamper carries) ----
    const idxp: usize = @intCast(idx_off);
    var t: u32 = 0;
    while (t < nt * 3) : (t += 1) {
        if (u32at(f, idxp + @as(usize, t) * 4) >= nv) return ERR_FGM1_INDEX;
    }
    const indices: [*]const u32 = @ptrCast(@alignCast(f.ptr + @as(usize, @intCast(idx_off))));

    // ---- the LOD ladder: validate + repack into the static arenas ----
    const lod_first = n_lod_rows;
    const lod_id_first = n_lod_ids;
    if (n_lod_rows + nlod > MAX_LOD_ROWS) return ERR_LOD_CAP;
    var q: u64 = lod_off + 4;
    var lod: u32 = 0;
    while (lod < nlod) : (lod += 1) {
        if (q + 4 > f.len) return ERR_FGM1_TRUNCATED;
        const nids = u32at(f, @intCast(q));
        const ids_off: u64 = q + 4;
        const row_end: u64 = ids_off + @as(u64, nids) * 4 + 4 + 12 + 4;
        if (row_end > f.len) return ERR_FGM1_TRUNCATED;
        if (n_lod_ids + nids > MAX_LOD_IDS) return ERR_LOD_ID_CAP;
        // ids valid + unique within the level (sort a copy, adjacent check)
        const dst = id_scratch[n_lod_ids..][0..nids];
        var k: u32 = 0;
        while (k < nids) : (k += 1) {
            const id = u32at(f, @intCast(ids_off + @as(u64, k) * 4));
            if (id >= nml) return ERR_FGM1_LOD_ID;
            dst[k] = id;
        }
        std.mem.sort(u32, dst, {}, std.sort.asc(u32));
        k = 1;
        while (k < nids) : (k += 1) {
            if (dst[k] == dst[k - 1]) return ERR_FGM1_LOD_UNIQUE;
        }
        const err_off: u64 = ids_off + @as(u64, nids) * 4;
        const max_error = f32at(f, @intCast(err_off));
        const c0 = f32at(f, @intCast(err_off + 4));
        const c1 = f32at(f, @intCast(err_off + 8));
        const c2 = f32at(f, @intCast(err_off + 12));
        const radius = f32at(f, @intCast(err_off + 16));
        if (!std.math.isFinite(max_error) or max_error < 0 or
            !std.math.isFinite(c0) or !std.math.isFinite(c1) or
            !std.math.isFinite(c2) or !std.math.isFinite(radius) or radius < 0)
            return ERR_FGM1_LOD_BOUND;
        lod_rows[n_lod_rows] = .{
            .first_id = n_lod_ids - lod_id_first, // relative to THIS mesh's list
            .n_ids = nids,
            .max_error = max_error,
            .center = .{ c0, c1, c2 },
            .radius = radius,
        };
        n_lod_rows += 1;
        // append the ids in FILE ORDER (not sorted) — the ladder's
        // cluster composition is the forge's merge order, preserved
        k = 0;
        while (k < nids) : (k += 1) {
            lod_ids[n_lod_ids] = u32at(f, @intCast(ids_off + @as(u64, k) * 4));
            n_lod_ids += 1;
        }
        q = row_end;
    }
    if (q != f.len) return ERR_FGM1_TRUNCATED; // a trailing byte is a lie

    // ---- register ----
    meshes[n_meshes] = .{
        .region = region_i,
        .tag_index = r.index,
        .n_verts = nv,
        .n_tris = nt,
        .verts = f.ptr + @as(usize, @intCast(verts_off)),
        .indices = indices,
        .meshlets = mlp,
        .n_meshlets = nml,
        .lod_first = lod_first,
        .n_lods = nlod,
        .lod_id_first = lod_id_first,
        .bb_min = .{ f32at(f, 12), f32at(f, 16), f32at(f, 20) },
        .bb_extent = extent,
        .rig = -1, // v63: STATIC until the RIG1 pass lands its rig
    };
    n_meshes += 1;
    return 0;
}

/// v63: parse + validate one RIG1 region into `rigs[n_rigs]` (the caller
/// checked the cap). The READER's half of the RIG1 contract (mesh.rs::
/// emit_rig is the writer's), checked shallow first — a coherent lie that
/// passes the digest layers still dies at the named deep check. Returns 0
/// or a negative RIG1 code. All extent math in u64 (the wasm32 doctrine).
fn loadRig(bytes: []const u8, region_i: u32) i32 {
    const r = regions[region_i];
    const f = bytes[r.off..][0..r.len];
    if (f.len < 12) return ERR_RIG1_TRUNCATED;
    if (!std.mem.eql(u8, f[0..4], "RIG1")) return ERR_RIG1_MAGIC;
    const jc = u32at(f, 4);
    const vc = u32at(f, 8);
    if (jc == 0 or jc > MAX_RIG_JOINTS) return ERR_RIG1_JOINTS;

    // ---- THE PAIRING LAW: RIG1#t completes exactly one MESH#t ----
    // (join BY TAG INDEX — never by TOC position; the same scan catches
    // the ambiguous duplicated-MESH-index lie, and the mesh's own rig
    // slot catches the duplicated-RIG1-index lie)
    var mesh_ord: ?u32 = null;
    var m: u32 = 0;
    while (m < n_meshes) : (m += 1) {
        if (meshes[m].tag_index != r.index) continue;
        if (mesh_ord != null) return ERR_RIG1_PAIR; // two MESH#t — ambiguous
        mesh_ord = m;
    }
    const mi = mesh_ord orelse return ERR_RIG1_PAIR; // RIG1#t without MESH#t
    if (meshes[mi].rig != -1) return ERR_RIG1_PAIR; // two RIG1#t

    // ---- extents (u64; must land EXACTLY on the region end) ----
    // the chassis is 96 B/joint: 4 parent + 64 IBM + 12 rest-tr + 16
    // rest-rq; then vc rows x 12 B. (usize casts below are safe: every
    // offset is bounds-proven < f.len <= u32 by the extent check — the
    // same argument loadMesh makes after its own u64 arithmetic.)
    const chassis_off: u64 = 12;
    const parents_off: u64 = chassis_off;
    const ibms_off: u64 = parents_off + @as(u64, jc) * 4;
    const rest_tr_off: u64 = ibms_off + @as(u64, jc) * 64;
    const rest_rq_off: u64 = rest_tr_off + @as(u64, jc) * 12;
    const jw_off: u64 = rest_rq_off + @as(u64, jc) * 16;
    const end: u64 = jw_off + @as(u64, vc) * 12;
    if (end != f.len) return ERR_RIG1_TRUNCATED; // short AND trailing both

    // ---- THE CROSS-SECTION LAW: vc == the paired MESH's own count ----
    if (vc != meshes[mi].n_verts) return ERR_RIG1_CROSS;

    // ---- the chassis: parents in range and PARENTS-FIRST ----
    // (the writer's reorder law: every joint's parent sits in an EARLIER
    // slot; -1 = no parent in this skin. A parent at or after the child
    // is a misauthored reorder, not a legal layout.)
    const parents: [*]const i32 = @ptrCast(@alignCast(f.ptr + @as(usize, @intCast(parents_off))));
    var j: u32 = 0;
    while (j < jc) : (j += 1) {
        const p = parents[j];
        if (p < -1 or p >= @as(i32, @intCast(jc))) return ERR_RIG1_PARENT;
        if (p >= @as(i32, @intCast(j))) return ERR_RIG1_PARENT; // parents-first
    }

    // ---- the chassis: every IBM / rest-tr / rest-rq cell finite ----
    // (a NaN here poisons every downstream transform chain — the same
    // class the FGM1 bound checks close for the mesh half)
    const ibms: [*]const f32 = @ptrCast(@alignCast(f.ptr + @as(usize, @intCast(ibms_off))));
    const rest_tr: [*]const f32 = @ptrCast(@alignCast(f.ptr + @as(usize, @intCast(rest_tr_off))));
    const rest_rq: [*]const f32 = @ptrCast(@alignCast(f.ptr + @as(usize, @intCast(rest_rq_off))));
    var cell: u32 = 0;
    while (cell < jc * 16) : (cell += 1) {
        if (!std.math.isFinite(ibms[cell])) return ERR_RIG1_NONFINITE;
    }
    cell = 0;
    while (cell < jc * 3) : (cell += 1) {
        if (!std.math.isFinite(rest_tr[cell])) return ERR_RIG1_NONFINITE;
    }
    cell = 0;
    while (cell < jc * 4) : (cell += 1) {
        if (!std.math.isFinite(rest_rq[cell])) return ERR_RIG1_NONFINITE;
    }

    // ---- the influence rows: slots in range, every row sums to 256 ----
    // (the quant law — the writer's quant_weights_q8; a row off 256 is
    // a misauthored pack, the exact class the loud contract exists to
    // catch before a host skins with it)
    const jw: [*]const RigInfluence = @ptrCast(@alignCast(f.ptr + @as(usize, @intCast(jw_off))));
    var v: u32 = 0;
    while (v < vc) : (v += 1) {
        const row = jw[v];
        for (row.joints) |js| {
            if (@as(u32, js) >= jc) return ERR_RIG1_JOINT_RANGE;
        }
        var sum: u32 = 0;
        for (row.weights) |w| sum += w;
        if (sum != 256) return ERR_RIG1_WEIGHT_SUM;
    }

    // ---- register (the mesh's rig slot completes the join both ways) ----
    rigs[n_rigs] = .{
        .region = region_i,
        .mesh = mi,
        .tag_index = r.index,
        .joint_count = jc,
        .vert_count = vc,
        .parents = parents,
        .ibms = ibms,
        .rest_tr = rest_tr,
        .rest_rq = rest_rq,
        .jw = jw,
    };
    meshes[mi].rig = @intCast(n_rigs);
    n_rigs += 1;
    return 0;
}

// ---------------- queries (the served views) ----------------

pub fn loaded() bool {
    return pak_ptr != null;
}
pub fn regionCount() i32 {
    if (pak_ptr == null) return ERR_NOT_LOADED;
    return @intCast(n_regions);
}
pub fn region(i: u32, out_tag: *[4]u8, out_index: *u32, out_len: *u32) i32 {
    if (pak_ptr == null) return ERR_NOT_LOADED;
    if (i >= n_regions) return ERR_NOT_LOADED;
    out_tag.* = regions[i].tag;
    out_index.* = regions[i].index;
    out_len.* = regions[i].len;
    return 0;
}
pub fn regionPtr(i: u32) ?[*]const u8 {
    if (pak_ptr == null or i >= n_regions) return null;
    return pak_ptr.? + regions[i].off;
}
pub fn meshCount() i32 {
    if (pak_ptr == null) return ERR_NOT_LOADED;
    return @intCast(n_meshes);
}
fn meshAt(i: u32) ?*const MeshRec {
    if (pak_ptr == null or i >= n_meshes) return null;
    return &meshes[i];
}
pub fn meshRegion(i: u32) i32 {
    const m = meshAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(m.region);
}
pub fn meshVertCount(i: u32) i32 {
    const m = meshAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(m.n_verts);
}
pub fn meshVerts(i: u32) ?[*]const u8 {
    const m = meshAt(i) orelse return null;
    return m.verts;
}
pub fn meshTriCount(i: u32) i32 {
    const m = meshAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(m.n_tris);
}
pub fn meshIndices(i: u32) ?[*]const u32 {
    const m = meshAt(i) orelse return null;
    return m.indices;
}
pub fn meshMeshletCount(i: u32) i32 {
    const m = meshAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(m.n_meshlets);
}
pub fn meshMeshlets(i: u32) ?[*]const MeshletView {
    const m = meshAt(i) orelse return null;
    return m.meshlets;
}
pub fn meshLodCount(i: u32) i32 {
    const m = meshAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(m.n_lods);
}
pub fn meshLods(i: u32) ?[*]const LodView {
    const m = meshAt(i) orelse return null;
    if (m.n_lods == 0) return null;
    return lod_rows[m.lod_first..].ptr;
}
pub fn meshLodIds(i: u32) ?[*]const u32 {
    const m = meshAt(i) orelse return null;
    if (m.n_lods == 0) return null;
    return lod_ids[m.lod_id_first..].ptr;
}
pub fn meshBbox(i: u32, out_min: *[3]f32, out_extent: *[3]f32) i32 {
    const m = meshAt(i) orelse return ERR_NOT_LOADED;
    out_min.* = m.bb_min;
    out_extent.* = m.bb_extent;
    return 0;
}

// ---------------- v63: the typed rig views (the served surface) ----------------

pub fn rigCount() i32 {
    if (pak_ptr == null) return ERR_NOT_LOADED;
    return @intCast(n_rigs);
}
fn rigAt(i: u32) ?*const RigRec {
    if (pak_ptr == null or i >= n_rigs) return null;
    return &rigs[i];
}
/// The region ordinal this rig's RIG1 lives at.
pub fn rigRegion(i: u32) i32 {
    const g = rigAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(g.region);
}
/// The paired mesh's ORDINAL in the mesh table (the join a host wants
/// to feed the rig's verts into the mesh's FGM1 views).
pub fn rigMesh(i: u32) i32 {
    const g = rigAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(g.mesh);
}
/// The rig completing mesh m, or -1 when the mesh is STATIC (no RIG1
/// region carries m's tag index — the mixed-file law's runtime face;
/// the same "no answer" -1 the mesh queries serve for not-loaded/OOB,
/// never one of the contract codes, which all live at load time).
pub fn meshRig(m: u32) i32 {
    const mm = meshAt(m) orelse return ERR_NOT_LOADED;
    return mm.rig;
}
pub fn rigJointCount(i: u32) i32 {
    const g = rigAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(g.joint_count);
}
/// == the paired MESH's own vert count (the cross-section law, re-served
/// as a view so a host never has to join the two surfaces to check it).
pub fn rigVertCount(i: u32) i32 {
    const g = rigAt(i) orelse return ERR_NOT_LOADED;
    return @intCast(g.vert_count);
}
/// joint_count rows, i32; -1 = no parent in this skin; PARENTS-FIRST.
pub fn rigParents(i: u32) ?[*]const i32 {
    const g = rigAt(i) orelse return null;
    return g.parents;
}
/// joint_count x 16 f32, column-major (the LILA m4 order AND Unity's
/// Matrix4x4 — no transpose anywhere; cells 12/13/14 are the translation).
pub fn rigIbms(i: u32) ?[*]const f32 {
    const g = rigAt(i) orelse return null;
    return g.ibms;
}
/// joint_count x 3 f32 (the rest translation).
pub fn rigRestTr(i: u32) ?[*]const f32 {
    const g = rigAt(i) orelse return null;
    return g.rest_tr;
}
/// joint_count x 4 f32, xyzw (the glTF order IS Unity's).
pub fn rigRestRq(i: u32) ?[*]const f32 {
    const g = rigAt(i) orelse return null;
    return g.rest_rq;
}
/// vert_count rows of 12 B (row i pairs with MESH vert i): 4 u8 joint
/// slots + 4 u16 Q0.8-of-256 weight cells, every row summing to 256.
pub fn rigInfluences(i: u32) ?[*]const RigInfluence {
    const g = rigAt(i) orelse return null;
    return g.jw;
}
