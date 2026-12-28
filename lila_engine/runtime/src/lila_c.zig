//! LILA native host ABI — embed the deterministic console inside a real
//! engine (Unity via P/Invoke, Unreal via module link, plain C hosts).
//!
//! Build (from runtime/):
//!   zig build-lib src/lila_c.zig -dynamic -O ReleaseFast   -> liblila_c.so
//!   zig build-lib src/lila_c.zig -O ReleaseFast            -> liblila_c.a
//!   zig build-lib src/lila_c.zig -dynamic -O ReleaseFast \
//!        -target x86_64-windows-gnu                         -> lila_c.dll
//!
//! This is the SAME engine the native runner executes (same core.zig, same
//! VM, same loader): a host embedding this library reproduces the runner's
//! recorded hash chains bit-for-bit. examples/c_host proves it by replaying
//! an LIR1 movie through this ABI and byte-comparing the audio path.
//!
//! The frame contract (60Hz fixed tick, mirrored from the runner):
//!     lila_input_set(mask);          // write input BEFORE the frame
//!     lila_frame();                  // one simulation tick
//!     lila_audio_fill(pcm, 735);     // pull exactly one frame of audio
//!     ... = lila_state_hash(f);     // hash AFTER the f-th frame, passing f
//!
//! Determinism boundary rules (see hosting/INTEGRATION.md):
//!   - the engine is integer-only Q24.8; convert to float at the RENDER
//!     boundary only, never write floats back into simulation words
//!   - host may write: input (0x00), camera registers (0x54..0x6C),
//!     SRAM (before init). Writing any other word forks your timeline away
//!     from recorded movies — allowed (it's your game), just knowingly.

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const texmap = @import("texmap.zig"); // v29: sprite -> atlas-rect mapping plane (host-installed, unhashed)
const ent = @import("entity.zig");
const tt = @import("timetravel.zig");
const audio = @import("audio.zig");
const hostopt = @import("hostopt.zig");
const fpenv = @import("fpenv.zig"); // F1: RAII FP lock at lila_init
const drawlist = @import("drawlist.zig"); // v27: the P25 GPU instance feed
const tables = @import("tables.zig");
const overlay = @import("overlay.zig");
const pak = @import("pak.zig"); // v49: the .lilapak plane (P26.1: region manifests + FGM1's runtime consumer)
const asset = @import("asset.zig"); // v24: the no-hash content plane (P24 plane split)
const out_arena = @import("out_arena.zig");
var stream_empty: [1]u8 = .{0};
const mplane = @import("lila_mosaic.zig"); // v74: the MOSAIC analytic feed (ABI 8)
const mosaic = @import("mosaic.zig"); // v74: the ABI-stable row types the feed serves

pub const LILA_ABI_VERSION: i32 = 8; // v74: + the mosaic analytic feed (v49 / ABI 7: the pak surface; v23.7 part 3 / ABI 6: pool cell addressing; v23 ABI 5: overlays; v20 ABI 4: pools/reflection; v19: tables; v17.2: batches/deltas/history)
pub const LILA_ENGINE_VERSION: i32 = 28; // v63: the typed rig views (the RIG1 reader — the decoded-views backlog item; engine bytes moved; v74 adds HOST surface only — engine core untouched, stays 28)

/// Cartridge staging buffer (same pattern as the wasm ABI: init copies the
/// blob in, then the loader consumes it synchronously).
var blob_store: [1024 * 1024]u8 = undefined;

// ---------------- identity ----------------

pub export fn lila_abi_version() i32 {
    return LILA_ABI_VERSION;
}
pub export fn lila_engine_version() i32 {
    return LILA_ENGINE_VERSION;
}

// ---------------- v20 / ABI 4: reflection + pool introspection ----------------

/// Copy a reflection name into `out` (NUL-terminated); returns the length
/// or -1 when unknown. kind: 0=entity(a=type) 1=field(a=tf) 2=fn(a=fi)
/// 3=pool(a=pi) 4=pool field(a=pi,b=field). Requires the cartridge to ship
/// `game { reflection: true }` (the names trailer).
pub export fn lila_name(kind: u8, a: u32, b: u32, out: [*]u8, cap: u32) i32 {
    if (cap == 0) return -1;
    return c.nameCopy(kind, a, b, out[0..cap]);
}

/// Number of dynamic pools the cartridge declared.
pub export fn lila_pool_count() i32 {
    return @intCast(c.n_pools);
}

/// Declared capacity of pool pi (0-based), or -1.
pub export fn lila_pool_cap(pi: i32) i32 {
    if (pi < 0 or pi >= c.n_pools) return -1;
    return c.pool_cap[@intCast(pi)];
}

/// LIVE row count of pool pi (read straight from the flat image — the same
/// bytes the hash chain covers), or -1.
pub export fn lila_pool_len(pi: i32) i32 {
    if (pi < 0 or pi >= c.n_pools) return -1;
    return @bitCast(c.rd32(c.pool_base[@intCast(pi)]));
}

// ---------------- ABI 6 (v23.7 part 3): pool cell addressing ----------------
// v20 ABI 4 exposed pool COUNT/CAP/LEN only — enough to watch a pool, not
// enough to ADDRESS one. The wasm tier's ABI 5 pool surface landed first
// (same day), and both tiers share ONE validator (core.poolCellAddr) so a
// host write lands in the exact cell the game's next PL_LD reads, on every
// tier. Field-level metadata rides the same schema the loader parsed
// (width-aware columns since v23.6, vec4fixed lane planes since v23.7 —
// hand-computed offsets are impossible now, the schema IS the addressing).

/// Declared fields in pool pi's schema, -1 when pi is outside the schema.
pub export fn lila_pool_fields(pi: i32) i32 {
    if (pi < 0 or pi >= c.n_pools) return -1;
    return @intCast(c.pool_nfields[@intCast(pi)]);
}

/// Cells per row for field f of pool pi (1 scalar / 2 f64/i64/u64 / 4
/// vec4fixed),
/// -1 when (pi, f) is outside the schema.
pub export fn lila_pool_fwidth(pi: i32, f: i32) i32 {
    if (pi < 0 or f < 0) return -1;
    const p: u32 = @intCast(pi);
    const fu: u32 = @intCast(f);
    if (p >= c.n_pools or fu >= c.pool_nfields[p]) return -1;
    return @intCast(c.pool_fw[p][fu]);
}

/// Schema vt tag for field f (0=fixed 1=int 2=bool 3=ang 4=f32 5=f64
/// 7=vec4fixed 8=i64 9=u64), -1 when (pi, f) is outside the schema. Hosts LABEL lanes
/// with the tag — the v23.1 hazard class was an f64 plane mislabeled as a
/// 16-bit angle — so the tag rides verbatim instead of being derived.
pub export fn lila_pool_fvt(pi: i32, f: i32) i32 {
    if (pi < 0 or f < 0) return -1;
    const p: u32 = @intCast(pi);
    const fu: u32 = @intCast(f);
    if (p >= c.n_pools or fu >= c.pool_nfields[p]) return -1;
    return @intCast(c.pool_fvt[p][fu]);
}

/// Column of field f within the pool's field plane (the width-aware prefix
/// sum the loader laid out), -1 when (pi, f) is outside the schema.
pub export fn lila_pool_fcol(pi: i32, f: i32) i32 {
    if (pi < 0 or f < 0) return -1;
    const p: u32 = @intCast(pi);
    const fu: u32 = @intCast(f);
    if (p >= c.n_pools or fu >= c.pool_nfields[p]) return -1;
    return @intCast(c.pool_fcol[p][fu]);
}

/// Pointer to one live cell (row, lane of field f in pool pi), NULL when
/// the tuple does not address a live cell (schema OOB, row past the live
/// count, lane past the field width). The address is engine-flat — the
/// same space lila_mem_ptr/lila_read32 speak.
pub export fn lila_pool_cell_addr(pi: i32, f: i32, row: i32, lane: i32) ?[*]u8 {
    if (pi < 0 or f < 0 or row < 0 or lane < 0) return null;
    const addr = c.poolCellAddr(@intCast(pi), @intCast(f), @intCast(row), @intCast(lane)) orelse return null;
    return c.mem[addr..].ptr;
}

/// Checked cell read: the i32 cell value, 0 when the tuple does not
/// address a live cell (the stale-reads-zero contract).
pub export fn lila_pool_cell_read(pi: i32, f: i32, row: i32, lane: i32) i32 {
    if (pi < 0 or f < 0 or row < 0 or lane < 0) return 0;
    const addr = c.poolCellAddr(@intCast(pi), @intCast(f), @intCast(row), @intCast(lane)) orelse return 0;
    return @bitCast(c.rd32(addr));
}

/// Checked cell write: 0 when the value landed (the game's next PL_LD of
/// this cell reads it), -1 when the tuple does not address a live cell.
/// Legal between ticks, like every other host poke.
pub export fn lila_pool_cell_write(pi: i32, f: i32, row: i32, lane: i32, v: i32) i32 {
    if (pi < 0 or f < 0 or row < 0 or lane < 0) return -1;
    const addr = c.poolCellAddr(@intCast(pi), @intCast(f), @intCast(row), @intCast(lane)) orelse return -1;
    c.wr32(addr, @bitCast(v));
    return 0;
}

/// The flat-image size of this engine build, in MB (the v20 memory tier).
pub export fn lila_mem_mb() i32 {
    return @intCast(c.MEM_SIZE / (1024 * 1024));
}

/// v35: the v16 light3d knob from the host chair — the runner's --light3d
/// for embedders. Render-only STREAM-content policy: the knob picks the
/// 3D emit path's shading (flat Lambert vs the default depth cue) for
/// every Mosaic GPU host AND every drawlist expansion (the oracle rows a
/// GPU host falls back to; the CPU raster that once consumed this retired
/// in v66). It is NOT hashed state — the sim, snapshots, rollback
/// and replays are bit-identical with the knob either way (the runner has
/// flipped it per-CLI since v16). The knob persists across lila_init/
/// hot_swap (a load-time global, never reset); hosts that want the boot
/// default re-assert after every cart load, the install_atlas doctrine.
pub export fn lila_set_light3d(on: u32) void {
    c.light3d = on != 0;
}

// ---------------- v36: framebuffer-knob surface (the wasm tier's twin) ------
// lila_render_knobs/lila_set_render_knob: the five framebuffer-only fidelity
// knobs as one bitmask — the SAME surface wasm.zig exports (the C/wasm ABI
// parity doctrine; the wgpu host's --light3d taught the lesson of tier-only
// knobs). Four knobs (sky_dusk, dither, vignette, gamma_blend) are
// hash-invariant (fb-only); zbuf3d additionally arms tok3d so a 3D-drawing
// cart's stream — inside c.mem — hashes differently under it (test_v12's
// pin). Set once at boot; engine.init never resets them.
pub export fn lila_render_knobs() u32 {
    return @as(u32, @intFromBool(c.zbuf3d)) |
        (@as(u32, @intFromBool(c.sky_dusk)) << 1) |
        (@as(u32, @intFromBool(c.dither)) << 2) |
        (@as(u32, @intFromBool(c.vignette)) << 3) |
        (@as(u32, @intFromBool(c.gamma_blend)) << 4);
}
pub export fn lila_set_render_knob(bit: u32, on: u32) void {
    const v = on != 0;
    switch (bit) {
        0 => c.zbuf3d = v,
        1 => c.sky_dusk = v,
        2 => c.dither = v,
        3 => c.vignette = v,
        4 => c.gamma_blend = v,
        else => {},
    }
}

/// Read the knob back (1/0) — the ABI round-trip proof.
pub export fn lila_light3d() u32 {
    return if (c.light3d) 1 else 0;
}

// ---------------- lifecycle ----------------

/// Load a .libyte (v1..v4) and run its init() fns. Returns 0 on success,
/// a loader error code otherwise (lila_last_error mirrors it).
pub export fn lila_init(ptr: [*]const u8, len: usize) i32 {
    // F1: RAII FP lock — host MXCSR/FPCR saved, FTZ=0/DAZ=0/RNE forced,
    // restored on every return path (including error returns).
    const fp_guard = fpenv.guard();
    defer fp_guard.restore();
    if (len == 0 or len > blob_store.len) return c.ERR_TOO_BIG;
    @memcpy(blob_store[0..len], ptr[0..len]);
    c.stream_drop_total = 0;
    c.spawn_denied_total = 0;
    c.last_error = 0;
    overlay.reset(); // v23: new cartridge -> new interop layouts
    mplane.reset(); // v74: new cartridge -> new analytic scene (the texmap rule)
    const rc = engine.init(blob_store[0..len]);
    if (rc == c.ERR_OK) engine.rememberSchema();
    return rc;
}

/// Live reload of a new .libyte, preserving entity+globals state when the
/// schema signature matches (the live-coding primitive). Returns 1 if state
/// was preserved, 0 if it was a full re-init.
pub export fn lila_hot_swap(ptr: [*]const u8, len: usize) i32 {
    if (len == 0 or len > blob_store.len) return 0;
    @memcpy(blob_store[0..len], ptr[0..len]);
    overlay.reset(); // v23: the new cartridge may carry new layouts
    mplane.reset(); // v74: the new cartridge's analytic scene is host-installed anew
    return if (engine.hotSwap(blob_store[0..len])) 1 else 0;
}

// ---------------- the frame ----------------

/// One 60Hz simulation tick. Runs updates, auto-integration, draws (into the
/// render stream), decays screen-shake, advances the frame counter. When the
/// opt-in history ring is armed (lila_history_start), the PREVIOUS frame's
/// settled (post-audio-pull) state is delta-captured first — exactly the
/// state the canonical hash contract hashes, so seeks restore hash-identical
/// states. Read-only pass: the simulation and its hash chain are untouched.
pub export fn lila_frame() void {
    hostopt.historyTick();
    engine.frame();
}

/// Current frame counter (the u32 at address 0x04).
pub export fn lila_tick() u32 {
    return c.rd32(c.ADDR_FRAME);
}

// ---------------- input ----------------

/// Write the input bitmask BEFORE calling lila_frame(). Bit i = key i as
/// the game's key() queries define it (v16 demo: 0=left 1=right 2=up 3=fire).
/// Edge registers (key_pressed/key_released) are maintained automatically
/// by the engine for games that use them.
pub export fn lila_input_set(mask: u32) void {
    c.wr32(c.ADDR_INPUT, mask);
}
pub export fn lila_input_get() u32 {
    return c.rd32(c.ADDR_INPUT);
}

// ---------------- determinism primitives ----------------

/// The CURRENT chain hash (v25: the incremental two-level Merkle chain —
/// write-tracked dirty pages, per-page cached Wyhash, in-order L1 roots).
/// Pure integer math, identical on every platform. Call AFTER stepping the
/// f-th frame, passing the same 0-based f the runner's movies use. Movies
/// the CURRENT engine records (LIR v3) store these values.
pub export fn lila_state_hash(frame: u32) u64 {
    return tt.stateHash(frame);
}

/// The v1-v24 chain hash: Wyhash over (frame, full flat memory, host
/// scalars) in one streaming pass. Movies recorded before v25 (LIR v1/v2)
/// store THESE values — hosts verifying old movies against this ABI pick
/// the definition by the movie's version word, exactly like the runner.
/// Slow by design; never call it per-frame for new recordings.
pub export fn lila_state_hash_legacy(frame: u32) u64 {
    return tt.stateHashLegacy(frame);
}

/// v26.5: FNV-1a 64 over the loaded cart blob — the pairing stamp for
/// guarded AOT installs. Hosts pass the compiler's stamp (from the cart's
/// AOT .so, lila_aot_cart_hash()) to lila_aot_install_for_cart; a value
/// differing from THIS hash means the table was built for another image
/// and the install refuses. 0 before the first successful load.
pub export fn lila_cart_hash() u64 {
    return c.cart_hash;
}

/// Byte size of an LSA1 save-state image (44 + MEM_SIZE).
pub export fn lila_snapshot_size() usize {
    return tt.imageSize();
}

/// Serialize the ENTIRE engine state (a 2MB memcpy) into dst as an LSA1
/// image — the "save anywhere, instantly" primitive. Returns 0 on success,
/// -1 if the buffer is too small.
pub export fn lila_snapshot_save(dst: [*]u8, len: usize) i32 {
    const extra = tt.extraSize();
    const need = 44 + @as(usize, c.MEM_SIZE) + extra;
    if (len < need) return -1;
    // v26.2: this IS a capture — the moment an LSA1 base (and thus a
    // potential delta base) is born. Arm the opt-in tracking epoch so a
    // subsequent lila_delta_save AGAINST THIS IMAGE takes the tracked path.
    tt.armDeltaTracking(c.rd32(c.ADDR_FRAME));
    const out = dst[0..need];
    @memset(out[0..44], 0);
    std.mem.writeInt(u32, out[0..4], tt.SNAP_MAGIC, .little);
    std.mem.writeInt(u32, out[4..8], tt.SNAP_VERSION, .little);
    std.mem.writeInt(u32, out[8..12], c.rd32(c.ADDR_FRAME), .little);
    std.mem.writeInt(u32, out[12..16], c.MEM_SIZE, .little);
    std.mem.writeInt(u64, out[16..24], engine.computeSchemaSig(), .little);
    std.mem.writeInt(u32, out[24..28], c.spawn_denied_total, .little);
    std.mem.writeInt(u32, out[28..32], c.stream_drop_total, .little);
    std.mem.writeInt(u32, out[32..36], c.sram_dirty, .little);
    @memcpy(out[44 .. 44 + c.MEM_SIZE], c.mem[0..]);
    if (extra != 0) {
        if (tt.writeExtra(out[44 + c.MEM_SIZE ..]) != extra) return -1;
    }
    return 0;
}

/// Restore an LSA1 image (another memcpy back + interpreter reset).
/// Returns the stored frame number (>= 0), or -1 if rejected. Rejection
/// causes are distinguishable via lila_last_error (G0.3): ERR_SNAP_MAGIC
/// (not an LSA image), ERR_SNAP_VERSION (future format or missing
/// migration step), ERR_SNAP_SIZE (wrong memory tier / truncated), or
/// ERR_SNAP_SCHEMA (the image was saved by a DIFFERENT cartridge — loading
/// it was silent corruption before this gate existed).
pub export fn lila_snapshot_load(src: [*]const u8, len: usize) i32 {
    c.last_error = 0;
    const f = tt.deserializeInto(src[0..len]) catch |e| {
        c.last_error = switch (e) {
            tt.DeserError.BadMagic => c.ERR_SNAP_MAGIC,
            tt.DeserError.BadVersion => c.ERR_SNAP_VERSION,
            tt.DeserError.BadSize => c.ERR_SNAP_SIZE,
            tt.DeserError.BadSchema => c.ERR_SNAP_SCHEMA,
        };
        return -1;
    };
    return @intCast(f);
}

// ---------------- memory bridge ----------------

/// Direct pointer to the flat engine memory. READ by convention; the
/// sanctioned host-writable words are input (0x00) and camera (0x54..0x6C).
pub export fn lila_mem_ptr() [*]u8 {
    return &c.mem;
}
pub export fn lila_mem_size() usize {
    return c.MEM_SIZE;
}

// ---------------- v24: the ASSET plane (P24 plane split) ----------------
// Bulk content OUTSIDE c.mem: never hashed, never snapshotted, never rolled
// back. Loader-fed from the cart's v11 ASSET trailer; a host may stream its
// own content in (P25 GPU textures, P26 imports) — BEFORE the first frame,
// exactly like lila_write32's contract: mid-timeline writes diverge
// recorded replays. Reads through the game source: asset(i).

/// Plane base for host streaming (write at boot; read any time).
pub export fn lila_asset_ptr() [*]u8 {
    return &asset.plane;
}
/// Plane capacity in bytes (profile knob ASSET_MB).
pub export fn lila_asset_size() usize {
    return asset.PLANE_SIZE;
}
/// Bytes installed by the cartridge's embedded trailer (host extends past
/// this at its own risk — reads past it land on whatever the host left).
pub export fn lila_asset_len() u32 {
    return asset.n_bytes;
}

/// Read a 32-bit word at an engine address (see the address map in lila.h).
pub export fn lila_read32(addr: u32) i32 {
    return @bitCast(c.rd32(addr));
}

/// Write a 32-bit word at an engine address. For host-fed state ONLY
/// (input, camera, scene). Writing simulation words diverges recorded
/// timelines — deterministic, but no longer the same movie.
pub export fn lila_write32(addr: u32, v: i32) void {
    c.wr32(addr, @bitCast(v));
}

// ---------------- render stream (path A: render the game's draws) -------

/// Pointer to the vertex stream filled by this frame's draw fns:
/// count x 14-byte verts (i16 x, i16 y, u16 uv, u32 rgba, u16 token),
/// screen-space pixels. Rasterized by the runner/wasm host; a Unity or
/// Unreal host can turn the same records into quads/meshes instead.
pub export fn lila_stream_ptr() [*]const u8 {
    return out_arena.ptr(.stream, 4) catch @as([*]const u8, @ptrCast(&stream_empty));
}
pub export fn lila_stream_count() i32 {
    return @intCast(out_arena.readU32(.stream, 0));
}

// ---------------- v17.2 host services (hostopt.zig) ----------------

/// Batched feed for instanced rendering: the same verts, grouped by token,
/// stable within groups, batches in first-appearance (painter) order.
/// *out_count == 0 -> fall back to the raw stream above.
pub export fn lila_stream_batches(out_count: *i32) [*]const hostopt.CBatch {
    return hostopt.streamBatches(out_count);
}
pub export fn lila_stream_sorted_ptr() [*]const u8 {
    return hostopt.streamSortedPtr();
}

// ---------------- v27 DRAW-LIST (drawlist.zig — the P25 GPU feed) ------
//
// One 20-byte instance per sprite draw call, captured alongside the stream
// by drawSprite itself (interpreter and both AOT backends call the same
// engine function, so every execution tier produces the identical list).
// The stream above stays the oracle and the compatibility floor; this feed
// exists so a GPU host uploads 20 bytes per draw + the static sprite vert
// tables (uploaded once per cart) and expands quads in the vertex shader
// instead of re-uploading nv*14 transformed bytes per frame. All values are
// bit-exact inputs of the stream transform — see drawlist.zig's header for
// the bake algebra. Reading order per frame: lila_frame() -> optionally
// lila_drawlist_dropped_frame() (nonzero: the list is INCOMPLETE for this
// frame, fall back to the raw stream) -> count/instances or batch groups.

pub export fn lila_drawlist_count() u32 {
    return drawlist.count();
}
/// The raw capture in DRAW ORDER (matches the stream's sprite-draw order).
/// Each record: LILA_INSTANCE_STRIDE bytes (bx i32, by i32, scale i32,
/// rgba u32, sprite u16, rot i16, pad u16 — see lila.h).
pub export fn lila_drawlist_instances() [*]const drawlist.Instance {
    return drawlist.rawPtr();
}
/// Instances grouped by sprite for instanced draws: batches in
/// first-appearance (painter's) order; within a batch, draw order is kept.
pub export fn lila_drawlist_batch_count() u32 {
    return drawlist.batchCount();
}
pub export fn lila_drawlist_batches() [*]const drawlist.IBatch {
    return drawlist.batchPtr();
}
pub export fn lila_drawlist_sorted_ptr() [*]const drawlist.Instance {
    return drawlist.sortedPtr();
}
/// Drops THIS frame (vert-budget or instance-budget overflows). Nonzero
/// means the list is not a complete representation of the frame's sprite
/// draws — the raw stream is authoritative for that frame.
pub export fn lila_drawlist_dropped_frame() u32 {
    return drawlist.dropped_frame;
}
/// Lifetime diagnostic (wraps at 2^32; not snapshot state).
pub export fn lila_drawlist_dropped_total() u32 {
    return drawlist.dropped_total;
}
/// The oracle expansion: instance `idx` -> nv packed 14-byte verts, byte-
/// identical to the stream slice that draw emitted. Returns bytes written
/// (nv*14), or 0 (bad index / cap too small). Hosts use this to verify
/// their GPU quad expansion against the engine's own math.
pub export fn lila_drawlist_expand(idx: u32, dst: [*]u8, cap: usize) usize {
    const slice = dst[0..cap];
    return drawlist.expandInstance(idx, slice);
}

// ------------- v32 TEXTURED MESH instance feed (drawlist.zig) -------------
//
// One 48-byte MeshInstance per draw3dit call: the three array ids, the
// texture id (sprite-domain atlas rect), the model transform, and the
// camera state baked at draw time. Hosts read the mesh geometry once per
// cart (verts/uvs/idx through the lila_array_* ABI below) and expand
// triangles in the vertex shader; the atlas rect comes from the texmap
// plane (lila_texture_rect) exactly like sprite atlas draws. Reading
// order per frame: lila_frame() -> lila_drawlist_mesh_dropped_frame()
// (nonzero: fall back to the raw stream) -> count/raw or batch groups.

pub export fn lila_drawlist_mesh_count() u32 {
    return drawlist.meshCount();
}
/// The raw capture in DRAW ORDER. Each record: LILA_MESH_INSTANCE_STRIDE
/// bytes (see lila.h — v_arr/uv_arr/i_arr/tex u16, mx/my/mz i32, yaw i16,
/// pad u16, rgba u32, camx/camy/camz/camyaw/campitch i32).
pub export fn lila_drawlist_mesh_instances() [*]const drawlist.MeshInstance {
    return drawlist.meshRawPtr();
}
/// Instances grouped by (mesh, texture): first-appearance batch order,
/// draw order within. batchCount 0 with count > 0 = more distinct meshes
/// than the sorted feed carries — use raw draw order.
pub export fn lila_drawlist_mesh_batch_count() u32 {
    return drawlist.meshBatchCount();
}
pub export fn lila_drawlist_mesh_batches() [*]const drawlist.MBatch {
    return drawlist.meshBatchesPtr();
}
pub export fn lila_drawlist_mesh_sorted_ptr() [*]const drawlist.MeshInstance {
    return drawlist.meshSortedPtr();
}
/// Drops THIS frame (instance budget / mid-draw stream truncation):
/// nonzero -> the mesh list is incomplete, the raw stream is authoritative.
pub export fn lila_drawlist_mesh_dropped_frame() u32 {
    return drawlist.meshDroppedFrame();
}
/// The oracle expansion: mesh instance `idx` -> the draw's packed 14-byte
/// stream verts (wire/lit/flat + clip, all with the record's UVs), byte-
/// identical to what the draw emitted. Returns bytes written or 0 (bad
/// index / cap too small / stale arrays). Worst case cap: 256 tris x 18
/// wire verts x 14 = 64512. Same-frame exact — the arrays are read LIVE,
/// so expand right after the frame (the way the content test does).
pub export fn lila_drawlist_mesh_expand(idx: u32, dst: [*]u8, cap: usize) usize {
    const slice = dst[0..cap];
    return drawlist.expandMeshInstance(idx, slice);
}

// ---- v32 mesh geometry ABI: static array reads for the GPU upload ----
// The v11 arrays plane lives in c.mem; hosts are in-process (the same
// doctrine as lila_sprite_verts). These three calls let a host upload
// the mesh's verts/uvs/idx tables ONCE per cart, exactly the way the
// sprite manifest is uploaded — then a frame is 48B per draw3dit.

/// Number of declared arrays (the v11 arrays plane).
pub export fn lila_array_count() u32 {
    return c.n_arrs;
}
/// The array's capacity in CELLS (a fixed/int cell = 4 bytes; an f64
/// array stores each element in 2 cells). -1 = bad id.
pub export fn lila_array_cells(id: u32) i32 {
    if (id >= c.n_arrs) return -1;
    return @intCast(c.arr_cap[id]);
}
/// Pointer to the array's cell plane inside the engine image (read-only
/// for the host: c.mem, little-endian i32 cells). NULL = bad id. The mesh
/// vocabulary on top: verts = 3 cells per unique vertex, uvs = 2 cells
/// (each 0..65535 sprite-local normalized), idx = 1 cell per corner.
pub export fn lila_array_ptr(id: u32) ?[*]const u8 {
    if (id >= c.n_arrs) return null;
    return @ptrCast(&c.mem[c.arr_base[id]]);
}

// ------------- v74 / ABI 8: THE MOSAIC ANALYTIC FEED (lila_mosaic.zig) ------
//
// The analytic pass of the Mosaic graphics layer, wired to hosts at last
// (it was a standalone module since v70 — "not wired into the VM or any
// host ABI", its own Status section said; THIS is the wire). The engine
// PRODUCES the analytic draw data — the resident quadric table (16 B hot +
// 48 B cold per prim), the per-frame constants (76 B/prim prep), and the
// near-to-far per-tile walk lists (the early-Z draw order) — and the GPU
// host renders it by evaluating the SAME closed-form expression tree in
// its own shader (reject ~8 flops, solve ~45, glow ~12; no march, no
// field). CPU-side, the same surface serves EXACT raycast probes
// (lila_mosaic_trace/normal — gameplay hit tests at fixed cost) and the
// ORACLE tile render (lila_mosaic_render_tile — verify the GPU against
// the engine's own math, byte for byte; the lila_drawlist_expand
// doctrine).
//
// Determinism boundary: the whole plane lives in lila_mosaic.zig statics
// OUTSIDE c.mem — never hashed, never snapshotted, never rolled back
// (the texmap/drawlist doctrine; pinned by test_mosaic_abi's hash-blind
// gate). Every cart load resets it (ids are cart-local). The bridge adds
// NO math of its own — every call lands in the module's own fns, and the
// ABI gate pins the whole chain byte-for-byte against direct module use.
//
// Reading order per scene:  lila_mosaic_build(specs, n)
// Reading order per frame:  marks = lila_mosaic_frame(w,h,ut,vt, cx,cy,cz)
//                           lila_mosaic_tiles(&ntx,&nty) -> size the CSR
//                           lila_mosaic_bins(counts, offsets, flat)
// GPU upload per scene:     lila_mosaic_hot_ptr / cold_ptr (row layouts
//                           in lila.h — ABI-stable extern, size-pinned)
// GPU upload per frame:     lila_mosaic_prep_ptr
// Verify + gameplay:        lila_mosaic_render_tile / trace / normal

/// Clear the analytic plane (also happens on every lila_init/hot_swap —
/// a new cartridge means new content, the texmap rule).
pub export fn lila_mosaic_reset() void {
    mplane.reset();
}

/// Validate + pack a host spec table (n rows of LilaPrimSpec — the
/// extern layout lila.h documents, 60 B/row) into the resident SoA rows.
/// The bounding radius is COMPUTED here per kind — callers cannot lie
/// about it. Returns 0, or a named code (lila_mosaic_error_name); a
/// BadSpec names its row through lila_mosaic_bad_row.
pub export fn lila_mosaic_build(specs: [*]const mosaic.PrimSpec, n_specs: u32) i32 {
    return mplane.build(specs, n_specs);
}

/// Resident prim count (0 until a successful build).
pub export fn lila_mosaic_count() u32 {
    return mplane.count();
}

/// The resident hot rows (16 B/prim: cx, cy, cz, rb f32) — upload once
/// per scene. NULL before a build.
pub export fn lila_mosaic_hot_ptr() ?[*]const mosaic.HotRow {
    return mplane.hotPtr();
}

/// The resident cold rows (48 B/prim: quat, k-coeffs, slab, kind, token,
/// rgba — the layout lila.h documents) — upload once per scene.
pub export fn lila_mosaic_cold_ptr() ?[*]const mosaic.ColdRow {
    return mplane.coldPtr();
}

/// One frame's constants: camera + position, prep + plan into the bridge
/// statics. Returns the frame's MARK COUNT (>= 0 — size the bins' flat
/// array to exactly this many u16), or a named error. Must follow a
/// successful build; invalidates the previous frame.
pub export fn lila_mosaic_frame(
    w: u32,
    h: u32,
    ut: f32,
    vt: f32,
    camx: f32,
    camy: f32,
    camz: f32,
) i32 {
    return mplane.frame(w, h, ut, vt, camx, camy, camz);
}

/// The current camera's tile grid — counts is ntx*nty u16, offsets is
/// ntx*nty+1 u32 (call after lila_mosaic_frame).
pub export fn lila_mosaic_tiles(out_ntx: *u32, out_nty: *u32) void {
    mplane.tiles(out_ntx, out_nty);
}

/// The per-frame prep rows (76 B/prim: the reject/skip constants + the
/// world->local rotation) — upload once per frame, or read CPU-side.
/// NULL before frame().
pub export fn lila_mosaic_prep_ptr() ?[*]const mosaic.Prep {
    return mplane.prepPtr();
}

/// The frame's draw order (n u16 prim ids, near-first, id-stable within
/// a bucket — the record the bins admit, in order). NULL before frame().
pub export fn lila_mosaic_order_ptr() ?[*]const u16 {
    return mplane.orderPtr();
}

/// The mark count of the planned frame (the value frame() returned).
pub export fn lila_mosaic_marks() u32 {
    return mplane.markCount();
}

/// Fill the host's CSR walk lists from the plan (the module's
/// buildBinsPlanned, verbatim, over host memory): every tile list is
/// near-to-far. Returns 0 or a named code (cap = flat too small).
pub export fn lila_mosaic_bins(
    counts: [*]u16,
    counts_len: u32,
    offsets: [*]u32,
    offsets_len: u32,
    flat: [*]u16,
    flat_len: u32,
) i32 {
    return mplane.bins(counts, counts_len, offsets, offsets_len, flat, flat_len);
}

/// The CPU ORACLE render: tile (tx, ty) -> packed LilaHit rows
/// (npx*npy, row-major within the tile). The tile's list is assembled
/// from the same plan the bins were filled from — oracle and feed cannot
/// disagree. Returns rows written, or a named code. out_stats is
/// optional profiling counters (may be NULL).
pub export fn lila_mosaic_render_tile(
    tx: u32,
    ty: u32,
    out: [*]mosaic.Hit,
    cap: u32,
    out_stats: ?*mosaic.Stats,
) i32 {
    return mplane.renderTile(tx, ty, out, cap, out_stats);
}

/// EXACT closed-form raycast vs prim `id` (origin = frame()'s camera;
/// dir need not be normalized — t is in the dir's units). Writes out_t +
/// out_detail (lila.h's table). Returns 1 hit / 0 miss / < 0 error.
pub export fn lila_mosaic_trace(
    id: u32,
    dx: f32,
    dy: f32,
    dz: f32,
    out_t: *f32,
    out_detail: *u8,
) i32 {
    return mplane.trace(id, dx, dy, dz, out_t, out_detail);
}

/// The hit's world normal (outward, unit) — pass back the (t, detail)
/// lila_mosaic_trace returned. Analytic gradient; one code path with the
/// pixel loop. Returns 0 / < 0.
pub export fn lila_mosaic_normal(
    id: u32,
    dx: f32,
    dy: f32,
    dz: f32,
    t: f32,
    detail: u8,
    out_n: *[3]f32,
) i32 {
    return mplane.normal(id, dx, dy, dz, t, detail, out_n);
}

/// The 0-based spec row that failed the last lila_mosaic_build
/// (-1 = the last build passed).
pub export fn lila_mosaic_bad_row() i32 {
    return mplane.badRow();
}

/// NUL-terminated name of a lila_mosaic_* error code (the pak's loud
/// contract): writes at most cap-1 bytes, returns the full length, -1
/// unknown.
pub export fn lila_mosaic_error_name(code: i32, out: [*]u8, cap: u32) i32 {
    return mplane.errorName(code, out[0..cap]);
}

/// Delta snapshots vs a full LSA1 base: lila_delta_save encodes only the
/// changed words (+ host scalars); lila_delta_load reconstructs through
/// the same verified LSA1 path. Returns bytes written / frame or -1.
pub export fn lila_delta_max() usize {
    return hostopt.deltaMax();
}
pub export fn lila_delta_save(base: [*]const u8, base_len: usize, dst: [*]u8, dst_len: usize) usize {
    return hostopt.deltaSave(base, base_len, dst, dst_len);
}
pub export fn lila_delta_load(base: [*]const u8, base_len: usize, delta: [*]const u8, delta_len: usize) i32 {
    return hostopt.deltaLoad(base, base_len, delta, delta_len);
}
/// v26.2: OPT IN to page-tracked delta encoding. While enabled, every
/// engine store also marks a page bitmap that drains ONLY when a full
/// snapshot is captured — so a lila_delta_save against the image saved
/// at the LAST capture compares only the pages that actually changed
/// (O(changed pages) instead of O(image)). Deltas against any other base
/// (older checkpoints, interleaved ring saves, post-restore states)
/// automatically take the exact full-scan path — never stale, never
/// wrong; the emitted region format is byte-identical either way.
/// Costs one byte store per store-span while ON; zero when OFF (default).
/// Call before the capture that becomes your delta base.
pub export fn lila_delta_tracking_enable(on: bool) void {
    c.delta_tracking = on;
    if (!on) c.delta_track_valid = false;
}
/// Diagnostics: how many lila_delta_save calls took the page-tracked fast
/// path so far. Lets a host VERIFY its save-base-then-delta flow actually
/// arms tracking (the frame gate silently falls back to the exact full
/// scan on any other pairing — correct, but hosts paying for O(changed)
/// want to know it engaged).
pub export fn lila_delta_tracked_hits() u64 {
    return hostopt.delta_tracked_hits;
}

/// Built-in history ring: opt-in recorder + instant rewind. Frames are
/// delta-captured as they run; seek restores and truncates the future
/// (GGPO semantics). An external snapshot_load is detected (counter jump)
/// and the ring restarts cleanly.
// ---------------- v19: execution-as-data (tables) ----------------
// The host owns the forgepack bytes (it already parses them for graphics);
// these two exports let it hand the TBL1 sections to the VM. Install AFTER
// lila_init, BEFORE the first lila_frame. The values are baked by the real
// VM on first use — there is no second implementation of the game's logic
// anywhere. Returns the installed table count (negative = error; -6 means
// the pack was forged for a different cartridge).

pub export fn lila_tables_install(pack: [*]const u8, len: usize) i32 {
    return tables.installPack(pack[0..len]);
}

/// Aggregate table telemetry (hits/misses/spot-checks/mismatches) for
/// dashboards and tests. OUTSIDE the hashed memory — diagnostics only.
pub export fn lila_tables_stats(out_hits: *u64, out_misses: *u64, out_spot_checks: *u64, out_mismatches: *u64, out_active: *u32) void {
    const s = tables.stats();
    out_hits.* = s.hits;
    out_misses.* = s.misses;
    out_spot_checks.* = s.spot_checks;
    out_mismatches.* = s.spot_mismatches;
    out_active.* = s.active;
}

// ---------------- v49 / ABI 7: THE PACK (P26.1) ----------------
// The .lilapak is the forge's sealed sidecar — region manifests + the
// FGM1 meshes, sha256-locked at every level (lilac forge writes
// game.lilapak). The engine is its RUNTIME CONSUMER: verify everything
// once at boot, then serve zero-copy views. The buffer is BORROWED
// (pointer-overlay doctrine): keep it alive until lila_pak_clear, the
// next lila_pak_load, or the next lila_init (a cart load resets the
// plane — the texmap rule). Call AFTER lila_init, BEFORE the first
// lila_frame. Every lie fires a NAMED code — lila_pak_error_name.

pub export fn lila_pak_load(ptr: [*]const u8, len: usize) i32 {
    return pak.load(ptr[0..len]);
}

pub export fn lila_pak_clear() void {
    pak.reset();
}

pub export fn lila_pak_region_count() i32 {
    return pak.regionCount();
}

/// One region manifest row: the 4-byte tag, the per-tag index (the
/// manifest's meshes[i] binds MESH region i to its entity name — the
/// host reads the LMAN region's JSON for names), and the payload length.
pub export fn lila_pak_region(i: u32, out_tag: [*]u8, out_index: *u32, out_len: *u32) i32 {
    return pak.region(i, out_tag[0..4], out_index, out_len);
}

/// The verified region bytes (zero-copy, inside the borrowed buffer).
/// Region 0 is always LMAN — the JSON manifest, host-interpreted.
pub export fn lila_pak_region_ptr(i: u32) ?[*]const u8 {
    return pak.regionPtr(i);
}

pub export fn lila_pak_mesh_count() i32 {
    return pak.meshCount();
}

/// The region ordinal this mesh's FGM1 lives at (region tag MESH).
pub export fn lila_pak_mesh_region(i: u32) i32 {
    return pak.meshRegion(i);
}

/// FGM1 packed verts: n rows x 12 bytes (i16x3 pos + i8x2 octa normal +
/// u16x2 uv). Dequantize with the mesh's bbox: pos = bb_min + q/32767 *
/// bb_extent (lila_pak_mesh_bbox) — the host-side recipe the probes pin.
pub export fn lila_pak_mesh_vert_count(i: u32) i32 {
    return pak.meshVertCount(i);
}
pub export fn lila_pak_mesh_verts(i: u32) ?[*]const u8 {
    return pak.meshVerts(i);
}

pub export fn lila_pak_mesh_tri_count(i: u32) i32 {
    return pak.meshTriCount(i);
}
pub export fn lila_pak_mesh_indices(i: u32) ?[*]const u32 {
    return pak.meshIndices(i);
}

/// The meshlet table — 32-byte extern rows, zero-copy into the pack:
/// (tri_first, tri_count, vert_first, vert_count, center f32[3],
/// radius f32). Tri ranges tile [0, tri_count) and vert ranges tile
/// [0, vert_count) exactly (validated at load — the writer partitions
/// the streams); center/radius are world-space culling bounds.
pub export fn lila_pak_mesh_meshlet_count(i: u32) i32 {
    return pak.meshMeshletCount(i);
}
pub export fn lila_pak_mesh_meshlets(i: u32) ?[*]const pak.MeshletView {
    return pak.meshMeshlets(i);
}

/// The LOD ladder (may be 0 levels — full detail is "draw all
/// meshlets"). 28-byte extern rows: (first_id, n_ids, max_error,
/// center f32[3], radius) — first_id indexes THIS mesh's flat id list
/// (lila_pak_mesh_lod_ids), the ids are meshlet ordinals in the forge's
/// merge order, max_error is the measured bound growth in world units.
pub export fn lila_pak_mesh_lod_count(i: u32) i32 {
    return pak.meshLodCount(i);
}
pub export fn lila_pak_mesh_lods(i: u32) ?[*]const pak.LodView {
    return pak.meshLods(i);
}
pub export fn lila_pak_mesh_lod_ids(i: u32) ?[*]const u32 {
    return pak.meshLodIds(i);
}

pub export fn lila_pak_mesh_bbox(i: u32, out_min: *[3]f32, out_extent: *[3]f32) i32 {
    return pak.meshBbox(i, out_min, out_extent);
}

// ---------------- v63: THE TYPED RIG VIEWS (the decoded-views backlog
// item — RIG1 parsed + validated at load, served zero-copy like the
// FGM1 surface) ----------------
// RIG1#i rides MESH#i (the pairing law, joined BY TAG INDEX); the engine
// validates the full reader contract (magic, joint count 1..=256, the
// pairing, the cross-section law, the exact extent, parents in range +
// PARENTS-FIRST, finite chassis cells, influence slots in range, every
// row summing to 256 EXACT) and serves the typed views. The WEIGHTS->
// TRANSFORMS decode stays a HOST concern (the manifest doctrine).

pub export fn lila_pak_rig_count() i32 {
    return pak.rigCount();
}

/// The region ordinal this rig's RIG1 lives at.
pub export fn lila_pak_rig_region(i: u32) i32 {
    return pak.rigRegion(i);
}

/// The paired mesh's ordinal in the mesh table (the join).
pub export fn lila_pak_rig_mesh(i: u32) i32 {
    return pak.rigMesh(i);
}

/// The rig completing mesh m, or -1 when the mesh is STATIC (no RIG1
/// region carries m's tag index — the mixed-file law's runtime face;
/// the same "no answer" -1 the mesh queries serve for not-loaded/OOB).
pub export fn lila_pak_mesh_rig(m: u32) i32 {
    return pak.meshRig(m);
}

pub export fn lila_pak_rig_joint_count(i: u32) i32 {
    return pak.rigJointCount(i);
}

/// == the paired MESH's own vert count (the cross-section law, re-served).
pub export fn lila_pak_rig_vert_count(i: u32) i32 {
    return pak.rigVertCount(i);
}

/// joint_count rows, i32; -1 = no parent in this skin; PARENTS-FIRST.
pub export fn lila_pak_rig_parents(i: u32) ?[*]const i32 {
    return pak.rigParents(i);
}

/// joint_count x 16 f32, column-major (the LILA m4 order AND Unity's
/// Matrix4x4 — cells 12/13/14 are the translation).
pub export fn lila_pak_rig_ibms(i: u32) ?[*]const f32 {
    return pak.rigIbms(i);
}

/// joint_count x 3 f32 (the rest translation).
pub export fn lila_pak_rig_rest_tr(i: u32) ?[*]const f32 {
    return pak.rigRestTr(i);
}

/// joint_count x 4 f32, xyzw (the glTF order IS Unity's).
pub export fn lila_pak_rig_rest_rq(i: u32) ?[*]const f32 {
    return pak.rigRestRq(i);
}

/// vert_count rows of 12 B (row i pairs with MESH vert i).
pub export fn lila_pak_rig_influences(i: u32) ?[*]const pak.RigInfluence {
    return pak.rigInfluences(i);
}

/// The named text for a lila_pak_* error code (NUL-terminated into out,
/// at most cap-1 bytes; returns the full length, -1 unknown). The loud
/// contract, consumable: the probes and negtests grep these strings.
pub export fn lila_pak_error_name(code: i32, out: [*]u8, cap: u32) i32 {
    return pak.errorName(code, out[0..cap]);
}

pub export fn lila_history_start(frames: u32) i32 {
    return hostopt.historyStart(frames);
}
pub export fn lila_history_stop() void {
    hostopt.historyStop();
}
pub export fn lila_history_begin() i32 {
    return hostopt.historyBegin();
}
pub export fn lila_history_frames() i32 {
    return hostopt.historyFrames();
}
pub export fn lila_history_seek(frame: u32) i32 {
    return hostopt.historySeek(frame);
}

/// Sprite manifest (Path B asset discovery): the loader's sprite table,
/// same 14B vert layout as the render stream. Build placeholder
/// meshes/textures from these at boot — per game, no game-specific code.
pub export fn lila_sprite_count() i32 {
    return hostopt.spriteCount();
}
pub export fn lila_sprite_vert_count(i: u32) i32 {
    return hostopt.spriteVertCount(i);
}
pub export fn lila_sprite_verts(i: u32) ?[*]const u8 {
    return hostopt.spriteVerts(i);
}

// ---------------- v29: texture mapping plane (render interpretation) ------
// FORGE's atlas decisions live in the HOST's GPU memory (the forgepack's
// ATL1 page); the engine stores only the sprite -> rect mapping so the
// render loop never parses the manifest per frame. OUTSIDE c.mem: never
// hashed, never snapshotted (pinned by test_v29texmap). Install at BOOT,
// like overlays; every cart load clears the plane (ids are cart-local).
pub export fn lila_texture_install(sprite: u16, x: u16, y: u16, w: u16, h: u16) i32 {
    return texmap.install(sprite, x, y, w, h);
}
/// out[0..4] = x, y, w, h (u32s). Returns 0 when installed, -1 when the
/// sprite has no atlas rect (PGX geometry, unpacked format, or plain
/// flat-poly sprite — host renders those through its other paths).
pub export fn lila_texture_rect(sprite: u16, out: [*]u32) i32 {
    const r = texmap.rect(sprite) orelse {
        out[0] = 0; out[1] = 0; out[2] = 0; out[3] = 0;
        return -1;
    };
    out[0] = r.x;
    out[1] = r.y;
    out[2] = r.w;
    out[3] = r.h;
    return 0;
}
pub export fn lila_texture_count() u32 {
    return texmap.count();
}
/// Emergency host-side wipe (keep the plane empty without reloading).
pub export fn lila_texture_clear() void {
    texmap.reset();
}

// ---------------- v55: the dispatch-table host surface (runtime-resizable) ----
// The audit's 26.4 line: "Dispatch tables grow runtime-resizable above
// their 255-entry cap." The wire half is v15 (wide keys ride the trailer);
// THIS is the runtime half — the host can read, rebind, and GROW the
// dispatch mapping between loads, exactly like it live-patches globals
// (the same doctrine: host-owned input, deterministic given the same host
// actions; the effects are hashed through the fns that run).
//   - key <= 255 rebinds the direct-map slot IN c.mem (hashed — a
//     live-patch in the strict sense, snapshots see it like any state)
//   - key > 255 rebinds/extends the module-side sparse plane (never
//     hashed — the texmap doctrine; two hosts making the same calls get
//     the same simulation bit-for-bit)
// Narrow keys the cart never mapped can be ADDED the same way: the plane
// was zero (miss -> fn 0) and now maps.

/// Number of dispatch tables this cart declared (0..8).
pub export fn lila_table_count() u32 {
    return c.n_tables;
}

/// Read one mapping. Returns 0 (out_fn written; 0xFFFF when the key is
/// unmapped), ERR_BAD_HEADER (-6) when table >= lila_table_count().
pub export fn lila_table_get(table: u16, key: u16, out_fn: [*]u16) i32 {
    if (table >= c.n_tables) return c.ERR_BAD_HEADER;
    out_fn[0] = if (key <= 255)
        c.rd16(c.ADDR_TABLES + @as(u32, table) * c.TABLE_STRIDE + @as(u32, key) * 2)
    else
        c.tblWideLookup(table, key);
    return 0;
}

/// Rebind or add one mapping (the runtime-resizable surface).
/// Returns 0 on success; ERR_BAD_HEADER (-6) when table >= the cart's
/// table count; ERR_LIMIT_FNS (-8) when fn >= the cart's fn count (a
/// mapping may only target THIS cart's fns — a stale fn index would call
/// garbage); ERR_LIMIT_TABLES (-9) when a NEW wide key would exceed the
/// build profile's MAX_WIDE_TBL (rebinding an existing key never fails).
pub export fn lila_table_set(table: u16, key: u16, fn_idx: u16) i32 {
    if (table >= c.n_tables) return c.ERR_BAD_HEADER;
    if (fn_idx >= c.n_fns) return c.ERR_LIMIT_FNS;
    if (key <= 255) {
        // the direct-map slot: flat memory, hashed, snapshot-visible —
        // the live-patch doctrine (globals have worked this way since v2)
        c.wr16(c.ADDR_TABLES + @as(u32, table) * c.TABLE_STRIDE + @as(u32, key) * 2, fn_idx);
    } else if (!c.tblWideInsert(table, key, fn_idx)) {
        return c.ERR_LIMIT_TABLES;
    }
    return 0;
}

/// Dispatch calls on unmapped WIDE keys since the last load (skipped, not
/// fired — see the v55 miss law). Diagnostic only, never hashed: the
/// pool_denied_total pattern. Reset by every load.
pub export fn lila_table_misses() u32 {
    return c.tbl_miss_total;
}

// ---------------- v56: the locale-selection host surface ----------------
// The audit's 26.4 line: "The Phase 24 string plane matures into a loc-ready
// text table keyed by handle." The wire half is v16 (the locale trailer —
// per-locale overrides keyed by text handle); the plane half is module-side
// core.loc_texts (never hashed — locale is presentation, not simulation);
// THIS is the selection half — the host picks the active locale between
// loads or mid-run, exactly like it installs the texmap or grows the wide
// dispatch plane (the same doctrine: host-owned input, deterministic given
// the same host actions; the effects flow through the strings the game
// draws, into the hashed vertex stream, never through the texts region
// itself).
//   The fallback law: a handle the active locale does not override draws
// the locale-0 string — every handle resolves at every locale. A fresh
// load resets the selection to locale 0 (the loc plane's reload law).

/// Locales this cart declared (1 = locale 0 only, no variants shipped).
/// Ids 0..count-1 are selectable.
pub export fn lila_loc_count() u32 {
    return c.n_locales;
}

/// The active locale (0 after every load).
pub export fn lila_loc_get() u32 {
    return c.loc_active;
}

/// Select the active locale. Returns 0 on success; ERR_BAD_HEADER (-6)
/// when loc >= the cart's declared locale count (the cart knows its
/// locales — picking one it does not ship is a host bug, loud by design;
/// WITHIN the shipped set the fallback law guarantees every handle
/// resolves). Switching never writes c.mem: the state hash moves only
/// through the different string a subsequent draw emits (the texmap
/// doctrine — presentation, not simulation).
pub export fn lila_loc_set(loc: u8) i32 {
    if (loc >= c.n_locales) return c.ERR_BAD_HEADER;
    c.loc_active = loc;
    return 0;
}

// ---------------- audio ----------------

/// Pull up to `len` i16 PCM samples (call with 735 = 44100/60 per frame,
/// AFTER lila_frame, to keep audio phase on the hash chain). Returns the
/// number of samples written.
pub export fn lila_audio_fill(dst: [*]i16, len: usize) usize {
    if (len == 0) return 0;
    const n: usize = @min(len, 16384);
    return audio.pull(dst[0..n]);
}

// ---------------- entity bridge (path B: read tables, drive transforms) ---

pub export fn lila_entity_types() i32 {
    return @intCast(c.n_entities);
}
pub export fn lila_entity_count(t: u32) i32 {
    return @intCast(ent.count(t));
}
pub export fn lila_live_ents() i32 {
    var n: i32 = 0;
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) n += @intCast(ent.count(t));
    return n;
}

/// Typed-field registry (see SPEC.md): the schema of every entity field
/// plus globals. ent == 0xFF marks a global.
pub export fn lila_tf_count() i32 {
    return @intCast(c.n_tfs);
}
pub export fn lila_tf_ent(tf: u32) i32 {
    return @intCast(c.tfEnt(tf));
}
/// Byte offset of the field inside its entity's 32-byte dense row.
pub export fn lila_tf_off(tf: u32) i32 {
    return @intCast(c.tfOff(tf));
}
/// Field width in bits.
pub export fn lila_tf_bits(tf: u32) i32 {
    return @intCast(c.tfBits(tf));
}
/// Value type code (0 = fixed Q24.8, per SPEC.md typed-field registry).
pub export fn lila_tf_vt(tf: u32) i32 {
    return @intCast(c.tfVt(tf));
}
/// 1 if the field lives in the cold row (8B stride) instead of dense.
pub export fn lila_tf_cold(tf: u32) i32 {
    return @intCast(c.tfCold(tf));
}

/// Walk live slots of a type: returns the next live index >= from, or -1.
/// Pair with lila_gen to build stable handles.
pub export fn lila_next_live(t: u32, from: u32) i32 {
    const idx = ent.nextLive(t, from);
    return if (idx == 0xFFFFFFFF) -1 else @intCast(idx);
}
pub export fn lila_gen(t: u32, idx: u32) i32 {
    return @intCast(ent.genOf(t, idx));
}

/// handle = (gen << 20) | idx — the entity's identity across respawns.
pub export fn lila_make_handle(gen: u32, idx: u32) u32 {
    return (gen << 20) | idx;
}

/// Read/write a typed field of entity `handle` (the engine's own accessors —
/// no duplicated address math). Writes are game-visible next frame.
pub export fn lila_field_read(tf: u32, handle: u32) i32 {
    return ent.fieldLoad(tf, handle);
}
pub export fn lila_field_write(tf: u32, handle: u32, v: i32) void {
    ent.fieldStore(tf, handle, v);
}

/// Read/write a global (tf with ent == 0xFF) — score, lives, wave, ...
pub export fn lila_global_read(tf: u32) i32 {
    return ent.globalLoad(tf);
}
pub export fn lila_global_write(tf: u32, v: i32) void {
    ent.globalStore(tf, v);
}

// ---------------- v25: batched entity pull (path B, one call per type) -----
//
// The per-field walk (next_live + gen + make_handle + field_read xK per
// entity) is ~3 FFI calls + K reads PER ENTITY. Measured honestly at scale
// (2048-entity type, warm): ~9 ns/read — cheap, but the audit's design
// point stands: ONE call per type per frame beats (1+K) calls per entity,
// keeps the slot cursor hot and lets the host read packed rows
// contiguously. Values are IDENTICAL to lila_field_read by construction —
// ent.fieldLoad is reused, never re-implemented.

/// Max tfs per pull — keeps row_bytes bounded and the pre-scan tiny.
pub const PULL_MAX_TFS: u32 = 32;

/// One-call batched entity read. Walks live slots of `t` in slot order
/// (lila_next_live order — deterministic), extracts the requested fields,
/// writes packed rows into `dst`:
///     row r = { u32 slot; u32 handle; i32 lanes[n_tfs]; }
///     row_bytes = 8 + 4 * n_tfs   (little-endian, no padding)
/// `slot` = entity slot index; `handle` = (gen<<20)|slot — stable identity
/// across respawns; lanes in tf-list order, each == lila_field_read(tf,
/// handle) exactly (soft-land semantics included: an out-of-registry tf
/// lane reads 0, a stale-gen/dead slot never appears in the walk).
/// Returns rows written. If the return == cap_rows, MORE live entities
/// exist — compare against lila_entity_count(t) and re-buffer.
/// Errors: -1 bad type, -2 n_tfs out of range (1..32), -3 a requested tf
/// is wider than 32 bits (f64/vec4 lanes stay on the overlay / per-field
/// APIs — rejecting loudly beats truncating silently).
pub export fn lila_ent_pull(
    t: u32,
    tfs: [*]const u16,
    n_tfs: u32,
    dst: [*]u8,
    cap_rows: u32,
) i32 {
    if (t >= c.MAX_TYPES) return -1;
    if (n_tfs == 0 or n_tfs > PULL_MAX_TFS) return -2;
    // width gate: fieldLoad is the 32-bit accessor; a 64-bit or vec4 tf
    // would truncate silently — refuse the whole call instead.
    var j: u32 = 0;
    while (j < n_tfs) : (j += 1) {
        const tf: u32 = tfs[j];
        if (tf >= c.n_tfs) continue; // soft-land lane (reads 0), like field_read
        if ((c.tfBits(tf) & 0x7F) > 32 or c.tfVt(tf) == 7) return -3;
    }
    const row_bytes: usize = 8 + 4 * @as(usize, n_tfs);
    var rows: u32 = 0;
    var from: u32 = 0;
    while (rows < cap_rows) {
        const idx = ent.nextLive(t, from);
        if (idx == 0xFFFFFFFF) break;
        from = idx + 1;
        const gen = ent.genOf(t, idx);
        const handle: u32 = (@as(u32, gen) << 20) | idx;
        const row = dst + @as(usize, rows) * row_bytes;
        std.mem.writeInt(u32, row[0..4], idx, .little);
        std.mem.writeInt(u32, row[4..8], handle, .little);
        var k: u32 = 0;
        while (k < n_tfs) : (k += 1) {
            const v = ent.fieldLoad(tfs[k], handle);
            std.mem.writeInt(i32, row[8 + 4 * @as(usize, k) ..][0..4], v, .little);
        }
        rows += 1;
    }
    return @intCast(rows);
}

// ---------------- v23 / ABI 5: pointer overlays (zero-copy) --------------
//
// The host allocates the entity arrays itself (TArray / NativeArray /
// malloc — the LilaXRow structs lilac --emit-bridges generates) and hands
// us the raw pointer. Every tick we scatter the live dense rows straight
// into that memory, in place: no marshalling, no per-field FFI calls,
// nothing for the C# GC to track. Row i mirrors entity slot i; bit0 of
// lila_meta = alive (CHECK IT before reading lanes — dead rows keep stale
// lane bytes); bits 4..15 = slot generation.

/// The loaded cartridge's interop layout hash — compare against
/// LILA_INTEROP_LAYOUT_HASH in the generated LilaInterop.h / .cs.
pub export fn lila_overlay_layout_hash() u32 {
    return overlay.layoutHash();
}

/// Interop row size in bytes for entity type t (lila_meta included).
pub export fn lila_overlay_row_bytes(t: u32) i32 {
    return overlay.rowBytes(t);
}

/// Register a host buffer as type t's mirror surface. stride may exceed the
/// row size (embed the row in a bigger host struct); cap = rows allocated.
/// 0 ok; -1 bad type; -2 layout hash mismatch (REGENERATE the interop
/// files); -3 stride < row size; -4 cap > MAX_ENT.
pub export fn lila_overlay_install(t: u32, ptr: [*]u8, stride: u32, cap: u32, layout_hash: u32) i32 {
    return overlay.install(t, ptr, stride, cap, layout_hash);
}

/// Flush every installed overlay NOW. Read-only on engine memory — the
/// hash chain, snapshots and rollback are untouched by construction.
pub export fn lila_overlay_flush() void {
    overlay.flushAll();
}

/// One tick + flush (lila_input_set BEFORE this, as with lila_frame).
pub export fn lila_overlay_tick() void {
    hostopt.historyTick();
    engine.frame();
    overlay.flushAll();
}

/// The one-call pointer-overlay pipeline (single-type games): point type 0
/// at host_ptr (entity_count rows, canonical stride) and run one full frame
/// with the flush built in. Multi-type games: install per type, then
/// lila_overlay_tick / lila_overlay_flush.
pub export fn lila_tick_pipeline(host_ptr: ?[*]u8, entity_count: u32) void {
    if (host_ptr) |p| _ = overlay.retarget0(p, entity_count);
    hostopt.historyTick();
    engine.frame();
    overlay.flushAll();
}

/// Rows written by the last flush (diagnostics). -1 = bad type.
pub export fn lila_overlay_written(t: u32) i32 {
    return overlay.written(t);
}

/// Spawn entities of type t from host interop rows (the import path —
/// boot/level loads): floats quantize through the lila_f_to_q truncation
/// here, so the result is bit-identical to host-fed lila_field_write
/// spawns. Returns the number spawned; -1 = bad type.
pub export fn lila_overlay_spawn_from(t: u32, ptr: [*]const u8, count: u32) i32 {
    return overlay.spawnFrom(t, ptr, count);
}

// ---------------- SRAM persistence ----------------

/// 256-byte battery-backed block. Copy saved bytes here BEFORE lila_init
/// (init's zeroing pass skips this range). Poll lila_sram_dirty each frame.
pub export fn lila_sram_ptr() [*]u8 {
    return c.mem[c.ADDR_SRAM ..].ptr;
}
pub export fn lila_sram_size() usize {
    return c.SRAM_BYTES;
}
pub export fn lila_sram_dirty() i32 {
    if (c.sram_dirty != 0) {
        c.sram_dirty = 0;
        return 1;
    }
    return 0;
}

// ---------------- build profile + diagnostics ----------------

pub export fn lila_cap_types() i32 {
    return @intCast(c.MAX_TYPES);
}
pub export fn lila_cap_ent() i32 {
    return @intCast(c.MAX_ENT);
}
pub export fn lila_cap_verts() i32 {
    return @intCast(c.MAX_VERTS);
}
pub export fn lila_cap_instr() i32 {
    return @intCast(c.MAX_INSTR);
}
/// Screen (viewport) size this game declared.
pub export fn lila_screen_w() i32 {
    return @intCast(c.game_w);
}
pub export fn lila_screen_h() i32 {
    return @intCast(c.game_h);
}
/// Simulation bounds (== screen when the game declared no larger world).
pub export fn lila_world_w() i32 {
    return @intCast(c.game_world_w);
}
pub export fn lila_world_h() i32 {
    return @intCast(c.game_world_h);
}
pub export fn lila_last_error() i32 {
    return c.last_error;
}
pub export fn lila_stream_dropped() i32 {
    return @intCast(c.stream_drop_total);
}
pub export fn lila_spawn_denied() i32 {
    return @intCast(c.spawn_denied_total);
}

// ============================================================================
// v23 STEP 6: DEBUGGER + PROFILER BRIDGE
// ============================================================================
//
// Exposes the lila_debug.zig module via the C ABI. The host (Unity Editor,
// Unreal Insights, VS Code debugger) consumes these to provide interactive
// debugging + profiling of LILA code alongside the host's own debugger.
//
// Determinism boundary: breakpoints and inspection are READ-ONLY on engine
// memory — they don't touch the hash chain. The lila_write_local/global
// functions DO touch the hash chain (the host is responsible — typically
// only used in debug builds).
//
// See runtime/src/lila_debug.zig for the implementation.

const debug = @import("lila_debug.zig");

// ---- Breakpoints ----

/// Set a breakpoint at (fn_idx, pc_offset). Returns bp_id (>0) or -1.
pub export fn lila_set_breakpoint(fn_idx: i32, pc: i32) i32 {
    if (fn_idx < 0 or pc < 0) return -1;
    return debug.set_breakpoint(@intCast(fn_idx), @intCast(pc));
}

/// Clear a breakpoint by id. Returns 0 on success, -1 if not found.
pub export fn lila_clear_breakpoint(bp_id: i32) i32 {
    return debug.clear_breakpoint(bp_id);
}

/// Clear all breakpoints (e.g., on hot-swap).
pub export fn lila_clear_all_breakpoints() void {
    debug.clear_all_breakpoints();
}

/// Check if the current (fn_idx, pc) hits a breakpoint. The VM calls
/// this from its step loop. Returns 1 if the host should pause, 0 otherwise.
pub export fn lila_check_breakpoint_hit(fn_idx: i32, pc: i32) i32 {
    if (fn_idx < 0 or pc < 0) return 0;
    return if (debug.check_breakpoint_hit(@intCast(fn_idx), @intCast(pc))) 1 else 0;
}

// ---- Inspection (read engine memory) ----

/// Read a local variable from the current frame. slot is the u8 operand
/// of OP_LD_LOCAL. Returns 0 if out of range.
pub export fn lila_inspect_local(slot: i32) i32 {
    if (slot < 0 or slot > 255) return 0;
    return debug.inspect_local(@intCast(slot));
}

/// Write a local variable in the current frame. Affects the hash chain.
pub export fn lila_write_local(slot: i32, value: i32) void {
    if (slot < 0 or slot > 255) return;
    debug.write_local(@intCast(slot), value);
}

/// Read a global variable. offset is the u16 operand of OP_LD_GLBL.
pub export fn lila_inspect_global(offset: i32) i32 {
    if (offset < 0 or offset > 65535) return 0;
    return debug.inspect_global(@intCast(offset));
}

/// Write a global variable. Affects the hash chain.
pub export fn lila_write_global(offset: i32, value: i32) void {
    if (offset < 0 or offset > 65535) return;
    debug.write_global(@intCast(offset), value);
}

// ---- Chrome tracing event emission (for host profiler) ----

/// Trace event callback signature: void (*)(i32 kind, const char* name, u64 ts_ns)
/// kind: 0=begin, 1=end, 2=instant
/// The host registers a callback; the VM emits events at fn entry/exit.
pub const TraceCallback = *const fn (kind: i32, name_ptr: [*]const u8, name_len: usize, ts_ns: u64) void;

var trace_cb: ?TraceCallback = null;

/// Set the trace callback (null to disable).
pub export fn lila_trace_set_callback(cb: ?TraceCallback) void {
    trace_cb = cb;
    debug.set_trace_callback(if (cb != null) struct {
        fn wrap(ev: debug.TraceEvent) void {
            if (trace_cb) |live| live(@intFromEnum(ev.kind), &ev.name, ev.name_len, ev.ts_ns);
        }
    }.wrap else null);
}

/// Emit a trace begin event. The VM calls this at fn entry.
pub export fn lila_trace_begin(name_ptr: [*]const u8, name_len: usize) void {
    if (name_len == 0 or name_len > 64) return;
    var name_buf: [64]u8 = undefined;
    @memcpy(name_buf[0..name_len], name_ptr[0..name_len]);
    debug.emit_trace(.begin, name_buf[0..name_len]);
}

/// Emit a trace end event. The VM calls this at fn exit.
pub export fn lila_trace_end(name_ptr: [*]const u8, name_len: usize) void {
    if (name_len == 0 or name_len > 64) return;
    var name_buf: [64]u8 = undefined;
    @memcpy(name_buf[0..name_len], name_ptr[0..name_len]);
    debug.emit_trace(.end, name_buf[0..name_len]);
}

/// Emit an instant event (point-in-time marker, e.g. a scene change).
pub export fn lila_trace_instant(name_ptr: [*]const u8, name_len: usize) void {
    if (name_len == 0 or name_len > 64) return;
    var name_buf: [64]u8 = undefined;
    @memcpy(name_buf[0..name_len], name_ptr[0..name_len]);
    debug.emit_trace(.instant, name_buf[0..name_len]);
}

/// Drain the trace buffer (host polls this if no callback was set).
/// Returns the number of events written to out (up to out_cap).
pub export fn lila_trace_drain(out: [*]u8, out_cap: usize) usize {
    _ = out;
    _ = out_cap;
    // The real impl packs TraceEvent structs into the byte buffer.
    // For the v23 bridge, we return 0 — the host uses the callback form.
    return 0;
}

// ---- Step (single-instruction advance) ----

/// Advance the VM by ONE instruction. Returns the new pc, or -1 if a
/// breakpoint fires this step (host should pause). The host calls this
/// in a loop for step-by-step debugging.
pub export fn lila_step() i32 {
    // v23.1: real single-step — one instruction, new pc (or -1 halted).
    // The host pauses when a breakpoint fires (lila_check_breakpoint_hit /
    // debug.paused).
    const vm = @import("vm.zig");
    return vm.dbgStepOne();
}

// ---------------- Slice 5: liblila_hal C ABI ----------------
const hal = @import("lila_hal.zig");

pub export fn lila_hal_init(ptr: [*]const u8, len: usize) i32 {
    return hal.init(ptr[0..len]);
}
pub export fn lila_hal_version() i32 {
    return hal.version();
}
pub export fn lila_hal_submit_meshlets(ptr: [*]const u8, count: u32) i32 {
    return hal.submit_meshlets(ptr[0 .. @as(usize, count) * 28], count);
}
pub export fn lila_hal_submit_analytic(kind: i32, a: i32, b: i32, cc: i32, d: i32, rgba: u32) i32 {
    return hal.submit_analytic(kind, a, b, cc, d, rgba);
}
pub export fn lila_hal_submit_hud_glyphs(ptr: [*]const u8, count: u32) i32 {
    return hal.submit_hud_glyphs(ptr[0 .. @as(usize, count) * 20], count);
}
pub export fn lila_hal_submit_2d_quads(ptr: [*]const u8, count: u32) i32 {
    return hal.submit_2d_quads(ptr[0 .. @as(usize, count) * 20], count);
}
pub export fn lila_hal_present_rgba(out: [*]u8, out_len: u32) i32 {
    return hal.present_rgba(out[0..@as(usize, out_len)]);
}
pub export fn lila_hal_play_spatial_voice(src_x: i32, src_z: i32, listen_x: i32, listen_z: i32, gain_q8: i32, wave: i32, freq_hz: i32, duration_ms: i32) i32 {
    return hal.play_spatial_voice(src_x, src_z, listen_x, listen_z, gain_q8, wave, freq_hz, duration_ms);
}
pub export fn lila_hal_pull_audio(dst: [*]i16, samples: u32) i32 {
    return hal.pull_audio(dst[0..@as(usize, samples)]);
}
pub export fn lila_hal_read_input() u32 {
    return hal.read_input();
}
pub export fn lila_hal_step_tick() i32 {
    return hal.step_tick();
}
pub export fn lila_hal_state_hash(frame: u32) u64 {
    return hal.state_hash(frame);
}
pub export fn lila_hal_snapshot_size() usize {
    return hal.snapshot_size();
}
pub export fn lila_hal_snapshot_save(dst: [*]u8, len: usize) i32 {
    return hal.snapshot_save(dst[0..len]);
}
pub export fn lila_hal_snapshot_load(src: [*]const u8, len: usize) i32 {
    return hal.snapshot_load(src[0..len]);
}
