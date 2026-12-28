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
// SPEC_HASH 0x6d1df4a37ccc6bdf — FNV-1a over the spec's canonical form; the SAME
// constant is stamped into every artifact and cross-pinned by the gates.

/// FNV-1a over the spec's canonical form (comments/layout excluded).
/// Cross-pinned: gen_spec_gates.rs reads the Zig registry's copy off disk
/// and compares; render_gate.sh step 0 greps both files. Drift anywhere
/// fails a gate, never a rendered pixel.
pub const SPEC_HASH: u64 = 0x6d1df4a37ccc6bdf;
pub const SPEC_HASH_HEX: &str = "6d1df4a37ccc6bdf";
pub const SPEC_FILE: &str = "spec/render_spec.toml";
pub const PRIM_COUNT: usize = 7;
pub const STYLE_NODE_COUNT: usize = 5;
pub const OPCODE_COUNT: usize = 272;
pub const HOST_ABI_COUNT: usize = 203;
pub const HOST_ABI_HASH: u64 = 0x55f077ac7f0fc1a3;
pub const HOST_ABI_HASH_HEX: &str = "55f077ac7f0fc1a3";

/// Every [[host_intrinsic]] name, spec order. gen_spec_gates.rs pins the
/// COMMITTED Zig registry against this list — one side can never rot.
pub const HOST_INTRINSIC_NAMES: &[&str] = &[
    // [spec/render_spec.toml:2176] lila_abi_version
    "lila_abi_version",
    // [spec/render_spec.toml:2183] lila_engine_version
    "lila_engine_version",
    // [spec/render_spec.toml:2190] lila_name
    "lila_name",
    // [spec/render_spec.toml:2198] lila_pool_count
    "lila_pool_count",
    // [spec/render_spec.toml:2206] lila_pool_cap
    "lila_pool_cap",
    // [spec/render_spec.toml:2214] lila_pool_len
    "lila_pool_len",
    // [spec/render_spec.toml:2222] lila_pool_fields
    "lila_pool_fields",
    // [spec/render_spec.toml:2229] lila_pool_fwidth
    "lila_pool_fwidth",
    // [spec/render_spec.toml:2236] lila_pool_fvt
    "lila_pool_fvt",
    // [spec/render_spec.toml:2243] lila_pool_fcol
    "lila_pool_fcol",
    // [spec/render_spec.toml:2250] lila_pool_cell_addr
    "lila_pool_cell_addr",
    // [spec/render_spec.toml:2257] lila_pool_cell_read
    "lila_pool_cell_read",
    // [spec/render_spec.toml:2264] lila_pool_cell_write
    "lila_pool_cell_write",
    // [spec/render_spec.toml:2271] lila_mem_mb
    "lila_mem_mb",
    // [spec/render_spec.toml:2279] lila_set_light3d
    "lila_set_light3d",
    // [spec/render_spec.toml:2286] lila_render_knobs
    "lila_render_knobs",
    // [spec/render_spec.toml:2292] lila_set_render_knob
    "lila_set_render_knob",
    // [spec/render_spec.toml:2298] lila_light3d
    "lila_light3d",
    // [spec/render_spec.toml:2305] lila_init
    "lila_init",
    // [spec/render_spec.toml:2313] lila_hot_swap
    "lila_hot_swap",
    // [spec/render_spec.toml:2321] lila_frame
    "lila_frame",
    // [spec/render_spec.toml:2329] lila_tick
    "lila_tick",
    // [spec/render_spec.toml:2337] lila_input_set
    "lila_input_set",
    // [spec/render_spec.toml:2345] lila_input_get
    "lila_input_get",
    // [spec/render_spec.toml:2352] lila_state_hash
    "lila_state_hash",
    // [spec/render_spec.toml:2360] lila_state_hash_legacy
    "lila_state_hash_legacy",
    // [spec/render_spec.toml:2367] lila_cart_hash
    "lila_cart_hash",
    // [spec/render_spec.toml:2374] lila_snapshot_size
    "lila_snapshot_size",
    // [spec/render_spec.toml:2382] lila_snapshot_save
    "lila_snapshot_save",
    // [spec/render_spec.toml:2390] lila_snapshot_load
    "lila_snapshot_load",
    // [spec/render_spec.toml:2398] lila_mem_ptr
    "lila_mem_ptr",
    // [spec/render_spec.toml:2406] lila_mem_size
    "lila_mem_size",
    // [spec/render_spec.toml:2413] lila_asset_ptr
    "lila_asset_ptr",
    // [spec/render_spec.toml:2420] lila_asset_size
    "lila_asset_size",
    // [spec/render_spec.toml:2427] lila_asset_len
    "lila_asset_len",
    // [spec/render_spec.toml:2434] lila_read32
    "lila_read32",
    // [spec/render_spec.toml:2442] lila_write32
    "lila_write32",
    // [spec/render_spec.toml:2450] lila_stream_ptr
    "lila_stream_ptr",
    // [spec/render_spec.toml:2458] lila_stream_count
    "lila_stream_count",
    // [spec/render_spec.toml:2465] lila_stream_batches
    "lila_stream_batches",
    // [spec/render_spec.toml:2473] lila_stream_sorted_ptr
    "lila_stream_sorted_ptr",
    // [spec/render_spec.toml:2480] lila_drawlist_count
    "lila_drawlist_count",
    // [spec/render_spec.toml:2486] lila_drawlist_instances
    "lila_drawlist_instances",
    // [spec/render_spec.toml:2493] lila_drawlist_batch_count
    "lila_drawlist_batch_count",
    // [spec/render_spec.toml:2500] lila_drawlist_batches
    "lila_drawlist_batches",
    // [spec/render_spec.toml:2506] lila_drawlist_sorted_ptr
    "lila_drawlist_sorted_ptr",
    // [spec/render_spec.toml:2512] lila_drawlist_dropped_frame
    "lila_drawlist_dropped_frame",
    // [spec/render_spec.toml:2519] lila_drawlist_dropped_total
    "lila_drawlist_dropped_total",
    // [spec/render_spec.toml:2526] lila_drawlist_expand
    "lila_drawlist_expand",
    // [spec/render_spec.toml:2533] lila_drawlist_mesh_count
    "lila_drawlist_mesh_count",
    // [spec/render_spec.toml:2539] lila_drawlist_mesh_instances
    "lila_drawlist_mesh_instances",
    // [spec/render_spec.toml:2546] lila_drawlist_mesh_batch_count
    "lila_drawlist_mesh_batch_count",
    // [spec/render_spec.toml:2553] lila_drawlist_mesh_batches
    "lila_drawlist_mesh_batches",
    // [spec/render_spec.toml:2559] lila_drawlist_mesh_sorted_ptr
    "lila_drawlist_mesh_sorted_ptr",
    // [spec/render_spec.toml:2565] lila_drawlist_mesh_dropped_frame
    "lila_drawlist_mesh_dropped_frame",
    // [spec/render_spec.toml:2572] lila_drawlist_mesh_expand
    "lila_drawlist_mesh_expand",
    // [spec/render_spec.toml:2579] lila_array_count
    "lila_array_count",
    // [spec/render_spec.toml:2586] lila_array_cells
    "lila_array_cells",
    // [spec/render_spec.toml:2593] lila_array_ptr
    "lila_array_ptr",
    // [spec/render_spec.toml:2600] lila_mosaic_reset
    "lila_mosaic_reset",
    // [spec/render_spec.toml:2607] lila_mosaic_build
    "lila_mosaic_build",
    // [spec/render_spec.toml:2614] lila_mosaic_count
    "lila_mosaic_count",
    // [spec/render_spec.toml:2621] lila_mosaic_hot_ptr
    "lila_mosaic_hot_ptr",
    // [spec/render_spec.toml:2628] lila_mosaic_cold_ptr
    "lila_mosaic_cold_ptr",
    // [spec/render_spec.toml:2635] lila_mosaic_frame
    "lila_mosaic_frame",
    // [spec/render_spec.toml:2642] lila_mosaic_tiles
    "lila_mosaic_tiles",
    // [spec/render_spec.toml:2649] lila_mosaic_prep_ptr
    "lila_mosaic_prep_ptr",
    // [spec/render_spec.toml:2656] lila_mosaic_order_ptr
    "lila_mosaic_order_ptr",
    // [spec/render_spec.toml:2663] lila_mosaic_marks
    "lila_mosaic_marks",
    // [spec/render_spec.toml:2670] lila_mosaic_bins
    "lila_mosaic_bins",
    // [spec/render_spec.toml:2677] lila_mosaic_render_tile
    "lila_mosaic_render_tile",
    // [spec/render_spec.toml:2684] lila_mosaic_trace
    "lila_mosaic_trace",
    // [spec/render_spec.toml:2691] lila_mosaic_normal
    "lila_mosaic_normal",
    // [spec/render_spec.toml:2698] lila_mosaic_bad_row
    "lila_mosaic_bad_row",
    // [spec/render_spec.toml:2705] lila_mosaic_error_name
    "lila_mosaic_error_name",
    // [spec/render_spec.toml:2712] lila_delta_max
    "lila_delta_max",
    // [spec/render_spec.toml:2719] lila_delta_save
    "lila_delta_save",
    // [spec/render_spec.toml:2725] lila_delta_load
    "lila_delta_load",
    // [spec/render_spec.toml:2731] lila_delta_tracking_enable
    "lila_delta_tracking_enable",
    // [spec/render_spec.toml:2738] lila_delta_tracked_hits
    "lila_delta_tracked_hits",
    // [spec/render_spec.toml:2745] lila_tables_install
    "lila_tables_install",
    // [spec/render_spec.toml:2752] lila_tables_stats
    "lila_tables_stats",
    // [spec/render_spec.toml:2760] lila_pak_load
    "lila_pak_load",
    // [spec/render_spec.toml:2766] lila_pak_clear
    "lila_pak_clear",
    // [spec/render_spec.toml:2772] lila_pak_region_count
    "lila_pak_region_count",
    // [spec/render_spec.toml:2778] lila_pak_region
    "lila_pak_region",
    // [spec/render_spec.toml:2785] lila_pak_region_ptr
    "lila_pak_region_ptr",
    // [spec/render_spec.toml:2792] lila_pak_mesh_count
    "lila_pak_mesh_count",
    // [spec/render_spec.toml:2798] lila_pak_mesh_region
    "lila_pak_mesh_region",
    // [spec/render_spec.toml:2805] lila_pak_mesh_vert_count
    "lila_pak_mesh_vert_count",
    // [spec/render_spec.toml:2812] lila_pak_mesh_verts
    "lila_pak_mesh_verts",
    // [spec/render_spec.toml:2818] lila_pak_mesh_tri_count
    "lila_pak_mesh_tri_count",
    // [spec/render_spec.toml:2824] lila_pak_mesh_indices
    "lila_pak_mesh_indices",
    // [spec/render_spec.toml:2830] lila_pak_mesh_meshlet_count
    "lila_pak_mesh_meshlet_count",
    // [spec/render_spec.toml:2837] lila_pak_mesh_meshlets
    "lila_pak_mesh_meshlets",
    // [spec/render_spec.toml:2843] lila_pak_mesh_lod_count
    "lila_pak_mesh_lod_count",
    // [spec/render_spec.toml:2850] lila_pak_mesh_lods
    "lila_pak_mesh_lods",
    // [spec/render_spec.toml:2856] lila_pak_mesh_lod_ids
    "lila_pak_mesh_lod_ids",
    // [spec/render_spec.toml:2862] lila_pak_mesh_bbox
    "lila_pak_mesh_bbox",
    // [spec/render_spec.toml:2868] lila_pak_rig_count
    "lila_pak_rig_count",
    // [spec/render_spec.toml:2874] lila_pak_rig_region
    "lila_pak_rig_region",
    // [spec/render_spec.toml:2881] lila_pak_rig_mesh
    "lila_pak_rig_mesh",
    // [spec/render_spec.toml:2888] lila_pak_mesh_rig
    "lila_pak_mesh_rig",
    // [spec/render_spec.toml:2895] lila_pak_rig_joint_count
    "lila_pak_rig_joint_count",
    // [spec/render_spec.toml:2901] lila_pak_rig_vert_count
    "lila_pak_rig_vert_count",
    // [spec/render_spec.toml:2908] lila_pak_rig_parents
    "lila_pak_rig_parents",
    // [spec/render_spec.toml:2915] lila_pak_rig_ibms
    "lila_pak_rig_ibms",
    // [spec/render_spec.toml:2922] lila_pak_rig_rest_tr
    "lila_pak_rig_rest_tr",
    // [spec/render_spec.toml:2929] lila_pak_rig_rest_rq
    "lila_pak_rig_rest_rq",
    // [spec/render_spec.toml:2936] lila_pak_rig_influences
    "lila_pak_rig_influences",
    // [spec/render_spec.toml:2943] lila_pak_error_name
    "lila_pak_error_name",
    // [spec/render_spec.toml:2950] lila_history_start
    "lila_history_start",
    // [spec/render_spec.toml:2956] lila_history_stop
    "lila_history_stop",
    // [spec/render_spec.toml:2962] lila_history_begin
    "lila_history_begin",
    // [spec/render_spec.toml:2968] lila_history_frames
    "lila_history_frames",
    // [spec/render_spec.toml:2974] lila_history_seek
    "lila_history_seek",
    // [spec/render_spec.toml:2980] lila_sprite_count
    "lila_sprite_count",
    // [spec/render_spec.toml:2987] lila_sprite_vert_count
    "lila_sprite_vert_count",
    // [spec/render_spec.toml:2993] lila_sprite_verts
    "lila_sprite_verts",
    // [spec/render_spec.toml:2999] lila_texture_install
    "lila_texture_install",
    // [spec/render_spec.toml:3005] lila_texture_rect
    "lila_texture_rect",
    // [spec/render_spec.toml:3012] lila_texture_count
    "lila_texture_count",
    // [spec/render_spec.toml:3018] lila_texture_clear
    "lila_texture_clear",
    // [spec/render_spec.toml:3025] lila_table_count
    "lila_table_count",
    // [spec/render_spec.toml:3032] lila_table_get
    "lila_table_get",
    // [spec/render_spec.toml:3039] lila_table_set
    "lila_table_set",
    // [spec/render_spec.toml:3046] lila_table_misses
    "lila_table_misses",
    // [spec/render_spec.toml:3053] lila_loc_count
    "lila_loc_count",
    // [spec/render_spec.toml:3060] lila_loc_get
    "lila_loc_get",
    // [spec/render_spec.toml:3067] lila_loc_set
    "lila_loc_set",
    // [spec/render_spec.toml:3074] lila_audio_fill
    "lila_audio_fill",
    // [spec/render_spec.toml:3082] lila_entity_types
    "lila_entity_types",
    // [spec/render_spec.toml:3089] lila_entity_count
    "lila_entity_count",
    // [spec/render_spec.toml:3096] lila_live_ents
    "lila_live_ents",
    // [spec/render_spec.toml:3103] lila_tf_count
    "lila_tf_count",
    // [spec/render_spec.toml:3111] lila_tf_ent
    "lila_tf_ent",
    // [spec/render_spec.toml:3118] lila_tf_off
    "lila_tf_off",
    // [spec/render_spec.toml:3126] lila_tf_bits
    "lila_tf_bits",
    // [spec/render_spec.toml:3134] lila_tf_vt
    "lila_tf_vt",
    // [spec/render_spec.toml:3142] lila_tf_cold
    "lila_tf_cold",
    // [spec/render_spec.toml:3150] lila_next_live
    "lila_next_live",
    // [spec/render_spec.toml:3158] lila_gen
    "lila_gen",
    // [spec/render_spec.toml:3165] lila_make_handle
    "lila_make_handle",
    // [spec/render_spec.toml:3173] lila_field_read
    "lila_field_read",
    // [spec/render_spec.toml:3181] lila_field_write
    "lila_field_write",
    // [spec/render_spec.toml:3188] lila_global_read
    "lila_global_read",
    // [spec/render_spec.toml:3196] lila_global_write
    "lila_global_write",
    // [spec/render_spec.toml:3203] lila_ent_pull
    "lila_ent_pull",
    // [spec/render_spec.toml:3210] lila_overlay_layout_hash
    "lila_overlay_layout_hash",
    // [spec/render_spec.toml:3218] lila_overlay_row_bytes
    "lila_overlay_row_bytes",
    // [spec/render_spec.toml:3226] lila_overlay_install
    "lila_overlay_install",
    // [spec/render_spec.toml:3234] lila_overlay_flush
    "lila_overlay_flush",
    // [spec/render_spec.toml:3242] lila_overlay_tick
    "lila_overlay_tick",
    // [spec/render_spec.toml:3250] lila_tick_pipeline
    "lila_tick_pipeline",
    // [spec/render_spec.toml:3258] lila_overlay_written
    "lila_overlay_written",
    // [spec/render_spec.toml:3266] lila_overlay_spawn_from
    "lila_overlay_spawn_from",
    // [spec/render_spec.toml:3274] lila_sram_ptr
    "lila_sram_ptr",
    // [spec/render_spec.toml:3282] lila_sram_size
    "lila_sram_size",
    // [spec/render_spec.toml:3289] lila_sram_dirty
    "lila_sram_dirty",
    // [spec/render_spec.toml:3296] lila_cap_types
    "lila_cap_types",
    // [spec/render_spec.toml:3303] lila_cap_ent
    "lila_cap_ent",
    // [spec/render_spec.toml:3310] lila_cap_verts
    "lila_cap_verts",
    // [spec/render_spec.toml:3317] lila_cap_instr
    "lila_cap_instr",
    // [spec/render_spec.toml:3324] lila_screen_w
    "lila_screen_w",
    // [spec/render_spec.toml:3332] lila_screen_h
    "lila_screen_h",
    // [spec/render_spec.toml:3339] lila_world_w
    "lila_world_w",
    // [spec/render_spec.toml:3347] lila_world_h
    "lila_world_h",
    // [spec/render_spec.toml:3354] lila_last_error
    "lila_last_error",
    // [spec/render_spec.toml:3361] lila_stream_dropped
    "lila_stream_dropped",
    // [spec/render_spec.toml:3368] lila_spawn_denied
    "lila_spawn_denied",
    // [spec/render_spec.toml:3375] lila_set_breakpoint
    "lila_set_breakpoint",
    // [spec/render_spec.toml:3382] lila_clear_breakpoint
    "lila_clear_breakpoint",
    // [spec/render_spec.toml:3389] lila_clear_all_breakpoints
    "lila_clear_all_breakpoints",
    // [spec/render_spec.toml:3396] lila_check_breakpoint_hit
    "lila_check_breakpoint_hit",
    // [spec/render_spec.toml:3403] lila_inspect_local
    "lila_inspect_local",
    // [spec/render_spec.toml:3410] lila_write_local
    "lila_write_local",
    // [spec/render_spec.toml:3417] lila_inspect_global
    "lila_inspect_global",
    // [spec/render_spec.toml:3424] lila_write_global
    "lila_write_global",
    // [spec/render_spec.toml:3431] lila_trace_set_callback
    "lila_trace_set_callback",
    // [spec/render_spec.toml:3438] lila_trace_begin
    "lila_trace_begin",
    // [spec/render_spec.toml:3445] lila_trace_end
    "lila_trace_end",
    // [spec/render_spec.toml:3452] lila_trace_instant
    "lila_trace_instant",
    // [spec/render_spec.toml:3459] lila_trace_drain
    "lila_trace_drain",
    // [spec/render_spec.toml:3466] lila_step
    "lila_step",
    // [spec/render_spec.toml:3474] lila_aot_install
    "lila_aot_install",
    // [spec/render_spec.toml:3483] lila_aot_install_for_cart
    "lila_aot_install_for_cart",
    // [spec/render_spec.toml:3492] lila_aot_installed
    "lila_aot_installed",
    // [spec/render_spec.toml:3501] lila_aot_uninstall
    "lila_aot_uninstall",
    // [spec/render_spec.toml:3510] lila_hal_init
    "lila_hal_init",
    // [spec/render_spec.toml:3517] lila_hal_version
    "lila_hal_version",
    // [spec/render_spec.toml:3524] lila_hal_submit_meshlets
    "lila_hal_submit_meshlets",
    // [spec/render_spec.toml:3531] lila_hal_submit_analytic
    "lila_hal_submit_analytic",
    // [spec/render_spec.toml:3538] lila_hal_submit_hud_glyphs
    "lila_hal_submit_hud_glyphs",
    // [spec/render_spec.toml:3545] lila_hal_submit_2d_quads
    "lila_hal_submit_2d_quads",
    // [spec/render_spec.toml:3552] lila_hal_present_rgba
    "lila_hal_present_rgba",
    // [spec/render_spec.toml:3559] lila_hal_play_spatial_voice
    "lila_hal_play_spatial_voice",
    // [spec/render_spec.toml:3566] lila_hal_pull_audio
    "lila_hal_pull_audio",
    // [spec/render_spec.toml:3573] lila_hal_read_input
    "lila_hal_read_input",
    // [spec/render_spec.toml:3580] lila_hal_step_tick
    "lila_hal_step_tick",
    // [spec/render_spec.toml:3587] lila_hal_state_hash
    "lila_hal_state_hash",
    // [spec/render_spec.toml:3594] lila_hal_snapshot_size
    "lila_hal_snapshot_size",
    // [spec/render_spec.toml:3601] lila_hal_snapshot_save
    "lila_hal_snapshot_save",
    // [spec/render_spec.toml:3608] lila_hal_snapshot_load
    "lila_hal_snapshot_load",
];
// ---------------------------------------------------------------------------
// [[primitive]] — the render primitive vocabulary (the ONLY definition:
// opt::render re-exports this enum; the checker, codegen, the libyte
// trailer and the emitter all flow through it)
// ---------------------------------------------------------------------------

/// The prim vocabulary — one enum, spec (declaration) order. Adding a
/// primitive: one [[primitive]] block in spec/render_spec.toml + the
/// handwritten solver in mosaic.zig the block points at. The generator
/// wires the wire byte, the routing table and the gates (R3).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum PrimKind {
    // [spec/render_spec.toml:1875] primitive sphere (wire 0)
    /// the ellipsoid kind under the a == b == c archetype contract
    Sphere,
    // [spec/render_spec.toml:1885] primitive glow (wire 7)
    /// the emission field — deliberately unoccluded (starfield doctrine)
    Glow,
    // [spec/render_spec.toml:1895] primitive capsule (wire 8)
    /// the spherocylinder — characters/lasers (wave 2)
    Capsule,
    // [spec/render_spec.toml:1905] primitive box (wire 5)
    /// the oriented architectural primitive — walls/floors (wave 2)
    Box,
    // [spec/render_spec.toml:1915] primitive cylinder (wire 1)
    /// the analytic cylinder under the r == a == b archetype contract
    Cylinder,
    // [spec/render_spec.toml:1935] primitive glyph (wire 10)
    /// a screen-space 5x7 glyph cell drawn by the modern plane's text arm
    Glyph,
    // [spec/render_spec.toml:1946] primitive mesh (wire 9)
    /// a mesh archetype drawn through the meshlet path (no analytic solve)
    Mesh,
}

impl PrimKind {
    /// every declared primitive, in spec order (7 of them)
    pub const ALL: [PrimKind; 7] = [
        PrimKind::Sphere, // [spec/render_spec.toml:1875]
        PrimKind::Glow, // [spec/render_spec.toml:1885]
        PrimKind::Capsule, // [spec/render_spec.toml:1895]
        PrimKind::Box, // [spec/render_spec.toml:1905]
        PrimKind::Cylinder, // [spec/render_spec.toml:1915]
        PrimKind::Glyph, // [spec/render_spec.toml:1935]
        PrimKind::Mesh, // [spec/render_spec.toml:1946]
    ];

    /// the ABI-8 wire byte (lila.h's kind codes). MUST equal the
    /// discriminant of mosaic.zig's Kind member `zig_kind` — pinned at
    /// comptime by runtime/src/gen_spec_registry.zig and at runtime by
    /// runtime/src/gen_gates.zig (the drift alarm).
    pub const fn wire_byte(self) -> u8 {
        match self {
            // [spec/render_spec.toml:1875] sphere
            PrimKind::Sphere => 0,
            // [spec/render_spec.toml:1885] glow
            PrimKind::Glow => 7,
            // [spec/render_spec.toml:1895] capsule
            PrimKind::Capsule => 8,
            // [spec/render_spec.toml:1905] box
            PrimKind::Box => 5,
            // [spec/render_spec.toml:1915] cylinder
            PrimKind::Cylinder => 1,
            // [spec/render_spec.toml:1935] glyph
            PrimKind::Glyph => 10,
            // [spec/render_spec.toml:1946] mesh
            PrimKind::Mesh => 9,
        }
    }

    /// the DSL keyword (`prim <name> <slot> (cap);`) — also the
    /// canonical manifest key and the parser's vocabulary.
    pub const fn name(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1876] id 0
            PrimKind::Sphere => "sphere",
            // [spec/render_spec.toml:1886] id 7
            PrimKind::Glow => "glow",
            // [spec/render_spec.toml:1896] id 8
            PrimKind::Capsule => "capsule",
            // [spec/render_spec.toml:1906] id 5
            PrimKind::Box => "box",
            // [spec/render_spec.toml:1916] id 1
            PrimKind::Cylinder => "cylinder",
            // [spec/render_spec.toml:1936] id 10
            PrimKind::Glyph => "glyph",
            // [spec/render_spec.toml:1947] id 9
            PrimKind::Mesh => "mesh",
        }
    }

    /// parse the DSL keyword (the parser's prim arm)
    pub fn from_name(s: &str) -> Option<PrimKind> {
        match s {
            // [spec/render_spec.toml:1876]
            "sphere" => Some(PrimKind::Sphere),
            // [spec/render_spec.toml:1886]
            "glow" => Some(PrimKind::Glow),
            // [spec/render_spec.toml:1896]
            "capsule" => Some(PrimKind::Capsule),
            // [spec/render_spec.toml:1906]
            "box" => Some(PrimKind::Box),
            // [spec/render_spec.toml:1916]
            "cylinder" => Some(PrimKind::Cylinder),
            // [spec/render_spec.toml:1936]
            "glyph" => Some(PrimKind::Glyph),
            // [spec/render_spec.toml:1947]
            "mesh" => Some(PrimKind::Mesh),
            _ => None,
        }
    }

    /// the mosaic.zig Kind member (the solver dispatch target)
    pub const fn zig_kind(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1878]
            PrimKind::Sphere => "ellipsoid",
            // [spec/render_spec.toml:1888]
            PrimKind::Glow => "glow",
            // [spec/render_spec.toml:1898]
            PrimKind::Capsule => "capsule",
            // [spec/render_spec.toml:1908]
            PrimKind::Box => "box",
            // [spec/render_spec.toml:1918]
            PrimKind::Cylinder => "cylinder",
            // [spec/render_spec.toml:1938]
            PrimKind::Glyph => "text",
            // [spec/render_spec.toml:1949]
            PrimKind::Mesh => "mesh",
        }
    }

    /// the handwritten Zig solver this primitive routes to (R4: the math lives there)
    pub const fn zig_solver(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1879]
            PrimKind::Sphere => "mosaic.solveQuad",
            // [spec/render_spec.toml:1889]
            PrimKind::Glow => "mosaic.renderTileCore",
            // [spec/render_spec.toml:1899]
            PrimKind::Capsule => "mosaic.capsuleTraceVec",
            // [spec/render_spec.toml:1909]
            PrimKind::Box => "mosaic.boxTraceVec",
            // [spec/render_spec.toml:1919]
            PrimKind::Cylinder => "mosaic.tracePrim",
            // [spec/render_spec.toml:1939]
            PrimKind::Glyph => "mqArmText",
            // [spec/render_spec.toml:1950]
            PrimKind::Mesh => "render3d.draw3d",
        }
    }

    /// the WGSL kernel name (the GPU mirror's routing contract)
    pub const fn wgsl_solver(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1880]
            PrimKind::Sphere => "solve_quad",
            // [spec/render_spec.toml:1890]
            PrimKind::Glow => "glow_sums",
            // [spec/render_spec.toml:1900]
            PrimKind::Capsule => "capsule_union",
            // [spec/render_spec.toml:1910]
            PrimKind::Box => "box_slabs",
            // [spec/render_spec.toml:1920]
            PrimKind::Cylinder => "cylinder_quad",
            // [spec/render_spec.toml:1940]
            PrimKind::Glyph => "text_cell",
            // [spec/render_spec.toml:1951]
            PrimKind::Mesh => "mesh_surface",
        }
    }

    /// the emitter's binning law (render_emit.rs routing)
    pub const fn bin_strategy(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1881]
            PrimKind::Sphere => "exact_conic",
            // [spec/render_spec.toml:1891]
            PrimKind::Glow => "sphere_exact",
            // [spec/render_spec.toml:1901]
            PrimKind::Capsule => "capsule_union",
            // [spec/render_spec.toml:1911]
            PrimKind::Box => "box_hull",
            // [spec/render_spec.toml:1921]
            PrimKind::Cylinder => "exact_conic",
            // [spec/render_spec.toml:1941]
            PrimKind::Glyph => "screen_rect",
            // [spec/render_spec.toml:1952]
            PrimKind::Mesh => "box_hull",
        }
    }

    /// true when the primitive has an analytic solver (a mesh does not)
    pub const fn analytic(self) -> bool {
        match self {
            // [spec/render_spec.toml:1875]
            PrimKind::Sphere => true,
            // [spec/render_spec.toml:1885]
            PrimKind::Glow => true,
            // [spec/render_spec.toml:1895]
            PrimKind::Capsule => true,
            // [spec/render_spec.toml:1905]
            PrimKind::Box => true,
            // [spec/render_spec.toml:1915]
            PrimKind::Cylinder => true,
            // [spec/render_spec.toml:1935]
            PrimKind::Glyph => false,
            // [spec/render_spec.toml:1946]
            PrimKind::Mesh => false,
        }
    }

    /// the drawq row's u16 token payload semantics (the 24 B ABI's
    /// per-kind contract — lila_mosaic.zig's buildFromDrawq decodes it)
    pub const fn token_semantics(self) -> TokenSemantics {
        match self {
            // [spec/render_spec.toml:1882]
            PrimKind::Sphere => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1892]
            PrimKind::Glow => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1902]
            PrimKind::Capsule => TokenSemantics::HalfLengthQ8,
            // [spec/render_spec.toml:1912]
            PrimKind::Box => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1922]
            PrimKind::Cylinder => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1942]
            PrimKind::Glyph => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1953]
            PrimKind::Mesh => TokenSemantics::Ignored,
        }
    }
}

/// the drawq token payload semantics (spec/render_spec.toml's `token`)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenSemantics {
    /// `ignored` — first used by [spec/render_spec.toml:1875] sphere
    Ignored,
    /// `half_length_q8` — first used by [spec/render_spec.toml:1895] capsule
    HalfLengthQ8,
}

/// the emitter's binning law (generated as an enum so a typo'd strategy
/// is a TYPE error, not a silent string mismatch)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BinStrategy {
    /// `exact_conic` — [spec/render_spec.toml:1875:1881] sphere
    ExactConic,
    /// `sphere_exact` — [spec/render_spec.toml:1885:1891] glow
    SphereExact,
    /// `capsule_union` — [spec/render_spec.toml:1895:1901] capsule
    CapsuleUnion,
    /// `box_hull` — [spec/render_spec.toml:1905:1911] box
    BoxHull,
    /// `screen_rect` — [spec/render_spec.toml:1935:1941] glyph
    ScreenRect,
}

// ---------------------------------------------------------------------------
// [[drawq_row]] — the analytic draw row ABI (the 64 B aligned row)
// ---------------------------------------------------------------------------
/// the drawq row's packed size in bytes (spec line 1963)
pub const DRAWQ_ROW_BYTES: usize = 64;
/// the row's alignment (every row starts on this boundary)
pub const DRAWQ_ROW_ALIGN: usize = 64;
/// the .libyte version that carries this row shape (older versions keep 24 B)
pub const DRAWQ_ROW_WIRE_VER: u8 = 19;

/// One row kind: the row's kind byte and the primitive it routes to.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DrawqKindSpec {
    pub name: &'static str,
    pub id: u8,
    pub prim: &'static str,
    pub spec_line: u32,
}

/// every declared row kind, in spec order (9 kinds)
pub const DRAWQ_KINDS: [DrawqKindSpec; 9] = [
    // [spec/render_spec.toml:1976] drawq_kind sphere
    DrawqKindSpec { name: "sphere", id: 0, prim: "sphere", spec_line: 1976 },
    // [spec/render_spec.toml:1982] drawq_kind glow
    DrawqKindSpec { name: "glow", id: 1, prim: "glow", spec_line: 1982 },
    // [spec/render_spec.toml:1988] drawq_kind box
    DrawqKindSpec { name: "box", id: 2, prim: "box", spec_line: 1988 },
    // [spec/render_spec.toml:1994] drawq_kind cylinder
    DrawqKindSpec { name: "cylinder", id: 3, prim: "cylinder", spec_line: 1994 },
    // [spec/render_spec.toml:2000] drawq_kind capsule
    DrawqKindSpec { name: "capsule", id: 4, prim: "capsule", spec_line: 2000 },
    // [spec/render_spec.toml:2006] drawq_kind mesh
    DrawqKindSpec { name: "mesh", id: 5, prim: "mesh", spec_line: 2006 },
    // [spec/render_spec.toml:2012] drawq_kind glyph
    DrawqKindSpec { name: "glyph", id: 6, prim: "glyph", spec_line: 2012 },
    // [spec/render_spec.toml:2018] drawq_kind terrain
    DrawqKindSpec { name: "terrain", id: 7, prim: "mesh", spec_line: 2018 },
    // [spec/render_spec.toml:2024] drawq_kind light
    DrawqKindSpec { name: "light", id: 8, prim: "mesh", spec_line: 2024 },
];

/// the row kind byte for a DSL name (the parser's kind argument)
pub fn drawq_kind_id(name: &str) -> Option<u8> {
    DRAWQ_KINDS.iter().find(|k| k.name == name).map(|k| k.id)
}

/// the primitive name a row kind routes to (the checker's inference)
pub fn drawq_kind_prim(id: u8) -> Option<&'static str> {
    DRAWQ_KINDS.iter().find(|k| k.id == id).map(|k| k.prim)
}

// ---------------------------------------------------------------------------
// [[ir_type]] — the front-end IR type spellings (the host number
// vocabulary's names; .lila fixed stays Q24.8)
// ---------------------------------------------------------------------------
/// One IR type spelling: the generated name, the exact .lila spelling and
/// the scalar storage width behind it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IrTypeSpec {
    pub name: &'static str,
    pub lila: &'static str,
    pub storage: &'static str,
    pub spec_line: u32,
}

/// every declared IR type spelling, in spec order (2 types)
pub const IR_TYPES: [IrTypeSpec; 2] = [
    // [spec/render_spec.toml:2038] ir_type sector_f32
    IrTypeSpec { name: "sector_f32", lila: "sector_f32", storage: "f32", spec_line: 2038 },
    // [spec/render_spec.toml:2044] ir_type rotor32
    IrTypeSpec { name: "rotor32", lila: "rotor", storage: "f32x4", spec_line: 2044 },
];

/// the front-end's f32 position spelling ([spec/render_spec.toml:2038])
pub const SECTOR_F32_SPELLING: &str = "sector_f32";
/// the scalar width behind that spelling
pub const SECTOR_F32_STORAGE: &str = "f32";

/// [spec/render_spec.toml:2055] meshlet_row m10 — EXACTLY 10 bytes
pub const MESHLET_ROW_BYTES: usize = 10;
pub const MESHLET_ROW_ALIGN: usize = 1;
pub const MESHLET_ROW_FIELDS: [&str; 6] = ["id u16", "vert_first u16", "vert_count u8", "tri_count u8", "center q2 i8[3]", "radius q2 u8"];

/// [spec/render_spec.toml:2091] octahedral normal16 — the 2 B normal codec
pub const OCTAHEDRAL_NORMAL_BYTES: usize = 2;
pub const OCTAHEDRAL_MAX_MICRODEG: u64 = 776000;

/// [spec/render_spec.toml:2073] sat_table sat32 — one summed-area cell
pub const SAT_CELL_BYTES: usize = 4;
pub const SAT_CELL_ELEM: &str = "f32";

/// one [[fast_math]] row: the variant, its fixed step count and the
/// measured-error bound the gate fails above (parts per billion)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FastMathSpec {
    pub name: &'static str,
    pub steps: u32,
    pub max_rel_err_ppb: u64,
    pub spec_line: u32,
}

pub const FAST_MATH: [FastMathSpec; 2] = [
    // [spec/render_spec.toml:2079] fast_math rsqrt_cheap
    FastMathSpec { name: "rsqrt_cheap", steps: 2, max_rel_err_ppb: 5000, spec_line: 2079 },
    // [spec/render_spec.toml:2085] fast_math rsqrt_refined
    FastMathSpec { name: "rsqrt_refined", steps: 3, max_rel_err_ppb: 200, spec_line: 2085 },
];

/// the bound for a named fast-math variant (None: not declared)
pub fn fast_math_bound_ppb(name: &str) -> Option<u64> {
    FAST_MATH.iter().find(|f| f.name == name).map(|f| f.max_rel_err_ppb)
}

/// [spec/render_spec.toml:2067] epilogue hdrp_single_pass — exposure,tonemap,grade,dither,transfer
pub const EPILOGUE_ORDER: &str = "exposure,tonemap,grade,dither,transfer";
pub const EPILOGUE_DEFAULT_ON: bool = false;

// ---------------------------------------------------------------------------
// [[style_node]] — the style block vocabulary + THE limits
// (parser.rs reads these consts; the gates probe the real parser at the
// declared boundaries — moving a limit is a one-line spec edit)
// ---------------------------------------------------------------------------

/// [spec/render_spec.toml:2117] style_node light — the cel band ceiling
pub const MAX_CEL_BANDS: usize = 8;
/// [spec/render_spec.toml:2154] style_node quantize — the posterize floor
pub const QUANT_MIN_LEVELS: u32 = 2;
/// [spec/render_spec.toml:2155] style_node quantize — the posterize ceiling
pub const QUANT_MAX_LEVELS: u32 = 256;

/// One style node's contract (routing-grade; the kernel math is R4 and
/// lives in render_emit.rs)
pub struct StyleNodeSpec {
    pub name: &'static str,
    pub dsl_field: &'static str,
    /// participates in the fused style kernel (flat alone is kernelless — RG4)
    pub kernel: bool,
    /// the spec line this node was declared on (R2)
    pub spec_line: u32,
}

/// the style node set, in spec order (5 nodes)
pub const STYLE_NODES: &[StyleNodeSpec] = &[
    // [spec/render_spec.toml:2113] style_node light
    // flat = no shaping; cel = the multi-band toon step (thresholds squared-form, sign-guarded)
    StyleNodeSpec { name: "light", dsl_field: "light", kernel: true, spec_line: 2113 },
    // [spec/render_spec.toml:2126] style_node sun
    // the integer direction, f64-normalized, rounded once at emission (S7)
    StyleNodeSpec { name: "sun", dsl_field: "sun", kernel: true, spec_line: 2126 },
    // [spec/render_spec.toml:2135] style_node ramp
    // the piecewise-linear curve baked to three per-channel LUTs (S8)
    StyleNodeSpec { name: "ramp", dsl_field: "ramp", kernel: true, spec_line: 2135 },
    // [spec/render_spec.toml:2141] style_node fog
    // the depth blend — surface law, the no-winner branch stays unfogged
    StyleNodeSpec { name: "fog", dsl_field: "fog", kernel: true, spec_line: 2141 },
    // [spec/render_spec.toml:2151] style_node quantize
    // the output posterize — gr..gb only, alpha is coverage (never quantized)
    StyleNodeSpec { name: "quantize", dsl_field: "quantize", kernel: true, spec_line: 2151 },
];

/// look up a style node by its DSL field name (the parser's arm)
pub fn style_node(dsl_field: &str) -> Option<&'static StyleNodeSpec> {
    STYLE_NODES.iter().find(|n| n.dsl_field == dsl_field)
}

// ---------------------------------------------------------------------------
// [[opcode]] — THE VM OPCODE TABLE (v81: the full wire vocabulary;
// the constants live in gen_opcodes.rs, glob-re-exported as codegen::OP_*)
// ---------------------------------------------------------------------------

/// One opcode's contract (routing-grade; the semantics are R4 and live in
/// the interpreter + both AOT backends)
pub struct OpcodeSpec {
    pub name: &'static str,
    /// codegen.rs's OP_* constant (gen_opcodes.rs — glob-re-exported);
    /// gen_spec_gates cross-pins every entry
    pub code: u16,
    /// the AOT posture: "all" | "c" | "llvm" | "bridge" (both backends
    /// fall back to the bridge snippet for bridge-tier ops)
    pub tier: &'static str,
    /// the disasm mnemonic (the six legacy short forms differ from the name)
    pub disasm: &'static str,
    /// sig()'s operand kinds (a, b, c) — the wire's immediate shape
    pub form: &'static [&'static str],
    /// a reserved slot (never emitted, no Zig const — 0x7E SIGNAL)
    pub reserved: bool,
    /// the minimum .libyte wire version a runtime must speak
    pub wire_min_ver: u32,
    pub stack_pop: &'static [&'static str],
    pub stack_push: &'static [&'static str],
    pub aot_strategy: &'static str,
    pub zig_handler: &'static str,
    pub spec_line: u32,
}

/// the opcode set, in spec order (272 opcodes)
pub const OPCODES: &[OpcodeSpec] = &[
    // [spec/render_spec.toml:75] opcode MESH_TILE (0x0000)
    OpcodeSpec { name: "MESH_TILE", code: 0, tier: "all", disasm: "MESH_TILE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 75 },
    // [spec/render_spec.toml:81] opcode PUSH_S8 (0x0001)
    OpcodeSpec { name: "PUSH_S8", code: 1, tier: "all", disasm: "PUSH_S8", form: &["s8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 81 },
    // [spec/render_spec.toml:87] opcode PUSH_POOL (0x0002)
    OpcodeSpec { name: "PUSH_POOL", code: 2, tier: "all", disasm: "PUSH_POOL", form: &["pool_u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 87 },
    // [spec/render_spec.toml:93] opcode LD_LOCAL (0x0003)
    OpcodeSpec { name: "LD_LOCAL", code: 3, tier: "all", disasm: "LD_L", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 93 },
    // [spec/render_spec.toml:100] opcode ST_LOCAL (0x0004)
    OpcodeSpec { name: "ST_LOCAL", code: 4, tier: "all", disasm: "ST_L", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 100 },
    // [spec/render_spec.toml:107] opcode LD_GLBL (0x0005)
    OpcodeSpec { name: "LD_GLBL", code: 5, tier: "all", disasm: "LD_G", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 107 },
    // [spec/render_spec.toml:114] opcode ST_GLBL (0x0006)
    OpcodeSpec { name: "ST_GLBL", code: 6, tier: "all", disasm: "ST_G", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 114 },
    // [spec/render_spec.toml:121] opcode LD_ENT (0x0007)
    OpcodeSpec { name: "LD_ENT", code: 7, tier: "all", disasm: "LD_E", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 121 },
    // [spec/render_spec.toml:128] opcode ST_ENT (0x0008)
    OpcodeSpec { name: "ST_ENT", code: 8, tier: "all", disasm: "ST_E", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 128 },
    // [spec/render_spec.toml:135] opcode ADD_F (0x0009)
    OpcodeSpec { name: "ADD_F", code: 9, tier: "all", disasm: "ADD_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 135 },
    // [spec/render_spec.toml:141] opcode SUB_F (0x000A)
    OpcodeSpec { name: "SUB_F", code: 10, tier: "all", disasm: "SUB_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 141 },
    // [spec/render_spec.toml:147] opcode MUL_F (0x000B)
    OpcodeSpec { name: "MUL_F", code: 11, tier: "all", disasm: "MUL_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 147 },
    // [spec/render_spec.toml:153] opcode DIV_F (0x000C)
    OpcodeSpec { name: "DIV_F", code: 12, tier: "all", disasm: "DIV_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 153 },
    // [spec/render_spec.toml:159] opcode ADD_I (0x000D)
    OpcodeSpec { name: "ADD_I", code: 13, tier: "all", disasm: "ADD_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 159 },
    // [spec/render_spec.toml:165] opcode SUB_I (0x000E)
    OpcodeSpec { name: "SUB_I", code: 14, tier: "all", disasm: "SUB_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 165 },
    // [spec/render_spec.toml:171] opcode MUL_I (0x000F)
    OpcodeSpec { name: "MUL_I", code: 15, tier: "all", disasm: "MUL_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 171 },
    // [spec/render_spec.toml:177] opcode DIV_I (0x0010)
    OpcodeSpec { name: "DIV_I", code: 16, tier: "all", disasm: "DIV_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 177 },
    // [spec/render_spec.toml:183] opcode MOD_I (0x0011)
    OpcodeSpec { name: "MOD_I", code: 17, tier: "all", disasm: "MOD_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 183 },
    // [spec/render_spec.toml:189] opcode AND_I (0x0012)
    OpcodeSpec { name: "AND_I", code: 18, tier: "all", disasm: "AND_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 189 },
    // [spec/render_spec.toml:195] opcode OR_I (0x0013)
    OpcodeSpec { name: "OR_I", code: 19, tier: "all", disasm: "OR_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 195 },
    // [spec/render_spec.toml:201] opcode XOR_I (0x0014)
    OpcodeSpec { name: "XOR_I", code: 20, tier: "all", disasm: "XOR_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 201 },
    // [spec/render_spec.toml:207] opcode SHL (0x0015)
    OpcodeSpec { name: "SHL", code: 21, tier: "all", disasm: "SHL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 207 },
    // [spec/render_spec.toml:213] opcode SHR (0x0016)
    OpcodeSpec { name: "SHR", code: 22, tier: "all", disasm: "SHR", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 213 },
    // [spec/render_spec.toml:219] opcode AND_B (0x0017)
    OpcodeSpec { name: "AND_B", code: 23, tier: "all", disasm: "AND_B", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 219 },
    // [spec/render_spec.toml:225] opcode OR_B (0x0018)
    OpcodeSpec { name: "OR_B", code: 24, tier: "all", disasm: "OR_B", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 225 },
    // [spec/render_spec.toml:231] opcode NOT_B (0x0019)
    OpcodeSpec { name: "NOT_B", code: 25, tier: "all", disasm: "NOT_B", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 231 },
    // [spec/render_spec.toml:237] opcode NEG (0x001A)
    OpcodeSpec { name: "NEG", code: 26, tier: "all", disasm: "NEG", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 237 },
    // [spec/render_spec.toml:243] opcode EQ_F (0x001B)
    OpcodeSpec { name: "EQ_F", code: 27, tier: "all", disasm: "EQ_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 243 },
    // [spec/render_spec.toml:249] opcode NE_F (0x001C)
    OpcodeSpec { name: "NE_F", code: 28, tier: "all", disasm: "NE_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 249 },
    // [spec/render_spec.toml:255] opcode LT_F (0x001D)
    OpcodeSpec { name: "LT_F", code: 29, tier: "all", disasm: "LT_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 255 },
    // [spec/render_spec.toml:261] opcode GT_F (0x001E)
    OpcodeSpec { name: "GT_F", code: 30, tier: "all", disasm: "GT_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 261 },
    // [spec/render_spec.toml:267] opcode LE_F (0x001F)
    OpcodeSpec { name: "LE_F", code: 31, tier: "all", disasm: "LE_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 267 },
    // [spec/render_spec.toml:273] opcode GE_F (0x0020)
    OpcodeSpec { name: "GE_F", code: 32, tier: "all", disasm: "GE_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 273 },
    // [spec/render_spec.toml:279] opcode EQ_I (0x0021)
    OpcodeSpec { name: "EQ_I", code: 33, tier: "all", disasm: "EQ_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 279 },
    // [spec/render_spec.toml:285] opcode NE_I (0x0022)
    OpcodeSpec { name: "NE_I", code: 34, tier: "all", disasm: "NE_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 285 },
    // [spec/render_spec.toml:291] opcode LT_I (0x0023)
    OpcodeSpec { name: "LT_I", code: 35, tier: "all", disasm: "LT_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 291 },
    // [spec/render_spec.toml:297] opcode GT_I (0x0024)
    OpcodeSpec { name: "GT_I", code: 36, tier: "all", disasm: "GT_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 297 },
    // [spec/render_spec.toml:303] opcode LE_I (0x0025)
    OpcodeSpec { name: "LE_I", code: 37, tier: "all", disasm: "LE_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 303 },
    // [spec/render_spec.toml:309] opcode GE_I (0x0026)
    OpcodeSpec { name: "GE_I", code: 38, tier: "all", disasm: "GE_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 309 },
    // [spec/render_spec.toml:315] opcode SIN (0x0027)
    OpcodeSpec { name: "SIN", code: 39, tier: "all", disasm: "SIN", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 315 },
    // [spec/render_spec.toml:321] opcode COS (0x0028)
    OpcodeSpec { name: "COS", code: 40, tier: "all", disasm: "COS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 321 },
    // [spec/render_spec.toml:327] opcode RAND_MAX (0x0029)
    OpcodeSpec { name: "RAND_MAX", code: 41, tier: "all", disasm: "RAND_MAX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 327 },
    // [spec/render_spec.toml:333] opcode ANIM (0x002A)
    OpcodeSpec { name: "ANIM", code: 42, tier: "all", disasm: "ANIM", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 333 },
    // [spec/render_spec.toml:339] opcode KEY (0x002B)
    OpcodeSpec { name: "KEY", code: 43, tier: "all", disasm: "KEY", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 339 },
    // [spec/render_spec.toml:345] opcode JMP (0x002C)
    OpcodeSpec { name: "JMP", code: 44, tier: "all", disasm: "JMP", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 345 },
    // [spec/render_spec.toml:351] opcode JZ (0x002D)
    OpcodeSpec { name: "JZ", code: 45, tier: "all", disasm: "JZ", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 351 },
    // [spec/render_spec.toml:357] opcode JNZ (0x002E)
    OpcodeSpec { name: "JNZ", code: 46, tier: "all", disasm: "JNZ", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 357 },
    // [spec/render_spec.toml:363] opcode FOR_BGN (0x002F)
    OpcodeSpec { name: "FOR_BGN", code: 47, tier: "all", disasm: "FOR_BGN", form: &["u8", "u8", "s16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 363 },
    // [spec/render_spec.toml:369] opcode FOR_ADV (0x0030)
    OpcodeSpec { name: "FOR_ADV", code: 48, tier: "all", disasm: "FOR_ADV", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 369 },
    // [spec/render_spec.toml:375] opcode SPAWN (0x0031)
    OpcodeSpec { name: "SPAWN", code: 49, tier: "c", disasm: "SPAWN", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 375 },
    // [spec/render_spec.toml:381] opcode KILL (0x0032)
    OpcodeSpec { name: "KILL", code: 50, tier: "all", disasm: "KILL", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 381 },
    // [spec/render_spec.toml:387] opcode SFX (0x0033)
    OpcodeSpec { name: "SFX", code: 51, tier: "all", disasm: "SFX", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 387 },
    // [spec/render_spec.toml:393] opcode MUSIC (0x0034)
    OpcodeSpec { name: "MUSIC", code: 52, tier: "all", disasm: "MUSIC", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 393 },
    // [spec/render_spec.toml:399] opcode STOP_MUSIC (0x0035)
    OpcodeSpec { name: "STOP_MUSIC", code: 53, tier: "all", disasm: "STOP_MUSIC", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 399 },
    // [spec/render_spec.toml:405] opcode GOTO (0x0036)
    OpcodeSpec { name: "GOTO", code: 54, tier: "all", disasm: "GOTO", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 405 },
    // [spec/render_spec.toml:411] opcode DRAW (0x0037)
    OpcodeSpec { name: "DRAW", code: 55, tier: "all", disasm: "DRAW", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 411 },
    // [spec/render_spec.toml:417] opcode DRAW_TEXT (0x0038)
    OpcodeSpec { name: "DRAW_TEXT", code: 56, tier: "all", disasm: "DRAW_TEXT", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 417 },
    // [spec/render_spec.toml:423] opcode DRAW_NUM (0x0039)
    OpcodeSpec { name: "DRAW_NUM", code: 57, tier: "all", disasm: "DRAW_NUM", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 423 },
    // [spec/render_spec.toml:429] opcode CALL_TBL (0x003A)
    OpcodeSpec { name: "CALL_TBL", code: 58, tier: "c", disasm: "CALL_TBL", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 429 },
    // [spec/render_spec.toml:435] opcode COUNT (0x003B)
    OpcodeSpec { name: "COUNT", code: 59, tier: "all", disasm: "COUNT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 435 },
    // [spec/render_spec.toml:441] opcode RET (0x003C)
    OpcodeSpec { name: "RET", code: 60, tier: "all", disasm: "RET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 441 },
    // [spec/render_spec.toml:447] opcode CALL_FN (0x003D)
    OpcodeSpec { name: "CALL_FN", code: 61, tier: "all", disasm: "CALL_FN", form: &["u16", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 447 },
    // [spec/render_spec.toml:453] opcode I2F (0x003E)
    OpcodeSpec { name: "I2F", code: 62, tier: "all", disasm: "I2F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 453 },
    // [spec/render_spec.toml:459] opcode F2I (0x003F)
    OpcodeSpec { name: "F2I", code: 63, tier: "all", disasm: "F2I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 459 },
    // [spec/render_spec.toml:465] opcode SHAKE (0x0040)
    OpcodeSpec { name: "SHAKE", code: 64, tier: "all", disasm: "SHAKE", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 465 },
    // [spec/render_spec.toml:471] opcode CAMERA (0x0041)
    OpcodeSpec { name: "CAMERA", code: 65, tier: "all", disasm: "CAMERA", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 471 },
    // [spec/render_spec.toml:477] opcode MUSIC_VOL (0x0042)
    OpcodeSpec { name: "MUSIC_VOL", code: 66, tier: "all", disasm: "MUSIC_VOL", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 477 },
    // [spec/render_spec.toml:483] opcode SAVE (0x0043)
    OpcodeSpec { name: "SAVE", code: 67, tier: "all", disasm: "SAVE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 483 },
    // [spec/render_spec.toml:489] opcode SAVED (0x0044)
    OpcodeSpec { name: "SAVED", code: 68, tier: "all", disasm: "SAVED", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 489 },
    // [spec/render_spec.toml:495] opcode DIST (0x0045)
    OpcodeSpec { name: "DIST", code: 69, tier: "all", disasm: "DIST", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 495 },
    // [spec/render_spec.toml:501] opcode ATAN2 (0x0046)
    OpcodeSpec { name: "ATAN2", code: 70, tier: "all", disasm: "ATAN2", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 501 },
    // [spec/render_spec.toml:507] opcode CAM_X (0x0047)
    OpcodeSpec { name: "CAM_X", code: 71, tier: "all", disasm: "CAM_X", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 507 },
    // [spec/render_spec.toml:513] opcode CAM_Y (0x0048)
    OpcodeSpec { name: "CAM_Y", code: 72, tier: "all", disasm: "CAM_Y", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 513 },
    // [spec/render_spec.toml:519] opcode SWEPT (0x0049)
    OpcodeSpec { name: "SWEPT", code: 73, tier: "c", disasm: "SWEPT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 519 },
    // [spec/render_spec.toml:525] opcode COLLIDE_MASK (0x004A)
    OpcodeSpec { name: "COLLIDE_MASK", code: 74, tier: "bridge", disasm: "COLLIDE_MASK", form: &["u8", "pool_u16", "pool_u16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 525 },
    // [spec/render_spec.toml:531] opcode FOR_MASK_BGN (0x004B)
    OpcodeSpec { name: "FOR_MASK_BGN", code: 75, tier: "all", disasm: "FOR_MASK_BGN", form: &["u8", "u8", "s16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 531 },
    // [spec/render_spec.toml:537] opcode FOR_MASK_ADV (0x004C)
    OpcodeSpec { name: "FOR_MASK_ADV", code: 76, tier: "all", disasm: "FOR_MASK_ADV", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 537 },
    // [spec/render_spec.toml:543] opcode FSM_NEXT (0x004D)
    OpcodeSpec { name: "FSM_NEXT", code: 77, tier: "all", disasm: "FSM_NEXT", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 543 },
    // [spec/render_spec.toml:549] opcode SEL (0x004E)
    OpcodeSpec { name: "SEL", code: 78, tier: "all", disasm: "SEL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 549 },
    // [spec/render_spec.toml:555] opcode LD_GARR (0x004F)
    OpcodeSpec { name: "LD_GARR", code: 79, tier: "all", disasm: "LD_GARR", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 555 },
    // [spec/render_spec.toml:561] opcode ST_GARR (0x0050)
    OpcodeSpec { name: "ST_GARR", code: 80, tier: "all", disasm: "ST_GARR", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 561 },
    // [spec/render_spec.toml:567] opcode LD_EARR (0x0051)
    OpcodeSpec { name: "LD_EARR", code: 81, tier: "all", disasm: "LD_EARR", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 567 },
    // [spec/render_spec.toml:573] opcode ST_EARR (0x0052)
    OpcodeSpec { name: "ST_EARR", code: 82, tier: "all", disasm: "ST_EARR", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 573 },
    // [spec/render_spec.toml:579] opcode DUP (0x0053)
    OpcodeSpec { name: "DUP", code: 83, tier: "all", disasm: "DUP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 579 },
    // [spec/render_spec.toml:585] opcode CAM3 (0x0054)
    OpcodeSpec { name: "CAM3", code: 84, tier: "bridge", disasm: "CAM3", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 585 },
    // [spec/render_spec.toml:591] opcode PROJ3 (0x0055)
    OpcodeSpec { name: "PROJ3", code: 85, tier: "all", disasm: "PROJ3", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 591 },
    // [spec/render_spec.toml:597] opcode PROJ_X (0x0056)
    OpcodeSpec { name: "PROJ_X", code: 86, tier: "llvm", disasm: "PROJ_X", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 597 },
    // [spec/render_spec.toml:603] opcode PROJ_Y (0x0057)
    OpcodeSpec { name: "PROJ_Y", code: 87, tier: "llvm", disasm: "PROJ_Y", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 603 },
    // [spec/render_spec.toml:609] opcode PROJ_OK (0x0058)
    OpcodeSpec { name: "PROJ_OK", code: 88, tier: "llvm", disasm: "PROJ_OK", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 609 },
    // [spec/render_spec.toml:615] opcode DRAW3D (0x0059)
    OpcodeSpec { name: "DRAW3D", code: 89, tier: "bridge", disasm: "DRAW3D", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 615 },
    // [spec/render_spec.toml:621] opcode QUAT_AA (0x005A)
    OpcodeSpec { name: "QUAT_AA", code: 90, tier: "all", disasm: "QUAT_AA", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 621 },
    // [spec/render_spec.toml:627] opcode Q_MUL (0x005B)
    OpcodeSpec { name: "Q_MUL", code: 91, tier: "all", disasm: "Q_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 627 },
    // [spec/render_spec.toml:633] opcode M4_QT (0x005C)
    OpcodeSpec { name: "M4_QT", code: 92, tier: "all", disasm: "M4_QT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 633 },
    // [spec/render_spec.toml:639] opcode M4_MUL (0x005D)
    OpcodeSpec { name: "M4_MUL", code: 93, tier: "all", disasm: "M4_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 639 },
    // [spec/render_spec.toml:645] opcode SKIN3 (0x005E)
    OpcodeSpec { name: "SKIN3", code: 94, tier: "all", disasm: "SKIN3", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 645 },
    // [spec/render_spec.toml:651] opcode DRAW3DI (0x005F)
    OpcodeSpec { name: "DRAW3DI", code: 95, tier: "bridge", disasm: "DRAW3DI", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 651 },
    // [spec/render_spec.toml:657] opcode RET_V (0x0060)
    OpcodeSpec { name: "RET_V", code: 96, tier: "all", disasm: "RET_V", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 657 },
    // [spec/render_spec.toml:663] opcode RET_GET (0x0061)
    OpcodeSpec { name: "RET_GET", code: 97, tier: "all", disasm: "RET_GET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 663 },
    // [spec/render_spec.toml:669] opcode ITER_POP (0x0062)
    OpcodeSpec { name: "ITER_POP", code: 98, tier: "all", disasm: "ITER_POP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 669 },
    // [spec/render_spec.toml:675] opcode KEY_EDGE (0x0063)
    OpcodeSpec { name: "KEY_EDGE", code: 99, tier: "all", disasm: "KEY_EDGE", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 675 },
    // [spec/render_spec.toml:681] opcode DIST_NEAR (0x0064)
    OpcodeSpec { name: "DIST_NEAR", code: 100, tier: "bridge", disasm: "DIST_NEAR", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 681 },
    // [spec/render_spec.toml:687] opcode M4_LOOK (0x0065)
    OpcodeSpec { name: "M4_LOOK", code: 101, tier: "all", disasm: "M4_LOOK", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 687 },
    // [spec/render_spec.toml:693] opcode F32_ADD (0x0066)
    OpcodeSpec { name: "F32_ADD", code: 102, tier: "all", disasm: "F32_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 693 },
    // [spec/render_spec.toml:699] opcode F32_SUB (0x0067)
    OpcodeSpec { name: "F32_SUB", code: 103, tier: "all", disasm: "F32_SUB", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 699 },
    // [spec/render_spec.toml:705] opcode F32_MUL (0x0068)
    OpcodeSpec { name: "F32_MUL", code: 104, tier: "all", disasm: "F32_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 705 },
    // [spec/render_spec.toml:711] opcode F32_DIV (0x0069)
    OpcodeSpec { name: "F32_DIV", code: 105, tier: "all", disasm: "F32_DIV", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 711 },
    // [spec/render_spec.toml:717] opcode F32_SQRT (0x006A)
    OpcodeSpec { name: "F32_SQRT", code: 106, tier: "all", disasm: "F32_SQRT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 717 },
    // [spec/render_spec.toml:723] opcode F32_EQ (0x006B)
    OpcodeSpec { name: "F32_EQ", code: 107, tier: "all", disasm: "F32_EQ", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 723 },
    // [spec/render_spec.toml:729] opcode F32_NE (0x006C)
    OpcodeSpec { name: "F32_NE", code: 108, tier: "all", disasm: "F32_NE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 729 },
    // [spec/render_spec.toml:735] opcode F32_LT (0x006D)
    OpcodeSpec { name: "F32_LT", code: 109, tier: "all", disasm: "F32_LT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 735 },
    // [spec/render_spec.toml:741] opcode F32_GT (0x006E)
    OpcodeSpec { name: "F32_GT", code: 110, tier: "all", disasm: "F32_GT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 741 },
    // [spec/render_spec.toml:747] opcode F32_LE (0x006F)
    OpcodeSpec { name: "F32_LE", code: 111, tier: "all", disasm: "F32_LE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 747 },
    // [spec/render_spec.toml:753] opcode F32_GE (0x0070)
    OpcodeSpec { name: "F32_GE", code: 112, tier: "all", disasm: "F32_GE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 753 },
    // [spec/render_spec.toml:759] opcode I2F32 (0x0071)
    OpcodeSpec { name: "I2F32", code: 113, tier: "all", disasm: "I2F32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 759 },
    // [spec/render_spec.toml:765] opcode F322I (0x0072)
    OpcodeSpec { name: "F322I", code: 114, tier: "all", disasm: "F322I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 765 },
    // [spec/render_spec.toml:771] opcode FIX2F32 (0x0073)
    OpcodeSpec { name: "FIX2F32", code: 115, tier: "all", disasm: "FIX2F32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 771 },
    // [spec/render_spec.toml:777] opcode F322FIX (0x0074)
    OpcodeSpec { name: "F322FIX", code: 116, tier: "all", disasm: "F322FIX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 777 },
    // [spec/render_spec.toml:791] opcode FMA_F32 (0x00E6)
    OpcodeSpec { name: "FMA_F32", code: 230, tier: "all", disasm: "FMA_F32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 791 },
    // [spec/render_spec.toml:804] opcode ROTOR_MUL (0x00E7)
    OpcodeSpec { name: "ROTOR_MUL", code: 231, tier: "all", disasm: "ROTOR_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 804 },
    // [spec/render_spec.toml:810] opcode ROTOR_PT (0x00E8)
    OpcodeSpec { name: "ROTOR_PT", code: 232, tier: "all", disasm: "ROTOR_PT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 810 },
    // [spec/render_spec.toml:816] opcode ROTOR_NRM (0x00E9)
    OpcodeSpec { name: "ROTOR_NRM", code: 233, tier: "all", disasm: "ROTOR_NRM", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 816 },
    // [spec/render_spec.toml:822] opcode PL_PUSH (0x0076)
    OpcodeSpec { name: "PL_PUSH", code: 118, tier: "all", disasm: "PL_PUSH", form: &["u8", "u8", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 822 },
    // [spec/render_spec.toml:828] opcode PL_REM (0x0077)
    OpcodeSpec { name: "PL_REM", code: 119, tier: "all", disasm: "PL_REM", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 828 },
    // [spec/render_spec.toml:834] opcode PL_LEN (0x0078)
    OpcodeSpec { name: "PL_LEN", code: 120, tier: "all", disasm: "PL_LEN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 834 },
    // [spec/render_spec.toml:840] opcode PL_LD (0x0079)
    OpcodeSpec { name: "PL_LD", code: 121, tier: "all", disasm: "PL_LD", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 840 },
    // [spec/render_spec.toml:846] opcode PL_ST (0x007A)
    OpcodeSpec { name: "PL_ST", code: 122, tier: "all", disasm: "PL_ST", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 846 },
    // [spec/render_spec.toml:852] opcode PL_FOR_BGN (0x007B)
    OpcodeSpec { name: "PL_FOR_BGN", code: 123, tier: "all", disasm: "PL_FOR_BGN", form: &["u8", "u8", "s16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 852 },
    // [spec/render_spec.toml:858] opcode PL_FOR_ADV (0x007C)
    OpcodeSpec { name: "PL_FOR_ADV", code: 124, tier: "all", disasm: "PL_FOR_ADV", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 858 },
    // [spec/render_spec.toml:864] opcode AGG (0x007D)
    OpcodeSpec { name: "AGG", code: 125, tier: "c", disasm: "AGG", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 864 },
    // [spec/render_spec.toml:870] opcode TEX_SET (0x007E)
    OpcodeSpec { name: "TEX_SET", code: 126, tier: "all", disasm: "TEX_SET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 870 },
    // [spec/render_spec.toml:885] opcode PSORT (0x007F)
    OpcodeSpec { name: "PSORT", code: 127, tier: "all", disasm: "PSORT", form: &["u8", "u16", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 885 },
    // [spec/render_spec.toml:891] opcode M_PUT (0x0080)
    OpcodeSpec { name: "M_PUT", code: 128, tier: "all", disasm: "M_PUT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 891 },
    // [spec/render_spec.toml:897] opcode M_GET (0x0081)
    OpcodeSpec { name: "M_GET", code: 129, tier: "all", disasm: "M_GET", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 897 },
    // [spec/render_spec.toml:903] opcode M_DEL (0x0082)
    OpcodeSpec { name: "M_DEL", code: 130, tier: "all", disasm: "M_DEL", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 903 },
    // [spec/render_spec.toml:909] opcode M_LEN (0x0083)
    OpcodeSpec { name: "M_LEN", code: 131, tier: "all", disasm: "M_LEN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 909 },
    // [spec/render_spec.toml:915] opcode RAY (0x0084)
    OpcodeSpec { name: "RAY", code: 132, tier: "all", disasm: "RAY", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 915 },
    // [spec/render_spec.toml:921] opcode RAY_X (0x0085)
    OpcodeSpec { name: "RAY_X", code: 133, tier: "all", disasm: "RAY_X", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 921 },
    // [spec/render_spec.toml:927] opcode RAY_Y (0x0086)
    OpcodeSpec { name: "RAY_Y", code: 134, tier: "all", disasm: "RAY_Y", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 927 },
    // [spec/render_spec.toml:933] opcode ASTAR (0x0087)
    OpcodeSpec { name: "ASTAR", code: 135, tier: "bridge", disasm: "ASTAR", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 933 },
    // [spec/render_spec.toml:939] opcode FRAME (0x0088)
    OpcodeSpec { name: "FRAME", code: 136, tier: "all", disasm: "FRAME", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 939 },
    // [spec/render_spec.toml:945] opcode DRAW_NUMZ (0x0089)
    OpcodeSpec { name: "DRAW_NUMZ", code: 137, tier: "all", disasm: "DRAW_NUMZ", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 945 },
    // [spec/render_spec.toml:951] opcode NOISE1 (0x008A)
    OpcodeSpec { name: "NOISE1", code: 138, tier: "all", disasm: "NOISE1", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 951 },
    // [spec/render_spec.toml:957] opcode NOISE2 (0x008B)
    OpcodeSpec { name: "NOISE2", code: 139, tier: "all", disasm: "NOISE2", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 957 },
    // [spec/render_spec.toml:963] opcode M_NEXT (0x008C)
    OpcodeSpec { name: "M_NEXT", code: 140, tier: "all", disasm: "M_NEXT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 963 },
    // [spec/render_spec.toml:969] opcode M_NEXT_V (0x008D)
    OpcodeSpec { name: "M_NEXT_V", code: 141, tier: "all", disasm: "M_NEXT_V", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 969 },
    // [spec/render_spec.toml:975] opcode M_NEXT_C (0x008E)
    OpcodeSpec { name: "M_NEXT_C", code: 142, tier: "all", disasm: "M_NEXT_C", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 975 },
    // [spec/render_spec.toml:981] opcode QPUSH (0x008F)
    OpcodeSpec { name: "QPUSH", code: 143, tier: "all", disasm: "QPUSH", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 981 },
    // [spec/render_spec.toml:987] opcode QPOP (0x0090)
    OpcodeSpec { name: "QPOP", code: 144, tier: "all", disasm: "QPOP", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 987 },
    // [spec/render_spec.toml:993] opcode QLEN (0x0091)
    OpcodeSpec { name: "QLEN", code: 145, tier: "all", disasm: "QLEN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 993 },
    // [spec/render_spec.toml:999] opcode SPUSH (0x0092)
    OpcodeSpec { name: "SPUSH", code: 146, tier: "all", disasm: "SPUSH", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 999 },
    // [spec/render_spec.toml:1005] opcode SPOP (0x0093)
    OpcodeSpec { name: "SPOP", code: 147, tier: "all", disasm: "SPOP", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1005 },
    // [spec/render_spec.toml:1011] opcode SLEN (0x0094)
    OpcodeSpec { name: "SLEN", code: 148, tier: "all", disasm: "SLEN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1011 },
    // [spec/render_spec.toml:1017] opcode SPEEK (0x0095)
    OpcodeSpec { name: "SPEEK", code: 149, tier: "all", disasm: "SPEEK", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1017 },
    // [spec/render_spec.toml:1023] opcode AFILL (0x0096)
    OpcodeSpec { name: "AFILL", code: 150, tier: "all", disasm: "AFILL", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1023 },
    // [spec/render_spec.toml:1029] opcode ACOPY (0x0097)
    OpcodeSpec { name: "ACOPY", code: 151, tier: "all", disasm: "ACOPY", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1029 },
    // [spec/render_spec.toml:1035] opcode ASHUF (0x0098)
    OpcodeSpec { name: "ASHUF", code: 152, tier: "all", disasm: "ASHUF", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1035 },
    // [spec/render_spec.toml:1041] opcode AFIND (0x0099)
    OpcodeSpec { name: "AFIND", code: 153, tier: "all", disasm: "AFIND", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1041 },
    // [spec/render_spec.toml:1047] opcode ACOUNT (0x009A)
    OpcodeSpec { name: "ACOUNT", code: 154, tier: "all", disasm: "ACOUNT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1047 },
    // [spec/render_spec.toml:1053] opcode F64_ADD (0x00A0)
    OpcodeSpec { name: "F64_ADD", code: 160, tier: "all", disasm: "F64_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1053 },
    // [spec/render_spec.toml:1059] opcode F64_SUB (0x00A1)
    OpcodeSpec { name: "F64_SUB", code: 161, tier: "all", disasm: "F64_SUB", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1059 },
    // [spec/render_spec.toml:1065] opcode F64_MUL (0x00A2)
    OpcodeSpec { name: "F64_MUL", code: 162, tier: "all", disasm: "F64_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1065 },
    // [spec/render_spec.toml:1071] opcode F64_DIV (0x00A3)
    OpcodeSpec { name: "F64_DIV", code: 163, tier: "all", disasm: "F64_DIV", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1071 },
    // [spec/render_spec.toml:1077] opcode F64_SQRT (0x00A4)
    OpcodeSpec { name: "F64_SQRT", code: 164, tier: "all", disasm: "F64_SQRT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1077 },
    // [spec/render_spec.toml:1083] opcode F64_EQ (0x00A5)
    OpcodeSpec { name: "F64_EQ", code: 165, tier: "all", disasm: "F64_EQ", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1083 },
    // [spec/render_spec.toml:1089] opcode F64_NE (0x00A6)
    OpcodeSpec { name: "F64_NE", code: 166, tier: "all", disasm: "F64_NE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1089 },
    // [spec/render_spec.toml:1095] opcode F64_LT (0x00A7)
    OpcodeSpec { name: "F64_LT", code: 167, tier: "all", disasm: "F64_LT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1095 },
    // [spec/render_spec.toml:1101] opcode F64_GT (0x00A8)
    OpcodeSpec { name: "F64_GT", code: 168, tier: "all", disasm: "F64_GT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1101 },
    // [spec/render_spec.toml:1107] opcode F64_LE (0x00A9)
    OpcodeSpec { name: "F64_LE", code: 169, tier: "all", disasm: "F64_LE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1107 },
    // [spec/render_spec.toml:1113] opcode F64_GE (0x00AA)
    OpcodeSpec { name: "F64_GE", code: 170, tier: "all", disasm: "F64_GE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1113 },
    // [spec/render_spec.toml:1119] opcode F64_SIN (0xFE0F)
    OpcodeSpec { name: "F64_SIN", code: 65039, tier: "all", disasm: "F64_SIN", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1119 },
    // [spec/render_spec.toml:1125] opcode F64_COS (0xFE10)
    OpcodeSpec { name: "F64_COS", code: 65040, tier: "all", disasm: "F64_COS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1125 },
    // [spec/render_spec.toml:1137] opcode MATH_EXT (0xFE11)
    OpcodeSpec { name: "MATH_EXT", code: 65041, tier: "all", disasm: "MATH_EXT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1137 },
    // [spec/render_spec.toml:1143] opcode I2F64 (0x00AB)
    OpcodeSpec { name: "I2F64", code: 171, tier: "all", disasm: "I2F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1143 },
    // [spec/render_spec.toml:1149] opcode F642I (0x00AC)
    OpcodeSpec { name: "F642I", code: 172, tier: "all", disasm: "F642I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1149 },
    // [spec/render_spec.toml:1155] opcode FIX2F64 (0x00AD)
    OpcodeSpec { name: "FIX2F64", code: 173, tier: "all", disasm: "FIX2F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1155 },
    // [spec/render_spec.toml:1161] opcode F642FIX (0x00AE)
    OpcodeSpec { name: "F642FIX", code: 174, tier: "all", disasm: "F642FIX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1161 },
    // [spec/render_spec.toml:1167] opcode F322F64 (0x00AF)
    OpcodeSpec { name: "F322F64", code: 175, tier: "all", disasm: "F322F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1167 },
    // [spec/render_spec.toml:1173] opcode F642F32 (0x00B0)
    OpcodeSpec { name: "F642F32", code: 176, tier: "all", disasm: "F642F32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1173 },
    // [spec/render_spec.toml:1179] opcode VEC4F_ADD (0x00B1)
    OpcodeSpec { name: "VEC4F_ADD", code: 177, tier: "all", disasm: "VEC4F_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1179 },
    // [spec/render_spec.toml:1185] opcode VEC4F_SUB (0x00B2)
    OpcodeSpec { name: "VEC4F_SUB", code: 178, tier: "all", disasm: "VEC4F_SUB", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1185 },
    // [spec/render_spec.toml:1191] opcode VEC4F_MUL (0x00B3)
    OpcodeSpec { name: "VEC4F_MUL", code: 179, tier: "all", disasm: "VEC4F_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1191 },
    // [spec/render_spec.toml:1197] opcode VEC4F_DOT (0x00B4)
    OpcodeSpec { name: "VEC4F_DOT", code: 180, tier: "all", disasm: "VEC4F_DOT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1197 },
    // [spec/render_spec.toml:1203] opcode VEC4U_ADD (0x00B5)
    OpcodeSpec { name: "VEC4U_ADD", code: 181, tier: "all", disasm: "VEC4U_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1203 },
    // [spec/render_spec.toml:1209] opcode VEC4U_PACK (0x00B6)
    OpcodeSpec { name: "VEC4U_PACK", code: 182, tier: "all", disasm: "VEC4U_PACK", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1209 },
    // [spec/render_spec.toml:1215] opcode VEC4U_UNPACK (0x00B7)
    OpcodeSpec { name: "VEC4U_UNPACK", code: 183, tier: "all", disasm: "VEC4U_UNPACK", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1215 },
    // [spec/render_spec.toml:1221] opcode TRY (0x00B8)
    OpcodeSpec { name: "TRY", code: 184, tier: "bridge", disasm: "TRY", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1221 },
    // [spec/render_spec.toml:1227] opcode TRY_END (0x00B9)
    OpcodeSpec { name: "TRY_END", code: 185, tier: "bridge", disasm: "TRY_END", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1227 },
    // [spec/render_spec.toml:1233] opcode THROW (0x00BA)
    OpcodeSpec { name: "THROW", code: 186, tier: "bridge", disasm: "THROW", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1233 },
    // [spec/render_spec.toml:1239] opcode DROP (0x00BB)
    OpcodeSpec { name: "DROP", code: 187, tier: "llvm", disasm: "DROP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1239 },
    // [spec/render_spec.toml:1245] opcode PL_LD64 (0x00BC)
    OpcodeSpec { name: "PL_LD64", code: 188, tier: "all", disasm: "PL_LD64", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1245 },
    // [spec/render_spec.toml:1251] opcode PL_ST64 (0x00BD)
    OpcodeSpec { name: "PL_ST64", code: 189, tier: "all", disasm: "PL_ST64", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1251 },
    // [spec/render_spec.toml:1257] opcode SEL_W (0x00BE)
    OpcodeSpec { name: "SEL_W", code: 190, tier: "all", disasm: "SEL_W", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1257 },
    // [spec/render_spec.toml:1263] opcode VEC4F_DIV (0x00BF)
    OpcodeSpec { name: "VEC4F_DIV", code: 191, tier: "all", disasm: "VEC4F_DIV", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1263 },
    // [spec/render_spec.toml:1269] opcode PL_LD4 (0x00C0)
    OpcodeSpec { name: "PL_LD4", code: 192, tier: "all", disasm: "PL_LD4", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1269 },
    // [spec/render_spec.toml:1275] opcode PL_ST4 (0x00C1)
    OpcodeSpec { name: "PL_ST4", code: 193, tier: "all", disasm: "PL_ST4", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1275 },
    // [spec/render_spec.toml:1281] opcode SPATSCAN (0x00C2)
    OpcodeSpec { name: "SPATSCAN", code: 194, tier: "c", disasm: "SPATSCAN", form: &["u8", "u8", "u16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1281 },
    // [spec/render_spec.toml:1287] opcode AREAD (0x00C3)
    OpcodeSpec { name: "AREAD", code: 195, tier: "c", disasm: "AREAD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1287 },
    // [spec/render_spec.toml:1293] opcode SPATSCAN_MERGED (0x00C4)
    OpcodeSpec { name: "SPATSCAN_MERGED", code: 196, tier: "bridge", disasm: "SPATSCAN_MERGED", form: &["u8", "u8", "u16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1293 },
    // [spec/render_spec.toml:1299] opcode DRAW3DIT (0x00C5)
    OpcodeSpec { name: "DRAW3DIT", code: 197, tier: "bridge", disasm: "DRAW3DIT", form: &["u8", "u8", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1299 },
    // [spec/render_spec.toml:1305] opcode I64_ADD (0x00C6)
    OpcodeSpec { name: "I64_ADD", code: 198, tier: "all", disasm: "I64_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1305 },
    // [spec/render_spec.toml:1311] opcode I64_SUB (0x00C7)
    OpcodeSpec { name: "I64_SUB", code: 199, tier: "all", disasm: "I64_SUB", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1311 },
    // [spec/render_spec.toml:1317] opcode I64_MUL (0x00C8)
    OpcodeSpec { name: "I64_MUL", code: 200, tier: "all", disasm: "I64_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1317 },
    // [spec/render_spec.toml:1323] opcode I64_DIV_S (0x00C9)
    OpcodeSpec { name: "I64_DIV_S", code: 201, tier: "all", disasm: "I64_DIV_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1323 },
    // [spec/render_spec.toml:1329] opcode I64_DIV_U (0x00CA)
    OpcodeSpec { name: "I64_DIV_U", code: 202, tier: "all", disasm: "I64_DIV_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1329 },
    // [spec/render_spec.toml:1335] opcode I64_MOD_S (0x00CB)
    OpcodeSpec { name: "I64_MOD_S", code: 203, tier: "all", disasm: "I64_MOD_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1335 },
    // [spec/render_spec.toml:1341] opcode I64_MOD_U (0x00CC)
    OpcodeSpec { name: "I64_MOD_U", code: 204, tier: "all", disasm: "I64_MOD_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1341 },
    // [spec/render_spec.toml:1347] opcode I64_NEG (0x00CD)
    OpcodeSpec { name: "I64_NEG", code: 205, tier: "all", disasm: "I64_NEG", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1347 },
    // [spec/render_spec.toml:1353] opcode I64_SHL (0x00CE)
    OpcodeSpec { name: "I64_SHL", code: 206, tier: "all", disasm: "I64_SHL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1353 },
    // [spec/render_spec.toml:1359] opcode I64_SHR_S (0x00CF)
    OpcodeSpec { name: "I64_SHR_S", code: 207, tier: "all", disasm: "I64_SHR_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1359 },
    // [spec/render_spec.toml:1365] opcode I64_SHR_U (0x00D0)
    OpcodeSpec { name: "I64_SHR_U", code: 208, tier: "all", disasm: "I64_SHR_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1365 },
    // [spec/render_spec.toml:1371] opcode I64_AND (0x00D1)
    OpcodeSpec { name: "I64_AND", code: 209, tier: "all", disasm: "I64_AND", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1371 },
    // [spec/render_spec.toml:1377] opcode I64_OR (0x00D2)
    OpcodeSpec { name: "I64_OR", code: 210, tier: "all", disasm: "I64_OR", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1377 },
    // [spec/render_spec.toml:1383] opcode I64_XOR (0x00D3)
    OpcodeSpec { name: "I64_XOR", code: 211, tier: "all", disasm: "I64_XOR", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1383 },
    // [spec/render_spec.toml:1389] opcode I64_EQ (0x00D4)
    OpcodeSpec { name: "I64_EQ", code: 212, tier: "all", disasm: "I64_EQ", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1389 },
    // [spec/render_spec.toml:1395] opcode I64_NE (0x00D5)
    OpcodeSpec { name: "I64_NE", code: 213, tier: "all", disasm: "I64_NE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1395 },
    // [spec/render_spec.toml:1401] opcode I64_LT_S (0x00D6)
    OpcodeSpec { name: "I64_LT_S", code: 214, tier: "all", disasm: "I64_LT_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1401 },
    // [spec/render_spec.toml:1407] opcode I64_LT_U (0x00D7)
    OpcodeSpec { name: "I64_LT_U", code: 215, tier: "all", disasm: "I64_LT_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1407 },
    // [spec/render_spec.toml:1413] opcode I64_GT_S (0x00D8)
    OpcodeSpec { name: "I64_GT_S", code: 216, tier: "all", disasm: "I64_GT_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1413 },
    // [spec/render_spec.toml:1419] opcode I64_GT_U (0x00D9)
    OpcodeSpec { name: "I64_GT_U", code: 217, tier: "all", disasm: "I64_GT_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1419 },
    // [spec/render_spec.toml:1425] opcode I64_LE_S (0x00DA)
    OpcodeSpec { name: "I64_LE_S", code: 218, tier: "all", disasm: "I64_LE_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1425 },
    // [spec/render_spec.toml:1431] opcode I64_LE_U (0x00DB)
    OpcodeSpec { name: "I64_LE_U", code: 219, tier: "all", disasm: "I64_LE_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1431 },
    // [spec/render_spec.toml:1437] opcode I64_GE_S (0x00DC)
    OpcodeSpec { name: "I64_GE_S", code: 220, tier: "all", disasm: "I64_GE_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1437 },
    // [spec/render_spec.toml:1443] opcode I64_GE_U (0x00DD)
    OpcodeSpec { name: "I64_GE_U", code: 221, tier: "all", disasm: "I64_GE_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1443 },
    // [spec/render_spec.toml:1449] opcode I2I64 (0x00DE)
    OpcodeSpec { name: "I2I64", code: 222, tier: "all", disasm: "I2I64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1449 },
    // [spec/render_spec.toml:1455] opcode I642I (0x00DF)
    OpcodeSpec { name: "I642I", code: 223, tier: "all", disasm: "I642I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1455 },
    // [spec/render_spec.toml:1461] opcode U2I64 (0x00E0)
    OpcodeSpec { name: "U2I64", code: 224, tier: "all", disasm: "U2I64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1461 },
    // [spec/render_spec.toml:1467] opcode F642I64 (0x00E1)
    OpcodeSpec { name: "F642I64", code: 225, tier: "all", disasm: "F642I64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1467 },
    // [spec/render_spec.toml:1473] opcode I642F64 (0x00E2)
    OpcodeSpec { name: "I642F64", code: 226, tier: "all", disasm: "I642F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1473 },
    // [spec/render_spec.toml:1479] opcode U642F64 (0x00E3)
    OpcodeSpec { name: "U642F64", code: 227, tier: "all", disasm: "U642F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1479 },
    // [spec/render_spec.toml:1485] opcode F642U64 (0x00E4)
    OpcodeSpec { name: "F642U64", code: 228, tier: "all", disasm: "F642U64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1485 },
    // [spec/render_spec.toml:1491] opcode DRAWQ (0x00E5)
    OpcodeSpec { name: "DRAWQ", code: 229, tier: "all", disasm: "DRAWQ", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 18, stack_pop: &["x: fixed", "y: fixed", "z: fixed", "r: fixed", "tok: fixed", "rgba: int"], stack_push: &[], aot_strategy: "bridge_leaf", zig_handler: "drawq_plane.append", spec_line: 1491 },
    // [spec/render_spec.toml:1502] opcode DRAWQ_OBOX (0xFE08)
    OpcodeSpec { name: "DRAWQ_OBOX", code: 65032, tier: "all", disasm: "DRAWQ_OBOX", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &["x: fixed", "y: fixed", "z: fixed", "hx: fixed", "hy: fixed", "hz: fixed", "rx: ang", "ry: ang", "rz: ang", "rgba: int"], stack_push: &[], aot_strategy: "bridge_leaf", zig_handler: "drawq_plane.append", spec_line: 1502 },
    // [spec/render_spec.toml:1512] opcode DRAWQ_TMESH (0xFE09)
    OpcodeSpec { name: "DRAWQ_TMESH", code: 65033, tier: "all", disasm: "DRAWQ_TMESH", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &["x: fixed", "y: fixed", "z: fixed", "mesh: fixed", "mat: fixed", "rx: ang", "ry: ang", "rz: ang", "rgba: int"], stack_push: &[], aot_strategy: "bridge_leaf", zig_handler: "drawq_plane.append", spec_line: 1512 },
    // [spec/render_spec.toml:1522] opcode DRAWQ_TERRAIN (0xFE0A)
    OpcodeSpec { name: "DRAWQ_TERRAIN", code: 65034, tier: "all", disasm: "DRAWQ_TERRAIN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &["x: fixed", "y: fixed", "z: fixed", "arr: fixed", "mat: fixed", "rx: ang", "ry: ang", "rz: ang", "rgba: int"], stack_push: &[], aot_strategy: "bridge_leaf", zig_handler: "drawq_plane.append", spec_line: 1522 },
    // [spec/render_spec.toml:1532] opcode DRAWQ_LIGHT (0xFE0B)
    OpcodeSpec { name: "DRAWQ_LIGHT", code: 65035, tier: "all", disasm: "DRAWQ_LIGHT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &["lkind: fixed", "x: fixed", "y: fixed", "z: fixed", "falloff: fixed", "intensity: fixed", "rgba: int"], stack_push: &[], aot_strategy: "bridge_leaf", zig_handler: "drawq_plane.append", spec_line: 1532 },
    // [spec/render_spec.toml:1552] opcode DRAWQ_SPOT (0xFE0C)
    OpcodeSpec { name: "DRAWQ_SPOT", code: 65036, tier: "all", disasm: "DRAWQ_SPOT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &["lk: int", "x: fixed", "y: fixed", "z: fixed", "ax: fixed", "ay: fixed", "az: fixed", "range: fixed", "inner: fixed", "outer: fixed", "falloff: fixed", "intensity: fixed", "rgba: int"], stack_push: &[], aot_strategy: "bridge_leaf", zig_handler: "drawq_plane.append", spec_line: 1552 },
    // [spec/render_spec.toml:1562] opcode DRAWQ_SUN (0xFE0D)
    OpcodeSpec { name: "DRAWQ_SUN", code: 65037, tier: "all", disasm: "DRAWQ_SUN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &["ax: fixed", "ay: fixed", "az: fixed", "intensity: fixed", "rgba: int"], stack_push: &[], aot_strategy: "bridge_leaf", zig_handler: "drawq_plane.append", spec_line: 1562 },
    // [spec/render_spec.toml:1572] opcode PHYS_RESET (0x00EA)
    OpcodeSpec { name: "PHYS_RESET", code: 234, tier: "all", disasm: "PHYS_RESET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1572 },
    // [spec/render_spec.toml:1578] opcode PHYS_ADD_BOX (0x00EB)
    OpcodeSpec { name: "PHYS_ADD_BOX", code: 235, tier: "all", disasm: "PHYS_ADD_BOX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1578 },
    // [spec/render_spec.toml:1584] opcode PHYS_ADD_SPHERE (0x00EC)
    OpcodeSpec { name: "PHYS_ADD_SPHERE", code: 236, tier: "all", disasm: "PHYS_ADD_SPHERE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1584 },
    // [spec/render_spec.toml:1590] opcode PHYS_ADD_CAPSULE (0x00ED)
    OpcodeSpec { name: "PHYS_ADD_CAPSULE", code: 237, tier: "all", disasm: "PHYS_ADD_CAPSULE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1590 },
    // [spec/render_spec.toml:1596] opcode PHYS_OVERLAP (0x00EE)
    OpcodeSpec { name: "PHYS_OVERLAP", code: 238, tier: "all", disasm: "PHYS_OVERLAP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1596 },
    // [spec/render_spec.toml:1602] opcode PHYS_RAY (0x00EF)
    OpcodeSpec { name: "PHYS_RAY", code: 239, tier: "all", disasm: "PHYS_RAY", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1602 },
    // [spec/render_spec.toml:1608] opcode PHYS_HIT (0x009B)
    OpcodeSpec { name: "PHYS_HIT", code: 155, tier: "all", disasm: "PHYS_HIT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1608 },
    // [spec/render_spec.toml:1614] opcode PHYS_RAY_HIT (0x009C)
    OpcodeSpec { name: "PHYS_RAY_HIT", code: 156, tier: "all", disasm: "PHYS_RAY_HIT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1614 },
    // [spec/render_spec.toml:1620] opcode PHYS_STATUS (0x009D)
    OpcodeSpec { name: "PHYS_STATUS", code: 157, tier: "all", disasm: "PHYS_STATUS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1620 },
    // [spec/render_spec.toml:1639] opcode PHYS_GRAVITY (0x009E)
    OpcodeSpec { name: "PHYS_GRAVITY", code: 158, tier: "all", disasm: "PHYS_GRAVITY", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1639 },
    // [spec/render_spec.toml:1645] opcode PHYS_ADD_BODY (0x009F)
    OpcodeSpec { name: "PHYS_ADD_BODY", code: 159, tier: "all", disasm: "PHYS_ADD_BODY", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1645 },
    // [spec/render_spec.toml:1651] opcode PHYS_BODY (0x0075)
    OpcodeSpec { name: "PHYS_BODY", code: 117, tier: "all", disasm: "PHYS_BODY", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1651 },
    // [spec/render_spec.toml:1670] opcode STR_SET (0x00F0)
    OpcodeSpec { name: "STR_SET", code: 240, tier: "all", disasm: "STR_SET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1670 },
    // [spec/render_spec.toml:1676] opcode STR_APPEND (0x00F1)
    OpcodeSpec { name: "STR_APPEND", code: 241, tier: "all", disasm: "STR_APPEND", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1676 },
    // [spec/render_spec.toml:1682] opcode STR_CLEAR (0x00F2)
    OpcodeSpec { name: "STR_CLEAR", code: 242, tier: "all", disasm: "STR_CLEAR", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1682 },
    // [spec/render_spec.toml:1688] opcode STR_INT (0x00F3)
    OpcodeSpec { name: "STR_INT", code: 243, tier: "all", disasm: "STR_INT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1688 },
    // [spec/render_spec.toml:1708] opcode AUDIO_RESET (0x00F4)
    OpcodeSpec { name: "AUDIO_RESET", code: 244, tier: "all", disasm: "AUDIO_RESET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1708 },
    // [spec/render_spec.toml:1714] opcode AUDIO_LOAD (0x00F5)
    OpcodeSpec { name: "AUDIO_LOAD", code: 245, tier: "all", disasm: "AUDIO_LOAD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1714 },
    // [spec/render_spec.toml:1720] opcode AUDIO_PLAY (0x00F6)
    OpcodeSpec { name: "AUDIO_PLAY", code: 246, tier: "all", disasm: "AUDIO_PLAY", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1720 },
    // [spec/render_spec.toml:1726] opcode AUDIO_STOP (0x00F7)
    OpcodeSpec { name: "AUDIO_STOP", code: 247, tier: "all", disasm: "AUDIO_STOP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1726 },
    // [spec/render_spec.toml:1732] opcode AUDIO_GAIN (0x00F8)
    OpcodeSpec { name: "AUDIO_GAIN", code: 248, tier: "all", disasm: "AUDIO_GAIN", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1732 },
    // [spec/render_spec.toml:1738] opcode AUDIO_MIX (0x00F9)
    OpcodeSpec { name: "AUDIO_MIX", code: 249, tier: "all", disasm: "AUDIO_MIX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1738 },
    // [spec/render_spec.toml:1755] opcode AUDIO_PLAY_AT (0x00FA)
    OpcodeSpec { name: "AUDIO_PLAY_AT", code: 250, tier: "all", disasm: "AUDIO_PLAY_AT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1755 },
    // [spec/render_spec.toml:1761] opcode AUDIO_LISTENER (0x00FB)
    OpcodeSpec { name: "AUDIO_LISTENER", code: 251, tier: "all", disasm: "AUDIO_LISTENER", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1761 },
    // [spec/render_spec.toml:1780] opcode LIGHT_RADIUS (0x00FC)
    OpcodeSpec { name: "LIGHT_RADIUS", code: 252, tier: "all", disasm: "LIGHT_RADIUS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1780 },
    // [spec/render_spec.toml:1786] opcode SHADOW_PCSS (0x00FD)
    OpcodeSpec { name: "SHADOW_PCSS", code: 253, tier: "all", disasm: "SHADOW_PCSS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1786 },
    // [spec/render_spec.toml:1798] opcode SHADOW_CASTERS (0xFE00)
    OpcodeSpec { name: "SHADOW_CASTERS", code: 65024, tier: "all", disasm: "SHADOW_CASTERS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1798 },
    // [spec/render_spec.toml:1807] opcode SIM_SEED (0xFE01)
    OpcodeSpec { name: "SIM_SEED", code: 65025, tier: "bridge", disasm: "SIM_SEED", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1807 },
    // [spec/render_spec.toml:1813] opcode SIM_RANDOM (0xFE02)
    OpcodeSpec { name: "SIM_RANDOM", code: 65026, tier: "bridge", disasm: "SIM_RANDOM", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1813 },
    // [spec/render_spec.toml:1819] opcode SIM_RNG_U32 (0xFE03)
    OpcodeSpec { name: "SIM_RNG_U32", code: 65027, tier: "bridge", disasm: "SIM_RNG_U32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1819 },
    // [spec/render_spec.toml:1825] opcode SIM_CLOCK (0xFE04)
    OpcodeSpec { name: "SIM_CLOCK", code: 65028, tier: "bridge", disasm: "SIM_CLOCK", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1825 },
    // [spec/render_spec.toml:1831] opcode SIM_MATH (0xFE05)
    OpcodeSpec { name: "SIM_MATH", code: 65029, tier: "bridge", disasm: "SIM_MATH", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1831 },
    // [spec/render_spec.toml:1837] opcode SIM_GRID (0xFE06)
    OpcodeSpec { name: "SIM_GRID", code: 65030, tier: "bridge", disasm: "SIM_GRID", form: &["u8", "u8", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1837 },
    // [spec/render_spec.toml:1846] opcode DOM_OP (0xFE07)
    OpcodeSpec { name: "DOM_OP", code: 65031, tier: "bridge", disasm: "DOM_OP", form: &["u8", "u8", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1846 },
    // [spec/render_spec.toml:1855] opcode LUA_OP (0xFE0E)
    OpcodeSpec { name: "LUA_OP", code: 65038, tier: "bridge", disasm: "LUA_OP", form: &["u8", "u8", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1855 },
];

/// look up an opcode by its UPPER_SNAKE name
pub fn opcode(name: &str) -> Option<&'static OpcodeSpec> {
    OPCODES.iter().find(|o| o.name == name)
}
