// ===========================================================================
// AUTO-GENERATED from spec/render_spec.toml — DO NOT EDIT
// ===========================================================================
// The Table-Driven Synthesis Pipeline (compiler/build.rs) stamped this
// file from the feature manifest. Edit spec/render_spec.toml and rebuild
// (`cargo build`); never this file. Deterministic: the same spec bytes
// synthesize byte-identical output (scripts/render_gate.sh step 0).
//
// Every arm carries its spec line number (`// [spec/render_spec.toml:N]`)
// — a compile error here points at the spec entry in seconds (R2).
//
// The pipeline's 6 artifacts (R1 — all committed, no OUT_DIR):
//   compiler/src/gen_spec_registry.rs            the Rust registry (kinds/wire/limits)
//   compiler/src/gen_opcodes.rs                  the VM opcode vocabulary (consts/sig/mnemonics)
//   compiler/src/gen_spec_gates.rs               the Rust differential gates
//   runtime/src/gen_spec_registry.zig            the Zig registry + Kind/OP cross-pins
//   runtime/src/gen_gates.zig                    the Zig gate harness
//   runtime/src/gen_host_abi.zig                 the host ABI registry + export pins
//
// SPEC_HASH 0x4eafc1e71c48cdfb — FNV-1a over the spec's canonical form; the SAME
// constant is stamped into every artifact and cross-pinned by the gates.

// THE HOST ABI REGISTRY: every [[host_intrinsic]] row — the `lila_*`
// C exports of runtime/src/lila_c.zig. `zig` is the EXACT
// @typeName(@TypeOf(lila_c.<name>)) pin (param names are dropped by
// the language; callconv(.c) IS part of the type), so the comptime pins
// below make export/manifest drift a COMPILE error (SPEC-9).
//
//   public = declared in hosting/include/lila.h (SPEC-10/SPEC-12)
//   cs     = P/Invoked in hosting/unity/LilaBridge.cs (SPEC-11)
//
// Adding a host intrinsic: ONE [[host_intrinsic]] block in
// spec/render_spec.toml + the `pub export fn` body in lila_c.zig (the
// math). This registry, the pins and the mirror gates stamp out
// automatically on `cargo build`. (203 intrinsics.)


const std = @import("std");
const testing = std.testing;
const lila_c = @import("lila_c.zig");
const lila_aot_bridge = @import("lila_aot_bridge.zig");

pub const SPEC_FILE = "spec/render_spec.toml";

pub const HostIntrinsic = struct {
    name: []const u8,
    /// the @typeName pin — the exact export type string
    zig: []const u8,
    /// the export's home module (lila_c | lila_aot_bridge)
    module: []const u8,
    /// declared in hosting/include/lila.h (the documented surface)
    public: bool,
    /// P/Invoked in hosting/unity/LilaBridge.cs
    cs: bool,
    group: []const u8,
    doc: []const u8,
    /// the spec line (R2 — a failure names the manifest entry)
    line: u32,
};

pub const HOST_INTRINSICS = [_]HostIntrinsic{
    // [spec/render_spec.toml:2091] lila_abi_version — identity
    .{ .name = "lila_abi_version", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "identity", .doc = "", .line = 2091 },
    // [spec/render_spec.toml:2098] lila_engine_version — identity
    .{ .name = "lila_engine_version", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "identity", .doc = "", .line = 2098 },
    // [spec/render_spec.toml:2105] lila_name — v20_abi_4_reflection_pool_introspection
    .{ .name = "lila_name", .zig = "fn (u8, u32, u32, [*]u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v20_abi_4_reflection_pool_introspection", .doc = "Copy a reflection name into `out` (NUL-terminated); returns the length or -1 when unknown. kind: 0=entity(a=type) 1=field(a=tf) 2=fn(a=fi) 3=pool(a=pi) 4=pool field(a=pi,b=field). Requires the cartridge to ship `game { reflection: true }` (the names trailer).", .line = 2105 },
    // [spec/render_spec.toml:2113] lila_pool_count — v20_abi_4_reflection_pool_introspection
    .{ .name = "lila_pool_count", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v20_abi_4_reflection_pool_introspection", .doc = "Number of dynamic pools the cartridge declared.", .line = 2113 },
    // [spec/render_spec.toml:2121] lila_pool_cap — v20_abi_4_reflection_pool_introspection
    .{ .name = "lila_pool_cap", .zig = "fn (i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v20_abi_4_reflection_pool_introspection", .doc = "Declared capacity of pool pi (0-based), or -1.", .line = 2121 },
    // [spec/render_spec.toml:2129] lila_pool_len — v20_abi_4_reflection_pool_introspection
    .{ .name = "lila_pool_len", .zig = "fn (i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v20_abi_4_reflection_pool_introspection", .doc = "LIVE row count of pool pi (read straight from the flat image — the same bytes the hash chain covers), or -1.", .line = 2129 },
    // [spec/render_spec.toml:2137] lila_pool_fields — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_pool_fields", .zig = "fn (i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "Declared fields in pool pi's schema, -1 when pi is outside the schema.", .line = 2137 },
    // [spec/render_spec.toml:2144] lila_pool_fwidth — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_pool_fwidth", .zig = "fn (i32, i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "Cells per row for field f of pool pi (1 scalar / 2 f64/i64/u64 / 4 vec4fixed), -1 when (pi, f) is outside the schema.", .line = 2144 },
    // [spec/render_spec.toml:2151] lila_pool_fvt — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_pool_fvt", .zig = "fn (i32, i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "Schema vt tag for field f (0=fixed 1=int 2=bool 3=ang 4=f32 5=f64 7=vec4fixed 8=i64 9=u64), -1 when (pi, f) is outside the schema. Hosts LABEL lanes with the tag — the v23.1 hazard class was an f64 plane mislabeled as a 16-bit angle — so the tag rides verbatim instead of being derived.", .line = 2151 },
    // [spec/render_spec.toml:2158] lila_pool_fcol — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_pool_fcol", .zig = "fn (i32, i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "Column of field f within the pool's field plane (the width-aware prefix sum the loader laid out), -1 when (pi, f) is outside the schema.", .line = 2158 },
    // [spec/render_spec.toml:2165] lila_pool_cell_addr — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_pool_cell_addr", .zig = "fn (i32, i32, i32, i32) callconv(.c) ?[*]u8", .module = "lila_c", .public = true, .cs = false, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "Pointer to one live cell (row, lane of field f in pool pi), NULL when the tuple does not address a live cell (schema OOB, row past the live count, lane past the field width). The address is engine-flat — the same space lila_mem_ptr/lila_read32 speak.", .line = 2165 },
    // [spec/render_spec.toml:2172] lila_pool_cell_read — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_pool_cell_read", .zig = "fn (i32, i32, i32, i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "Checked cell read: the i32 cell value, 0 when the tuple does not address a live cell (the stale-reads-zero contract).", .line = 2172 },
    // [spec/render_spec.toml:2179] lila_pool_cell_write — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_pool_cell_write", .zig = "fn (i32, i32, i32, i32, i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "Checked cell write: 0 when the value landed (the game's next PL_LD of this cell reads it), -1 when the tuple does not address a live cell. Legal between ticks, like every other host poke.", .line = 2179 },
    // [spec/render_spec.toml:2186] lila_mem_mb — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_mem_mb", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "The flat-image size of this engine build, in MB (the v20 memory tier).", .line = 2186 },
    // [spec/render_spec.toml:2194] lila_set_light3d — abi_6_v23_7_part_3_pool_cell_addressing
    .{ .name = "lila_set_light3d", .zig = "fn (u32) callconv(.c) void", .module = "lila_c", .public = true, .cs = false, .group = "abi_6_v23_7_part_3_pool_cell_addressing", .doc = "v35: the v16 light3d knob from the host chair — the runner's --light3d for embedders. Render-only STREAM-content policy: the knob picks the 3D emit path's shading (flat Lambert vs the default depth cue) for every Mosaic GPU host AND every drawlist expansion (the oracle rows a GPU host falls back to; the CPU raster that once consumed this retired in v66). It is NOT hashed state — the sim, snapshots, rollback and replays are bit-identical with the knob either way (the runner has flipped it per-CLI since v16). The knob persists across lila_init/ hot_swap (a load-time global, never reset); hosts that want the boot default re-assert after every cart load, the install_atlas doctrine.", .line = 2194 },
    // [spec/render_spec.toml:2201] lila_render_knobs — v36_framebuffer_knob_surface_the_wasm_tier_s_twin
    .{ .name = "lila_render_knobs", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = false, .cs = false, .group = "v36_framebuffer_knob_surface_the_wasm_tier_s_twin", .doc = "", .line = 2201 },
    // [spec/render_spec.toml:2207] lila_set_render_knob — v36_framebuffer_knob_surface_the_wasm_tier_s_twin
    .{ .name = "lila_set_render_knob", .zig = "fn (u32, u32) callconv(.c) void", .module = "lila_c", .public = false, .cs = false, .group = "v36_framebuffer_knob_surface_the_wasm_tier_s_twin", .doc = "", .line = 2207 },
    // [spec/render_spec.toml:2213] lila_light3d — v36_framebuffer_knob_surface_the_wasm_tier_s_twin
    .{ .name = "lila_light3d", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v36_framebuffer_knob_surface_the_wasm_tier_s_twin", .doc = "Read the knob back (1/0) — the ABI round-trip proof.", .line = 2213 },
    // [spec/render_spec.toml:2220] lila_init — lifecycle
    .{ .name = "lila_init", .zig = "fn ([*]const u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "lifecycle", .doc = "Load a .libyte (v1..v4) and run its init() fns. Returns 0 on success, a loader error code otherwise (lila_last_error mirrors it).", .line = 2220 },
    // [spec/render_spec.toml:2228] lila_hot_swap — lifecycle
    .{ .name = "lila_hot_swap", .zig = "fn ([*]const u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "lifecycle", .doc = "Live reload of a new .libyte, preserving entity+globals state when the schema signature matches (the live-coding primitive). Returns 1 if state was preserved, 0 if it was a full re-init.", .line = 2228 },
    // [spec/render_spec.toml:2236] lila_frame — the_frame
    .{ .name = "lila_frame", .zig = "fn () callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "the_frame", .doc = "One 60Hz simulation tick. Runs updates, auto-integration, draws (into the render stream), decays screen-shake, advances the frame counter. When the opt-in history ring is armed (lila_history_start), the PREVIOUS frame's settled (post-audio-pull) state is delta-captured first — exactly the state the canonical hash contract hashes, so seeks restore hash-identical states. Read-only pass: the simulation and its hash chain are untouched.", .line = 2236 },
    // [spec/render_spec.toml:2244] lila_tick — the_frame
    .{ .name = "lila_tick", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = true, .group = "the_frame", .doc = "Current frame counter (the u32 at address 0x04).", .line = 2244 },
    // [spec/render_spec.toml:2252] lila_input_set — input
    .{ .name = "lila_input_set", .zig = "fn (u32) callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "input", .doc = "Write the input bitmask BEFORE calling lila_frame(). Bit i = key i as the game's key() queries define it (v16 demo: 0=left 1=right 2=up 3=fire). Edge registers (key_pressed/key_released) are maintained automatically by the engine for games that use them.", .line = 2252 },
    // [spec/render_spec.toml:2260] lila_input_get — input
    .{ .name = "lila_input_get", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = true, .group = "input", .doc = "", .line = 2260 },
    // [spec/render_spec.toml:2267] lila_state_hash — determinism_primitives
    .{ .name = "lila_state_hash", .zig = "fn (u32) callconv(.c) u64", .module = "lila_c", .public = true, .cs = true, .group = "determinism_primitives", .doc = "The CURRENT chain hash (v25: the incremental two-level Merkle chain — write-tracked dirty pages, per-page cached Wyhash, in-order L1 roots). Pure integer math, identical on every platform. Call AFTER stepping the f-th frame, passing the same 0-based f the runner's movies use. Movies the CURRENT engine records (LIR v3) store these values.", .line = 2267 },
    // [spec/render_spec.toml:2275] lila_state_hash_legacy — determinism_primitives
    .{ .name = "lila_state_hash_legacy", .zig = "fn (u32) callconv(.c) u64", .module = "lila_c", .public = true, .cs = false, .group = "determinism_primitives", .doc = "The v1-v24 chain hash: Wyhash over (frame, full flat memory, host scalars) in one streaming pass. Movies recorded before v25 (LIR v1/v2) store THESE values — hosts verifying old movies against this ABI pick the definition by the movie's version word, exactly like the runner. Slow by design; never call it per-frame for new recordings.", .line = 2275 },
    // [spec/render_spec.toml:2282] lila_cart_hash — determinism_primitives
    .{ .name = "lila_cart_hash", .zig = "fn () callconv(.c) u64", .module = "lila_c", .public = true, .cs = false, .group = "determinism_primitives", .doc = "v26.5: FNV-1a 64 over the loaded cart blob — the pairing stamp for guarded AOT installs. Hosts pass the compiler's stamp (from the cart's AOT .so, lila_aot_cart_hash()) to lila_aot_install_for_cart; a value differing from THIS hash means the table was built for another image and the install refuses. 0 before the first successful load.", .line = 2282 },
    // [spec/render_spec.toml:2289] lila_snapshot_size — determinism_primitives
    .{ .name = "lila_snapshot_size", .zig = "fn () callconv(.c) usize", .module = "lila_c", .public = true, .cs = true, .group = "determinism_primitives", .doc = "Byte size of an LSA1 save-state image (44 + MEM_SIZE).", .line = 2289 },
    // [spec/render_spec.toml:2297] lila_snapshot_save — determinism_primitives
    .{ .name = "lila_snapshot_save", .zig = "fn ([*]u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "determinism_primitives", .doc = "Serialize the ENTIRE engine state (a 2MB memcpy) into dst as an LSA1 image — the \\\"save anywhere, instantly\\\" primitive. Returns 0 on success, -1 if the buffer is too small.", .line = 2297 },
    // [spec/render_spec.toml:2305] lila_snapshot_load — determinism_primitives
    .{ .name = "lila_snapshot_load", .zig = "fn ([*]const u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "determinism_primitives", .doc = "Restore an LSA1 image (another memcpy back + interpreter reset). Returns the stored frame number (>= 0), or -1 if rejected. Rejection causes are distinguishable via lila_last_error (G0.3): ERR_SNAP_MAGIC (not an LSA image), ERR_SNAP_VERSION (future format or missing migration step), ERR_SNAP_SIZE (wrong memory tier / truncated), or ERR_SNAP_SCHEMA (the image was saved by a DIFFERENT cartridge — loading it was silent corruption before this gate existed).", .line = 2305 },
    // [spec/render_spec.toml:2313] lila_mem_ptr — memory_bridge
    .{ .name = "lila_mem_ptr", .zig = "fn () callconv(.c) [*]u8", .module = "lila_c", .public = true, .cs = true, .group = "memory_bridge", .doc = "Direct pointer to the flat engine memory. READ by convention; the sanctioned host-writable words are input (0x00) and camera (0x54..0x6C).", .line = 2313 },
    // [spec/render_spec.toml:2321] lila_mem_size — memory_bridge
    .{ .name = "lila_mem_size", .zig = "fn () callconv(.c) usize", .module = "lila_c", .public = true, .cs = true, .group = "memory_bridge", .doc = "", .line = 2321 },
    // [spec/render_spec.toml:2328] lila_asset_ptr — v24_the_asset_plane_p24_plane_split
    .{ .name = "lila_asset_ptr", .zig = "fn () callconv(.c) [*]u8", .module = "lila_c", .public = true, .cs = false, .group = "v24_the_asset_plane_p24_plane_split", .doc = "Plane base for host streaming (write at boot; read any time).", .line = 2328 },
    // [spec/render_spec.toml:2335] lila_asset_size — v24_the_asset_plane_p24_plane_split
    .{ .name = "lila_asset_size", .zig = "fn () callconv(.c) usize", .module = "lila_c", .public = true, .cs = false, .group = "v24_the_asset_plane_p24_plane_split", .doc = "Plane capacity in bytes (profile knob ASSET_MB).", .line = 2335 },
    // [spec/render_spec.toml:2342] lila_asset_len — v24_the_asset_plane_p24_plane_split
    .{ .name = "lila_asset_len", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v24_the_asset_plane_p24_plane_split", .doc = "Bytes installed by the cartridge's embedded trailer (host extends past this at its own risk — reads past it land on whatever the host left).", .line = 2342 },
    // [spec/render_spec.toml:2349] lila_read32 — v24_the_asset_plane_p24_plane_split
    .{ .name = "lila_read32", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v24_the_asset_plane_p24_plane_split", .doc = "Read a 32-bit word at an engine address (see the address map in lila.h).", .line = 2349 },
    // [spec/render_spec.toml:2357] lila_write32 — v24_the_asset_plane_p24_plane_split
    .{ .name = "lila_write32", .zig = "fn (u32, i32) callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "v24_the_asset_plane_p24_plane_split", .doc = "Write a 32-bit word at an engine address. For host-fed state ONLY (input, camera, scene). Writing simulation words diverges recorded timelines — deterministic, but no longer the same movie.", .line = 2357 },
    // [spec/render_spec.toml:2365] lila_stream_ptr — render_stream_path_a_render_the_game_s_draws
    .{ .name = "lila_stream_ptr", .zig = "fn () callconv(.c) [*]const u8", .module = "lila_c", .public = true, .cs = true, .group = "render_stream_path_a_render_the_game_s_draws", .doc = "Pointer to the vertex stream filled by this frame's draw fns: count x 14-byte verts (i16 x, i16 y, u16 uv, u32 rgba, u16 token), screen-space pixels. Rasterized by the runner/wasm host; a Unity or Unreal host can turn the same records into quads/meshes instead.", .line = 2365 },
    // [spec/render_spec.toml:2373] lila_stream_count — render_stream_path_a_render_the_game_s_draws
    .{ .name = "lila_stream_count", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "render_stream_path_a_render_the_game_s_draws", .doc = "", .line = 2373 },
    // [spec/render_spec.toml:2380] lila_stream_batches — v17_2_host_services_hostopt_zig
    .{ .name = "lila_stream_batches", .zig = "fn (*i32) callconv(.c) [*]const hostopt.CBatch", .module = "lila_c", .public = true, .cs = true, .group = "v17_2_host_services_hostopt_zig", .doc = "Batched feed for instanced rendering: the same verts, grouped by token, stable within groups, batches in first-appearance (painter) order. *out_count == 0 -> fall back to the raw stream above.", .line = 2380 },
    // [spec/render_spec.toml:2388] lila_stream_sorted_ptr — v17_2_host_services_hostopt_zig
    .{ .name = "lila_stream_sorted_ptr", .zig = "fn () callconv(.c) [*]const u8", .module = "lila_c", .public = true, .cs = true, .group = "v17_2_host_services_hostopt_zig", .doc = "", .line = 2388 },
    // [spec/render_spec.toml:2395] lila_drawlist_count — v27_draw_list_drawlist_zig_the_p25_gpu_feed
    .{ .name = "lila_drawlist_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v27_draw_list_drawlist_zig_the_p25_gpu_feed", .doc = "", .line = 2395 },
    // [spec/render_spec.toml:2401] lila_drawlist_instances — v27_draw_list_drawlist_zig_the_p25_gpu_feed
    .{ .name = "lila_drawlist_instances", .zig = "fn () callconv(.c) [*]const drawlist.Instance", .module = "lila_c", .public = true, .cs = false, .group = "v27_draw_list_drawlist_zig_the_p25_gpu_feed", .doc = "The raw capture in DRAW ORDER (matches the stream's sprite-draw order). Each record: LILA_INSTANCE_STRIDE bytes (bx i32, by i32, scale i32, rgba u32, sprite u16, rot i16, pad u16 — see lila.h).", .line = 2401 },
    // [spec/render_spec.toml:2408] lila_drawlist_batch_count — v27_draw_list_drawlist_zig_the_p25_gpu_feed
    .{ .name = "lila_drawlist_batch_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v27_draw_list_drawlist_zig_the_p25_gpu_feed", .doc = "Instances grouped by sprite for instanced draws: batches in first-appearance (painter's) order; within a batch, draw order is kept.", .line = 2408 },
    // [spec/render_spec.toml:2415] lila_drawlist_batches — v27_draw_list_drawlist_zig_the_p25_gpu_feed
    .{ .name = "lila_drawlist_batches", .zig = "fn () callconv(.c) [*]const drawlist.IBatch", .module = "lila_c", .public = true, .cs = false, .group = "v27_draw_list_drawlist_zig_the_p25_gpu_feed", .doc = "", .line = 2415 },
    // [spec/render_spec.toml:2421] lila_drawlist_sorted_ptr — v27_draw_list_drawlist_zig_the_p25_gpu_feed
    .{ .name = "lila_drawlist_sorted_ptr", .zig = "fn () callconv(.c) [*]const drawlist.Instance", .module = "lila_c", .public = true, .cs = false, .group = "v27_draw_list_drawlist_zig_the_p25_gpu_feed", .doc = "", .line = 2421 },
    // [spec/render_spec.toml:2427] lila_drawlist_dropped_frame — v27_draw_list_drawlist_zig_the_p25_gpu_feed
    .{ .name = "lila_drawlist_dropped_frame", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v27_draw_list_drawlist_zig_the_p25_gpu_feed", .doc = "Drops THIS frame (vert-budget or instance-budget overflows). Nonzero means the list is not a complete representation of the frame's sprite draws — the raw stream is authoritative for that frame.", .line = 2427 },
    // [spec/render_spec.toml:2434] lila_drawlist_dropped_total — v27_draw_list_drawlist_zig_the_p25_gpu_feed
    .{ .name = "lila_drawlist_dropped_total", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v27_draw_list_drawlist_zig_the_p25_gpu_feed", .doc = "Lifetime diagnostic (wraps at 2^32; not snapshot state).", .line = 2434 },
    // [spec/render_spec.toml:2441] lila_drawlist_expand — v27_draw_list_drawlist_zig_the_p25_gpu_feed
    .{ .name = "lila_drawlist_expand", .zig = "fn (u32, [*]u8, usize) callconv(.c) usize", .module = "lila_c", .public = true, .cs = false, .group = "v27_draw_list_drawlist_zig_the_p25_gpu_feed", .doc = "The oracle expansion: instance `idx` -> nv packed 14-byte verts, byte- identical to the stream slice that draw emitted. Returns bytes written (nv*14), or 0 (bad index / cap too small). Hosts use this to verify their GPU quad expansion against the engine's own math.", .line = 2441 },
    // [spec/render_spec.toml:2448] lila_drawlist_mesh_count — v32_textured_mesh_instance_feed_drawlist_zig
    .{ .name = "lila_drawlist_mesh_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v32_textured_mesh_instance_feed_drawlist_zig", .doc = "", .line = 2448 },
    // [spec/render_spec.toml:2454] lila_drawlist_mesh_instances — v32_textured_mesh_instance_feed_drawlist_zig
    .{ .name = "lila_drawlist_mesh_instances", .zig = "fn () callconv(.c) [*]const drawlist.MeshInstance", .module = "lila_c", .public = true, .cs = false, .group = "v32_textured_mesh_instance_feed_drawlist_zig", .doc = "The raw capture in DRAW ORDER. Each record: LILA_MESH_INSTANCE_STRIDE bytes (see lila.h — v_arr/uv_arr/i_arr/tex u16, mx/my/mz i32, yaw i16, pad u16, rgba u32, camx/camy/camz/camyaw/campitch i32).", .line = 2454 },
    // [spec/render_spec.toml:2461] lila_drawlist_mesh_batch_count — v32_textured_mesh_instance_feed_drawlist_zig
    .{ .name = "lila_drawlist_mesh_batch_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v32_textured_mesh_instance_feed_drawlist_zig", .doc = "Instances grouped by (mesh, texture): first-appearance batch order, draw order within. batchCount 0 with count > 0 = more distinct meshes than the sorted feed carries — use raw draw order.", .line = 2461 },
    // [spec/render_spec.toml:2468] lila_drawlist_mesh_batches — v32_textured_mesh_instance_feed_drawlist_zig
    .{ .name = "lila_drawlist_mesh_batches", .zig = "fn () callconv(.c) [*]const drawlist.MBatch", .module = "lila_c", .public = true, .cs = false, .group = "v32_textured_mesh_instance_feed_drawlist_zig", .doc = "", .line = 2468 },
    // [spec/render_spec.toml:2474] lila_drawlist_mesh_sorted_ptr — v32_textured_mesh_instance_feed_drawlist_zig
    .{ .name = "lila_drawlist_mesh_sorted_ptr", .zig = "fn () callconv(.c) [*]const drawlist.MeshInstance", .module = "lila_c", .public = true, .cs = false, .group = "v32_textured_mesh_instance_feed_drawlist_zig", .doc = "", .line = 2474 },
    // [spec/render_spec.toml:2480] lila_drawlist_mesh_dropped_frame — v32_textured_mesh_instance_feed_drawlist_zig
    .{ .name = "lila_drawlist_mesh_dropped_frame", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v32_textured_mesh_instance_feed_drawlist_zig", .doc = "Drops THIS frame (instance budget / mid-draw stream truncation): nonzero -> the mesh list is incomplete, the raw stream is authoritative.", .line = 2480 },
    // [spec/render_spec.toml:2487] lila_drawlist_mesh_expand — v32_textured_mesh_instance_feed_drawlist_zig
    .{ .name = "lila_drawlist_mesh_expand", .zig = "fn (u32, [*]u8, usize) callconv(.c) usize", .module = "lila_c", .public = true, .cs = false, .group = "v32_textured_mesh_instance_feed_drawlist_zig", .doc = "The oracle expansion: mesh instance `idx` -> the draw's packed 14-byte stream verts (wire/lit/flat + clip, all with the record's UVs), byte- identical to what the draw emitted. Returns bytes written or 0 (bad index / cap too small / stale arrays). Worst case cap: 256 tris x 18 wire verts x 14 = 64512. Same-frame exact — the arrays are read LIVE, so expand right after the frame (the way the content test does).", .line = 2487 },
    // [spec/render_spec.toml:2494] lila_array_count — v32_mesh_geometry_abi_static_array_reads_for_the_gpu_upload
    .{ .name = "lila_array_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v32_mesh_geometry_abi_static_array_reads_for_the_gpu_upload", .doc = "Number of declared arrays (the v11 arrays plane).", .line = 2494 },
    // [spec/render_spec.toml:2501] lila_array_cells — v32_mesh_geometry_abi_static_array_reads_for_the_gpu_upload
    .{ .name = "lila_array_cells", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v32_mesh_geometry_abi_static_array_reads_for_the_gpu_upload", .doc = "The array's capacity in CELLS (a fixed/int cell = 4 bytes; an f64 array stores each element in 2 cells). -1 = bad id.", .line = 2501 },
    // [spec/render_spec.toml:2508] lila_array_ptr — v32_mesh_geometry_abi_static_array_reads_for_the_gpu_upload
    .{ .name = "lila_array_ptr", .zig = "fn (u32) callconv(.c) ?[*]const u8", .module = "lila_c", .public = true, .cs = false, .group = "v32_mesh_geometry_abi_static_array_reads_for_the_gpu_upload", .doc = "Pointer to the array's cell plane inside the engine image (read-only for the host: c.mem, little-endian i32 cells). NULL = bad id. The mesh vocabulary on top: verts = 3 cells per unique vertex, uvs = 2 cells (each 0..65535 sprite-local normalized), idx = 1 cell per corner.", .line = 2508 },
    // [spec/render_spec.toml:2515] lila_mosaic_reset — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_reset", .zig = "fn () callconv(.c) void", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "Clear the analytic plane (also happens on every lila_init/hot_swap — a new cartridge means new content, the texmap rule).", .line = 2515 },
    // [spec/render_spec.toml:2522] lila_mosaic_build — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_build", .zig = "fn ([*]const mosaic.PrimSpec, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "Validate + pack a host spec table (n rows of LilaPrimSpec — the extern layout lila.h documents, 60 B/row) into the resident SoA rows. The bounding radius is COMPUTED here per kind — callers cannot lie about it. Returns 0, or a named code (lila_mosaic_error_name); a BadSpec names its row through lila_mosaic_bad_row.", .line = 2522 },
    // [spec/render_spec.toml:2529] lila_mosaic_count — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "Resident prim count (0 until a successful build).", .line = 2529 },
    // [spec/render_spec.toml:2536] lila_mosaic_hot_ptr — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_hot_ptr", .zig = "fn () callconv(.c) ?[*]const mosaic.HotRow", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The resident hot rows (16 B/prim: cx, cy, cz, rb f32) — upload once per scene. NULL before a build.", .line = 2536 },
    // [spec/render_spec.toml:2543] lila_mosaic_cold_ptr — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_cold_ptr", .zig = "fn () callconv(.c) ?[*]const mosaic.ColdRow", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The resident cold rows (48 B/prim: quat, k-coeffs, slab, kind, token, rgba — the layout lila.h documents) — upload once per scene.", .line = 2543 },
    // [spec/render_spec.toml:2550] lila_mosaic_frame — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_frame", .zig = "fn (u32, u32, f32, f32, f32, f32, f32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "One frame's constants: camera + position, prep + plan into the bridge statics. Returns the frame's MARK COUNT (>= 0 — size the bins' flat array to exactly this many u16), or a named error. Must follow a successful build; invalidates the previous frame.", .line = 2550 },
    // [spec/render_spec.toml:2557] lila_mosaic_tiles — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_tiles", .zig = "fn (*u32, *u32) callconv(.c) void", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The current camera's tile grid — counts is ntx*nty u16, offsets is ntx*nty+1 u32 (call after lila_mosaic_frame).", .line = 2557 },
    // [spec/render_spec.toml:2564] lila_mosaic_prep_ptr — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_prep_ptr", .zig = "fn () callconv(.c) ?[*]const mosaic.Prep", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The per-frame prep rows (76 B/prim: the reject/skip constants + the world->local rotation) — upload once per frame, or read CPU-side. NULL before frame().", .line = 2564 },
    // [spec/render_spec.toml:2571] lila_mosaic_order_ptr — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_order_ptr", .zig = "fn () callconv(.c) ?[*]const u16", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The frame's draw order (n u16 prim ids, near-first, id-stable within a bucket — the record the bins admit, in order). NULL before frame().", .line = 2571 },
    // [spec/render_spec.toml:2578] lila_mosaic_marks — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_marks", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The mark count of the planned frame (the value frame() returned).", .line = 2578 },
    // [spec/render_spec.toml:2585] lila_mosaic_bins — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_bins", .zig = "fn ([*]u16, u32, [*]u32, u32, [*]u16, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "Fill the host's CSR walk lists from the plan (the module's buildBinsPlanned, verbatim, over host memory): every tile list is near-to-far. Returns 0 or a named code (cap = flat too small).", .line = 2585 },
    // [spec/render_spec.toml:2592] lila_mosaic_render_tile — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_render_tile", .zig = "fn (u32, u32, [*]mosaic.Hit, u32, ?*mosaic.Stats) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The CPU ORACLE render: tile (tx, ty) -> packed LilaHit rows (npx*npy, row-major within the tile). The tile's list is assembled from the same plan the bins were filled from — oracle and feed cannot disagree. Returns rows written, or a named code. out_stats is optional profiling counters (may be NULL).", .line = 2592 },
    // [spec/render_spec.toml:2599] lila_mosaic_trace — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_trace", .zig = "fn (u32, f32, f32, f32, *f32, *u8) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "EXACT closed-form raycast vs prim `id` (origin = frame()'s camera; dir need not be normalized — t is in the dir's units). Writes out_t + out_detail (lila.h's table). Returns 1 hit / 0 miss / < 0 error.", .line = 2599 },
    // [spec/render_spec.toml:2606] lila_mosaic_normal — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_normal", .zig = "fn (u32, f32, f32, f32, f32, u8, *[3]f32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The hit's world normal (outward, unit) — pass back the (t, detail) lila_mosaic_trace returned. Analytic gradient; one code path with the pixel loop. Returns 0 / < 0.", .line = 2606 },
    // [spec/render_spec.toml:2613] lila_mosaic_bad_row — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_bad_row", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "The 0-based spec row that failed the last lila_mosaic_build (-1 = the last build passed).", .line = 2613 },
    // [spec/render_spec.toml:2620] lila_mosaic_error_name — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_mosaic_error_name", .zig = "fn (i32, [*]u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "NUL-terminated name of a lila_mosaic_* error code (the pak's loud contract): writes at most cap-1 bytes, returns the full length, -1 unknown.", .line = 2620 },
    // [spec/render_spec.toml:2627] lila_delta_max — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_delta_max", .zig = "fn () callconv(.c) usize", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "Delta snapshots vs a full LSA1 base: lila_delta_save encodes only the changed words (+ host scalars); lila_delta_load reconstructs through the same verified LSA1 path. Returns bytes written / frame or -1.", .line = 2627 },
    // [spec/render_spec.toml:2634] lila_delta_save — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_delta_save", .zig = "fn ([*]const u8, usize, [*]u8, usize) callconv(.c) usize", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "", .line = 2634 },
    // [spec/render_spec.toml:2640] lila_delta_load — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_delta_load", .zig = "fn ([*]const u8, usize, [*]const u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "", .line = 2640 },
    // [spec/render_spec.toml:2646] lila_delta_tracking_enable — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_delta_tracking_enable", .zig = "fn (bool) callconv(.c) void", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "v26.2: OPT IN to page-tracked delta encoding. While enabled, every engine store also marks a page bitmap that drains ONLY when a full snapshot is captured — so a lila_delta_save against the image saved at the LAST capture compares only the pages that actually changed (O(changed pages) instead of O(image)). Deltas against any other base (older checkpoints, interleaved ring saves, post-restore states) automatically take the exact full-scan path — never stale, never wrong; the emitted region format is byte-identical either way. Costs one byte store per store-span while ON; zero when OFF (default). Call before the capture that becomes your delta base.", .line = 2646 },
    // [spec/render_spec.toml:2653] lila_delta_tracked_hits — v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig
    .{ .name = "lila_delta_tracked_hits", .zig = "fn () callconv(.c) u64", .module = "lila_c", .public = true, .cs = false, .group = "v74_abi_8_the_mosaic_analytic_feed_lila_mosaic_zig", .doc = "Diagnostics: how many lila_delta_save calls took the page-tracked fast path so far. Lets a host VERIFY its save-base-then-delta flow actually arms tracking (the frame gate silently falls back to the exact full scan on any other pairing — correct, but hosts paying for O(changed) want to know it engaged).", .line = 2653 },
    // [spec/render_spec.toml:2660] lila_tables_install — v19_execution_as_data_tables
    .{ .name = "lila_tables_install", .zig = "fn ([*]const u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v19_execution_as_data_tables", .doc = "", .line = 2660 },
    // [spec/render_spec.toml:2667] lila_tables_stats — v19_execution_as_data_tables
    .{ .name = "lila_tables_stats", .zig = "fn (*u64, *u64, *u64, *u64, *u32) callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "v19_execution_as_data_tables", .doc = "Aggregate table telemetry (hits/misses/spot-checks/mismatches) for dashboards and tests. OUTSIDE the hashed memory — diagnostics only.", .line = 2667 },
    // [spec/render_spec.toml:2675] lila_pak_load — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_load", .zig = "fn ([*]const u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2675 },
    // [spec/render_spec.toml:2681] lila_pak_clear — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_clear", .zig = "fn () callconv(.c) void", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2681 },
    // [spec/render_spec.toml:2687] lila_pak_region_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_region_count", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2687 },
    // [spec/render_spec.toml:2693] lila_pak_region — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_region", .zig = "fn (u32, [*]u8, *u32, *u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "One region manifest row: the 4-byte tag, the per-tag index (the manifest's meshes[i] binds MESH region i to its entity name — the host reads the LMAN region's JSON for names), and the payload length.", .line = 2693 },
    // [spec/render_spec.toml:2700] lila_pak_region_ptr — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_region_ptr", .zig = "fn (u32) callconv(.c) ?[*]const u8", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "The verified region bytes (zero-copy, inside the borrowed buffer). Region 0 is always LMAN — the JSON manifest, host-interpreted.", .line = 2700 },
    // [spec/render_spec.toml:2707] lila_pak_mesh_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_count", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2707 },
    // [spec/render_spec.toml:2713] lila_pak_mesh_region — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_region", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "The region ordinal this mesh's FGM1 lives at (region tag MESH).", .line = 2713 },
    // [spec/render_spec.toml:2720] lila_pak_mesh_vert_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_vert_count", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "FGM1 packed verts: n rows x 12 bytes (i16x3 pos + i8x2 octa normal + u16x2 uv). Dequantize with the mesh's bbox: pos = bb_min + q/32767 * bb_extent (lila_pak_mesh_bbox) — the host-side recipe the probes pin.", .line = 2720 },
    // [spec/render_spec.toml:2727] lila_pak_mesh_verts — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_verts", .zig = "fn (u32) callconv(.c) ?[*]const u8", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2727 },
    // [spec/render_spec.toml:2733] lila_pak_mesh_tri_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_tri_count", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2733 },
    // [spec/render_spec.toml:2739] lila_pak_mesh_indices — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_indices", .zig = "fn (u32) callconv(.c) ?[*]const u32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2739 },
    // [spec/render_spec.toml:2745] lila_pak_mesh_meshlet_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_meshlet_count", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "The meshlet table — 32-byte extern rows, zero-copy into the pack: (tri_first, tri_count, vert_first, vert_count, center f32[3], radius f32). Tri ranges tile [0, tri_count) and vert ranges tile [0, vert_count) exactly (validated at load — the writer partitions the streams); center/radius are world-space culling bounds.", .line = 2745 },
    // [spec/render_spec.toml:2752] lila_pak_mesh_meshlets — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_meshlets", .zig = "fn (u32) callconv(.c) ?[*]const pak.MeshletView", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2752 },
    // [spec/render_spec.toml:2758] lila_pak_mesh_lod_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_lod_count", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "The LOD ladder (may be 0 levels — full detail is \\\"draw all meshlets\\\"). 28-byte extern rows: (first_id, n_ids, max_error, center f32[3], radius) — first_id indexes THIS mesh's flat id list (lila_pak_mesh_lod_ids), the ids are meshlet ordinals in the forge's merge order, max_error is the measured bound growth in world units.", .line = 2758 },
    // [spec/render_spec.toml:2765] lila_pak_mesh_lods — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_lods", .zig = "fn (u32) callconv(.c) ?[*]const pak.LodView", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2765 },
    // [spec/render_spec.toml:2771] lila_pak_mesh_lod_ids — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_lod_ids", .zig = "fn (u32) callconv(.c) ?[*]const u32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2771 },
    // [spec/render_spec.toml:2777] lila_pak_mesh_bbox — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_bbox", .zig = "fn (u32, *[3]f32, *[3]f32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2777 },
    // [spec/render_spec.toml:2783] lila_pak_rig_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_count", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2783 },
    // [spec/render_spec.toml:2789] lila_pak_rig_region — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_region", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "The region ordinal this rig's RIG1 lives at.", .line = 2789 },
    // [spec/render_spec.toml:2796] lila_pak_rig_mesh — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_mesh", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "The paired mesh's ordinal in the mesh table (the join).", .line = 2796 },
    // [spec/render_spec.toml:2803] lila_pak_mesh_rig — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_mesh_rig", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "The rig completing mesh m, or -1 when the mesh is STATIC (no RIG1 region carries m's tag index — the mixed-file law's runtime face; the same \\\"no answer\\\" -1 the mesh queries serve for not-loaded/OOB).", .line = 2803 },
    // [spec/render_spec.toml:2810] lila_pak_rig_joint_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_joint_count", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2810 },
    // [spec/render_spec.toml:2816] lila_pak_rig_vert_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_vert_count", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "== the paired MESH's own vert count (the cross-section law, re-served).", .line = 2816 },
    // [spec/render_spec.toml:2823] lila_pak_rig_parents — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_parents", .zig = "fn (u32) callconv(.c) ?[*]const i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "joint_count rows, i32; -1 = no parent in this skin; PARENTS-FIRST.", .line = 2823 },
    // [spec/render_spec.toml:2830] lila_pak_rig_ibms — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_ibms", .zig = "fn (u32) callconv(.c) ?[*]const f32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "joint_count x 16 f32, column-major (the LILA m4 order AND Unity's Matrix4x4 — cells 12/13/14 are the translation).", .line = 2830 },
    // [spec/render_spec.toml:2837] lila_pak_rig_rest_tr — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_rest_tr", .zig = "fn (u32) callconv(.c) ?[*]const f32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "joint_count x 3 f32 (the rest translation).", .line = 2837 },
    // [spec/render_spec.toml:2844] lila_pak_rig_rest_rq — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_rest_rq", .zig = "fn (u32) callconv(.c) ?[*]const f32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "joint_count x 4 f32, xyzw (the glTF order IS Unity's).", .line = 2844 },
    // [spec/render_spec.toml:2851] lila_pak_rig_influences — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_rig_influences", .zig = "fn (u32) callconv(.c) ?[*]const pak.RigInfluence", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "vert_count rows of 12 B (row i pairs with MESH vert i).", .line = 2851 },
    // [spec/render_spec.toml:2858] lila_pak_error_name — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_pak_error_name", .zig = "fn (i32, [*]u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "The named text for a lila_pak_* error code (NUL-terminated into out, at most cap-1 bytes; returns the full length, -1 unknown). The loud contract, consumable: the probes and negtests grep these strings.", .line = 2858 },
    // [spec/render_spec.toml:2865] lila_history_start — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_history_start", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2865 },
    // [spec/render_spec.toml:2871] lila_history_stop — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_history_stop", .zig = "fn () callconv(.c) void", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2871 },
    // [spec/render_spec.toml:2877] lila_history_begin — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_history_begin", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2877 },
    // [spec/render_spec.toml:2883] lila_history_frames — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_history_frames", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2883 },
    // [spec/render_spec.toml:2889] lila_history_seek — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_history_seek", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2889 },
    // [spec/render_spec.toml:2895] lila_sprite_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_sprite_count", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "Sprite manifest (Path B asset discovery): the loader's sprite table, same 14B vert layout as the render stream. Build placeholder meshes/textures from these at boot — per game, no game-specific code.", .line = 2895 },
    // [spec/render_spec.toml:2902] lila_sprite_vert_count — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_sprite_vert_count", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2902 },
    // [spec/render_spec.toml:2908] lila_sprite_verts — v49_abi_7_the_pack_p26_1
    .{ .name = "lila_sprite_verts", .zig = "fn (u32) callconv(.c) ?[*]const u8", .module = "lila_c", .public = true, .cs = false, .group = "v49_abi_7_the_pack_p26_1", .doc = "", .line = 2908 },
    // [spec/render_spec.toml:2914] lila_texture_install — v29_texture_mapping_plane_render_interpretation
    .{ .name = "lila_texture_install", .zig = "fn (u16, u16, u16, u16, u16) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v29_texture_mapping_plane_render_interpretation", .doc = "", .line = 2914 },
    // [spec/render_spec.toml:2920] lila_texture_rect — v29_texture_mapping_plane_render_interpretation
    .{ .name = "lila_texture_rect", .zig = "fn (u16, [*]u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v29_texture_mapping_plane_render_interpretation", .doc = "out[0..4] = x, y, w, h (u32s). Returns 0 when installed, -1 when the sprite has no atlas rect (PGX geometry, unpacked format, or plain flat-poly sprite — host renders those through its other paths).", .line = 2920 },
    // [spec/render_spec.toml:2927] lila_texture_count — v29_texture_mapping_plane_render_interpretation
    .{ .name = "lila_texture_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v29_texture_mapping_plane_render_interpretation", .doc = "", .line = 2927 },
    // [spec/render_spec.toml:2933] lila_texture_clear — v29_texture_mapping_plane_render_interpretation
    .{ .name = "lila_texture_clear", .zig = "fn () callconv(.c) void", .module = "lila_c", .public = true, .cs = false, .group = "v29_texture_mapping_plane_render_interpretation", .doc = "Emergency host-side wipe (keep the plane empty without reloading).", .line = 2933 },
    // [spec/render_spec.toml:2940] lila_table_count — v55_the_dispatch_table_host_surface_runtime_resizable
    .{ .name = "lila_table_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v55_the_dispatch_table_host_surface_runtime_resizable", .doc = "Number of dispatch tables this cart declared (0..8).", .line = 2940 },
    // [spec/render_spec.toml:2947] lila_table_get — v55_the_dispatch_table_host_surface_runtime_resizable
    .{ .name = "lila_table_get", .zig = "fn (u16, u16, [*]u16) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v55_the_dispatch_table_host_surface_runtime_resizable", .doc = "Read one mapping. Returns 0 (out_fn written; 0xFFFF when the key is unmapped), ERR_BAD_HEADER (-6) when table >= lila_table_count().", .line = 2947 },
    // [spec/render_spec.toml:2954] lila_table_set — v55_the_dispatch_table_host_surface_runtime_resizable
    .{ .name = "lila_table_set", .zig = "fn (u16, u16, u16) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v55_the_dispatch_table_host_surface_runtime_resizable", .doc = "Rebind or add one mapping (the runtime-resizable surface). Returns 0 on success; ERR_BAD_HEADER (-6) when table >= the cart's table count; ERR_LIMIT_FNS (-8) when fn >= the cart's fn count (a mapping may only target THIS cart's fns — a stale fn index would call garbage); ERR_LIMIT_TABLES (-9) when a NEW wide key would exceed the build profile's MAX_WIDE_TBL (rebinding an existing key never fails).", .line = 2954 },
    // [spec/render_spec.toml:2961] lila_table_misses — v55_the_dispatch_table_host_surface_runtime_resizable
    .{ .name = "lila_table_misses", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v55_the_dispatch_table_host_surface_runtime_resizable", .doc = "Dispatch calls on unmapped WIDE keys since the last load (skipped, not fired — see the v55 miss law). Diagnostic only, never hashed: the pool_denied_total pattern. Reset by every load.", .line = 2961 },
    // [spec/render_spec.toml:2968] lila_loc_count — v56_the_locale_selection_host_surface
    .{ .name = "lila_loc_count", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v56_the_locale_selection_host_surface", .doc = "Locales this cart declared (1 = locale 0 only, no variants shipped). Ids 0..count-1 are selectable.", .line = 2968 },
    // [spec/render_spec.toml:2975] lila_loc_get — v56_the_locale_selection_host_surface
    .{ .name = "lila_loc_get", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "v56_the_locale_selection_host_surface", .doc = "The active locale (0 after every load).", .line = 2975 },
    // [spec/render_spec.toml:2982] lila_loc_set — v56_the_locale_selection_host_surface
    .{ .name = "lila_loc_set", .zig = "fn (u8) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v56_the_locale_selection_host_surface", .doc = "Select the active locale. Returns 0 on success; ERR_BAD_HEADER (-6) when loc >= the cart's declared locale count (the cart knows its locales — picking one it does not ship is a host bug, loud by design; WITHIN the shipped set the fallback law guarantees every handle resolves). Switching never writes c.mem: the state hash moves only through the different string a subsequent draw emits (the texmap doctrine — presentation, not simulation).", .line = 2982 },
    // [spec/render_spec.toml:2989] lila_audio_fill — audio
    .{ .name = "lila_audio_fill", .zig = "fn ([*]i16, usize) callconv(.c) usize", .module = "lila_c", .public = true, .cs = true, .group = "audio", .doc = "Pull up to `len` i16 PCM samples (call with 735 = 44100/60 per frame, AFTER lila_frame, to keep audio phase on the hash chain). Returns the number of samples written.", .line = 2989 },
    // [spec/render_spec.toml:2997] lila_entity_types — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_entity_types", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "", .line = 2997 },
    // [spec/render_spec.toml:3004] lila_entity_count — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_entity_count", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "", .line = 3004 },
    // [spec/render_spec.toml:3011] lila_live_ents — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_live_ents", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "", .line = 3011 },
    // [spec/render_spec.toml:3018] lila_tf_count — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_tf_count", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "Typed-field registry (see SPEC.md): the schema of every entity field plus globals. ent == 0xFF marks a global.", .line = 3018 },
    // [spec/render_spec.toml:3026] lila_tf_ent — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_tf_ent", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "", .line = 3026 },
    // [spec/render_spec.toml:3033] lila_tf_off — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_tf_off", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "Byte offset of the field inside its entity's 32-byte dense row.", .line = 3033 },
    // [spec/render_spec.toml:3041] lila_tf_bits — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_tf_bits", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "Field width in bits.", .line = 3041 },
    // [spec/render_spec.toml:3049] lila_tf_vt — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_tf_vt", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "Value type code (0 = fixed Q24.8, per SPEC.md typed-field registry).", .line = 3049 },
    // [spec/render_spec.toml:3057] lila_tf_cold — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_tf_cold", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "1 if the field lives in the cold row (8B stride) instead of dense.", .line = 3057 },
    // [spec/render_spec.toml:3065] lila_next_live — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_next_live", .zig = "fn (u32, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "Walk live slots of a type: returns the next live index >= from, or -1. Pair with lila_gen to build stable handles.", .line = 3065 },
    // [spec/render_spec.toml:3073] lila_gen — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_gen", .zig = "fn (u32, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "", .line = 3073 },
    // [spec/render_spec.toml:3080] lila_make_handle — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_make_handle", .zig = "fn (u32, u32) callconv(.c) u32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "handle = (gen << 20) | idx — the entity's identity across respawns.", .line = 3080 },
    // [spec/render_spec.toml:3088] lila_field_read — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_field_read", .zig = "fn (u32, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "Read/write a typed field of entity `handle` (the engine's own accessors — no duplicated address math). Writes are game-visible next frame.", .line = 3088 },
    // [spec/render_spec.toml:3096] lila_field_write — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_field_write", .zig = "fn (u32, u32, i32) callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "", .line = 3096 },
    // [spec/render_spec.toml:3103] lila_global_read — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_global_read", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "Read/write a global (tf with ent == 0xFF) — score, lives, wave, ...", .line = 3103 },
    // [spec/render_spec.toml:3111] lila_global_write — entity_bridge_path_b_read_tables_drive_transforms
    .{ .name = "lila_global_write", .zig = "fn (u32, i32) callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "entity_bridge_path_b_read_tables_drive_transforms", .doc = "", .line = 3111 },
    // [spec/render_spec.toml:3118] lila_ent_pull — v25_batched_entity_pull_path_b_one_call_per_type
    .{ .name = "lila_ent_pull", .zig = "fn (u32, [*]const u16, u32, [*]u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "v25_batched_entity_pull_path_b_one_call_per_type", .doc = "One-call batched entity read. Walks live slots of `t` in slot order (lila_next_live order — deterministic), extracts the requested fields, writes packed rows into `dst`: row r = { u32 slot; u32 handle; i32 lanes[n_tfs]; } row_bytes = 8 + 4 * n_tfs   (little-endian, no padding) `slot` = entity slot index; `handle` = (gen<<20)|slot — stable identity across respawns; lanes in tf-list order, each == lila_field_read(tf, handle) exactly (soft-land semantics included: an out-of-registry tf lane reads 0, a stale-gen/dead slot never appears in the walk). Returns rows written. If the return == cap_rows, MORE live entities exist — compare against lila_entity_count(t) and re-buffer. Errors: -1 bad type, -2 n_tfs out of range (1..32), -3 a requested tf is wider than 32 bits (f64/vec4 lanes stay on the overlay / per-field APIs — rejecting loudly beats truncating silently).", .line = 3118 },
    // [spec/render_spec.toml:3125] lila_overlay_layout_hash — v23_abi_5_pointer_overlays_zero_copy
    .{ .name = "lila_overlay_layout_hash", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = true, .group = "v23_abi_5_pointer_overlays_zero_copy", .doc = "The loaded cartridge's interop layout hash — compare against LILA_INTEROP_LAYOUT_HASH in the generated LilaInterop.h / .cs.", .line = 3125 },
    // [spec/render_spec.toml:3133] lila_overlay_row_bytes — v23_abi_5_pointer_overlays_zero_copy
    .{ .name = "lila_overlay_row_bytes", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v23_abi_5_pointer_overlays_zero_copy", .doc = "Interop row size in bytes for entity type t (lila_meta included).", .line = 3133 },
    // [spec/render_spec.toml:3141] lila_overlay_install — v23_abi_5_pointer_overlays_zero_copy
    .{ .name = "lila_overlay_install", .zig = "fn (u32, [*]u8, u32, u32, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v23_abi_5_pointer_overlays_zero_copy", .doc = "Register a host buffer as type t's mirror surface. stride may exceed the row size (embed the row in a bigger host struct); cap = rows allocated. 0 ok; -1 bad type; -2 layout hash mismatch (REGENERATE the interop files); -3 stride < row size; -4 cap > MAX_ENT.", .line = 3141 },
    // [spec/render_spec.toml:3149] lila_overlay_flush — v23_abi_5_pointer_overlays_zero_copy
    .{ .name = "lila_overlay_flush", .zig = "fn () callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "v23_abi_5_pointer_overlays_zero_copy", .doc = "Flush every installed overlay NOW. Read-only on engine memory — the hash chain, snapshots and rollback are untouched by construction.", .line = 3149 },
    // [spec/render_spec.toml:3157] lila_overlay_tick — v23_abi_5_pointer_overlays_zero_copy
    .{ .name = "lila_overlay_tick", .zig = "fn () callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "v23_abi_5_pointer_overlays_zero_copy", .doc = "One tick + flush (lila_input_set BEFORE this, as with lila_frame).", .line = 3157 },
    // [spec/render_spec.toml:3165] lila_tick_pipeline — v23_abi_5_pointer_overlays_zero_copy
    .{ .name = "lila_tick_pipeline", .zig = "fn (?[*]u8, u32) callconv(.c) void", .module = "lila_c", .public = true, .cs = true, .group = "v23_abi_5_pointer_overlays_zero_copy", .doc = "The one-call pointer-overlay pipeline (single-type games): point type 0 at host_ptr (entity_count rows, canonical stride) and run one full frame with the flush built in. Multi-type games: install per type, then lila_overlay_tick / lila_overlay_flush.", .line = 3165 },
    // [spec/render_spec.toml:3173] lila_overlay_written — v23_abi_5_pointer_overlays_zero_copy
    .{ .name = "lila_overlay_written", .zig = "fn (u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v23_abi_5_pointer_overlays_zero_copy", .doc = "Rows written by the last flush (diagnostics). -1 = bad type.", .line = 3173 },
    // [spec/render_spec.toml:3181] lila_overlay_spawn_from — v23_abi_5_pointer_overlays_zero_copy
    .{ .name = "lila_overlay_spawn_from", .zig = "fn (u32, [*]const u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "v23_abi_5_pointer_overlays_zero_copy", .doc = "Spawn entities of type t from host interop rows (the import path — boot/level loads): floats quantize through the lila_f_to_q truncation here, so the result is bit-identical to host-fed lila_field_write spawns. Returns the number spawned; -1 = bad type.", .line = 3181 },
    // [spec/render_spec.toml:3189] lila_sram_ptr — sram_persistence
    .{ .name = "lila_sram_ptr", .zig = "fn () callconv(.c) [*]u8", .module = "lila_c", .public = true, .cs = true, .group = "sram_persistence", .doc = "256-byte battery-backed block. Copy saved bytes here BEFORE lila_init (init's zeroing pass skips this range). Poll lila_sram_dirty each frame.", .line = 3189 },
    // [spec/render_spec.toml:3197] lila_sram_size — sram_persistence
    .{ .name = "lila_sram_size", .zig = "fn () callconv(.c) usize", .module = "lila_c", .public = true, .cs = true, .group = "sram_persistence", .doc = "", .line = 3197 },
    // [spec/render_spec.toml:3204] lila_sram_dirty — sram_persistence
    .{ .name = "lila_sram_dirty", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "sram_persistence", .doc = "", .line = 3204 },
    // [spec/render_spec.toml:3211] lila_cap_types — build_profile_diagnostics
    .{ .name = "lila_cap_types", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3211 },
    // [spec/render_spec.toml:3218] lila_cap_ent — build_profile_diagnostics
    .{ .name = "lila_cap_ent", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3218 },
    // [spec/render_spec.toml:3225] lila_cap_verts — build_profile_diagnostics
    .{ .name = "lila_cap_verts", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3225 },
    // [spec/render_spec.toml:3232] lila_cap_instr — build_profile_diagnostics
    .{ .name = "lila_cap_instr", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3232 },
    // [spec/render_spec.toml:3239] lila_screen_w — build_profile_diagnostics
    .{ .name = "lila_screen_w", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "Screen (viewport) size this game declared.", .line = 3239 },
    // [spec/render_spec.toml:3247] lila_screen_h — build_profile_diagnostics
    .{ .name = "lila_screen_h", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3247 },
    // [spec/render_spec.toml:3254] lila_world_w — build_profile_diagnostics
    .{ .name = "lila_world_w", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "Simulation bounds (== screen when the game declared no larger world).", .line = 3254 },
    // [spec/render_spec.toml:3262] lila_world_h — build_profile_diagnostics
    .{ .name = "lila_world_h", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3262 },
    // [spec/render_spec.toml:3269] lila_last_error — build_profile_diagnostics
    .{ .name = "lila_last_error", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3269 },
    // [spec/render_spec.toml:3276] lila_stream_dropped — build_profile_diagnostics
    .{ .name = "lila_stream_dropped", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3276 },
    // [spec/render_spec.toml:3283] lila_spawn_denied — build_profile_diagnostics
    .{ .name = "lila_spawn_denied", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = true, .group = "build_profile_diagnostics", .doc = "", .line = 3283 },
    // [spec/render_spec.toml:3290] lila_set_breakpoint — breakpoints
    .{ .name = "lila_set_breakpoint", .zig = "fn (i32, i32) callconv(.c) i32", .module = "lila_c", .public = false, .cs = false, .group = "breakpoints", .doc = "Set a breakpoint at (fn_idx, pc_offset). Returns bp_id (>0) or -1.", .line = 3290 },
    // [spec/render_spec.toml:3297] lila_clear_breakpoint — breakpoints
    .{ .name = "lila_clear_breakpoint", .zig = "fn (i32) callconv(.c) i32", .module = "lila_c", .public = false, .cs = false, .group = "breakpoints", .doc = "Clear a breakpoint by id. Returns 0 on success, -1 if not found.", .line = 3297 },
    // [spec/render_spec.toml:3304] lila_clear_all_breakpoints — breakpoints
    .{ .name = "lila_clear_all_breakpoints", .zig = "fn () callconv(.c) void", .module = "lila_c", .public = false, .cs = false, .group = "breakpoints", .doc = "Clear all breakpoints (e.g., on hot-swap).", .line = 3304 },
    // [spec/render_spec.toml:3311] lila_check_breakpoint_hit — breakpoints
    .{ .name = "lila_check_breakpoint_hit", .zig = "fn (i32, i32) callconv(.c) i32", .module = "lila_c", .public = false, .cs = false, .group = "breakpoints", .doc = "Check if the current (fn_idx, pc) hits a breakpoint. The VM calls this from its step loop. Returns 1 if the host should pause, 0 otherwise.", .line = 3311 },
    // [spec/render_spec.toml:3318] lila_inspect_local — inspection_read_engine_memory
    .{ .name = "lila_inspect_local", .zig = "fn (i32) callconv(.c) i32", .module = "lila_c", .public = false, .cs = false, .group = "inspection_read_engine_memory", .doc = "Read a local variable from the current frame. slot is the u8 operand of OP_LD_LOCAL. Returns 0 if out of range.", .line = 3318 },
    // [spec/render_spec.toml:3325] lila_write_local — inspection_read_engine_memory
    .{ .name = "lila_write_local", .zig = "fn (i32, i32) callconv(.c) void", .module = "lila_c", .public = false, .cs = false, .group = "inspection_read_engine_memory", .doc = "Write a local variable in the current frame. Affects the hash chain.", .line = 3325 },
    // [spec/render_spec.toml:3332] lila_inspect_global — inspection_read_engine_memory
    .{ .name = "lila_inspect_global", .zig = "fn (i32) callconv(.c) i32", .module = "lila_c", .public = false, .cs = false, .group = "inspection_read_engine_memory", .doc = "Read a global variable. offset is the u16 operand of OP_LD_GLBL.", .line = 3332 },
    // [spec/render_spec.toml:3339] lila_write_global — inspection_read_engine_memory
    .{ .name = "lila_write_global", .zig = "fn (i32, i32) callconv(.c) void", .module = "lila_c", .public = false, .cs = false, .group = "inspection_read_engine_memory", .doc = "Write a global variable. Affects the hash chain.", .line = 3339 },
    // [spec/render_spec.toml:3346] lila_trace_set_callback — chrome_tracing_event_emission_for_host_profiler
    .{ .name = "lila_trace_set_callback", .zig = "fn (?*const fn (i32, [*]const u8, usize, u64) void) callconv(.c) void", .module = "lila_c", .public = false, .cs = false, .group = "chrome_tracing_event_emission_for_host_profiler", .doc = "Set the trace callback (null to disable).", .line = 3346 },
    // [spec/render_spec.toml:3353] lila_trace_begin — chrome_tracing_event_emission_for_host_profiler
    .{ .name = "lila_trace_begin", .zig = "fn ([*]const u8, usize) callconv(.c) void", .module = "lila_c", .public = false, .cs = false, .group = "chrome_tracing_event_emission_for_host_profiler", .doc = "Emit a trace begin event. The VM calls this at fn entry.", .line = 3353 },
    // [spec/render_spec.toml:3360] lila_trace_end — chrome_tracing_event_emission_for_host_profiler
    .{ .name = "lila_trace_end", .zig = "fn ([*]const u8, usize) callconv(.c) void", .module = "lila_c", .public = false, .cs = false, .group = "chrome_tracing_event_emission_for_host_profiler", .doc = "Emit a trace end event. The VM calls this at fn exit.", .line = 3360 },
    // [spec/render_spec.toml:3367] lila_trace_instant — chrome_tracing_event_emission_for_host_profiler
    .{ .name = "lila_trace_instant", .zig = "fn ([*]const u8, usize) callconv(.c) void", .module = "lila_c", .public = false, .cs = false, .group = "chrome_tracing_event_emission_for_host_profiler", .doc = "Emit an instant event (point-in-time marker, e.g. a scene change).", .line = 3367 },
    // [spec/render_spec.toml:3374] lila_trace_drain — chrome_tracing_event_emission_for_host_profiler
    .{ .name = "lila_trace_drain", .zig = "fn ([*]u8, usize) callconv(.c) usize", .module = "lila_c", .public = false, .cs = false, .group = "chrome_tracing_event_emission_for_host_profiler", .doc = "Drain the trace buffer (host polls this if no callback was set). Returns the number of events written to out (up to out_cap).", .line = 3374 },
    // [spec/render_spec.toml:3381] lila_step — step_single_instruction_advance
    .{ .name = "lila_step", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = false, .cs = false, .group = "step_single_instruction_advance", .doc = "Advance the VM by ONE instruction. Returns the new pc, or -1 if a breakpoint fires this step (host should pause). The host calls this in a loop for step-by-step debugging.", .line = 3381 },
    // [spec/render_spec.toml:3389] lila_aot_install — aot_install_guarded
    .{ .name = "lila_aot_install", .zig = "fn ([*]const ?*const fn (*lila_aot_bridge.LilaState) callconv(.c) void, u32) callconv(.c) void", .module = "lila_aot_bridge", .public = true, .cs = false, .group = "aot_install_guarded", .doc = "install the AOT fn table (guarded: cart hash must match unless table matches the interpreter)", .line = 3389 },
    // [spec/render_spec.toml:3398] lila_aot_install_for_cart — aot_install_guarded
    .{ .name = "lila_aot_install_for_cart", .zig = "fn ([*]const ?*const fn (*lila_aot_bridge.LilaState) callconv(.c) void, u32, u64) callconv(.c) i32", .module = "lila_aot_bridge", .public = true, .cs = false, .group = "aot_install_guarded", .doc = "guarded install for a specific cart hash (0 = ok, else a named error)", .line = 3398 },
    // [spec/render_spec.toml:3407] lila_aot_installed — aot_install_guarded
    .{ .name = "lila_aot_installed", .zig = "fn () callconv(.c) u32", .module = "lila_aot_bridge", .public = true, .cs = false, .group = "aot_install_guarded", .doc = "the installed table length (0 = none)", .line = 3407 },
    // [spec/render_spec.toml:3416] lila_aot_uninstall — aot_install_guarded
    .{ .name = "lila_aot_uninstall", .zig = "fn () callconv(.c) void", .module = "lila_aot_bridge", .public = true, .cs = false, .group = "aot_install_guarded", .doc = "drop the AOT table (the interpreter owns everything again)", .line = 3416 },
    // [spec/render_spec.toml:3425] lila_hal_init — hal
    .{ .name = "lila_hal_init", .zig = "fn ([*]const u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Load a cartridge blob and reset liblila_hal presentation/audio state. 0 = ok, else loader error code.", .line = 3425 },
    // [spec/render_spec.toml:3432] lila_hal_version — hal
    .{ .name = "lila_hal_version", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "liblila_hal ABI version (1).", .line = 3432 },
    // [spec/render_spec.toml:3439] lila_hal_submit_meshlets — hal
    .{ .name = "lila_hal_submit_meshlets", .zig = "fn ([*]const u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Queue count packed 28-byte meshlet records (6 x i32 Q8.8 triangle vertices + u32 RGBA8888). Returns total queued commands or -1.", .line = 3439 },
    // [spec/render_spec.toml:3446] lila_hal_submit_analytic — hal
    .{ .name = "lila_hal_submit_analytic", .zig = "fn (i32, i32, i32, i32, i32, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Queue one analytic primitive: kind 0 box (x0,y0,x1,y1 Q8.8) or kind 1 circle (cx,cy,r Q8.8), plus RGBA8888. Returns queue index or -1.", .line = 3446 },
    // [spec/render_spec.toml:3453] lila_hal_submit_hud_glyphs — hal
    .{ .name = "lila_hal_submit_hud_glyphs", .zig = "fn ([*]const u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Queue count packed 20-byte HUD glyph records (i32 x,y Q8.8; u32 codepoint; u32 scale; u32 RGBA8888). Returns total queued commands or -1.", .line = 3453 },
    // [spec/render_spec.toml:3460] lila_hal_submit_2d_quads — hal
    .{ .name = "lila_hal_submit_2d_quads", .zig = "fn ([*]const u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Queue count packed 20-byte axis-aligned quad records (i32 x,y,w,h Q8.8; u32 RGBA8888). Returns total queued commands or -1.", .line = 3460 },
    // [spec/render_spec.toml:3467] lila_hal_present_rgba — hal
    .{ .name = "lila_hal_present_rgba", .zig = "fn ([*]u8, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Rasterize queued submissions into out as 64x48 RGBA8888 (12288 bytes). Returns 12288 or -1 when out_len is too small.", .line = 3467 },
    // [spec/render_spec.toml:3474] lila_hal_play_spatial_voice — hal
    .{ .name = "lila_hal_play_spatial_voice", .zig = "fn (i32, i32, i32, i32, i32, i32, i32, i32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Queue a deterministic spatial voice at Q8.8 (src_x,src_z) heard from Q8.8 (listen_x,listen_z), gain_q8 0..256, wave 0..3, freq_hz, duration_ms. Returns voice slot or -1.", .line = 3474 },
    // [spec/render_spec.toml:3481] lila_hal_pull_audio — hal
    .{ .name = "lila_hal_pull_audio", .zig = "fn ([*]i16, u32) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Generate samples of mono 16-bit PCM from the spatial voice table. Returns samples written.", .line = 3481 },
    // [spec/render_spec.toml:3488] lila_hal_read_input — hal
    .{ .name = "lila_hal_read_input", .zig = "fn () callconv(.c) u32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Current deterministic input word (low 16 bits key mask, touch fields above).", .line = 3488 },
    // [spec/render_spec.toml:3495] lila_hal_step_tick — hal
    .{ .name = "lila_hal_step_tick", .zig = "fn () callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Clear presentation queues and advance one fixed 60 Hz engine tick. Returns the new frame counter.", .line = 3495 },
    // [spec/render_spec.toml:3502] lila_hal_state_hash — hal
    .{ .name = "lila_hal_state_hash", .zig = "fn (u32) callconv(.c) u64", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Incremental Merkle state hash after the f-th frame (same definition as lila_state_hash).", .line = 3502 },
    // [spec/render_spec.toml:3509] lila_hal_snapshot_size — hal
    .{ .name = "lila_hal_snapshot_size", .zig = "fn () callconv(.c) usize", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "LSA1 snapshot image size (44 + flat memory + physics trailer).", .line = 3509 },
    // [spec/render_spec.toml:3516] lila_hal_snapshot_save — hal
    .{ .name = "lila_hal_snapshot_save", .zig = "fn ([*]u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Serialize the full LSA1 engine state into dst. 0 = ok, -1 = buffer too small.", .line = 3516 },
    // [spec/render_spec.toml:3523] lila_hal_snapshot_load — hal
    .{ .name = "lila_hal_snapshot_load", .zig = "fn ([*]const u8, usize) callconv(.c) i32", .module = "lila_c", .public = true, .cs = false, .group = "hal", .doc = "Restore an LSA1 image; clears HAL queues. Returns stored frame number (>=0) or -1.", .line = 3523 },
};

pub const HOST_ABI_COUNT: usize = HOST_INTRINSICS.len;
/// FNV-1a over the [[host_intrinsic]] canonical rows (SPEC_HASH's sibling;
/// pinned by the Rust gate and render_gate.sh step 0).
pub const HOST_ABI_HASH: u64 = 0x55f077ac7f0fc1a3;
pub const SPEC_HASH: u64 = 0x4eafc1e71c48cdfb;

// ---------------------------------------------------------------------------
// SPEC-9 — the signature pins: an export that drifts from the manifest
// is a COMPILE error (before any test, before any host binds it)
// ---------------------------------------------------------------------------
comptime {
    // [spec/render_spec.toml:2091] lila_abi_version
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_abi_version)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2091]: lila_abi_version is '" ++ @typeName(@TypeOf(lila_c.lila_abi_version)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2098] lila_engine_version
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_engine_version)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2098]: lila_engine_version is '" ++ @typeName(@TypeOf(lila_c.lila_engine_version)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2105] lila_name
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_name)), "fn (u8, u32, u32, [*]u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2105]: lila_name is '" ++ @typeName(@TypeOf(lila_c.lila_name)) ++ "' in lila_c.zig but the manifest pins 'fn (u8, u32, u32, [*]u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2113] lila_pool_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_count)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2113]: lila_pool_count is '" ++ @typeName(@TypeOf(lila_c.lila_pool_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2121] lila_pool_cap
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_cap)), "fn (i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2121]: lila_pool_cap is '" ++ @typeName(@TypeOf(lila_c.lila_pool_cap)) ++ "' in lila_c.zig but the manifest pins 'fn (i32) callconv(.c) i32'");
    // [spec/render_spec.toml:2129] lila_pool_len
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_len)), "fn (i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2129]: lila_pool_len is '" ++ @typeName(@TypeOf(lila_c.lila_pool_len)) ++ "' in lila_c.zig but the manifest pins 'fn (i32) callconv(.c) i32'");
    // [spec/render_spec.toml:2137] lila_pool_fields
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_fields)), "fn (i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2137]: lila_pool_fields is '" ++ @typeName(@TypeOf(lila_c.lila_pool_fields)) ++ "' in lila_c.zig but the manifest pins 'fn (i32) callconv(.c) i32'");
    // [spec/render_spec.toml:2144] lila_pool_fwidth
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_fwidth)), "fn (i32, i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2144]: lila_pool_fwidth is '" ++ @typeName(@TypeOf(lila_c.lila_pool_fwidth)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32) callconv(.c) i32'");
    // [spec/render_spec.toml:2151] lila_pool_fvt
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_fvt)), "fn (i32, i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2151]: lila_pool_fvt is '" ++ @typeName(@TypeOf(lila_c.lila_pool_fvt)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32) callconv(.c) i32'");
    // [spec/render_spec.toml:2158] lila_pool_fcol
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_fcol)), "fn (i32, i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2158]: lila_pool_fcol is '" ++ @typeName(@TypeOf(lila_c.lila_pool_fcol)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32) callconv(.c) i32'");
    // [spec/render_spec.toml:2165] lila_pool_cell_addr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_cell_addr)), "fn (i32, i32, i32, i32) callconv(.c) ?[*]u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2165]: lila_pool_cell_addr is '" ++ @typeName(@TypeOf(lila_c.lila_pool_cell_addr)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32, i32, i32) callconv(.c) ?[*]u8'");
    // [spec/render_spec.toml:2172] lila_pool_cell_read
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_cell_read)), "fn (i32, i32, i32, i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2172]: lila_pool_cell_read is '" ++ @typeName(@TypeOf(lila_c.lila_pool_cell_read)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32, i32, i32) callconv(.c) i32'");
    // [spec/render_spec.toml:2179] lila_pool_cell_write
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pool_cell_write)), "fn (i32, i32, i32, i32, i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2179]: lila_pool_cell_write is '" ++ @typeName(@TypeOf(lila_c.lila_pool_cell_write)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32, i32, i32, i32) callconv(.c) i32'");
    // [spec/render_spec.toml:2186] lila_mem_mb
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mem_mb)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2186]: lila_mem_mb is '" ++ @typeName(@TypeOf(lila_c.lila_mem_mb)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2194] lila_set_light3d
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_set_light3d)), "fn (u32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2194]: lila_set_light3d is '" ++ @typeName(@TypeOf(lila_c.lila_set_light3d)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) void'");
    // [spec/render_spec.toml:2201] lila_render_knobs
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_render_knobs)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2201]: lila_render_knobs is '" ++ @typeName(@TypeOf(lila_c.lila_render_knobs)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2207] lila_set_render_knob
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_set_render_knob)), "fn (u32, u32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2207]: lila_set_render_knob is '" ++ @typeName(@TypeOf(lila_c.lila_set_render_knob)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, u32) callconv(.c) void'");
    // [spec/render_spec.toml:2213] lila_light3d
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_light3d)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2213]: lila_light3d is '" ++ @typeName(@TypeOf(lila_c.lila_light3d)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2220] lila_init
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_init)), "fn ([*]const u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2220]: lila_init is '" ++ @typeName(@TypeOf(lila_c.lila_init)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:2228] lila_hot_swap
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hot_swap)), "fn ([*]const u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2228]: lila_hot_swap is '" ++ @typeName(@TypeOf(lila_c.lila_hot_swap)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:2236] lila_frame
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_frame)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2236]: lila_frame is '" ++ @typeName(@TypeOf(lila_c.lila_frame)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:2244] lila_tick
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tick)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2244]: lila_tick is '" ++ @typeName(@TypeOf(lila_c.lila_tick)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2252] lila_input_set
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_input_set)), "fn (u32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2252]: lila_input_set is '" ++ @typeName(@TypeOf(lila_c.lila_input_set)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) void'");
    // [spec/render_spec.toml:2260] lila_input_get
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_input_get)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2260]: lila_input_get is '" ++ @typeName(@TypeOf(lila_c.lila_input_get)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2267] lila_state_hash
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_state_hash)), "fn (u32) callconv(.c) u64"))
        @compileError("host ABI drift [spec/render_spec.toml:2267]: lila_state_hash is '" ++ @typeName(@TypeOf(lila_c.lila_state_hash)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) u64'");
    // [spec/render_spec.toml:2275] lila_state_hash_legacy
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_state_hash_legacy)), "fn (u32) callconv(.c) u64"))
        @compileError("host ABI drift [spec/render_spec.toml:2275]: lila_state_hash_legacy is '" ++ @typeName(@TypeOf(lila_c.lila_state_hash_legacy)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) u64'");
    // [spec/render_spec.toml:2282] lila_cart_hash
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_cart_hash)), "fn () callconv(.c) u64"))
        @compileError("host ABI drift [spec/render_spec.toml:2282]: lila_cart_hash is '" ++ @typeName(@TypeOf(lila_c.lila_cart_hash)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u64'");
    // [spec/render_spec.toml:2289] lila_snapshot_size
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_snapshot_size)), "fn () callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:2289]: lila_snapshot_size is '" ++ @typeName(@TypeOf(lila_c.lila_snapshot_size)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) usize'");
    // [spec/render_spec.toml:2297] lila_snapshot_save
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_snapshot_save)), "fn ([*]u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2297]: lila_snapshot_save is '" ++ @typeName(@TypeOf(lila_c.lila_snapshot_save)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:2305] lila_snapshot_load
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_snapshot_load)), "fn ([*]const u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2305]: lila_snapshot_load is '" ++ @typeName(@TypeOf(lila_c.lila_snapshot_load)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:2313] lila_mem_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mem_ptr)), "fn () callconv(.c) [*]u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2313]: lila_mem_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_mem_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]u8'");
    // [spec/render_spec.toml:2321] lila_mem_size
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mem_size)), "fn () callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:2321]: lila_mem_size is '" ++ @typeName(@TypeOf(lila_c.lila_mem_size)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) usize'");
    // [spec/render_spec.toml:2328] lila_asset_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_asset_ptr)), "fn () callconv(.c) [*]u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2328]: lila_asset_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_asset_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]u8'");
    // [spec/render_spec.toml:2335] lila_asset_size
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_asset_size)), "fn () callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:2335]: lila_asset_size is '" ++ @typeName(@TypeOf(lila_c.lila_asset_size)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) usize'");
    // [spec/render_spec.toml:2342] lila_asset_len
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_asset_len)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2342]: lila_asset_len is '" ++ @typeName(@TypeOf(lila_c.lila_asset_len)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2349] lila_read32
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_read32)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2349]: lila_read32 is '" ++ @typeName(@TypeOf(lila_c.lila_read32)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2357] lila_write32
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_write32)), "fn (u32, i32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2357]: lila_write32 is '" ++ @typeName(@TypeOf(lila_c.lila_write32)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, i32) callconv(.c) void'");
    // [spec/render_spec.toml:2365] lila_stream_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_stream_ptr)), "fn () callconv(.c) [*]const u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2365]: lila_stream_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_stream_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]const u8'");
    // [spec/render_spec.toml:2373] lila_stream_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_stream_count)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2373]: lila_stream_count is '" ++ @typeName(@TypeOf(lila_c.lila_stream_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2380] lila_stream_batches
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_stream_batches)), "fn (*i32) callconv(.c) [*]const hostopt.CBatch"))
        @compileError("host ABI drift [spec/render_spec.toml:2380]: lila_stream_batches is '" ++ @typeName(@TypeOf(lila_c.lila_stream_batches)) ++ "' in lila_c.zig but the manifest pins 'fn (*i32) callconv(.c) [*]const hostopt.CBatch'");
    // [spec/render_spec.toml:2388] lila_stream_sorted_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_stream_sorted_ptr)), "fn () callconv(.c) [*]const u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2388]: lila_stream_sorted_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_stream_sorted_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]const u8'");
    // [spec/render_spec.toml:2395] lila_drawlist_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2395]: lila_drawlist_count is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2401] lila_drawlist_instances
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_instances)), "fn () callconv(.c) [*]const drawlist.Instance"))
        @compileError("host ABI drift [spec/render_spec.toml:2401]: lila_drawlist_instances is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_instances)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]const drawlist.Instance'");
    // [spec/render_spec.toml:2408] lila_drawlist_batch_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_batch_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2408]: lila_drawlist_batch_count is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_batch_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2415] lila_drawlist_batches
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_batches)), "fn () callconv(.c) [*]const drawlist.IBatch"))
        @compileError("host ABI drift [spec/render_spec.toml:2415]: lila_drawlist_batches is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_batches)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]const drawlist.IBatch'");
    // [spec/render_spec.toml:2421] lila_drawlist_sorted_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_sorted_ptr)), "fn () callconv(.c) [*]const drawlist.Instance"))
        @compileError("host ABI drift [spec/render_spec.toml:2421]: lila_drawlist_sorted_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_sorted_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]const drawlist.Instance'");
    // [spec/render_spec.toml:2427] lila_drawlist_dropped_frame
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_dropped_frame)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2427]: lila_drawlist_dropped_frame is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_dropped_frame)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2434] lila_drawlist_dropped_total
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_dropped_total)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2434]: lila_drawlist_dropped_total is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_dropped_total)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2441] lila_drawlist_expand
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_expand)), "fn (u32, [*]u8, usize) callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:2441]: lila_drawlist_expand is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_expand)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, [*]u8, usize) callconv(.c) usize'");
    // [spec/render_spec.toml:2448] lila_drawlist_mesh_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_mesh_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2448]: lila_drawlist_mesh_count is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_mesh_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2454] lila_drawlist_mesh_instances
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_mesh_instances)), "fn () callconv(.c) [*]const drawlist.MeshInstance"))
        @compileError("host ABI drift [spec/render_spec.toml:2454]: lila_drawlist_mesh_instances is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_mesh_instances)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]const drawlist.MeshInstance'");
    // [spec/render_spec.toml:2461] lila_drawlist_mesh_batch_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_mesh_batch_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2461]: lila_drawlist_mesh_batch_count is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_mesh_batch_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2468] lila_drawlist_mesh_batches
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_mesh_batches)), "fn () callconv(.c) [*]const drawlist.MBatch"))
        @compileError("host ABI drift [spec/render_spec.toml:2468]: lila_drawlist_mesh_batches is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_mesh_batches)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]const drawlist.MBatch'");
    // [spec/render_spec.toml:2474] lila_drawlist_mesh_sorted_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_mesh_sorted_ptr)), "fn () callconv(.c) [*]const drawlist.MeshInstance"))
        @compileError("host ABI drift [spec/render_spec.toml:2474]: lila_drawlist_mesh_sorted_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_mesh_sorted_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]const drawlist.MeshInstance'");
    // [spec/render_spec.toml:2480] lila_drawlist_mesh_dropped_frame
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_mesh_dropped_frame)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2480]: lila_drawlist_mesh_dropped_frame is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_mesh_dropped_frame)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2487] lila_drawlist_mesh_expand
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_drawlist_mesh_expand)), "fn (u32, [*]u8, usize) callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:2487]: lila_drawlist_mesh_expand is '" ++ @typeName(@TypeOf(lila_c.lila_drawlist_mesh_expand)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, [*]u8, usize) callconv(.c) usize'");
    // [spec/render_spec.toml:2494] lila_array_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_array_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2494]: lila_array_count is '" ++ @typeName(@TypeOf(lila_c.lila_array_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2501] lila_array_cells
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_array_cells)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2501]: lila_array_cells is '" ++ @typeName(@TypeOf(lila_c.lila_array_cells)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2508] lila_array_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_array_ptr)), "fn (u32) callconv(.c) ?[*]const u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2508]: lila_array_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_array_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const u8'");
    // [spec/render_spec.toml:2515] lila_mosaic_reset
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_reset)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2515]: lila_mosaic_reset is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_reset)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:2522] lila_mosaic_build
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_build)), "fn ([*]const mosaic.PrimSpec, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2522]: lila_mosaic_build is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_build)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const mosaic.PrimSpec, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2529] lila_mosaic_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2529]: lila_mosaic_count is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2536] lila_mosaic_hot_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_hot_ptr)), "fn () callconv(.c) ?[*]const mosaic.HotRow"))
        @compileError("host ABI drift [spec/render_spec.toml:2536]: lila_mosaic_hot_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_hot_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) ?[*]const mosaic.HotRow'");
    // [spec/render_spec.toml:2543] lila_mosaic_cold_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_cold_ptr)), "fn () callconv(.c) ?[*]const mosaic.ColdRow"))
        @compileError("host ABI drift [spec/render_spec.toml:2543]: lila_mosaic_cold_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_cold_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) ?[*]const mosaic.ColdRow'");
    // [spec/render_spec.toml:2550] lila_mosaic_frame
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_frame)), "fn (u32, u32, f32, f32, f32, f32, f32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2550]: lila_mosaic_frame is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_frame)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, u32, f32, f32, f32, f32, f32) callconv(.c) i32'");
    // [spec/render_spec.toml:2557] lila_mosaic_tiles
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_tiles)), "fn (*u32, *u32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2557]: lila_mosaic_tiles is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_tiles)) ++ "' in lila_c.zig but the manifest pins 'fn (*u32, *u32) callconv(.c) void'");
    // [spec/render_spec.toml:2564] lila_mosaic_prep_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_prep_ptr)), "fn () callconv(.c) ?[*]const mosaic.Prep"))
        @compileError("host ABI drift [spec/render_spec.toml:2564]: lila_mosaic_prep_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_prep_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) ?[*]const mosaic.Prep'");
    // [spec/render_spec.toml:2571] lila_mosaic_order_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_order_ptr)), "fn () callconv(.c) ?[*]const u16"))
        @compileError("host ABI drift [spec/render_spec.toml:2571]: lila_mosaic_order_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_order_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) ?[*]const u16'");
    // [spec/render_spec.toml:2578] lila_mosaic_marks
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_marks)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2578]: lila_mosaic_marks is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_marks)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2585] lila_mosaic_bins
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_bins)), "fn ([*]u16, u32, [*]u32, u32, [*]u16, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2585]: lila_mosaic_bins is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_bins)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]u16, u32, [*]u32, u32, [*]u16, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2592] lila_mosaic_render_tile
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_render_tile)), "fn (u32, u32, [*]mosaic.Hit, u32, ?*mosaic.Stats) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2592]: lila_mosaic_render_tile is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_render_tile)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, u32, [*]mosaic.Hit, u32, ?*mosaic.Stats) callconv(.c) i32'");
    // [spec/render_spec.toml:2599] lila_mosaic_trace
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_trace)), "fn (u32, f32, f32, f32, *f32, *u8) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2599]: lila_mosaic_trace is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_trace)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, f32, f32, f32, *f32, *u8) callconv(.c) i32'");
    // [spec/render_spec.toml:2606] lila_mosaic_normal
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_normal)), "fn (u32, f32, f32, f32, f32, u8, *[3]f32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2606]: lila_mosaic_normal is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_normal)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, f32, f32, f32, f32, u8, *[3]f32) callconv(.c) i32'");
    // [spec/render_spec.toml:2613] lila_mosaic_bad_row
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_bad_row)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2613]: lila_mosaic_bad_row is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_bad_row)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2620] lila_mosaic_error_name
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_mosaic_error_name)), "fn (i32, [*]u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2620]: lila_mosaic_error_name is '" ++ @typeName(@TypeOf(lila_c.lila_mosaic_error_name)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, [*]u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2627] lila_delta_max
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_delta_max)), "fn () callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:2627]: lila_delta_max is '" ++ @typeName(@TypeOf(lila_c.lila_delta_max)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) usize'");
    // [spec/render_spec.toml:2634] lila_delta_save
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_delta_save)), "fn ([*]const u8, usize, [*]u8, usize) callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:2634]: lila_delta_save is '" ++ @typeName(@TypeOf(lila_c.lila_delta_save)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize, [*]u8, usize) callconv(.c) usize'");
    // [spec/render_spec.toml:2640] lila_delta_load
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_delta_load)), "fn ([*]const u8, usize, [*]const u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2640]: lila_delta_load is '" ++ @typeName(@TypeOf(lila_c.lila_delta_load)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize, [*]const u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:2646] lila_delta_tracking_enable
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_delta_tracking_enable)), "fn (bool) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2646]: lila_delta_tracking_enable is '" ++ @typeName(@TypeOf(lila_c.lila_delta_tracking_enable)) ++ "' in lila_c.zig but the manifest pins 'fn (bool) callconv(.c) void'");
    // [spec/render_spec.toml:2653] lila_delta_tracked_hits
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_delta_tracked_hits)), "fn () callconv(.c) u64"))
        @compileError("host ABI drift [spec/render_spec.toml:2653]: lila_delta_tracked_hits is '" ++ @typeName(@TypeOf(lila_c.lila_delta_tracked_hits)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u64'");
    // [spec/render_spec.toml:2660] lila_tables_install
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tables_install)), "fn ([*]const u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2660]: lila_tables_install is '" ++ @typeName(@TypeOf(lila_c.lila_tables_install)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:2667] lila_tables_stats
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tables_stats)), "fn (*u64, *u64, *u64, *u64, *u32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2667]: lila_tables_stats is '" ++ @typeName(@TypeOf(lila_c.lila_tables_stats)) ++ "' in lila_c.zig but the manifest pins 'fn (*u64, *u64, *u64, *u64, *u32) callconv(.c) void'");
    // [spec/render_spec.toml:2675] lila_pak_load
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_load)), "fn ([*]const u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2675]: lila_pak_load is '" ++ @typeName(@TypeOf(lila_c.lila_pak_load)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:2681] lila_pak_clear
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_clear)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2681]: lila_pak_clear is '" ++ @typeName(@TypeOf(lila_c.lila_pak_clear)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:2687] lila_pak_region_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_region_count)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2687]: lila_pak_region_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_region_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2693] lila_pak_region
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_region)), "fn (u32, [*]u8, *u32, *u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2693]: lila_pak_region is '" ++ @typeName(@TypeOf(lila_c.lila_pak_region)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, [*]u8, *u32, *u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2700] lila_pak_region_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_region_ptr)), "fn (u32) callconv(.c) ?[*]const u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2700]: lila_pak_region_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_pak_region_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const u8'");
    // [spec/render_spec.toml:2707] lila_pak_mesh_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_count)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2707]: lila_pak_mesh_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2713] lila_pak_mesh_region
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_region)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2713]: lila_pak_mesh_region is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_region)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2720] lila_pak_mesh_vert_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_vert_count)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2720]: lila_pak_mesh_vert_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_vert_count)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2727] lila_pak_mesh_verts
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_verts)), "fn (u32) callconv(.c) ?[*]const u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2727]: lila_pak_mesh_verts is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_verts)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const u8'");
    // [spec/render_spec.toml:2733] lila_pak_mesh_tri_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_tri_count)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2733]: lila_pak_mesh_tri_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_tri_count)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2739] lila_pak_mesh_indices
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_indices)), "fn (u32) callconv(.c) ?[*]const u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2739]: lila_pak_mesh_indices is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_indices)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const u32'");
    // [spec/render_spec.toml:2745] lila_pak_mesh_meshlet_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_meshlet_count)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2745]: lila_pak_mesh_meshlet_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_meshlet_count)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2752] lila_pak_mesh_meshlets
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_meshlets)), "fn (u32) callconv(.c) ?[*]const pak.MeshletView"))
        @compileError("host ABI drift [spec/render_spec.toml:2752]: lila_pak_mesh_meshlets is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_meshlets)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const pak.MeshletView'");
    // [spec/render_spec.toml:2758] lila_pak_mesh_lod_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_lod_count)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2758]: lila_pak_mesh_lod_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_lod_count)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2765] lila_pak_mesh_lods
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_lods)), "fn (u32) callconv(.c) ?[*]const pak.LodView"))
        @compileError("host ABI drift [spec/render_spec.toml:2765]: lila_pak_mesh_lods is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_lods)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const pak.LodView'");
    // [spec/render_spec.toml:2771] lila_pak_mesh_lod_ids
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_lod_ids)), "fn (u32) callconv(.c) ?[*]const u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2771]: lila_pak_mesh_lod_ids is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_lod_ids)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const u32'");
    // [spec/render_spec.toml:2777] lila_pak_mesh_bbox
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_bbox)), "fn (u32, *[3]f32, *[3]f32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2777]: lila_pak_mesh_bbox is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_bbox)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, *[3]f32, *[3]f32) callconv(.c) i32'");
    // [spec/render_spec.toml:2783] lila_pak_rig_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_count)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2783]: lila_pak_rig_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2789] lila_pak_rig_region
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_region)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2789]: lila_pak_rig_region is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_region)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2796] lila_pak_rig_mesh
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_mesh)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2796]: lila_pak_rig_mesh is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_mesh)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2803] lila_pak_mesh_rig
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_mesh_rig)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2803]: lila_pak_mesh_rig is '" ++ @typeName(@TypeOf(lila_c.lila_pak_mesh_rig)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2810] lila_pak_rig_joint_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_joint_count)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2810]: lila_pak_rig_joint_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_joint_count)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2816] lila_pak_rig_vert_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_vert_count)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2816]: lila_pak_rig_vert_count is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_vert_count)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2823] lila_pak_rig_parents
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_parents)), "fn (u32) callconv(.c) ?[*]const i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2823]: lila_pak_rig_parents is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_parents)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const i32'");
    // [spec/render_spec.toml:2830] lila_pak_rig_ibms
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_ibms)), "fn (u32) callconv(.c) ?[*]const f32"))
        @compileError("host ABI drift [spec/render_spec.toml:2830]: lila_pak_rig_ibms is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_ibms)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const f32'");
    // [spec/render_spec.toml:2837] lila_pak_rig_rest_tr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_rest_tr)), "fn (u32) callconv(.c) ?[*]const f32"))
        @compileError("host ABI drift [spec/render_spec.toml:2837]: lila_pak_rig_rest_tr is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_rest_tr)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const f32'");
    // [spec/render_spec.toml:2844] lila_pak_rig_rest_rq
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_rest_rq)), "fn (u32) callconv(.c) ?[*]const f32"))
        @compileError("host ABI drift [spec/render_spec.toml:2844]: lila_pak_rig_rest_rq is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_rest_rq)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const f32'");
    // [spec/render_spec.toml:2851] lila_pak_rig_influences
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_rig_influences)), "fn (u32) callconv(.c) ?[*]const pak.RigInfluence"))
        @compileError("host ABI drift [spec/render_spec.toml:2851]: lila_pak_rig_influences is '" ++ @typeName(@TypeOf(lila_c.lila_pak_rig_influences)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const pak.RigInfluence'");
    // [spec/render_spec.toml:2858] lila_pak_error_name
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_pak_error_name)), "fn (i32, [*]u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2858]: lila_pak_error_name is '" ++ @typeName(@TypeOf(lila_c.lila_pak_error_name)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, [*]u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2865] lila_history_start
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_history_start)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2865]: lila_history_start is '" ++ @typeName(@TypeOf(lila_c.lila_history_start)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2871] lila_history_stop
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_history_stop)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2871]: lila_history_stop is '" ++ @typeName(@TypeOf(lila_c.lila_history_stop)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:2877] lila_history_begin
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_history_begin)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2877]: lila_history_begin is '" ++ @typeName(@TypeOf(lila_c.lila_history_begin)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2883] lila_history_frames
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_history_frames)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2883]: lila_history_frames is '" ++ @typeName(@TypeOf(lila_c.lila_history_frames)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2889] lila_history_seek
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_history_seek)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2889]: lila_history_seek is '" ++ @typeName(@TypeOf(lila_c.lila_history_seek)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2895] lila_sprite_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_sprite_count)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2895]: lila_sprite_count is '" ++ @typeName(@TypeOf(lila_c.lila_sprite_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:2902] lila_sprite_vert_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_sprite_vert_count)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2902]: lila_sprite_vert_count is '" ++ @typeName(@TypeOf(lila_c.lila_sprite_vert_count)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2908] lila_sprite_verts
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_sprite_verts)), "fn (u32) callconv(.c) ?[*]const u8"))
        @compileError("host ABI drift [spec/render_spec.toml:2908]: lila_sprite_verts is '" ++ @typeName(@TypeOf(lila_c.lila_sprite_verts)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) ?[*]const u8'");
    // [spec/render_spec.toml:2914] lila_texture_install
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_texture_install)), "fn (u16, u16, u16, u16, u16) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2914]: lila_texture_install is '" ++ @typeName(@TypeOf(lila_c.lila_texture_install)) ++ "' in lila_c.zig but the manifest pins 'fn (u16, u16, u16, u16, u16) callconv(.c) i32'");
    // [spec/render_spec.toml:2920] lila_texture_rect
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_texture_rect)), "fn (u16, [*]u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2920]: lila_texture_rect is '" ++ @typeName(@TypeOf(lila_c.lila_texture_rect)) ++ "' in lila_c.zig but the manifest pins 'fn (u16, [*]u32) callconv(.c) i32'");
    // [spec/render_spec.toml:2927] lila_texture_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_texture_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2927]: lila_texture_count is '" ++ @typeName(@TypeOf(lila_c.lila_texture_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2933] lila_texture_clear
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_texture_clear)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:2933]: lila_texture_clear is '" ++ @typeName(@TypeOf(lila_c.lila_texture_clear)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:2940] lila_table_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_table_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2940]: lila_table_count is '" ++ @typeName(@TypeOf(lila_c.lila_table_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2947] lila_table_get
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_table_get)), "fn (u16, u16, [*]u16) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2947]: lila_table_get is '" ++ @typeName(@TypeOf(lila_c.lila_table_get)) ++ "' in lila_c.zig but the manifest pins 'fn (u16, u16, [*]u16) callconv(.c) i32'");
    // [spec/render_spec.toml:2954] lila_table_set
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_table_set)), "fn (u16, u16, u16) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2954]: lila_table_set is '" ++ @typeName(@TypeOf(lila_c.lila_table_set)) ++ "' in lila_c.zig but the manifest pins 'fn (u16, u16, u16) callconv(.c) i32'");
    // [spec/render_spec.toml:2961] lila_table_misses
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_table_misses)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2961]: lila_table_misses is '" ++ @typeName(@TypeOf(lila_c.lila_table_misses)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2968] lila_loc_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_loc_count)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2968]: lila_loc_count is '" ++ @typeName(@TypeOf(lila_c.lila_loc_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2975] lila_loc_get
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_loc_get)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:2975]: lila_loc_get is '" ++ @typeName(@TypeOf(lila_c.lila_loc_get)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:2982] lila_loc_set
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_loc_set)), "fn (u8) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2982]: lila_loc_set is '" ++ @typeName(@TypeOf(lila_c.lila_loc_set)) ++ "' in lila_c.zig but the manifest pins 'fn (u8) callconv(.c) i32'");
    // [spec/render_spec.toml:2989] lila_audio_fill
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_audio_fill)), "fn ([*]i16, usize) callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:2989]: lila_audio_fill is '" ++ @typeName(@TypeOf(lila_c.lila_audio_fill)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]i16, usize) callconv(.c) usize'");
    // [spec/render_spec.toml:2997] lila_entity_types
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_entity_types)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:2997]: lila_entity_types is '" ++ @typeName(@TypeOf(lila_c.lila_entity_types)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3004] lila_entity_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_entity_count)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3004]: lila_entity_count is '" ++ @typeName(@TypeOf(lila_c.lila_entity_count)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3011] lila_live_ents
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_live_ents)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3011]: lila_live_ents is '" ++ @typeName(@TypeOf(lila_c.lila_live_ents)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3018] lila_tf_count
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tf_count)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3018]: lila_tf_count is '" ++ @typeName(@TypeOf(lila_c.lila_tf_count)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3026] lila_tf_ent
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tf_ent)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3026]: lila_tf_ent is '" ++ @typeName(@TypeOf(lila_c.lila_tf_ent)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3033] lila_tf_off
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tf_off)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3033]: lila_tf_off is '" ++ @typeName(@TypeOf(lila_c.lila_tf_off)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3041] lila_tf_bits
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tf_bits)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3041]: lila_tf_bits is '" ++ @typeName(@TypeOf(lila_c.lila_tf_bits)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3049] lila_tf_vt
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tf_vt)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3049]: lila_tf_vt is '" ++ @typeName(@TypeOf(lila_c.lila_tf_vt)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3057] lila_tf_cold
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tf_cold)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3057]: lila_tf_cold is '" ++ @typeName(@TypeOf(lila_c.lila_tf_cold)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3065] lila_next_live
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_next_live)), "fn (u32, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3065]: lila_next_live is '" ++ @typeName(@TypeOf(lila_c.lila_next_live)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3073] lila_gen
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_gen)), "fn (u32, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3073]: lila_gen is '" ++ @typeName(@TypeOf(lila_c.lila_gen)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3080] lila_make_handle
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_make_handle)), "fn (u32, u32) callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:3080]: lila_make_handle is '" ++ @typeName(@TypeOf(lila_c.lila_make_handle)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, u32) callconv(.c) u32'");
    // [spec/render_spec.toml:3088] lila_field_read
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_field_read)), "fn (u32, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3088]: lila_field_read is '" ++ @typeName(@TypeOf(lila_c.lila_field_read)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3096] lila_field_write
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_field_write)), "fn (u32, u32, i32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3096]: lila_field_write is '" ++ @typeName(@TypeOf(lila_c.lila_field_write)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, u32, i32) callconv(.c) void'");
    // [spec/render_spec.toml:3103] lila_global_read
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_global_read)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3103]: lila_global_read is '" ++ @typeName(@TypeOf(lila_c.lila_global_read)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3111] lila_global_write
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_global_write)), "fn (u32, i32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3111]: lila_global_write is '" ++ @typeName(@TypeOf(lila_c.lila_global_write)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, i32) callconv(.c) void'");
    // [spec/render_spec.toml:3118] lila_ent_pull
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_ent_pull)), "fn (u32, [*]const u16, u32, [*]u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3118]: lila_ent_pull is '" ++ @typeName(@TypeOf(lila_c.lila_ent_pull)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, [*]const u16, u32, [*]u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3125] lila_overlay_layout_hash
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_overlay_layout_hash)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:3125]: lila_overlay_layout_hash is '" ++ @typeName(@TypeOf(lila_c.lila_overlay_layout_hash)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:3133] lila_overlay_row_bytes
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_overlay_row_bytes)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3133]: lila_overlay_row_bytes is '" ++ @typeName(@TypeOf(lila_c.lila_overlay_row_bytes)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3141] lila_overlay_install
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_overlay_install)), "fn (u32, [*]u8, u32, u32, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3141]: lila_overlay_install is '" ++ @typeName(@TypeOf(lila_c.lila_overlay_install)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, [*]u8, u32, u32, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3149] lila_overlay_flush
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_overlay_flush)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3149]: lila_overlay_flush is '" ++ @typeName(@TypeOf(lila_c.lila_overlay_flush)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:3157] lila_overlay_tick
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_overlay_tick)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3157]: lila_overlay_tick is '" ++ @typeName(@TypeOf(lila_c.lila_overlay_tick)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:3165] lila_tick_pipeline
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_tick_pipeline)), "fn (?[*]u8, u32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3165]: lila_tick_pipeline is '" ++ @typeName(@TypeOf(lila_c.lila_tick_pipeline)) ++ "' in lila_c.zig but the manifest pins 'fn (?[*]u8, u32) callconv(.c) void'");
    // [spec/render_spec.toml:3173] lila_overlay_written
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_overlay_written)), "fn (u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3173]: lila_overlay_written is '" ++ @typeName(@TypeOf(lila_c.lila_overlay_written)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3181] lila_overlay_spawn_from
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_overlay_spawn_from)), "fn (u32, [*]const u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3181]: lila_overlay_spawn_from is '" ++ @typeName(@TypeOf(lila_c.lila_overlay_spawn_from)) ++ "' in lila_c.zig but the manifest pins 'fn (u32, [*]const u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3189] lila_sram_ptr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_sram_ptr)), "fn () callconv(.c) [*]u8"))
        @compileError("host ABI drift [spec/render_spec.toml:3189]: lila_sram_ptr is '" ++ @typeName(@TypeOf(lila_c.lila_sram_ptr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) [*]u8'");
    // [spec/render_spec.toml:3197] lila_sram_size
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_sram_size)), "fn () callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:3197]: lila_sram_size is '" ++ @typeName(@TypeOf(lila_c.lila_sram_size)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) usize'");
    // [spec/render_spec.toml:3204] lila_sram_dirty
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_sram_dirty)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3204]: lila_sram_dirty is '" ++ @typeName(@TypeOf(lila_c.lila_sram_dirty)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3211] lila_cap_types
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_cap_types)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3211]: lila_cap_types is '" ++ @typeName(@TypeOf(lila_c.lila_cap_types)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3218] lila_cap_ent
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_cap_ent)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3218]: lila_cap_ent is '" ++ @typeName(@TypeOf(lila_c.lila_cap_ent)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3225] lila_cap_verts
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_cap_verts)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3225]: lila_cap_verts is '" ++ @typeName(@TypeOf(lila_c.lila_cap_verts)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3232] lila_cap_instr
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_cap_instr)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3232]: lila_cap_instr is '" ++ @typeName(@TypeOf(lila_c.lila_cap_instr)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3239] lila_screen_w
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_screen_w)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3239]: lila_screen_w is '" ++ @typeName(@TypeOf(lila_c.lila_screen_w)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3247] lila_screen_h
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_screen_h)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3247]: lila_screen_h is '" ++ @typeName(@TypeOf(lila_c.lila_screen_h)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3254] lila_world_w
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_world_w)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3254]: lila_world_w is '" ++ @typeName(@TypeOf(lila_c.lila_world_w)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3262] lila_world_h
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_world_h)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3262]: lila_world_h is '" ++ @typeName(@TypeOf(lila_c.lila_world_h)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3269] lila_last_error
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_last_error)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3269]: lila_last_error is '" ++ @typeName(@TypeOf(lila_c.lila_last_error)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3276] lila_stream_dropped
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_stream_dropped)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3276]: lila_stream_dropped is '" ++ @typeName(@TypeOf(lila_c.lila_stream_dropped)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3283] lila_spawn_denied
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_spawn_denied)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3283]: lila_spawn_denied is '" ++ @typeName(@TypeOf(lila_c.lila_spawn_denied)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3290] lila_set_breakpoint
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_set_breakpoint)), "fn (i32, i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3290]: lila_set_breakpoint is '" ++ @typeName(@TypeOf(lila_c.lila_set_breakpoint)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32) callconv(.c) i32'");
    // [spec/render_spec.toml:3297] lila_clear_breakpoint
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_clear_breakpoint)), "fn (i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3297]: lila_clear_breakpoint is '" ++ @typeName(@TypeOf(lila_c.lila_clear_breakpoint)) ++ "' in lila_c.zig but the manifest pins 'fn (i32) callconv(.c) i32'");
    // [spec/render_spec.toml:3304] lila_clear_all_breakpoints
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_clear_all_breakpoints)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3304]: lila_clear_all_breakpoints is '" ++ @typeName(@TypeOf(lila_c.lila_clear_all_breakpoints)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:3311] lila_check_breakpoint_hit
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_check_breakpoint_hit)), "fn (i32, i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3311]: lila_check_breakpoint_hit is '" ++ @typeName(@TypeOf(lila_c.lila_check_breakpoint_hit)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32) callconv(.c) i32'");
    // [spec/render_spec.toml:3318] lila_inspect_local
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_inspect_local)), "fn (i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3318]: lila_inspect_local is '" ++ @typeName(@TypeOf(lila_c.lila_inspect_local)) ++ "' in lila_c.zig but the manifest pins 'fn (i32) callconv(.c) i32'");
    // [spec/render_spec.toml:3325] lila_write_local
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_write_local)), "fn (i32, i32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3325]: lila_write_local is '" ++ @typeName(@TypeOf(lila_c.lila_write_local)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32) callconv(.c) void'");
    // [spec/render_spec.toml:3332] lila_inspect_global
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_inspect_global)), "fn (i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3332]: lila_inspect_global is '" ++ @typeName(@TypeOf(lila_c.lila_inspect_global)) ++ "' in lila_c.zig but the manifest pins 'fn (i32) callconv(.c) i32'");
    // [spec/render_spec.toml:3339] lila_write_global
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_write_global)), "fn (i32, i32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3339]: lila_write_global is '" ++ @typeName(@TypeOf(lila_c.lila_write_global)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32) callconv(.c) void'");
    // [spec/render_spec.toml:3346] lila_trace_set_callback
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_trace_set_callback)), "fn (?*const fn (i32, [*]const u8, usize, u64) void) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3346]: lila_trace_set_callback is '" ++ @typeName(@TypeOf(lila_c.lila_trace_set_callback)) ++ "' in lila_c.zig but the manifest pins 'fn (?*const fn (i32, [*]const u8, usize, u64) void) callconv(.c) void'");
    // [spec/render_spec.toml:3353] lila_trace_begin
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_trace_begin)), "fn ([*]const u8, usize) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3353]: lila_trace_begin is '" ++ @typeName(@TypeOf(lila_c.lila_trace_begin)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) void'");
    // [spec/render_spec.toml:3360] lila_trace_end
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_trace_end)), "fn ([*]const u8, usize) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3360]: lila_trace_end is '" ++ @typeName(@TypeOf(lila_c.lila_trace_end)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) void'");
    // [spec/render_spec.toml:3367] lila_trace_instant
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_trace_instant)), "fn ([*]const u8, usize) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3367]: lila_trace_instant is '" ++ @typeName(@TypeOf(lila_c.lila_trace_instant)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) void'");
    // [spec/render_spec.toml:3374] lila_trace_drain
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_trace_drain)), "fn ([*]u8, usize) callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:3374]: lila_trace_drain is '" ++ @typeName(@TypeOf(lila_c.lila_trace_drain)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]u8, usize) callconv(.c) usize'");
    // [spec/render_spec.toml:3381] lila_step
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_step)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3381]: lila_step is '" ++ @typeName(@TypeOf(lila_c.lila_step)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3389] lila_aot_install
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_aot_bridge.lila_aot_install)), "fn ([*]const ?*const fn (*lila_aot_bridge.LilaState) callconv(.c) void, u32) callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3389]: lila_aot_install is '" ++ @typeName(@TypeOf(lila_aot_bridge.lila_aot_install)) ++ "' in lila_aot_bridge.zig but the manifest pins 'fn ([*]const ?*const fn (*lila_aot_bridge.LilaState) callconv(.c) void, u32) callconv(.c) void'");
    // [spec/render_spec.toml:3398] lila_aot_install_for_cart
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_aot_bridge.lila_aot_install_for_cart)), "fn ([*]const ?*const fn (*lila_aot_bridge.LilaState) callconv(.c) void, u32, u64) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3398]: lila_aot_install_for_cart is '" ++ @typeName(@TypeOf(lila_aot_bridge.lila_aot_install_for_cart)) ++ "' in lila_aot_bridge.zig but the manifest pins 'fn ([*]const ?*const fn (*lila_aot_bridge.LilaState) callconv(.c) void, u32, u64) callconv(.c) i32'");
    // [spec/render_spec.toml:3407] lila_aot_installed
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_aot_bridge.lila_aot_installed)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:3407]: lila_aot_installed is '" ++ @typeName(@TypeOf(lila_aot_bridge.lila_aot_installed)) ++ "' in lila_aot_bridge.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:3416] lila_aot_uninstall
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_aot_bridge.lila_aot_uninstall)), "fn () callconv(.c) void"))
        @compileError("host ABI drift [spec/render_spec.toml:3416]: lila_aot_uninstall is '" ++ @typeName(@TypeOf(lila_aot_bridge.lila_aot_uninstall)) ++ "' in lila_aot_bridge.zig but the manifest pins 'fn () callconv(.c) void'");
    // [spec/render_spec.toml:3425] lila_hal_init
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_init)), "fn ([*]const u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3425]: lila_hal_init is '" ++ @typeName(@TypeOf(lila_c.lila_hal_init)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:3432] lila_hal_version
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_version)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3432]: lila_hal_version is '" ++ @typeName(@TypeOf(lila_c.lila_hal_version)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3439] lila_hal_submit_meshlets
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_submit_meshlets)), "fn ([*]const u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3439]: lila_hal_submit_meshlets is '" ++ @typeName(@TypeOf(lila_c.lila_hal_submit_meshlets)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3446] lila_hal_submit_analytic
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_submit_analytic)), "fn (i32, i32, i32, i32, i32, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3446]: lila_hal_submit_analytic is '" ++ @typeName(@TypeOf(lila_c.lila_hal_submit_analytic)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32, i32, i32, i32, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3453] lila_hal_submit_hud_glyphs
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_submit_hud_glyphs)), "fn ([*]const u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3453]: lila_hal_submit_hud_glyphs is '" ++ @typeName(@TypeOf(lila_c.lila_hal_submit_hud_glyphs)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3460] lila_hal_submit_2d_quads
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_submit_2d_quads)), "fn ([*]const u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3460]: lila_hal_submit_2d_quads is '" ++ @typeName(@TypeOf(lila_c.lila_hal_submit_2d_quads)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3467] lila_hal_present_rgba
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_present_rgba)), "fn ([*]u8, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3467]: lila_hal_present_rgba is '" ++ @typeName(@TypeOf(lila_c.lila_hal_present_rgba)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]u8, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3474] lila_hal_play_spatial_voice
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_play_spatial_voice)), "fn (i32, i32, i32, i32, i32, i32, i32, i32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3474]: lila_hal_play_spatial_voice is '" ++ @typeName(@TypeOf(lila_c.lila_hal_play_spatial_voice)) ++ "' in lila_c.zig but the manifest pins 'fn (i32, i32, i32, i32, i32, i32, i32, i32) callconv(.c) i32'");
    // [spec/render_spec.toml:3481] lila_hal_pull_audio
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_pull_audio)), "fn ([*]i16, u32) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3481]: lila_hal_pull_audio is '" ++ @typeName(@TypeOf(lila_c.lila_hal_pull_audio)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]i16, u32) callconv(.c) i32'");
    // [spec/render_spec.toml:3488] lila_hal_read_input
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_read_input)), "fn () callconv(.c) u32"))
        @compileError("host ABI drift [spec/render_spec.toml:3488]: lila_hal_read_input is '" ++ @typeName(@TypeOf(lila_c.lila_hal_read_input)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) u32'");
    // [spec/render_spec.toml:3495] lila_hal_step_tick
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_step_tick)), "fn () callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3495]: lila_hal_step_tick is '" ++ @typeName(@TypeOf(lila_c.lila_hal_step_tick)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) i32'");
    // [spec/render_spec.toml:3502] lila_hal_state_hash
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_state_hash)), "fn (u32) callconv(.c) u64"))
        @compileError("host ABI drift [spec/render_spec.toml:3502]: lila_hal_state_hash is '" ++ @typeName(@TypeOf(lila_c.lila_hal_state_hash)) ++ "' in lila_c.zig but the manifest pins 'fn (u32) callconv(.c) u64'");
    // [spec/render_spec.toml:3509] lila_hal_snapshot_size
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_snapshot_size)), "fn () callconv(.c) usize"))
        @compileError("host ABI drift [spec/render_spec.toml:3509]: lila_hal_snapshot_size is '" ++ @typeName(@TypeOf(lila_c.lila_hal_snapshot_size)) ++ "' in lila_c.zig but the manifest pins 'fn () callconv(.c) usize'");
    // [spec/render_spec.toml:3516] lila_hal_snapshot_save
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_snapshot_save)), "fn ([*]u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3516]: lila_hal_snapshot_save is '" ++ @typeName(@TypeOf(lila_c.lila_hal_snapshot_save)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]u8, usize) callconv(.c) i32'");
    // [spec/render_spec.toml:3523] lila_hal_snapshot_load
    if (!std.mem.eql(u8, @typeName(@TypeOf(lila_c.lila_hal_snapshot_load)), "fn ([*]const u8, usize) callconv(.c) i32"))
        @compileError("host ABI drift [spec/render_spec.toml:3523]: lila_hal_snapshot_load is '" ++ @typeName(@TypeOf(lila_c.lila_hal_snapshot_load)) ++ "' in lila_c.zig but the manifest pins 'fn ([*]const u8, usize) callconv(.c) i32'");
}

// ---------------------------------------------------------------------------
// the live-mirror helpers: the gates read the HANDWRITTEN mirrors off
// disk at test time (POSIX, no snapshot files to go stale)
// ---------------------------------------------------------------------------
fn slurp(candidates: []const []const u8, buf: []u8) ?usize {
    for (candidates) |path| {
        const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch continue;
        defer std.Io.Threaded.closeFd(fd);
        var total: usize = 0;
        while (total < buf.len) {
            const n = std.posix.read(fd, buf[total..]) catch break;
            if (n == 0) break;
            total += n;
        }
        return total;
    }
    return null;
}

fn isIdent(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
}

/// top-level argument count of a C or zig-pin parameter list
/// (depth-aware: fn-pointer args nest; `(void)` is zero args)
fn argCount(params: []const u8) usize {
    const t = std.mem.trim(u8, params, " \t\r\n");
    if (t.len == 0 or std.mem.eql(u8, t, "void")) return 0;
    var depth: usize = 0;
    var commas: usize = 0;
    for (t) |c| {
        switch (c) {
            '(', '[' => depth += 1,
            ')', ']' => if (depth > 0) {
                depth -= 1;
            },
            ',' => if (depth == 0) {
                commas += 1;
            },
            else => {},
        }
    }
    return commas + 1;
}

/// the params span of `name(` in a C decl line (null: no such decl).
/// `lila_input` will not match `lila_input_get(` (prefix collision law).
fn cParams(line: []const u8, name: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, line, from, name)) |at| {
        from = at + 1;
        if (at > 0 and isIdent(line[at - 1])) continue;
        if (at + name.len >= line.len or line[at + name.len] != '(') continue;
        var depth: usize = 0;
        var i = at + name.len + 1;
        while (i < line.len) : (i += 1) {
            if (line[i] == '(') depth += 1;
            if (line[i] == ')') {
                if (depth == 0) return line[at + name.len + 1 .. i];
                depth -= 1;
            }
        }
        return null;
    }
    return null;
}

/// the params span of a spec zig pin: `fn (A, B) callconv(.c) R` -> `A, B`
fn pinParams(pin: []const u8) []const u8 {
    const open = std.mem.indexOf(u8, pin, "fn (") orelse return "";
    var depth: usize = 0;
    var i = open + 4;
    while (i < pin.len) : (i += 1) {
        if (pin[i] == '(') depth += 1;
        if (pin[i] == ')') {
            if (depth == 0) return pin[open + 4 .. i];
            depth -= 1;
        }
    }
    return "";
}

/// the decl name of a lila.h LILA_API line (null: not a decl line)
fn hDeclName(line: []const u8) ?[]const u8 {
    const api = std.mem.indexOf(u8, line, "LILA_API") orelse return null;
    const open = std.mem.indexOfScalarPos(u8, line, api, '(') orelse return null;
    var end = open;
    while (end > api + 8 and (line[end - 1] == ' ' or line[end - 1] == '\t' or line[end - 1] == '*')) end -= 1;
    var start = end;
    while (start > api + 8 and isIdent(line[start - 1])) start -= 1;
    if (start == end) return null;
    const name = line[start..end];
    if (!std.mem.startsWith(u8, name, "lila_")) return null;
    return name;
}

/// the P/Invoke name of a LilaBridge.cs DllImport line (null: not one)
fn csDeclName(line: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, line, "DllImport") == null) return null;
    const at = std.mem.indexOf(u8, line, "lila_") orelse return null;
    const open = std.mem.indexOfScalarPos(u8, line, at, '(') orelse return null;
    if (open <= at) return null;
    const name = std.mem.trim(u8, line[at..open], " \t");
    for (name) |c| if (!isIdent(c)) return null;
    return name;
}

/// strip C comments from src into out (newlines preserved so lines
/// stay addressable); returns the stripped length. Strings never occur
/// in these decls (comment content is dropped wholesale).
fn stripComments(src: []const u8, out: []u8) usize {
    var i: usize = 0;
    var w: usize = 0;
    var in_bc = false;
    while (i < src.len) {
        if (in_bc) {
            if (src[i] == '\n') {
                if (w < out.len) {
                    out[w] = '\n';
                    w += 1;
                }
            }
            if (i + 1 < src.len and src[i] == '*' and src[i + 1] == '/') {
                in_bc = false;
                i += 2;
                continue;
            }
            i += 1;
            continue;
        }
        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '*') {
            in_bc = true;
            i += 2;
            continue;
        }
        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '/') {
            const j = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
            i = j;
            continue;
        }
        if (w < out.len) {
            out[w] = src[i];
            w += 1;
        }
        i += 1;
    }
    return w;
}

/// logical lila_ decl lines of the (comment-stripped) header: LILA_API
/// and plain extern-C decls, multi-line spans joined contiguously,
/// definitions ('{') and `static inline` helpers excluded.
fn collectDeclLines(src: []const u8, out: [][]const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    var open_idx: ?usize = null;
    var open_start: usize = 0;
    while (i < src.len) {
        const nl = std.mem.indexOfScalarPos(u8, src, i, '\n') orelse src.len;
        const line_start = i;
        const line = src[i..nl];
        const next = if (nl < src.len) nl + 1 else src.len;
        i = next;
        const t = std.mem.trim(u8, line, " \t");
        if (t.len == 0) continue;
        if (std.mem.indexOfScalar(u8, t, '{') != null) continue; // definitions
        const noise = t[0] == '*' or t[0] == '/' or t[0] == '#' or t[0] == '}';
        if (open_idx != null) {
            if (!noise and std.mem.endsWith(u8, t, ";")) {
                const idx = open_idx.?;
                out[idx] = src[open_start..nl];
                open_idx = null;
            }
            continue;
        }
        if (noise) continue;
        if (std.mem.startsWith(u8, t, "static inline")) continue; // header helpers
        if (std.mem.indexOf(u8, t, "lila_") == null) continue;
        if (std.mem.indexOfScalar(u8, t, '(') == null) continue;
        if (count >= out.len) continue;
        if (std.mem.endsWith(u8, t, ";")) {
            out[count] = src[line_start..nl];
            count += 1;
        } else {
            open_idx = count;
            open_start = line_start;
            count += 1; // reserve the slot; the span closes later
        }
    }
    if (open_idx) |idx| return idx; // drop an unterminated tail
    return count;
}

const MIRROR_CAP: usize = 1 << 17; // 128 KiB — both mirrors fit with room

test "SPEC-9: the export pins held (the comptime block compiled)" {
    // the pins above are comptime asserts — importing this file IS the
    // proof. The walk is the smoke: the registry is non-empty and shaped.
    var n: usize = 0;
    for (HOST_INTRINSICS) |hi| {
        n += 1;
        try testing.expect(std.mem.startsWith(u8, hi.name, "lila_"));
    }
    try testing.expectEqual(HOST_ABI_COUNT, n);
}

test "SPEC-10: every public intrinsic is declared in lila.h with the pin's arg count" {
    var buf: [MIRROR_CAP]u8 = undefined;
    var clean: [MIRROR_CAP]u8 = undefined;
    const n = slurp(&[_][]const u8{ "../../hosting/include/lila.h", "../hosting/include/lila.h", "hosting/include/lila.h" }, &buf) orelse return error.LilaHeaderUnreadable;
    const m = stripComments(buf[0..n], &clean);
    var lines_buf: [256][]const u8 = undefined;
    const n_lines = collectDeclLines(clean[0..m], &lines_buf);
    var fails: usize = 0;
    for (HOST_INTRINSICS) |hi| {
        if (!hi.public) continue;
        var found = false;
        for (lines_buf[0..n_lines]) |line| {
            const params = cParams(line, hi.name) orelse continue;
            found = true;
            const c_args = argCount(params);
            const z_args = argCount(pinParams(hi.zig));
            if (c_args != z_args) {
                std.debug.print("SPEC-10: {s} [spec/render_spec.toml:{d}]: lila.h declares {d} args, the zig pin has {d}\n  decl: {s}\n  pin:  {s}\n", .{ hi.name, hi.line, c_args, z_args, std.mem.trim(u8, line, " \t"), hi.zig });
                fails += 1;
            }
            break;
        }
        if (!found) {
            std.debug.print("SPEC-10: {s} [spec/render_spec.toml:{d}] is public but lila.h has no LILA_API decl\n", .{ hi.name, hi.line });
            fails += 1;
        }
    }
    if (fails != 0) return error.HostHeaderDrift;
}

test "SPEC-12: every lila.h decl is a public spec intrinsic (header rot is loud)" {
    var buf: [MIRROR_CAP]u8 = undefined;
    var clean: [MIRROR_CAP]u8 = undefined;
    const n = slurp(&[_][]const u8{ "../../hosting/include/lila.h", "../hosting/include/lila.h", "hosting/include/lila.h" }, &buf) orelse return error.LilaHeaderUnreadable;
    const m = stripComments(buf[0..n], &clean);
    var lines_buf: [256][]const u8 = undefined;
    const n_lines = collectDeclLines(clean[0..m], &lines_buf);
    var fails: usize = 0;
    for (lines_buf[0..n_lines]) |line| {
        const name = hDeclName(line) orelse continue;
        var known = false;
        var pub_ = false;
        for (HOST_INTRINSICS) |hi| {
            if (std.mem.eql(u8, hi.name, name)) {
                known = true;
                pub_ = hi.public;
                break;
            }
        }
        if (!known or !pub_) {
            std.debug.print("SPEC-12: lila.h declares {s} but the spec has no public row for it\n", .{name});
            fails += 1;
        }
    }
    if (fails != 0) return error.HeaderRot;
}

test "SPEC-11: the C# mirror is exactly the spec's cs set" {
    var buf: [MIRROR_CAP]u8 = undefined;
    const n = slurp(&[_][]const u8{ "../../hosting/unity/LilaBridge.cs", "../hosting/unity/LilaBridge.cs", "hosting/unity/LilaBridge.cs" }, &buf) orelse return error.BridgeCsUnreadable;
    const cs = buf[0..n];
    var fails: usize = 0;
    // forward: every cs row is DllImport'd
    for (HOST_INTRINSICS) |hi| {
        if (!hi.cs) continue;
        var found = false;
        var it = std.mem.splitScalar(u8, cs, '\n');
        while (it.next()) |line| {
            const nm = csDeclName(line) orelse continue;
            if (std.mem.eql(u8, nm, hi.name)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("SPEC-11: {s} [spec/render_spec.toml:{d}] is cs-mirrored but LilaBridge.cs has no DllImport\n", .{ hi.name, hi.line });
            fails += 1;
        }
    }
    // reverse: every DllImport is a spec cs row
    var it2 = std.mem.splitScalar(u8, cs, '\n');
    while (it2.next()) |line| {
        const nm = csDeclName(line) orelse continue;
        var known = false;
        var cs_ = false;
        for (HOST_INTRINSICS) |hi| {
            if (std.mem.eql(u8, hi.name, nm)) {
                known = true;
                cs_ = hi.cs;
                break;
            }
        }
        if (!known or !cs_) {
            std.debug.print("SPEC-11: LilaBridge.cs P/Invokes {s} but the spec has no cs row for it\n", .{nm});
            fails += 1;
        }
    }
    if (fails != 0) return error.CsMirrorDrift;
}
