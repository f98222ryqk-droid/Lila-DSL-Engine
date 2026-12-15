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
// SPEC_HASH 0x76103b4710de3a86 — FNV-1a over the spec's canonical form; the SAME
// constant is stamped into every artifact and cross-pinned by the gates.

/// FNV-1a over the spec's canonical form (comments/layout excluded).
/// Cross-pinned: gen_spec_gates.rs reads the Zig registry's copy off disk
/// and compares; render_gate.sh step 0 greps both files. Drift anywhere
/// fails a gate, never a rendered pixel.
pub const SPEC_HASH: u64 = 0x76103b4710de3a86;
pub const SPEC_HASH_HEX: &str = "76103b4710de3a86";
pub const SPEC_FILE: &str = "spec/render_spec.toml";
pub const PRIM_COUNT: usize = 7;
pub const STYLE_NODE_COUNT: usize = 5;
pub const OPCODE_COUNT: usize = 255;
pub const HOST_ABI_COUNT: usize = 188;
pub const HOST_ABI_HASH: u64 = 0xc4a00617b9b6fdb8;
pub const HOST_ABI_HASH_HEX: &str = "c4a00617b9b6fdb8";

/// Every [[host_intrinsic]] name, spec order. gen_spec_gates.rs pins the
/// COMMITTED Zig registry against this list — one side can never rot.
pub const HOST_INTRINSIC_NAMES: &[&str] = &[
    // [spec/render_spec.toml:2021] lila_abi_version
    "lila_abi_version",
    // [spec/render_spec.toml:2028] lila_engine_version
    "lila_engine_version",
    // [spec/render_spec.toml:2035] lila_name
    "lila_name",
    // [spec/render_spec.toml:2043] lila_pool_count
    "lila_pool_count",
    // [spec/render_spec.toml:2051] lila_pool_cap
    "lila_pool_cap",
    // [spec/render_spec.toml:2059] lila_pool_len
    "lila_pool_len",
    // [spec/render_spec.toml:2067] lila_pool_fields
    "lila_pool_fields",
    // [spec/render_spec.toml:2074] lila_pool_fwidth
    "lila_pool_fwidth",
    // [spec/render_spec.toml:2081] lila_pool_fvt
    "lila_pool_fvt",
    // [spec/render_spec.toml:2088] lila_pool_fcol
    "lila_pool_fcol",
    // [spec/render_spec.toml:2095] lila_pool_cell_addr
    "lila_pool_cell_addr",
    // [spec/render_spec.toml:2102] lila_pool_cell_read
    "lila_pool_cell_read",
    // [spec/render_spec.toml:2109] lila_pool_cell_write
    "lila_pool_cell_write",
    // [spec/render_spec.toml:2116] lila_mem_mb
    "lila_mem_mb",
    // [spec/render_spec.toml:2124] lila_set_light3d
    "lila_set_light3d",
    // [spec/render_spec.toml:2131] lila_render_knobs
    "lila_render_knobs",
    // [spec/render_spec.toml:2137] lila_set_render_knob
    "lila_set_render_knob",
    // [spec/render_spec.toml:2143] lila_light3d
    "lila_light3d",
    // [spec/render_spec.toml:2150] lila_init
    "lila_init",
    // [spec/render_spec.toml:2158] lila_hot_swap
    "lila_hot_swap",
    // [spec/render_spec.toml:2166] lila_frame
    "lila_frame",
    // [spec/render_spec.toml:2174] lila_tick
    "lila_tick",
    // [spec/render_spec.toml:2182] lila_input_set
    "lila_input_set",
    // [spec/render_spec.toml:2190] lila_input_get
    "lila_input_get",
    // [spec/render_spec.toml:2197] lila_state_hash
    "lila_state_hash",
    // [spec/render_spec.toml:2205] lila_state_hash_legacy
    "lila_state_hash_legacy",
    // [spec/render_spec.toml:2212] lila_cart_hash
    "lila_cart_hash",
    // [spec/render_spec.toml:2219] lila_snapshot_size
    "lila_snapshot_size",
    // [spec/render_spec.toml:2227] lila_snapshot_save
    "lila_snapshot_save",
    // [spec/render_spec.toml:2235] lila_snapshot_load
    "lila_snapshot_load",
    // [spec/render_spec.toml:2243] lila_mem_ptr
    "lila_mem_ptr",
    // [spec/render_spec.toml:2251] lila_mem_size
    "lila_mem_size",
    // [spec/render_spec.toml:2258] lila_asset_ptr
    "lila_asset_ptr",
    // [spec/render_spec.toml:2265] lila_asset_size
    "lila_asset_size",
    // [spec/render_spec.toml:2272] lila_asset_len
    "lila_asset_len",
    // [spec/render_spec.toml:2279] lila_read32
    "lila_read32",
    // [spec/render_spec.toml:2287] lila_write32
    "lila_write32",
    // [spec/render_spec.toml:2295] lila_stream_ptr
    "lila_stream_ptr",
    // [spec/render_spec.toml:2303] lila_stream_count
    "lila_stream_count",
    // [spec/render_spec.toml:2310] lila_stream_batches
    "lila_stream_batches",
    // [spec/render_spec.toml:2318] lila_stream_sorted_ptr
    "lila_stream_sorted_ptr",
    // [spec/render_spec.toml:2325] lila_drawlist_count
    "lila_drawlist_count",
    // [spec/render_spec.toml:2331] lila_drawlist_instances
    "lila_drawlist_instances",
    // [spec/render_spec.toml:2338] lila_drawlist_batch_count
    "lila_drawlist_batch_count",
    // [spec/render_spec.toml:2345] lila_drawlist_batches
    "lila_drawlist_batches",
    // [spec/render_spec.toml:2351] lila_drawlist_sorted_ptr
    "lila_drawlist_sorted_ptr",
    // [spec/render_spec.toml:2357] lila_drawlist_dropped_frame
    "lila_drawlist_dropped_frame",
    // [spec/render_spec.toml:2364] lila_drawlist_dropped_total
    "lila_drawlist_dropped_total",
    // [spec/render_spec.toml:2371] lila_drawlist_expand
    "lila_drawlist_expand",
    // [spec/render_spec.toml:2378] lila_drawlist_mesh_count
    "lila_drawlist_mesh_count",
    // [spec/render_spec.toml:2384] lila_drawlist_mesh_instances
    "lila_drawlist_mesh_instances",
    // [spec/render_spec.toml:2391] lila_drawlist_mesh_batch_count
    "lila_drawlist_mesh_batch_count",
    // [spec/render_spec.toml:2398] lila_drawlist_mesh_batches
    "lila_drawlist_mesh_batches",
    // [spec/render_spec.toml:2404] lila_drawlist_mesh_sorted_ptr
    "lila_drawlist_mesh_sorted_ptr",
    // [spec/render_spec.toml:2410] lila_drawlist_mesh_dropped_frame
    "lila_drawlist_mesh_dropped_frame",
    // [spec/render_spec.toml:2417] lila_drawlist_mesh_expand
    "lila_drawlist_mesh_expand",
    // [spec/render_spec.toml:2424] lila_array_count
    "lila_array_count",
    // [spec/render_spec.toml:2431] lila_array_cells
    "lila_array_cells",
    // [spec/render_spec.toml:2438] lila_array_ptr
    "lila_array_ptr",
    // [spec/render_spec.toml:2445] lila_mosaic_reset
    "lila_mosaic_reset",
    // [spec/render_spec.toml:2452] lila_mosaic_build
    "lila_mosaic_build",
    // [spec/render_spec.toml:2459] lila_mosaic_count
    "lila_mosaic_count",
    // [spec/render_spec.toml:2466] lila_mosaic_hot_ptr
    "lila_mosaic_hot_ptr",
    // [spec/render_spec.toml:2473] lila_mosaic_cold_ptr
    "lila_mosaic_cold_ptr",
    // [spec/render_spec.toml:2480] lila_mosaic_frame
    "lila_mosaic_frame",
    // [spec/render_spec.toml:2487] lila_mosaic_tiles
    "lila_mosaic_tiles",
    // [spec/render_spec.toml:2494] lila_mosaic_prep_ptr
    "lila_mosaic_prep_ptr",
    // [spec/render_spec.toml:2501] lila_mosaic_order_ptr
    "lila_mosaic_order_ptr",
    // [spec/render_spec.toml:2508] lila_mosaic_marks
    "lila_mosaic_marks",
    // [spec/render_spec.toml:2515] lila_mosaic_bins
    "lila_mosaic_bins",
    // [spec/render_spec.toml:2522] lila_mosaic_render_tile
    "lila_mosaic_render_tile",
    // [spec/render_spec.toml:2529] lila_mosaic_trace
    "lila_mosaic_trace",
    // [spec/render_spec.toml:2536] lila_mosaic_normal
    "lila_mosaic_normal",
    // [spec/render_spec.toml:2543] lila_mosaic_bad_row
    "lila_mosaic_bad_row",
    // [spec/render_spec.toml:2550] lila_mosaic_error_name
    "lila_mosaic_error_name",
    // [spec/render_spec.toml:2557] lila_delta_max
    "lila_delta_max",
    // [spec/render_spec.toml:2564] lila_delta_save
    "lila_delta_save",
    // [spec/render_spec.toml:2570] lila_delta_load
    "lila_delta_load",
    // [spec/render_spec.toml:2576] lila_delta_tracking_enable
    "lila_delta_tracking_enable",
    // [spec/render_spec.toml:2583] lila_delta_tracked_hits
    "lila_delta_tracked_hits",
    // [spec/render_spec.toml:2590] lila_tables_install
    "lila_tables_install",
    // [spec/render_spec.toml:2597] lila_tables_stats
    "lila_tables_stats",
    // [spec/render_spec.toml:2605] lila_pak_load
    "lila_pak_load",
    // [spec/render_spec.toml:2611] lila_pak_clear
    "lila_pak_clear",
    // [spec/render_spec.toml:2617] lila_pak_region_count
    "lila_pak_region_count",
    // [spec/render_spec.toml:2623] lila_pak_region
    "lila_pak_region",
    // [spec/render_spec.toml:2630] lila_pak_region_ptr
    "lila_pak_region_ptr",
    // [spec/render_spec.toml:2637] lila_pak_mesh_count
    "lila_pak_mesh_count",
    // [spec/render_spec.toml:2643] lila_pak_mesh_region
    "lila_pak_mesh_region",
    // [spec/render_spec.toml:2650] lila_pak_mesh_vert_count
    "lila_pak_mesh_vert_count",
    // [spec/render_spec.toml:2657] lila_pak_mesh_verts
    "lila_pak_mesh_verts",
    // [spec/render_spec.toml:2663] lila_pak_mesh_tri_count
    "lila_pak_mesh_tri_count",
    // [spec/render_spec.toml:2669] lila_pak_mesh_indices
    "lila_pak_mesh_indices",
    // [spec/render_spec.toml:2675] lila_pak_mesh_meshlet_count
    "lila_pak_mesh_meshlet_count",
    // [spec/render_spec.toml:2682] lila_pak_mesh_meshlets
    "lila_pak_mesh_meshlets",
    // [spec/render_spec.toml:2688] lila_pak_mesh_lod_count
    "lila_pak_mesh_lod_count",
    // [spec/render_spec.toml:2695] lila_pak_mesh_lods
    "lila_pak_mesh_lods",
    // [spec/render_spec.toml:2701] lila_pak_mesh_lod_ids
    "lila_pak_mesh_lod_ids",
    // [spec/render_spec.toml:2707] lila_pak_mesh_bbox
    "lila_pak_mesh_bbox",
    // [spec/render_spec.toml:2713] lila_pak_rig_count
    "lila_pak_rig_count",
    // [spec/render_spec.toml:2719] lila_pak_rig_region
    "lila_pak_rig_region",
    // [spec/render_spec.toml:2726] lila_pak_rig_mesh
    "lila_pak_rig_mesh",
    // [spec/render_spec.toml:2733] lila_pak_mesh_rig
    "lila_pak_mesh_rig",
    // [spec/render_spec.toml:2740] lila_pak_rig_joint_count
    "lila_pak_rig_joint_count",
    // [spec/render_spec.toml:2746] lila_pak_rig_vert_count
    "lila_pak_rig_vert_count",
    // [spec/render_spec.toml:2753] lila_pak_rig_parents
    "lila_pak_rig_parents",
    // [spec/render_spec.toml:2760] lila_pak_rig_ibms
    "lila_pak_rig_ibms",
    // [spec/render_spec.toml:2767] lila_pak_rig_rest_tr
    "lila_pak_rig_rest_tr",
    // [spec/render_spec.toml:2774] lila_pak_rig_rest_rq
    "lila_pak_rig_rest_rq",
    // [spec/render_spec.toml:2781] lila_pak_rig_influences
    "lila_pak_rig_influences",
    // [spec/render_spec.toml:2788] lila_pak_error_name
    "lila_pak_error_name",
    // [spec/render_spec.toml:2795] lila_history_start
    "lila_history_start",
    // [spec/render_spec.toml:2801] lila_history_stop
    "lila_history_stop",
    // [spec/render_spec.toml:2807] lila_history_begin
    "lila_history_begin",
    // [spec/render_spec.toml:2813] lila_history_frames
    "lila_history_frames",
    // [spec/render_spec.toml:2819] lila_history_seek
    "lila_history_seek",
    // [spec/render_spec.toml:2825] lila_sprite_count
    "lila_sprite_count",
    // [spec/render_spec.toml:2832] lila_sprite_vert_count
    "lila_sprite_vert_count",
    // [spec/render_spec.toml:2838] lila_sprite_verts
    "lila_sprite_verts",
    // [spec/render_spec.toml:2844] lila_texture_install
    "lila_texture_install",
    // [spec/render_spec.toml:2850] lila_texture_rect
    "lila_texture_rect",
    // [spec/render_spec.toml:2857] lila_texture_count
    "lila_texture_count",
    // [spec/render_spec.toml:2863] lila_texture_clear
    "lila_texture_clear",
    // [spec/render_spec.toml:2870] lila_table_count
    "lila_table_count",
    // [spec/render_spec.toml:2877] lila_table_get
    "lila_table_get",
    // [spec/render_spec.toml:2884] lila_table_set
    "lila_table_set",
    // [spec/render_spec.toml:2891] lila_table_misses
    "lila_table_misses",
    // [spec/render_spec.toml:2898] lila_loc_count
    "lila_loc_count",
    // [spec/render_spec.toml:2905] lila_loc_get
    "lila_loc_get",
    // [spec/render_spec.toml:2912] lila_loc_set
    "lila_loc_set",
    // [spec/render_spec.toml:2919] lila_audio_fill
    "lila_audio_fill",
    // [spec/render_spec.toml:2927] lila_entity_types
    "lila_entity_types",
    // [spec/render_spec.toml:2934] lila_entity_count
    "lila_entity_count",
    // [spec/render_spec.toml:2941] lila_live_ents
    "lila_live_ents",
    // [spec/render_spec.toml:2948] lila_tf_count
    "lila_tf_count",
    // [spec/render_spec.toml:2956] lila_tf_ent
    "lila_tf_ent",
    // [spec/render_spec.toml:2963] lila_tf_off
    "lila_tf_off",
    // [spec/render_spec.toml:2971] lila_tf_bits
    "lila_tf_bits",
    // [spec/render_spec.toml:2979] lila_tf_vt
    "lila_tf_vt",
    // [spec/render_spec.toml:2987] lila_tf_cold
    "lila_tf_cold",
    // [spec/render_spec.toml:2995] lila_next_live
    "lila_next_live",
    // [spec/render_spec.toml:3003] lila_gen
    "lila_gen",
    // [spec/render_spec.toml:3010] lila_make_handle
    "lila_make_handle",
    // [spec/render_spec.toml:3018] lila_field_read
    "lila_field_read",
    // [spec/render_spec.toml:3026] lila_field_write
    "lila_field_write",
    // [spec/render_spec.toml:3033] lila_global_read
    "lila_global_read",
    // [spec/render_spec.toml:3041] lila_global_write
    "lila_global_write",
    // [spec/render_spec.toml:3048] lila_ent_pull
    "lila_ent_pull",
    // [spec/render_spec.toml:3055] lila_overlay_layout_hash
    "lila_overlay_layout_hash",
    // [spec/render_spec.toml:3063] lila_overlay_row_bytes
    "lila_overlay_row_bytes",
    // [spec/render_spec.toml:3071] lila_overlay_install
    "lila_overlay_install",
    // [spec/render_spec.toml:3079] lila_overlay_flush
    "lila_overlay_flush",
    // [spec/render_spec.toml:3087] lila_overlay_tick
    "lila_overlay_tick",
    // [spec/render_spec.toml:3095] lila_tick_pipeline
    "lila_tick_pipeline",
    // [spec/render_spec.toml:3103] lila_overlay_written
    "lila_overlay_written",
    // [spec/render_spec.toml:3111] lila_overlay_spawn_from
    "lila_overlay_spawn_from",
    // [spec/render_spec.toml:3119] lila_sram_ptr
    "lila_sram_ptr",
    // [spec/render_spec.toml:3127] lila_sram_size
    "lila_sram_size",
    // [spec/render_spec.toml:3134] lila_sram_dirty
    "lila_sram_dirty",
    // [spec/render_spec.toml:3141] lila_cap_types
    "lila_cap_types",
    // [spec/render_spec.toml:3148] lila_cap_ent
    "lila_cap_ent",
    // [spec/render_spec.toml:3155] lila_cap_verts
    "lila_cap_verts",
    // [spec/render_spec.toml:3162] lila_cap_instr
    "lila_cap_instr",
    // [spec/render_spec.toml:3169] lila_screen_w
    "lila_screen_w",
    // [spec/render_spec.toml:3177] lila_screen_h
    "lila_screen_h",
    // [spec/render_spec.toml:3184] lila_world_w
    "lila_world_w",
    // [spec/render_spec.toml:3192] lila_world_h
    "lila_world_h",
    // [spec/render_spec.toml:3199] lila_last_error
    "lila_last_error",
    // [spec/render_spec.toml:3206] lila_stream_dropped
    "lila_stream_dropped",
    // [spec/render_spec.toml:3213] lila_spawn_denied
    "lila_spawn_denied",
    // [spec/render_spec.toml:3220] lila_set_breakpoint
    "lila_set_breakpoint",
    // [spec/render_spec.toml:3227] lila_clear_breakpoint
    "lila_clear_breakpoint",
    // [spec/render_spec.toml:3234] lila_clear_all_breakpoints
    "lila_clear_all_breakpoints",
    // [spec/render_spec.toml:3241] lila_check_breakpoint_hit
    "lila_check_breakpoint_hit",
    // [spec/render_spec.toml:3248] lila_inspect_local
    "lila_inspect_local",
    // [spec/render_spec.toml:3255] lila_write_local
    "lila_write_local",
    // [spec/render_spec.toml:3262] lila_inspect_global
    "lila_inspect_global",
    // [spec/render_spec.toml:3269] lila_write_global
    "lila_write_global",
    // [spec/render_spec.toml:3276] lila_trace_set_callback
    "lila_trace_set_callback",
    // [spec/render_spec.toml:3283] lila_trace_begin
    "lila_trace_begin",
    // [spec/render_spec.toml:3290] lila_trace_end
    "lila_trace_end",
    // [spec/render_spec.toml:3297] lila_trace_instant
    "lila_trace_instant",
    // [spec/render_spec.toml:3304] lila_trace_drain
    "lila_trace_drain",
    // [spec/render_spec.toml:3311] lila_step
    "lila_step",
    // [spec/render_spec.toml:3319] lila_aot_install
    "lila_aot_install",
    // [spec/render_spec.toml:3328] lila_aot_install_for_cart
    "lila_aot_install_for_cart",
    // [spec/render_spec.toml:3337] lila_aot_installed
    "lila_aot_installed",
    // [spec/render_spec.toml:3346] lila_aot_uninstall
    "lila_aot_uninstall",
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
    // [spec/render_spec.toml:1732] primitive sphere (wire 0)
    /// the ellipsoid kind under the a == b == c archetype contract
    Sphere,
    // [spec/render_spec.toml:1742] primitive glow (wire 7)
    /// the emission field — deliberately unoccluded (starfield doctrine)
    Glow,
    // [spec/render_spec.toml:1752] primitive capsule (wire 8)
    /// the spherocylinder — characters/lasers (wave 2)
    Capsule,
    // [spec/render_spec.toml:1762] primitive box (wire 5)
    /// the oriented architectural primitive — walls/floors (wave 2)
    Box,
    // [spec/render_spec.toml:1772] primitive cylinder (wire 1)
    /// the analytic cylinder under the r == a == b archetype contract
    Cylinder,
    // [spec/render_spec.toml:1792] primitive glyph (wire 10)
    /// a screen-space 5x7 glyph cell drawn by the modern plane's text arm
    Glyph,
    // [spec/render_spec.toml:1803] primitive mesh (wire 9)
    /// a mesh archetype drawn through the meshlet path (no analytic solve)
    Mesh,
}

impl PrimKind {
    /// every declared primitive, in spec order (7 of them)
    pub const ALL: [PrimKind; 7] = [
        PrimKind::Sphere, // [spec/render_spec.toml:1732]
        PrimKind::Glow, // [spec/render_spec.toml:1742]
        PrimKind::Capsule, // [spec/render_spec.toml:1752]
        PrimKind::Box, // [spec/render_spec.toml:1762]
        PrimKind::Cylinder, // [spec/render_spec.toml:1772]
        PrimKind::Glyph, // [spec/render_spec.toml:1792]
        PrimKind::Mesh, // [spec/render_spec.toml:1803]
    ];

    /// the ABI-8 wire byte (lila.h's kind codes). MUST equal the
    /// discriminant of mosaic.zig's Kind member `zig_kind` — pinned at
    /// comptime by runtime/src/gen_spec_registry.zig and at runtime by
    /// runtime/src/gen_gates.zig (the drift alarm).
    pub const fn wire_byte(self) -> u8 {
        match self {
            // [spec/render_spec.toml:1732] sphere
            PrimKind::Sphere => 0,
            // [spec/render_spec.toml:1742] glow
            PrimKind::Glow => 7,
            // [spec/render_spec.toml:1752] capsule
            PrimKind::Capsule => 8,
            // [spec/render_spec.toml:1762] box
            PrimKind::Box => 5,
            // [spec/render_spec.toml:1772] cylinder
            PrimKind::Cylinder => 1,
            // [spec/render_spec.toml:1792] glyph
            PrimKind::Glyph => 10,
            // [spec/render_spec.toml:1803] mesh
            PrimKind::Mesh => 9,
        }
    }

    /// the DSL keyword (`prim <name> <slot> (cap);`) — also the
    /// canonical manifest key and the parser's vocabulary.
    pub const fn name(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1733] id 0
            PrimKind::Sphere => "sphere",
            // [spec/render_spec.toml:1743] id 7
            PrimKind::Glow => "glow",
            // [spec/render_spec.toml:1753] id 8
            PrimKind::Capsule => "capsule",
            // [spec/render_spec.toml:1763] id 5
            PrimKind::Box => "box",
            // [spec/render_spec.toml:1773] id 1
            PrimKind::Cylinder => "cylinder",
            // [spec/render_spec.toml:1793] id 10
            PrimKind::Glyph => "glyph",
            // [spec/render_spec.toml:1804] id 9
            PrimKind::Mesh => "mesh",
        }
    }

    /// parse the DSL keyword (the parser's prim arm)
    pub fn from_name(s: &str) -> Option<PrimKind> {
        match s {
            // [spec/render_spec.toml:1733]
            "sphere" => Some(PrimKind::Sphere),
            // [spec/render_spec.toml:1743]
            "glow" => Some(PrimKind::Glow),
            // [spec/render_spec.toml:1753]
            "capsule" => Some(PrimKind::Capsule),
            // [spec/render_spec.toml:1763]
            "box" => Some(PrimKind::Box),
            // [spec/render_spec.toml:1773]
            "cylinder" => Some(PrimKind::Cylinder),
            // [spec/render_spec.toml:1793]
            "glyph" => Some(PrimKind::Glyph),
            // [spec/render_spec.toml:1804]
            "mesh" => Some(PrimKind::Mesh),
            _ => None,
        }
    }

    /// the mosaic.zig Kind member (the solver dispatch target)
    pub const fn zig_kind(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1735]
            PrimKind::Sphere => "ellipsoid",
            // [spec/render_spec.toml:1745]
            PrimKind::Glow => "glow",
            // [spec/render_spec.toml:1755]
            PrimKind::Capsule => "capsule",
            // [spec/render_spec.toml:1765]
            PrimKind::Box => "box",
            // [spec/render_spec.toml:1775]
            PrimKind::Cylinder => "cylinder",
            // [spec/render_spec.toml:1795]
            PrimKind::Glyph => "text",
            // [spec/render_spec.toml:1806]
            PrimKind::Mesh => "mesh",
        }
    }

    /// the handwritten Zig solver this primitive routes to (R4: the math lives there)
    pub const fn zig_solver(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1736]
            PrimKind::Sphere => "mosaic.solveQuad",
            // [spec/render_spec.toml:1746]
            PrimKind::Glow => "mosaic.renderTileCore",
            // [spec/render_spec.toml:1756]
            PrimKind::Capsule => "mosaic.capsuleTraceVec",
            // [spec/render_spec.toml:1766]
            PrimKind::Box => "mosaic.boxTraceVec",
            // [spec/render_spec.toml:1776]
            PrimKind::Cylinder => "mosaic.tracePrim",
            // [spec/render_spec.toml:1796]
            PrimKind::Glyph => "mqArmText",
            // [spec/render_spec.toml:1807]
            PrimKind::Mesh => "render3d.draw3d",
        }
    }

    /// the WGSL kernel name (the GPU mirror's routing contract)
    pub const fn wgsl_solver(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1737]
            PrimKind::Sphere => "solve_quad",
            // [spec/render_spec.toml:1747]
            PrimKind::Glow => "glow_sums",
            // [spec/render_spec.toml:1757]
            PrimKind::Capsule => "capsule_union",
            // [spec/render_spec.toml:1767]
            PrimKind::Box => "box_slabs",
            // [spec/render_spec.toml:1777]
            PrimKind::Cylinder => "cylinder_quad",
            // [spec/render_spec.toml:1797]
            PrimKind::Glyph => "text_cell",
            // [spec/render_spec.toml:1808]
            PrimKind::Mesh => "mesh_surface",
        }
    }

    /// the emitter's binning law (render_emit.rs routing)
    pub const fn bin_strategy(self) -> &'static str {
        match self {
            // [spec/render_spec.toml:1738]
            PrimKind::Sphere => "exact_conic",
            // [spec/render_spec.toml:1748]
            PrimKind::Glow => "sphere_exact",
            // [spec/render_spec.toml:1758]
            PrimKind::Capsule => "capsule_union",
            // [spec/render_spec.toml:1768]
            PrimKind::Box => "box_hull",
            // [spec/render_spec.toml:1778]
            PrimKind::Cylinder => "exact_conic",
            // [spec/render_spec.toml:1798]
            PrimKind::Glyph => "screen_rect",
            // [spec/render_spec.toml:1809]
            PrimKind::Mesh => "box_hull",
        }
    }

    /// true when the primitive has an analytic solver (a mesh does not)
    pub const fn analytic(self) -> bool {
        match self {
            // [spec/render_spec.toml:1732]
            PrimKind::Sphere => true,
            // [spec/render_spec.toml:1742]
            PrimKind::Glow => true,
            // [spec/render_spec.toml:1752]
            PrimKind::Capsule => true,
            // [spec/render_spec.toml:1762]
            PrimKind::Box => true,
            // [spec/render_spec.toml:1772]
            PrimKind::Cylinder => true,
            // [spec/render_spec.toml:1792]
            PrimKind::Glyph => false,
            // [spec/render_spec.toml:1803]
            PrimKind::Mesh => false,
        }
    }

    /// the drawq row's u16 token payload semantics (the 24 B ABI's
    /// per-kind contract — lila_mosaic.zig's buildFromDrawq decodes it)
    pub const fn token_semantics(self) -> TokenSemantics {
        match self {
            // [spec/render_spec.toml:1739]
            PrimKind::Sphere => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1749]
            PrimKind::Glow => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1759]
            PrimKind::Capsule => TokenSemantics::HalfLengthQ8,
            // [spec/render_spec.toml:1769]
            PrimKind::Box => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1779]
            PrimKind::Cylinder => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1799]
            PrimKind::Glyph => TokenSemantics::Ignored,
            // [spec/render_spec.toml:1810]
            PrimKind::Mesh => TokenSemantics::Ignored,
        }
    }
}

/// the drawq token payload semantics (spec/render_spec.toml's `token`)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenSemantics {
    /// `ignored` — first used by [spec/render_spec.toml:1732] sphere
    Ignored,
    /// `half_length_q8` — first used by [spec/render_spec.toml:1752] capsule
    HalfLengthQ8,
}

/// the emitter's binning law (generated as an enum so a typo'd strategy
/// is a TYPE error, not a silent string mismatch)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BinStrategy {
    /// `exact_conic` — [spec/render_spec.toml:1732:1738] sphere
    ExactConic,
    /// `sphere_exact` — [spec/render_spec.toml:1742:1748] glow
    SphereExact,
    /// `capsule_union` — [spec/render_spec.toml:1752:1758] capsule
    CapsuleUnion,
    /// `box_hull` — [spec/render_spec.toml:1762:1768] box
    BoxHull,
    /// `screen_rect` — [spec/render_spec.toml:1792:1798] glyph
    ScreenRect,
}

// ---------------------------------------------------------------------------
// [[drawq_row]] — the analytic draw row ABI (the 64 B aligned row)
// ---------------------------------------------------------------------------
/// the drawq row's packed size in bytes (spec line 1820)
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

/// every declared row kind, in spec order (7 kinds)
pub const DRAWQ_KINDS: [DrawqKindSpec; 7] = [
    // [spec/render_spec.toml:1833] drawq_kind sphere
    DrawqKindSpec { name: "sphere", id: 0, prim: "sphere", spec_line: 1833 },
    // [spec/render_spec.toml:1839] drawq_kind glow
    DrawqKindSpec { name: "glow", id: 1, prim: "glow", spec_line: 1839 },
    // [spec/render_spec.toml:1845] drawq_kind box
    DrawqKindSpec { name: "box", id: 2, prim: "box", spec_line: 1845 },
    // [spec/render_spec.toml:1851] drawq_kind cylinder
    DrawqKindSpec { name: "cylinder", id: 3, prim: "cylinder", spec_line: 1851 },
    // [spec/render_spec.toml:1857] drawq_kind capsule
    DrawqKindSpec { name: "capsule", id: 4, prim: "capsule", spec_line: 1857 },
    // [spec/render_spec.toml:1863] drawq_kind mesh
    DrawqKindSpec { name: "mesh", id: 5, prim: "mesh", spec_line: 1863 },
    // [spec/render_spec.toml:1869] drawq_kind glyph
    DrawqKindSpec { name: "glyph", id: 6, prim: "glyph", spec_line: 1869 },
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
    // [spec/render_spec.toml:1883] ir_type sector_f32
    IrTypeSpec { name: "sector_f32", lila: "sector_f32", storage: "f32", spec_line: 1883 },
    // [spec/render_spec.toml:1889] ir_type rotor32
    IrTypeSpec { name: "rotor32", lila: "rotor", storage: "f32x4", spec_line: 1889 },
];

/// the front-end's f32 position spelling ([spec/render_spec.toml:1883])
pub const SECTOR_F32_SPELLING: &str = "sector_f32";
/// the scalar width behind that spelling
pub const SECTOR_F32_STORAGE: &str = "f32";

/// [spec/render_spec.toml:1900] meshlet_row m10 — EXACTLY 10 bytes
pub const MESHLET_ROW_BYTES: usize = 10;
pub const MESHLET_ROW_ALIGN: usize = 1;
pub const MESHLET_ROW_FIELDS: [&str; 6] = ["id u16", "vert_first u16", "vert_count u8", "tri_count u8", "center q2 i8[3]", "radius q2 u8"];

/// [spec/render_spec.toml:1936] octahedral normal16 — the 2 B normal codec
pub const OCTAHEDRAL_NORMAL_BYTES: usize = 2;
pub const OCTAHEDRAL_MAX_MICRODEG: u64 = 776000;

/// [spec/render_spec.toml:1918] sat_table sat32 — one summed-area cell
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
    // [spec/render_spec.toml:1924] fast_math rsqrt_cheap
    FastMathSpec { name: "rsqrt_cheap", steps: 2, max_rel_err_ppb: 5000, spec_line: 1924 },
    // [spec/render_spec.toml:1930] fast_math rsqrt_refined
    FastMathSpec { name: "rsqrt_refined", steps: 3, max_rel_err_ppb: 200, spec_line: 1930 },
];

/// the bound for a named fast-math variant (None: not declared)
pub fn fast_math_bound_ppb(name: &str) -> Option<u64> {
    FAST_MATH.iter().find(|f| f.name == name).map(|f| f.max_rel_err_ppb)
}

/// [spec/render_spec.toml:1912] epilogue hdrp_single_pass — exposure,tonemap,grade,dither,transfer
pub const EPILOGUE_ORDER: &str = "exposure,tonemap,grade,dither,transfer";
pub const EPILOGUE_DEFAULT_ON: bool = false;

// ---------------------------------------------------------------------------
// [[style_node]] — the style block vocabulary + THE limits
// (parser.rs reads these consts; the gates probe the real parser at the
// declared boundaries — moving a limit is a one-line spec edit)
// ---------------------------------------------------------------------------

/// [spec/render_spec.toml:1962] style_node light — the cel band ceiling
pub const MAX_CEL_BANDS: usize = 8;
/// [spec/render_spec.toml:1999] style_node quantize — the posterize floor
pub const QUANT_MIN_LEVELS: u32 = 2;
/// [spec/render_spec.toml:2000] style_node quantize — the posterize ceiling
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
    // [spec/render_spec.toml:1958] style_node light
    // flat = no shaping; cel = the multi-band toon step (thresholds squared-form, sign-guarded)
    StyleNodeSpec { name: "light", dsl_field: "light", kernel: true, spec_line: 1958 },
    // [spec/render_spec.toml:1971] style_node sun
    // the integer direction, f64-normalized, rounded once at emission (S7)
    StyleNodeSpec { name: "sun", dsl_field: "sun", kernel: true, spec_line: 1971 },
    // [spec/render_spec.toml:1980] style_node ramp
    // the piecewise-linear curve baked to three per-channel LUTs (S8)
    StyleNodeSpec { name: "ramp", dsl_field: "ramp", kernel: true, spec_line: 1980 },
    // [spec/render_spec.toml:1986] style_node fog
    // the depth blend — surface law, the no-winner branch stays unfogged
    StyleNodeSpec { name: "fog", dsl_field: "fog", kernel: true, spec_line: 1986 },
    // [spec/render_spec.toml:1996] style_node quantize
    // the output posterize — gr..gb only, alpha is coverage (never quantized)
    StyleNodeSpec { name: "quantize", dsl_field: "quantize", kernel: true, spec_line: 1996 },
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
    pub code: u8,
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

/// the opcode set, in spec order (255 opcodes)
pub const OPCODES: &[OpcodeSpec] = &[
    // [spec/render_spec.toml:75] opcode MESH_TILE (0x00)
    OpcodeSpec { name: "MESH_TILE", code: 0, tier: "all", disasm: "MESH_TILE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 75 },
    // [spec/render_spec.toml:81] opcode PUSH_S8 (0x01)
    OpcodeSpec { name: "PUSH_S8", code: 1, tier: "all", disasm: "PUSH_S8", form: &["s8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 81 },
    // [spec/render_spec.toml:87] opcode PUSH_POOL (0x02)
    OpcodeSpec { name: "PUSH_POOL", code: 2, tier: "all", disasm: "PUSH_POOL", form: &["pool_u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 87 },
    // [spec/render_spec.toml:93] opcode LD_LOCAL (0x03)
    OpcodeSpec { name: "LD_LOCAL", code: 3, tier: "all", disasm: "LD_L", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 93 },
    // [spec/render_spec.toml:100] opcode ST_LOCAL (0x04)
    OpcodeSpec { name: "ST_LOCAL", code: 4, tier: "all", disasm: "ST_L", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 100 },
    // [spec/render_spec.toml:107] opcode LD_GLBL (0x05)
    OpcodeSpec { name: "LD_GLBL", code: 5, tier: "all", disasm: "LD_G", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 107 },
    // [spec/render_spec.toml:114] opcode ST_GLBL (0x06)
    OpcodeSpec { name: "ST_GLBL", code: 6, tier: "all", disasm: "ST_G", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 114 },
    // [spec/render_spec.toml:121] opcode LD_ENT (0x07)
    OpcodeSpec { name: "LD_ENT", code: 7, tier: "all", disasm: "LD_E", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 121 },
    // [spec/render_spec.toml:128] opcode ST_ENT (0x08)
    OpcodeSpec { name: "ST_ENT", code: 8, tier: "all", disasm: "ST_E", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 128 },
    // [spec/render_spec.toml:135] opcode ADD_F (0x09)
    OpcodeSpec { name: "ADD_F", code: 9, tier: "all", disasm: "ADD_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 135 },
    // [spec/render_spec.toml:141] opcode SUB_F (0x0A)
    OpcodeSpec { name: "SUB_F", code: 10, tier: "all", disasm: "SUB_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 141 },
    // [spec/render_spec.toml:147] opcode MUL_F (0x0B)
    OpcodeSpec { name: "MUL_F", code: 11, tier: "all", disasm: "MUL_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 147 },
    // [spec/render_spec.toml:153] opcode DIV_F (0x0C)
    OpcodeSpec { name: "DIV_F", code: 12, tier: "all", disasm: "DIV_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 153 },
    // [spec/render_spec.toml:159] opcode ADD_I (0x0D)
    OpcodeSpec { name: "ADD_I", code: 13, tier: "all", disasm: "ADD_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 159 },
    // [spec/render_spec.toml:165] opcode SUB_I (0x0E)
    OpcodeSpec { name: "SUB_I", code: 14, tier: "all", disasm: "SUB_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 165 },
    // [spec/render_spec.toml:171] opcode MUL_I (0x0F)
    OpcodeSpec { name: "MUL_I", code: 15, tier: "all", disasm: "MUL_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 171 },
    // [spec/render_spec.toml:177] opcode DIV_I (0x10)
    OpcodeSpec { name: "DIV_I", code: 16, tier: "all", disasm: "DIV_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 177 },
    // [spec/render_spec.toml:183] opcode MOD_I (0x11)
    OpcodeSpec { name: "MOD_I", code: 17, tier: "all", disasm: "MOD_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 183 },
    // [spec/render_spec.toml:189] opcode AND_I (0x12)
    OpcodeSpec { name: "AND_I", code: 18, tier: "all", disasm: "AND_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 189 },
    // [spec/render_spec.toml:195] opcode OR_I (0x13)
    OpcodeSpec { name: "OR_I", code: 19, tier: "all", disasm: "OR_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 195 },
    // [spec/render_spec.toml:201] opcode XOR_I (0x14)
    OpcodeSpec { name: "XOR_I", code: 20, tier: "all", disasm: "XOR_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 201 },
    // [spec/render_spec.toml:207] opcode SHL (0x15)
    OpcodeSpec { name: "SHL", code: 21, tier: "all", disasm: "SHL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 207 },
    // [spec/render_spec.toml:213] opcode SHR (0x16)
    OpcodeSpec { name: "SHR", code: 22, tier: "all", disasm: "SHR", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 213 },
    // [spec/render_spec.toml:219] opcode AND_B (0x17)
    OpcodeSpec { name: "AND_B", code: 23, tier: "all", disasm: "AND_B", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 219 },
    // [spec/render_spec.toml:225] opcode OR_B (0x18)
    OpcodeSpec { name: "OR_B", code: 24, tier: "all", disasm: "OR_B", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 225 },
    // [spec/render_spec.toml:231] opcode NOT_B (0x19)
    OpcodeSpec { name: "NOT_B", code: 25, tier: "all", disasm: "NOT_B", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 231 },
    // [spec/render_spec.toml:237] opcode NEG (0x1A)
    OpcodeSpec { name: "NEG", code: 26, tier: "all", disasm: "NEG", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 237 },
    // [spec/render_spec.toml:243] opcode EQ_F (0x1B)
    OpcodeSpec { name: "EQ_F", code: 27, tier: "all", disasm: "EQ_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 243 },
    // [spec/render_spec.toml:249] opcode NE_F (0x1C)
    OpcodeSpec { name: "NE_F", code: 28, tier: "all", disasm: "NE_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 249 },
    // [spec/render_spec.toml:255] opcode LT_F (0x1D)
    OpcodeSpec { name: "LT_F", code: 29, tier: "all", disasm: "LT_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 255 },
    // [spec/render_spec.toml:261] opcode GT_F (0x1E)
    OpcodeSpec { name: "GT_F", code: 30, tier: "all", disasm: "GT_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 261 },
    // [spec/render_spec.toml:267] opcode LE_F (0x1F)
    OpcodeSpec { name: "LE_F", code: 31, tier: "all", disasm: "LE_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 267 },
    // [spec/render_spec.toml:273] opcode GE_F (0x20)
    OpcodeSpec { name: "GE_F", code: 32, tier: "all", disasm: "GE_F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 273 },
    // [spec/render_spec.toml:279] opcode EQ_I (0x21)
    OpcodeSpec { name: "EQ_I", code: 33, tier: "all", disasm: "EQ_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 279 },
    // [spec/render_spec.toml:285] opcode NE_I (0x22)
    OpcodeSpec { name: "NE_I", code: 34, tier: "all", disasm: "NE_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 285 },
    // [spec/render_spec.toml:291] opcode LT_I (0x23)
    OpcodeSpec { name: "LT_I", code: 35, tier: "all", disasm: "LT_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 291 },
    // [spec/render_spec.toml:297] opcode GT_I (0x24)
    OpcodeSpec { name: "GT_I", code: 36, tier: "all", disasm: "GT_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 297 },
    // [spec/render_spec.toml:303] opcode LE_I (0x25)
    OpcodeSpec { name: "LE_I", code: 37, tier: "all", disasm: "LE_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 303 },
    // [spec/render_spec.toml:309] opcode GE_I (0x26)
    OpcodeSpec { name: "GE_I", code: 38, tier: "all", disasm: "GE_I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 309 },
    // [spec/render_spec.toml:315] opcode SIN (0x27)
    OpcodeSpec { name: "SIN", code: 39, tier: "all", disasm: "SIN", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 315 },
    // [spec/render_spec.toml:321] opcode COS (0x28)
    OpcodeSpec { name: "COS", code: 40, tier: "all", disasm: "COS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 321 },
    // [spec/render_spec.toml:327] opcode RAND_MAX (0x29)
    OpcodeSpec { name: "RAND_MAX", code: 41, tier: "all", disasm: "RAND_MAX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 327 },
    // [spec/render_spec.toml:333] opcode ANIM (0x2A)
    OpcodeSpec { name: "ANIM", code: 42, tier: "all", disasm: "ANIM", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 333 },
    // [spec/render_spec.toml:339] opcode KEY (0x2B)
    OpcodeSpec { name: "KEY", code: 43, tier: "all", disasm: "KEY", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 339 },
    // [spec/render_spec.toml:345] opcode JMP (0x2C)
    OpcodeSpec { name: "JMP", code: 44, tier: "all", disasm: "JMP", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 345 },
    // [spec/render_spec.toml:351] opcode JZ (0x2D)
    OpcodeSpec { name: "JZ", code: 45, tier: "all", disasm: "JZ", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 351 },
    // [spec/render_spec.toml:357] opcode JNZ (0x2E)
    OpcodeSpec { name: "JNZ", code: 46, tier: "all", disasm: "JNZ", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 357 },
    // [spec/render_spec.toml:363] opcode FOR_BGN (0x2F)
    OpcodeSpec { name: "FOR_BGN", code: 47, tier: "all", disasm: "FOR_BGN", form: &["u8", "u8", "s16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 363 },
    // [spec/render_spec.toml:369] opcode FOR_ADV (0x30)
    OpcodeSpec { name: "FOR_ADV", code: 48, tier: "all", disasm: "FOR_ADV", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 369 },
    // [spec/render_spec.toml:375] opcode SPAWN (0x31)
    OpcodeSpec { name: "SPAWN", code: 49, tier: "c", disasm: "SPAWN", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 375 },
    // [spec/render_spec.toml:381] opcode KILL (0x32)
    OpcodeSpec { name: "KILL", code: 50, tier: "all", disasm: "KILL", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 381 },
    // [spec/render_spec.toml:387] opcode SFX (0x33)
    OpcodeSpec { name: "SFX", code: 51, tier: "all", disasm: "SFX", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 387 },
    // [spec/render_spec.toml:393] opcode MUSIC (0x34)
    OpcodeSpec { name: "MUSIC", code: 52, tier: "all", disasm: "MUSIC", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 393 },
    // [spec/render_spec.toml:399] opcode STOP_MUSIC (0x35)
    OpcodeSpec { name: "STOP_MUSIC", code: 53, tier: "all", disasm: "STOP_MUSIC", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 399 },
    // [spec/render_spec.toml:405] opcode GOTO (0x36)
    OpcodeSpec { name: "GOTO", code: 54, tier: "all", disasm: "GOTO", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 405 },
    // [spec/render_spec.toml:411] opcode DRAW (0x37)
    OpcodeSpec { name: "DRAW", code: 55, tier: "all", disasm: "DRAW", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 411 },
    // [spec/render_spec.toml:417] opcode DRAW_TEXT (0x38)
    OpcodeSpec { name: "DRAW_TEXT", code: 56, tier: "all", disasm: "DRAW_TEXT", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 417 },
    // [spec/render_spec.toml:423] opcode DRAW_NUM (0x39)
    OpcodeSpec { name: "DRAW_NUM", code: 57, tier: "all", disasm: "DRAW_NUM", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 423 },
    // [spec/render_spec.toml:429] opcode CALL_TBL (0x3A)
    OpcodeSpec { name: "CALL_TBL", code: 58, tier: "c", disasm: "CALL_TBL", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 429 },
    // [spec/render_spec.toml:435] opcode COUNT (0x3B)
    OpcodeSpec { name: "COUNT", code: 59, tier: "all", disasm: "COUNT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 435 },
    // [spec/render_spec.toml:441] opcode RET (0x3C)
    OpcodeSpec { name: "RET", code: 60, tier: "all", disasm: "RET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 441 },
    // [spec/render_spec.toml:447] opcode CALL_FN (0x3D)
    OpcodeSpec { name: "CALL_FN", code: 61, tier: "all", disasm: "CALL_FN", form: &["u16", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 447 },
    // [spec/render_spec.toml:453] opcode I2F (0x3E)
    OpcodeSpec { name: "I2F", code: 62, tier: "all", disasm: "I2F", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 453 },
    // [spec/render_spec.toml:459] opcode F2I (0x3F)
    OpcodeSpec { name: "F2I", code: 63, tier: "all", disasm: "F2I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 459 },
    // [spec/render_spec.toml:465] opcode SHAKE (0x40)
    OpcodeSpec { name: "SHAKE", code: 64, tier: "all", disasm: "SHAKE", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 465 },
    // [spec/render_spec.toml:471] opcode CAMERA (0x41)
    OpcodeSpec { name: "CAMERA", code: 65, tier: "all", disasm: "CAMERA", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 471 },
    // [spec/render_spec.toml:477] opcode MUSIC_VOL (0x42)
    OpcodeSpec { name: "MUSIC_VOL", code: 66, tier: "all", disasm: "MUSIC_VOL", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 477 },
    // [spec/render_spec.toml:483] opcode SAVE (0x43)
    OpcodeSpec { name: "SAVE", code: 67, tier: "all", disasm: "SAVE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 483 },
    // [spec/render_spec.toml:489] opcode SAVED (0x44)
    OpcodeSpec { name: "SAVED", code: 68, tier: "all", disasm: "SAVED", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 489 },
    // [spec/render_spec.toml:495] opcode DIST (0x45)
    OpcodeSpec { name: "DIST", code: 69, tier: "all", disasm: "DIST", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 495 },
    // [spec/render_spec.toml:501] opcode ATAN2 (0x46)
    OpcodeSpec { name: "ATAN2", code: 70, tier: "all", disasm: "ATAN2", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 501 },
    // [spec/render_spec.toml:507] opcode CAM_X (0x47)
    OpcodeSpec { name: "CAM_X", code: 71, tier: "all", disasm: "CAM_X", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 507 },
    // [spec/render_spec.toml:513] opcode CAM_Y (0x48)
    OpcodeSpec { name: "CAM_Y", code: 72, tier: "all", disasm: "CAM_Y", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 513 },
    // [spec/render_spec.toml:519] opcode SWEPT (0x49)
    OpcodeSpec { name: "SWEPT", code: 73, tier: "c", disasm: "SWEPT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 519 },
    // [spec/render_spec.toml:525] opcode COLLIDE_MASK (0x4A)
    OpcodeSpec { name: "COLLIDE_MASK", code: 74, tier: "bridge", disasm: "COLLIDE_MASK", form: &["u8", "pool_u16", "pool_u16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 525 },
    // [spec/render_spec.toml:531] opcode FOR_MASK_BGN (0x4B)
    OpcodeSpec { name: "FOR_MASK_BGN", code: 75, tier: "all", disasm: "FOR_MASK_BGN", form: &["u8", "u8", "s16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 531 },
    // [spec/render_spec.toml:537] opcode FOR_MASK_ADV (0x4C)
    OpcodeSpec { name: "FOR_MASK_ADV", code: 76, tier: "all", disasm: "FOR_MASK_ADV", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 537 },
    // [spec/render_spec.toml:543] opcode FSM_NEXT (0x4D)
    OpcodeSpec { name: "FSM_NEXT", code: 77, tier: "all", disasm: "FSM_NEXT", form: &["u16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 543 },
    // [spec/render_spec.toml:549] opcode SEL (0x4E)
    OpcodeSpec { name: "SEL", code: 78, tier: "all", disasm: "SEL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 549 },
    // [spec/render_spec.toml:555] opcode LD_GARR (0x4F)
    OpcodeSpec { name: "LD_GARR", code: 79, tier: "all", disasm: "LD_GARR", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 555 },
    // [spec/render_spec.toml:561] opcode ST_GARR (0x50)
    OpcodeSpec { name: "ST_GARR", code: 80, tier: "all", disasm: "ST_GARR", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 561 },
    // [spec/render_spec.toml:567] opcode LD_EARR (0x51)
    OpcodeSpec { name: "LD_EARR", code: 81, tier: "all", disasm: "LD_EARR", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 567 },
    // [spec/render_spec.toml:573] opcode ST_EARR (0x52)
    OpcodeSpec { name: "ST_EARR", code: 82, tier: "all", disasm: "ST_EARR", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 573 },
    // [spec/render_spec.toml:579] opcode DUP (0x53)
    OpcodeSpec { name: "DUP", code: 83, tier: "all", disasm: "DUP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 579 },
    // [spec/render_spec.toml:585] opcode CAM3 (0x54)
    OpcodeSpec { name: "CAM3", code: 84, tier: "bridge", disasm: "CAM3", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 585 },
    // [spec/render_spec.toml:591] opcode PROJ3 (0x55)
    OpcodeSpec { name: "PROJ3", code: 85, tier: "all", disasm: "PROJ3", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 591 },
    // [spec/render_spec.toml:597] opcode PROJ_X (0x56)
    OpcodeSpec { name: "PROJ_X", code: 86, tier: "llvm", disasm: "PROJ_X", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 597 },
    // [spec/render_spec.toml:603] opcode PROJ_Y (0x57)
    OpcodeSpec { name: "PROJ_Y", code: 87, tier: "llvm", disasm: "PROJ_Y", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 603 },
    // [spec/render_spec.toml:609] opcode PROJ_OK (0x58)
    OpcodeSpec { name: "PROJ_OK", code: 88, tier: "llvm", disasm: "PROJ_OK", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 609 },
    // [spec/render_spec.toml:615] opcode DRAW3D (0x59)
    OpcodeSpec { name: "DRAW3D", code: 89, tier: "bridge", disasm: "DRAW3D", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 615 },
    // [spec/render_spec.toml:621] opcode QUAT_AA (0x5A)
    OpcodeSpec { name: "QUAT_AA", code: 90, tier: "all", disasm: "QUAT_AA", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 621 },
    // [spec/render_spec.toml:627] opcode Q_MUL (0x5B)
    OpcodeSpec { name: "Q_MUL", code: 91, tier: "all", disasm: "Q_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 627 },
    // [spec/render_spec.toml:633] opcode M4_QT (0x5C)
    OpcodeSpec { name: "M4_QT", code: 92, tier: "all", disasm: "M4_QT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 633 },
    // [spec/render_spec.toml:639] opcode M4_MUL (0x5D)
    OpcodeSpec { name: "M4_MUL", code: 93, tier: "all", disasm: "M4_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 639 },
    // [spec/render_spec.toml:645] opcode SKIN3 (0x5E)
    OpcodeSpec { name: "SKIN3", code: 94, tier: "all", disasm: "SKIN3", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 645 },
    // [spec/render_spec.toml:651] opcode DRAW3DI (0x5F)
    OpcodeSpec { name: "DRAW3DI", code: 95, tier: "bridge", disasm: "DRAW3DI", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 651 },
    // [spec/render_spec.toml:657] opcode RET_V (0x60)
    OpcodeSpec { name: "RET_V", code: 96, tier: "all", disasm: "RET_V", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 657 },
    // [spec/render_spec.toml:663] opcode RET_GET (0x61)
    OpcodeSpec { name: "RET_GET", code: 97, tier: "all", disasm: "RET_GET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 663 },
    // [spec/render_spec.toml:669] opcode ITER_POP (0x62)
    OpcodeSpec { name: "ITER_POP", code: 98, tier: "all", disasm: "ITER_POP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 669 },
    // [spec/render_spec.toml:675] opcode KEY_EDGE (0x63)
    OpcodeSpec { name: "KEY_EDGE", code: 99, tier: "all", disasm: "KEY_EDGE", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 675 },
    // [spec/render_spec.toml:681] opcode DIST_NEAR (0x64)
    OpcodeSpec { name: "DIST_NEAR", code: 100, tier: "bridge", disasm: "DIST_NEAR", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 681 },
    // [spec/render_spec.toml:687] opcode M4_LOOK (0x65)
    OpcodeSpec { name: "M4_LOOK", code: 101, tier: "all", disasm: "M4_LOOK", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 687 },
    // [spec/render_spec.toml:693] opcode F32_ADD (0x66)
    OpcodeSpec { name: "F32_ADD", code: 102, tier: "all", disasm: "F32_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 693 },
    // [spec/render_spec.toml:699] opcode F32_SUB (0x67)
    OpcodeSpec { name: "F32_SUB", code: 103, tier: "all", disasm: "F32_SUB", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 699 },
    // [spec/render_spec.toml:705] opcode F32_MUL (0x68)
    OpcodeSpec { name: "F32_MUL", code: 104, tier: "all", disasm: "F32_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 705 },
    // [spec/render_spec.toml:711] opcode F32_DIV (0x69)
    OpcodeSpec { name: "F32_DIV", code: 105, tier: "all", disasm: "F32_DIV", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 711 },
    // [spec/render_spec.toml:717] opcode F32_SQRT (0x6A)
    OpcodeSpec { name: "F32_SQRT", code: 106, tier: "all", disasm: "F32_SQRT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 717 },
    // [spec/render_spec.toml:723] opcode F32_EQ (0x6B)
    OpcodeSpec { name: "F32_EQ", code: 107, tier: "all", disasm: "F32_EQ", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 723 },
    // [spec/render_spec.toml:729] opcode F32_NE (0x6C)
    OpcodeSpec { name: "F32_NE", code: 108, tier: "all", disasm: "F32_NE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 729 },
    // [spec/render_spec.toml:735] opcode F32_LT (0x6D)
    OpcodeSpec { name: "F32_LT", code: 109, tier: "all", disasm: "F32_LT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 735 },
    // [spec/render_spec.toml:741] opcode F32_GT (0x6E)
    OpcodeSpec { name: "F32_GT", code: 110, tier: "all", disasm: "F32_GT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 741 },
    // [spec/render_spec.toml:747] opcode F32_LE (0x6F)
    OpcodeSpec { name: "F32_LE", code: 111, tier: "all", disasm: "F32_LE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 747 },
    // [spec/render_spec.toml:753] opcode F32_GE (0x70)
    OpcodeSpec { name: "F32_GE", code: 112, tier: "all", disasm: "F32_GE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 753 },
    // [spec/render_spec.toml:759] opcode I2F32 (0x71)
    OpcodeSpec { name: "I2F32", code: 113, tier: "all", disasm: "I2F32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 759 },
    // [spec/render_spec.toml:765] opcode F322I (0x72)
    OpcodeSpec { name: "F322I", code: 114, tier: "all", disasm: "F322I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 765 },
    // [spec/render_spec.toml:771] opcode FIX2F32 (0x73)
    OpcodeSpec { name: "FIX2F32", code: 115, tier: "all", disasm: "FIX2F32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 771 },
    // [spec/render_spec.toml:777] opcode F322FIX (0x74)
    OpcodeSpec { name: "F322FIX", code: 116, tier: "all", disasm: "F322FIX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 777 },
    // [spec/render_spec.toml:791] opcode FMA_F32 (0xE6)
    OpcodeSpec { name: "FMA_F32", code: 230, tier: "all", disasm: "FMA_F32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 791 },
    // [spec/render_spec.toml:804] opcode ROTOR_MUL (0xE7)
    OpcodeSpec { name: "ROTOR_MUL", code: 231, tier: "all", disasm: "ROTOR_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 804 },
    // [spec/render_spec.toml:810] opcode ROTOR_PT (0xE8)
    OpcodeSpec { name: "ROTOR_PT", code: 232, tier: "all", disasm: "ROTOR_PT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 810 },
    // [spec/render_spec.toml:816] opcode ROTOR_NRM (0xE9)
    OpcodeSpec { name: "ROTOR_NRM", code: 233, tier: "all", disasm: "ROTOR_NRM", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 816 },
    // [spec/render_spec.toml:822] opcode PL_PUSH (0x76)
    OpcodeSpec { name: "PL_PUSH", code: 118, tier: "all", disasm: "PL_PUSH", form: &["u8", "u8", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 822 },
    // [spec/render_spec.toml:828] opcode PL_REM (0x77)
    OpcodeSpec { name: "PL_REM", code: 119, tier: "all", disasm: "PL_REM", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 828 },
    // [spec/render_spec.toml:834] opcode PL_LEN (0x78)
    OpcodeSpec { name: "PL_LEN", code: 120, tier: "all", disasm: "PL_LEN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 834 },
    // [spec/render_spec.toml:840] opcode PL_LD (0x79)
    OpcodeSpec { name: "PL_LD", code: 121, tier: "all", disasm: "PL_LD", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 840 },
    // [spec/render_spec.toml:846] opcode PL_ST (0x7A)
    OpcodeSpec { name: "PL_ST", code: 122, tier: "all", disasm: "PL_ST", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 846 },
    // [spec/render_spec.toml:852] opcode PL_FOR_BGN (0x7B)
    OpcodeSpec { name: "PL_FOR_BGN", code: 123, tier: "all", disasm: "PL_FOR_BGN", form: &["u8", "u8", "s16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 852 },
    // [spec/render_spec.toml:858] opcode PL_FOR_ADV (0x7C)
    OpcodeSpec { name: "PL_FOR_ADV", code: 124, tier: "all", disasm: "PL_FOR_ADV", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 858 },
    // [spec/render_spec.toml:864] opcode AGG (0x7D)
    OpcodeSpec { name: "AGG", code: 125, tier: "c", disasm: "AGG", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 864 },
    // [spec/render_spec.toml:870] opcode TEX_SET (0x7E)
    OpcodeSpec { name: "TEX_SET", code: 126, tier: "all", disasm: "TEX_SET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 870 },
    // [spec/render_spec.toml:885] opcode PSORT (0x7F)
    OpcodeSpec { name: "PSORT", code: 127, tier: "all", disasm: "PSORT", form: &["u8", "u16", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 885 },
    // [spec/render_spec.toml:891] opcode M_PUT (0x80)
    OpcodeSpec { name: "M_PUT", code: 128, tier: "all", disasm: "M_PUT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 891 },
    // [spec/render_spec.toml:897] opcode M_GET (0x81)
    OpcodeSpec { name: "M_GET", code: 129, tier: "all", disasm: "M_GET", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 897 },
    // [spec/render_spec.toml:903] opcode M_DEL (0x82)
    OpcodeSpec { name: "M_DEL", code: 130, tier: "all", disasm: "M_DEL", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 903 },
    // [spec/render_spec.toml:909] opcode M_LEN (0x83)
    OpcodeSpec { name: "M_LEN", code: 131, tier: "all", disasm: "M_LEN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 909 },
    // [spec/render_spec.toml:915] opcode RAY (0x84)
    OpcodeSpec { name: "RAY", code: 132, tier: "all", disasm: "RAY", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 915 },
    // [spec/render_spec.toml:921] opcode RAY_X (0x85)
    OpcodeSpec { name: "RAY_X", code: 133, tier: "all", disasm: "RAY_X", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 921 },
    // [spec/render_spec.toml:927] opcode RAY_Y (0x86)
    OpcodeSpec { name: "RAY_Y", code: 134, tier: "all", disasm: "RAY_Y", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 927 },
    // [spec/render_spec.toml:933] opcode ASTAR (0x87)
    OpcodeSpec { name: "ASTAR", code: 135, tier: "bridge", disasm: "ASTAR", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 933 },
    // [spec/render_spec.toml:939] opcode FRAME (0x88)
    OpcodeSpec { name: "FRAME", code: 136, tier: "all", disasm: "FRAME", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 939 },
    // [spec/render_spec.toml:945] opcode DRAW_NUMZ (0x89)
    OpcodeSpec { name: "DRAW_NUMZ", code: 137, tier: "all", disasm: "DRAW_NUMZ", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 945 },
    // [spec/render_spec.toml:951] opcode NOISE1 (0x8A)
    OpcodeSpec { name: "NOISE1", code: 138, tier: "all", disasm: "NOISE1", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 951 },
    // [spec/render_spec.toml:957] opcode NOISE2 (0x8B)
    OpcodeSpec { name: "NOISE2", code: 139, tier: "all", disasm: "NOISE2", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 957 },
    // [spec/render_spec.toml:963] opcode M_NEXT (0x8C)
    OpcodeSpec { name: "M_NEXT", code: 140, tier: "all", disasm: "M_NEXT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 963 },
    // [spec/render_spec.toml:969] opcode M_NEXT_V (0x8D)
    OpcodeSpec { name: "M_NEXT_V", code: 141, tier: "all", disasm: "M_NEXT_V", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 969 },
    // [spec/render_spec.toml:975] opcode M_NEXT_C (0x8E)
    OpcodeSpec { name: "M_NEXT_C", code: 142, tier: "all", disasm: "M_NEXT_C", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 975 },
    // [spec/render_spec.toml:981] opcode QPUSH (0x8F)
    OpcodeSpec { name: "QPUSH", code: 143, tier: "all", disasm: "QPUSH", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 981 },
    // [spec/render_spec.toml:987] opcode QPOP (0x90)
    OpcodeSpec { name: "QPOP", code: 144, tier: "all", disasm: "QPOP", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 987 },
    // [spec/render_spec.toml:993] opcode QLEN (0x91)
    OpcodeSpec { name: "QLEN", code: 145, tier: "all", disasm: "QLEN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 993 },
    // [spec/render_spec.toml:999] opcode SPUSH (0x92)
    OpcodeSpec { name: "SPUSH", code: 146, tier: "all", disasm: "SPUSH", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 999 },
    // [spec/render_spec.toml:1005] opcode SPOP (0x93)
    OpcodeSpec { name: "SPOP", code: 147, tier: "all", disasm: "SPOP", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1005 },
    // [spec/render_spec.toml:1011] opcode SLEN (0x94)
    OpcodeSpec { name: "SLEN", code: 148, tier: "all", disasm: "SLEN", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1011 },
    // [spec/render_spec.toml:1017] opcode SPEEK (0x95)
    OpcodeSpec { name: "SPEEK", code: 149, tier: "all", disasm: "SPEEK", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1017 },
    // [spec/render_spec.toml:1023] opcode AFILL (0x96)
    OpcodeSpec { name: "AFILL", code: 150, tier: "all", disasm: "AFILL", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1023 },
    // [spec/render_spec.toml:1029] opcode ACOPY (0x97)
    OpcodeSpec { name: "ACOPY", code: 151, tier: "all", disasm: "ACOPY", form: &["u8", "u8", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1029 },
    // [spec/render_spec.toml:1035] opcode ASHUF (0x98)
    OpcodeSpec { name: "ASHUF", code: 152, tier: "all", disasm: "ASHUF", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1035 },
    // [spec/render_spec.toml:1041] opcode AFIND (0x99)
    OpcodeSpec { name: "AFIND", code: 153, tier: "all", disasm: "AFIND", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1041 },
    // [spec/render_spec.toml:1047] opcode ACOUNT (0x9A)
    OpcodeSpec { name: "ACOUNT", code: 154, tier: "all", disasm: "ACOUNT", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1047 },
    // [spec/render_spec.toml:1053] opcode F64_ADD (0xA0)
    OpcodeSpec { name: "F64_ADD", code: 160, tier: "all", disasm: "F64_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1053 },
    // [spec/render_spec.toml:1059] opcode F64_SUB (0xA1)
    OpcodeSpec { name: "F64_SUB", code: 161, tier: "all", disasm: "F64_SUB", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1059 },
    // [spec/render_spec.toml:1065] opcode F64_MUL (0xA2)
    OpcodeSpec { name: "F64_MUL", code: 162, tier: "all", disasm: "F64_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1065 },
    // [spec/render_spec.toml:1071] opcode F64_DIV (0xA3)
    OpcodeSpec { name: "F64_DIV", code: 163, tier: "all", disasm: "F64_DIV", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1071 },
    // [spec/render_spec.toml:1077] opcode F64_SQRT (0xA4)
    OpcodeSpec { name: "F64_SQRT", code: 164, tier: "all", disasm: "F64_SQRT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1077 },
    // [spec/render_spec.toml:1083] opcode F64_EQ (0xA5)
    OpcodeSpec { name: "F64_EQ", code: 165, tier: "all", disasm: "F64_EQ", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1083 },
    // [spec/render_spec.toml:1089] opcode F64_NE (0xA6)
    OpcodeSpec { name: "F64_NE", code: 166, tier: "all", disasm: "F64_NE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1089 },
    // [spec/render_spec.toml:1095] opcode F64_LT (0xA7)
    OpcodeSpec { name: "F64_LT", code: 167, tier: "all", disasm: "F64_LT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1095 },
    // [spec/render_spec.toml:1101] opcode F64_GT (0xA8)
    OpcodeSpec { name: "F64_GT", code: 168, tier: "all", disasm: "F64_GT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1101 },
    // [spec/render_spec.toml:1107] opcode F64_LE (0xA9)
    OpcodeSpec { name: "F64_LE", code: 169, tier: "all", disasm: "F64_LE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1107 },
    // [spec/render_spec.toml:1113] opcode F64_GE (0xAA)
    OpcodeSpec { name: "F64_GE", code: 170, tier: "all", disasm: "F64_GE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1113 },
    // [spec/render_spec.toml:1119] opcode I2F64 (0xAB)
    OpcodeSpec { name: "I2F64", code: 171, tier: "all", disasm: "I2F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1119 },
    // [spec/render_spec.toml:1125] opcode F642I (0xAC)
    OpcodeSpec { name: "F642I", code: 172, tier: "all", disasm: "F642I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1125 },
    // [spec/render_spec.toml:1131] opcode FIX2F64 (0xAD)
    OpcodeSpec { name: "FIX2F64", code: 173, tier: "all", disasm: "FIX2F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1131 },
    // [spec/render_spec.toml:1137] opcode F642FIX (0xAE)
    OpcodeSpec { name: "F642FIX", code: 174, tier: "all", disasm: "F642FIX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1137 },
    // [spec/render_spec.toml:1143] opcode F322F64 (0xAF)
    OpcodeSpec { name: "F322F64", code: 175, tier: "all", disasm: "F322F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1143 },
    // [spec/render_spec.toml:1149] opcode F642F32 (0xB0)
    OpcodeSpec { name: "F642F32", code: 176, tier: "all", disasm: "F642F32", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1149 },
    // [spec/render_spec.toml:1155] opcode VEC4F_ADD (0xB1)
    OpcodeSpec { name: "VEC4F_ADD", code: 177, tier: "all", disasm: "VEC4F_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1155 },
    // [spec/render_spec.toml:1161] opcode VEC4F_SUB (0xB2)
    OpcodeSpec { name: "VEC4F_SUB", code: 178, tier: "all", disasm: "VEC4F_SUB", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1161 },
    // [spec/render_spec.toml:1167] opcode VEC4F_MUL (0xB3)
    OpcodeSpec { name: "VEC4F_MUL", code: 179, tier: "all", disasm: "VEC4F_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1167 },
    // [spec/render_spec.toml:1173] opcode VEC4F_DOT (0xB4)
    OpcodeSpec { name: "VEC4F_DOT", code: 180, tier: "all", disasm: "VEC4F_DOT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1173 },
    // [spec/render_spec.toml:1179] opcode VEC4U_ADD (0xB5)
    OpcodeSpec { name: "VEC4U_ADD", code: 181, tier: "all", disasm: "VEC4U_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1179 },
    // [spec/render_spec.toml:1185] opcode VEC4U_PACK (0xB6)
    OpcodeSpec { name: "VEC4U_PACK", code: 182, tier: "all", disasm: "VEC4U_PACK", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1185 },
    // [spec/render_spec.toml:1191] opcode VEC4U_UNPACK (0xB7)
    OpcodeSpec { name: "VEC4U_UNPACK", code: 183, tier: "all", disasm: "VEC4U_UNPACK", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1191 },
    // [spec/render_spec.toml:1197] opcode TRY (0xB8)
    OpcodeSpec { name: "TRY", code: 184, tier: "bridge", disasm: "TRY", form: &["s16", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1197 },
    // [spec/render_spec.toml:1203] opcode TRY_END (0xB9)
    OpcodeSpec { name: "TRY_END", code: 185, tier: "bridge", disasm: "TRY_END", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1203 },
    // [spec/render_spec.toml:1209] opcode THROW (0xBA)
    OpcodeSpec { name: "THROW", code: 186, tier: "bridge", disasm: "THROW", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1209 },
    // [spec/render_spec.toml:1215] opcode DROP (0xBB)
    OpcodeSpec { name: "DROP", code: 187, tier: "llvm", disasm: "DROP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1215 },
    // [spec/render_spec.toml:1221] opcode PL_LD64 (0xBC)
    OpcodeSpec { name: "PL_LD64", code: 188, tier: "all", disasm: "PL_LD64", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1221 },
    // [spec/render_spec.toml:1227] opcode PL_ST64 (0xBD)
    OpcodeSpec { name: "PL_ST64", code: 189, tier: "all", disasm: "PL_ST64", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1227 },
    // [spec/render_spec.toml:1233] opcode SEL_W (0xBE)
    OpcodeSpec { name: "SEL_W", code: 190, tier: "all", disasm: "SEL_W", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1233 },
    // [spec/render_spec.toml:1239] opcode VEC4F_DIV (0xBF)
    OpcodeSpec { name: "VEC4F_DIV", code: 191, tier: "all", disasm: "VEC4F_DIV", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1239 },
    // [spec/render_spec.toml:1245] opcode PL_LD4 (0xC0)
    OpcodeSpec { name: "PL_LD4", code: 192, tier: "all", disasm: "PL_LD4", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1245 },
    // [spec/render_spec.toml:1251] opcode PL_ST4 (0xC1)
    OpcodeSpec { name: "PL_ST4", code: 193, tier: "all", disasm: "PL_ST4", form: &["u8", "u16", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1251 },
    // [spec/render_spec.toml:1257] opcode SPATSCAN (0xC2)
    OpcodeSpec { name: "SPATSCAN", code: 194, tier: "c", disasm: "SPATSCAN", form: &["u8", "u8", "u16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1257 },
    // [spec/render_spec.toml:1263] opcode AREAD (0xC3)
    OpcodeSpec { name: "AREAD", code: 195, tier: "c", disasm: "AREAD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1263 },
    // [spec/render_spec.toml:1269] opcode SPATSCAN_MERGED (0xC4)
    OpcodeSpec { name: "SPATSCAN_MERGED", code: 196, tier: "bridge", disasm: "SPATSCAN_MERGED", form: &["u8", "u8", "u16"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1269 },
    // [spec/render_spec.toml:1275] opcode DRAW3DIT (0xC5)
    OpcodeSpec { name: "DRAW3DIT", code: 197, tier: "bridge", disasm: "DRAW3DIT", form: &["u8", "u8", "u8"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1275 },
    // [spec/render_spec.toml:1281] opcode I64_ADD (0xC6)
    OpcodeSpec { name: "I64_ADD", code: 198, tier: "all", disasm: "I64_ADD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1281 },
    // [spec/render_spec.toml:1287] opcode I64_SUB (0xC7)
    OpcodeSpec { name: "I64_SUB", code: 199, tier: "all", disasm: "I64_SUB", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1287 },
    // [spec/render_spec.toml:1293] opcode I64_MUL (0xC8)
    OpcodeSpec { name: "I64_MUL", code: 200, tier: "all", disasm: "I64_MUL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1293 },
    // [spec/render_spec.toml:1299] opcode I64_DIV_S (0xC9)
    OpcodeSpec { name: "I64_DIV_S", code: 201, tier: "all", disasm: "I64_DIV_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1299 },
    // [spec/render_spec.toml:1305] opcode I64_DIV_U (0xCA)
    OpcodeSpec { name: "I64_DIV_U", code: 202, tier: "all", disasm: "I64_DIV_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1305 },
    // [spec/render_spec.toml:1311] opcode I64_MOD_S (0xCB)
    OpcodeSpec { name: "I64_MOD_S", code: 203, tier: "all", disasm: "I64_MOD_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1311 },
    // [spec/render_spec.toml:1317] opcode I64_MOD_U (0xCC)
    OpcodeSpec { name: "I64_MOD_U", code: 204, tier: "all", disasm: "I64_MOD_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1317 },
    // [spec/render_spec.toml:1323] opcode I64_NEG (0xCD)
    OpcodeSpec { name: "I64_NEG", code: 205, tier: "all", disasm: "I64_NEG", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1323 },
    // [spec/render_spec.toml:1329] opcode I64_SHL (0xCE)
    OpcodeSpec { name: "I64_SHL", code: 206, tier: "all", disasm: "I64_SHL", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1329 },
    // [spec/render_spec.toml:1335] opcode I64_SHR_S (0xCF)
    OpcodeSpec { name: "I64_SHR_S", code: 207, tier: "all", disasm: "I64_SHR_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1335 },
    // [spec/render_spec.toml:1341] opcode I64_SHR_U (0xD0)
    OpcodeSpec { name: "I64_SHR_U", code: 208, tier: "all", disasm: "I64_SHR_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1341 },
    // [spec/render_spec.toml:1347] opcode I64_AND (0xD1)
    OpcodeSpec { name: "I64_AND", code: 209, tier: "all", disasm: "I64_AND", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1347 },
    // [spec/render_spec.toml:1353] opcode I64_OR (0xD2)
    OpcodeSpec { name: "I64_OR", code: 210, tier: "all", disasm: "I64_OR", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1353 },
    // [spec/render_spec.toml:1359] opcode I64_XOR (0xD3)
    OpcodeSpec { name: "I64_XOR", code: 211, tier: "all", disasm: "I64_XOR", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1359 },
    // [spec/render_spec.toml:1365] opcode I64_EQ (0xD4)
    OpcodeSpec { name: "I64_EQ", code: 212, tier: "all", disasm: "I64_EQ", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1365 },
    // [spec/render_spec.toml:1371] opcode I64_NE (0xD5)
    OpcodeSpec { name: "I64_NE", code: 213, tier: "all", disasm: "I64_NE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1371 },
    // [spec/render_spec.toml:1377] opcode I64_LT_S (0xD6)
    OpcodeSpec { name: "I64_LT_S", code: 214, tier: "all", disasm: "I64_LT_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1377 },
    // [spec/render_spec.toml:1383] opcode I64_LT_U (0xD7)
    OpcodeSpec { name: "I64_LT_U", code: 215, tier: "all", disasm: "I64_LT_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1383 },
    // [spec/render_spec.toml:1389] opcode I64_GT_S (0xD8)
    OpcodeSpec { name: "I64_GT_S", code: 216, tier: "all", disasm: "I64_GT_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1389 },
    // [spec/render_spec.toml:1395] opcode I64_GT_U (0xD9)
    OpcodeSpec { name: "I64_GT_U", code: 217, tier: "all", disasm: "I64_GT_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1395 },
    // [spec/render_spec.toml:1401] opcode I64_LE_S (0xDA)
    OpcodeSpec { name: "I64_LE_S", code: 218, tier: "all", disasm: "I64_LE_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1401 },
    // [spec/render_spec.toml:1407] opcode I64_LE_U (0xDB)
    OpcodeSpec { name: "I64_LE_U", code: 219, tier: "all", disasm: "I64_LE_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1407 },
    // [spec/render_spec.toml:1413] opcode I64_GE_S (0xDC)
    OpcodeSpec { name: "I64_GE_S", code: 220, tier: "all", disasm: "I64_GE_S", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1413 },
    // [spec/render_spec.toml:1419] opcode I64_GE_U (0xDD)
    OpcodeSpec { name: "I64_GE_U", code: 221, tier: "all", disasm: "I64_GE_U", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1419 },
    // [spec/render_spec.toml:1425] opcode I2I64 (0xDE)
    OpcodeSpec { name: "I2I64", code: 222, tier: "all", disasm: "I2I64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1425 },
    // [spec/render_spec.toml:1431] opcode I642I (0xDF)
    OpcodeSpec { name: "I642I", code: 223, tier: "all", disasm: "I642I", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1431 },
    // [spec/render_spec.toml:1437] opcode U2I64 (0xE0)
    OpcodeSpec { name: "U2I64", code: 224, tier: "all", disasm: "U2I64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1437 },
    // [spec/render_spec.toml:1443] opcode F642I64 (0xE1)
    OpcodeSpec { name: "F642I64", code: 225, tier: "all", disasm: "F642I64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1443 },
    // [spec/render_spec.toml:1449] opcode I642F64 (0xE2)
    OpcodeSpec { name: "I642F64", code: 226, tier: "all", disasm: "I642F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1449 },
    // [spec/render_spec.toml:1455] opcode U642F64 (0xE3)
    OpcodeSpec { name: "U642F64", code: 227, tier: "all", disasm: "U642F64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1455 },
    // [spec/render_spec.toml:1461] opcode F642U64 (0xE4)
    OpcodeSpec { name: "F642U64", code: 228, tier: "all", disasm: "F642U64", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1461 },
    // [spec/render_spec.toml:1467] opcode DRAWQ (0xE5)
    OpcodeSpec { name: "DRAWQ", code: 229, tier: "all", disasm: "DRAWQ", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 18, stack_pop: &["x: fixed", "y: fixed", "z: fixed", "r: fixed", "tok: fixed", "rgba: int"], stack_push: &[], aot_strategy: "bridge_leaf", zig_handler: "drawq_plane.append", spec_line: 1467 },
    // [spec/render_spec.toml:1488] opcode PHYS_RESET (0xEA)
    OpcodeSpec { name: "PHYS_RESET", code: 234, tier: "all", disasm: "PHYS_RESET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1488 },
    // [spec/render_spec.toml:1494] opcode PHYS_ADD_BOX (0xEB)
    OpcodeSpec { name: "PHYS_ADD_BOX", code: 235, tier: "all", disasm: "PHYS_ADD_BOX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1494 },
    // [spec/render_spec.toml:1500] opcode PHYS_ADD_SPHERE (0xEC)
    OpcodeSpec { name: "PHYS_ADD_SPHERE", code: 236, tier: "all", disasm: "PHYS_ADD_SPHERE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1500 },
    // [spec/render_spec.toml:1506] opcode PHYS_ADD_CAPSULE (0xED)
    OpcodeSpec { name: "PHYS_ADD_CAPSULE", code: 237, tier: "all", disasm: "PHYS_ADD_CAPSULE", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1506 },
    // [spec/render_spec.toml:1512] opcode PHYS_OVERLAP (0xEE)
    OpcodeSpec { name: "PHYS_OVERLAP", code: 238, tier: "all", disasm: "PHYS_OVERLAP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1512 },
    // [spec/render_spec.toml:1518] opcode PHYS_RAY (0xEF)
    OpcodeSpec { name: "PHYS_RAY", code: 239, tier: "all", disasm: "PHYS_RAY", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1518 },
    // [spec/render_spec.toml:1524] opcode PHYS_HIT (0x9B)
    OpcodeSpec { name: "PHYS_HIT", code: 155, tier: "all", disasm: "PHYS_HIT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1524 },
    // [spec/render_spec.toml:1530] opcode PHYS_RAY_HIT (0x9C)
    OpcodeSpec { name: "PHYS_RAY_HIT", code: 156, tier: "all", disasm: "PHYS_RAY_HIT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1530 },
    // [spec/render_spec.toml:1536] opcode PHYS_STATUS (0x9D)
    OpcodeSpec { name: "PHYS_STATUS", code: 157, tier: "all", disasm: "PHYS_STATUS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1536 },
    // [spec/render_spec.toml:1555] opcode PHYS_GRAVITY (0x9E)
    OpcodeSpec { name: "PHYS_GRAVITY", code: 158, tier: "all", disasm: "PHYS_GRAVITY", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1555 },
    // [spec/render_spec.toml:1561] opcode PHYS_ADD_BODY (0x9F)
    OpcodeSpec { name: "PHYS_ADD_BODY", code: 159, tier: "all", disasm: "PHYS_ADD_BODY", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1561 },
    // [spec/render_spec.toml:1567] opcode PHYS_BODY (0x75)
    OpcodeSpec { name: "PHYS_BODY", code: 117, tier: "all", disasm: "PHYS_BODY", form: &["u8", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1567 },
    // [spec/render_spec.toml:1586] opcode STR_SET (0xF0)
    OpcodeSpec { name: "STR_SET", code: 240, tier: "all", disasm: "STR_SET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1586 },
    // [spec/render_spec.toml:1592] opcode STR_APPEND (0xF1)
    OpcodeSpec { name: "STR_APPEND", code: 241, tier: "all", disasm: "STR_APPEND", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1592 },
    // [spec/render_spec.toml:1598] opcode STR_CLEAR (0xF2)
    OpcodeSpec { name: "STR_CLEAR", code: 242, tier: "all", disasm: "STR_CLEAR", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1598 },
    // [spec/render_spec.toml:1604] opcode STR_INT (0xF3)
    OpcodeSpec { name: "STR_INT", code: 243, tier: "all", disasm: "STR_INT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1604 },
    // [spec/render_spec.toml:1624] opcode AUDIO_RESET (0xF4)
    OpcodeSpec { name: "AUDIO_RESET", code: 244, tier: "all", disasm: "AUDIO_RESET", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1624 },
    // [spec/render_spec.toml:1630] opcode AUDIO_LOAD (0xF5)
    OpcodeSpec { name: "AUDIO_LOAD", code: 245, tier: "all", disasm: "AUDIO_LOAD", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1630 },
    // [spec/render_spec.toml:1636] opcode AUDIO_PLAY (0xF6)
    OpcodeSpec { name: "AUDIO_PLAY", code: 246, tier: "all", disasm: "AUDIO_PLAY", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1636 },
    // [spec/render_spec.toml:1642] opcode AUDIO_STOP (0xF7)
    OpcodeSpec { name: "AUDIO_STOP", code: 247, tier: "all", disasm: "AUDIO_STOP", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1642 },
    // [spec/render_spec.toml:1648] opcode AUDIO_GAIN (0xF8)
    OpcodeSpec { name: "AUDIO_GAIN", code: 248, tier: "all", disasm: "AUDIO_GAIN", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1648 },
    // [spec/render_spec.toml:1654] opcode AUDIO_MIX (0xF9)
    OpcodeSpec { name: "AUDIO_MIX", code: 249, tier: "all", disasm: "AUDIO_MIX", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1654 },
    // [spec/render_spec.toml:1671] opcode AUDIO_PLAY_AT (0xFA)
    OpcodeSpec { name: "AUDIO_PLAY_AT", code: 250, tier: "all", disasm: "AUDIO_PLAY_AT", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1671 },
    // [spec/render_spec.toml:1677] opcode AUDIO_LISTENER (0xFB)
    OpcodeSpec { name: "AUDIO_LISTENER", code: 251, tier: "all", disasm: "AUDIO_LISTENER", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1677 },
    // [spec/render_spec.toml:1696] opcode LIGHT_RADIUS (0xFC)
    OpcodeSpec { name: "LIGHT_RADIUS", code: 252, tier: "all", disasm: "LIGHT_RADIUS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1696 },
    // [spec/render_spec.toml:1702] opcode SHADOW_PCSS (0xFD)
    OpcodeSpec { name: "SHADOW_PCSS", code: 253, tier: "all", disasm: "SHADOW_PCSS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1702 },
    // [spec/render_spec.toml:1712] opcode SHADOW_CASTERS (0xFE)
    OpcodeSpec { name: "SHADOW_CASTERS", code: 254, tier: "all", disasm: "SHADOW_CASTERS", form: &["none", "none", "none"], reserved: false, wire_min_ver: 0, stack_pop: &[], stack_push: &[], aot_strategy: "", zig_handler: "", spec_line: 1712 },
];

/// look up an opcode by its UPPER_SNAKE name
pub fn opcode(name: &str) -> Option<&'static OpcodeSpec> {
    OPCODES.iter().find(|o| o.name == name)
}
