//! LILA wasm32-freestanding entry: the WebAssembly ABI.
//! Build: zig build-exe src/wasm.zig -target wasm32-freestanding -fno-entry
//!        -rdynamic -O ReleaseSmall
//! Exports: memory + lila_init/lila_frame/lila_stream_ptr/lila_stream_count/
//!          lila_audio_fill/lila_version/lila_hot_swap
//! v6 additions (build-profile introspection + diagnostics):
//!          lila_mem_size/lila_cap_ent/lila_cap_verts/lila_cap_instr/
//!          lila_stream_dropped/lila_spawn_denied/lila_last_error
//! v7 additions (ABI 3 — additive): lila_sram_ptr/lila_sram_dirty/
//!          lila_cap_types/lila_world_w/lila_world_h
//! v23.7 part 3 additions (ABI 5 — additive): POOL ADDRESSING — the wasm
//!          tier mirrors the C host tier's pool surface (v20 ABI 4 had only
//!          count/cap/len there; the wasm tier had NONE): lila_pool_count/
//!          cap/len/fields/fwidth/fvt/fcol + checked cell read/write/addr.
//!          One shared validator (core.poolCellAddr) means every host tier
//!          addresses the exact byte the VM's PL_LD/ST family addresses.
//! v23.7 part 3b (still ABI 5, additive): SNAPSHOTS + SCREEN — the
//!          documented F5/F9 gap closes: lila_snapshot_size/save/load move
//!          whole-state LSA1 images through linear-memory buffers (the C
//!          host tier's exact contract), and lila_screen_w/h expose the
//!          loaded game's screen dims (world dims were already exported).
//! v36 additions (ABI 6 — additive): the framebuffer-knob surface
//!          lila_render_knobs/lila_set_render_knob (the C-ABI twins).
//! v37 additions (ABI 7 — additive): THE ATLAS + INSTANCE-FEED SURFACE —
//!          the C tier's v27 draw-list (count/instances/dropped/expand +
//!          the engine-provided scratch) and v29 texture-plane
//!          (install/rect/count/clear) exports plus the Path-B sprite
//!          manifest trio, so the WebGL2 editor can play the HOST role for
//!          atlas content: the wgpu host's boot flow (parse the forgepack,
//!          install rects through the engine's plane, render textured
//!          draws from the instance feed) replicated in the browser. Thin
//!          twins only — zero new engine behavior.
//! v74 additions (ABI 8 — additive): THE MOSAIC ANALYTIC FEED — the C
//!          tier's lila_mosaic_* surface (build/frame/tiles/bins + the
//!          row pointers + render_tile/trace/normal probes), thin twins
//!          over the same lila_mosaic.zig impls. The browser host sizes
//!          its CSR bins in its own linear-memory arena (the snapshot
//!          contract) and walks the near-to-far lists in a WebGL2 shader
//!          — the closed-form expression tree ports verbatim.

const std = @import("std");
const c = @import("core.zig");
const engine = @import("engine.zig");
const audio = @import("audio.zig");
const tt = @import("timetravel.zig");
const timeline = @import("timeline.zig");
const asset = @import("asset.zig"); // v24: the no-hash content plane (P24 plane split)
const texmap = @import("texmap.zig"); // v37: the sprite->atlas-rect host plane
const pak = @import("pak.zig"); // v49: the .lilapak plane (P26.1)
const drawlist = @import("drawlist.zig"); // v37: the P25 GPU instance feed
const mplane = @import("lila_mosaic.zig"); // v74: the MOSAIC analytic feed (ABI 8 twins)
const mosaic = @import("mosaic.zig"); // v74: the ABI-stable row types the twins serve
const present = @import("present.zig"); // E1: the present tail (the same frame the runner's --ppm writes)
const softshadow = @import("softshadow.zig"); // E1: the cart's PCSS/light-radius config

var blob_store: [1024 * 1024]u8 = undefined;
/// v37: one instance's expansion scratch (the engine-provided host buffer —
/// the blob_store convention: engine-owned statics with ptr exports, because
/// the wasm tier has no malloc for hosts to allocate from).
var expand_scratch: [c.MAX_SPR_VERTS * 14]u8 align(4) = undefined;

export fn lila_init(ptr: [*]const u8, len: u32) i32 {
    // F1: RAII FP lock (no-op on wasm — the spec has no FTZ/DAZ/rounding
    // control state; kept for shape parity with the native hosts).
    const fp_guard = @import("fpenv.zig").guard();
    defer fp_guard.restore();
    if (len == 0 or len > blob_store.len) return c.ERR_TOO_BIG;
    @memcpy(blob_store[0..len], ptr[0..len]);
    // fresh session: reset diagnostics telemetry
    c.stream_drop_total = 0;
    c.spawn_denied_total = 0;
    c.last_error = 0;
    mplane.reset(); // v74: new cartridge -> new analytic scene (the texmap rule)
    const rc = engine.init(blob_store[0..len]);
    if (rc == c.ERR_OK) {
        engine.rememberSchema();
        timeline.disable();
    }
    return rc;
}

export fn lila_hot_swap(ptr: [*]const u8, len: u32) i32 {
    if (len == 0 or len > blob_store.len) return c.ERR_TOO_BIG;
    @memcpy(blob_store[0..len], ptr[0..len]);
    mplane.reset(); // v74: the new cartridge's analytic scene is host-installed anew
    const preserved = engine.hotSwap(blob_store[0..len]);
    return if (preserved) 1 else 0;
}

export fn lila_frame() void {
    frameTick();
}

fn applyScrubDelta(delta: i32) void {
    if (delta == 0) return;
    const dir: i32 = if (delta > 0) 1 else -1;
    var left: i32 = if (delta < 0) -delta else delta;
    while (left > 0) : (left -= 1) {
        const cur: i32 = @intCast(timeline.view());
        const nxt = cur + dir;
        if (nxt < 0) break;
        if (timeline.scrubTo(@intCast(nxt)) < 0) break;
    }
}

fn stepOnce() bool {
    if (!timeline.isEnabled() or !timeline.isPaused()) return false;
    if (timeline.isReadOnly()) {
        timeline.restoreLive();
    } else {
        timeline.notePausedState();
    }
    engine.frame();
    timeline.captureFrame(c.rd32(c.ADDR_FRAME));
    return true;
}

fn frameTick() void {
    if (!timeline.isEnabled()) {
        engine.frame();
        return;
    }
    if (!timeline.isPaused()) {
        engine.frame();
        timeline.captureFrame(c.rd32(c.ADDR_FRAME));
        return;
    }
    // Paused. A step requested by the host or the app advances exactly one
    // real simulation frame; otherwise this is a presentation-only tick.
    if (timeline.takeStepRequest()) {
        _ = stepOnce();
        return;
    }
    if (timeline.isReadOnly()) {
        const d = timeline.takeScrubDelta();
        if (d != 0) applyScrubDelta(d);
        if (timeline.isReadOnly()) {
            engine.drawOnlyTick();
            return;
        }
    }
    engine.pausedTick();
    if (timeline.takeStepRequest()) {
        _ = stepOnce();
        return;
    }
    const d = timeline.takeScrubDelta();
    if (d != 0) applyScrubDelta(d);
    if (timeline.isPaused() and timeline.isReadOnly()) {
        engine.drawOnlyTick();
    } else if (timeline.isPaused()) {
        timeline.notePausedState();
    }
}

export fn lila_version() i32 {
    return 7; // v74: the mosaic analytic feed joins the tier (6 was the pack surface)
}

// ---------------- v7: SRAM persistence + world introspection ----------------

/// Linear address of the 256-byte SRAM block. Hosts copy saved bytes here
/// BEFORE calling lila_init (the engine's zeroing pass skips this range, so
/// saved values survive init, re-init, and hot-swap).
export fn lila_sram_ptr() i32 {
    return @intCast(c.ADDR_SRAM + @intFromPtr(&c.mem));
}

/// Returns 1 if any save() happened since the last call, and clears the
/// flag — hosts poll this each frame and persist only on change.
export fn lila_sram_dirty() i32 {
    if (c.sram_dirty != 0) {
        c.sram_dirty = 0;
        return 1;
    }
    return 0;
}

/// Entity types this build supports (profile knob max_types).
export fn lila_cap_types() i32 {
    return @intCast(c.MAX_TYPES);
}

/// The loaded game's simulation bounds (world; == screen when undeclared).
export fn lila_world_w() i32 {
    return @intCast(c.game_world_w);
}
export fn lila_world_h() i32 {
    return @intCast(c.game_world_h);
}

// ---------------- v6: build-profile introspection + diagnostics ----------------
// The host reads these to display the engine profile and surface budget
// problems — same class of telemetry a native engine logs.

/// Total flat engine memory in bytes (the configurable "2MB").
export fn lila_mem_size() i32 {
    return @intCast(c.MEM_SIZE);
}
/// Entity slots per type this build provides.
export fn lila_cap_ent() i32 {
    return @intCast(c.MAX_ENT);
}
/// Per-frame render vertex budget.
export fn lila_cap_verts() i32 {
    return @intCast(c.MAX_VERTS);
}
/// Decoded instruction capacity.
export fn lila_cap_instr() i32 {
    return @intCast(c.MAX_INSTR);
}
/// Cumulative vertices dropped because the vertex budget was exceeded.
export fn lila_stream_dropped() i32 {
    return @intCast(c.stream_drop_total);
}
/// Cumulative spawns denied because an entity pool / per-type cap was full.
export fn lila_spawn_denied() i32 {
    return @intCast(c.spawn_denied_total);
}
// ---------------- v23.13: memory-map introspection (the editor inspector) ----------------
// The browser editor's watch/entity panels decode the bit-packed globals
// block and the dense/cold entity planes directly from wasm memory. Rather
// than have JS re-derive the map from cap exports (a THIRD copy of the
// layout math that could drift), the engine hands over the six constants
// it actually uses. All are compile-time constants of this profile; the
// values are pinned by wasm_abi_test.mjs.
export fn lila_addr_globals() i32 {
    return @intCast(@import("layout.zig").addr(.globals));
}
export fn lila_addr_meta() i32 {
    return @intCast(@import("layout.zig").addr(.meta));
}
export fn lila_meta_stride() i32 {
    return @intCast(c.META_STRIDE);
}
export fn lila_addr_dense() i32 {
    return @intCast(@import("layout.zig").addr(.dense));
}
export fn lila_dense_stride() i32 {
    return @intCast(c.DENSE_TYPE_STRIDE);
}
export fn lila_addr_cold() i32 {
    return @intCast(@import("layout.zig").addr(.cold));
}
export fn lila_cold_stride() i32 {
    return @intCast(c.COLD_TYPE_STRIDE);
}
/// Live entities right now (all types) — host telemetry.
export fn lila_live_ents() i32 {
    const ent = @import("entity.zig");
    var n: i32 = 0;
    var t: u32 = 0;
    while (t < c.n_entities) : (t += 1) {
        n += @intCast(ent.count(t));
    }
    return n;
}
/// Loader return code of the most recent load attempt (0 = ok).
export fn lila_last_error() i32 {
    return c.last_error;
}

/// Address of the staging buffer (JS copies fetched .libyte bytes here).
export fn lila_blob_ptr() i32 {
    return @intCast(@intFromPtr(&blob_store));
}

/// Linear address of the engine's flat 2MB buffer (its base is NOT 0 in
/// wasm: Zig places statics after the stack). All engine-space addresses
/// (input 0x00, stream, audio scratch) are offsets from THIS base.
export fn lila_mem_ptr() i32 {
    return @intCast(@intFromPtr(&c.mem));
}
export fn lila_sim_used() i32 {
    return @intCast(@import("layout.zig").simUsed());
}

/// Linear address of the vert stream body (v17.2 fix: LINEAR, like
/// lila_mem_ptr/lila_sram_ptr — earlier builds returned an engine-space
/// offset, forcing JS hosts to add the base by hand; no JS host shipped,
/// so this is the correct time to make it consistent).
export fn lila_stream_ptr() i32 {
    const p = @import("out_arena.zig").ptr(.stream, 4) catch return 0;
    return @intCast(@intFromPtr(p));
}

// v24: the ASSET plane (P24 plane split). LINEAR addresses, like the rest
// of the wasm bridge. The host streams bulk content here at boot (P25 GPU
// textures, P26 imports): never hashed, never snapshotted, never rolled
// back — see lila_c.zig's twins and asset.zig for the doctrine.
export fn lila_asset_ptr() i32 {
    return @intCast(@intFromPtr(&asset.plane));
}
export fn lila_asset_size() i32 {
    return @intCast(asset.PLANE_SIZE);
}
export fn lila_asset_len() i32 {
    return @intCast(asset.n_bytes);
}

export fn lila_stream_count() i32 {
    return @intCast(@import("out_arena.zig").readU32(.stream, 0));
}

/// Fill `len` i16 PCM samples at `dst` (a wasm-memory address).
/// Returns samples written. Called by the host audio path.
export fn lila_audio_fill(dst: i32, len: i32) i32 {
    if (len <= 0) return 0;
    const n: usize = @intCast(@min(len, 8192));
    // dst is ENGINE-space; convert to a wasm linear pointer.
    // v14: clamp the window to the 2MB flat buffer — a bad host-side dst
    // used to write straight through wasm memory (host-triggerable OOB).
    const base: usize = @intFromPtr(&c.mem);
    const mem_size: usize = c.mem.len;
    const off: usize = @as(usize, @intCast(@as(u32, @bitCast(dst)))) & ~@as(usize, 1);
    const avail: usize = if (off >= mem_size) 0 else (mem_size - off) / 2;
    if (avail == 0) return 0;
    const count: usize = @min(n, avail);
    const slice: []i16 = @as([*]i16, @ptrFromInt(base + off))[0..count];
    const written = audio.pull(slice);
    return @intCast(written);
}

/// Read/write the 4-byte input bitmask at address 0 (manual section 5).
export fn lila_input_set(mask: u32) void {
    c.wr32(c.ADDR_INPUT, mask);
}

// ---------------- ABI 5 (v23.7 part 3): pool addressing (additive) ----------------
// The wasm tier could not address pools AT ALL: the v20 C-host ABI gained
// count/cap/len, but the web ABI never did, and a v23.7 cart's vec4fixed
// pool fields (four lane planes per row, width-aware columns) made
// hand-computed offsets impossible anyway — the schema IS the addressing.
// Every export here goes through core.poolCellAddr, the same validator the
// VM's PL_* family implies, so a host write lands in the exact cell the
// game's next PL_LD reads. Metadata exports return -1 when the id is
// outside the schema; cell reads soft-land to 0 (the stale-reads-zero
// contract); cell writes report 0 (landed) or -1 (no such live cell).
// Addresses are LINEAR wasm addresses (mem base included) — the
// lila_sram_ptr/lila_stream_ptr convention, usable against memory.buffer
// directly.

/// Pools declared by the cartridge (0 when the cart has none).
export fn lila_pool_count() i32 {
    return @intCast(c.n_pools);
}

/// Declared capacity of pool p, -1 when p is outside the schema.
export fn lila_pool_cap(p: i32) i32 {
    if (p < 0 or @as(u32, @intCast(p)) >= c.n_pools) return -1;
    return @intCast(c.pool_cap[@intCast(p)]);
}

/// Live rows in pool p right now, -1 when p is outside the schema.
/// The same count word the VM's pool ops and plen() read.
export fn lila_pool_len(p: i32) i32 {
    if (p < 0 or @as(u32, @intCast(p)) >= c.n_pools) return -1;
    return @bitCast(c.rd32(c.pool_base[@intCast(p)]));
}

/// Declared fields in pool p's schema, -1 when p is outside the schema.
export fn lila_pool_fields(p: i32) i32 {
    if (p < 0 or @as(u32, @intCast(p)) >= c.n_pools) return -1;
    return @intCast(c.pool_nfields[@intCast(p)]);
}

/// Cells per row for field f of pool p (1 scalar / 2 f64/i64/u64 / 4
/// vec4fixed),
/// -1 when (p, f) is outside the schema.
export fn lila_pool_fwidth(p: i32, f: i32) i32 {
    if (p < 0 or f < 0) return -1;
    const pu: u32 = @intCast(p);
    const fu: u32 = @intCast(f);
    if (pu >= c.n_pools or fu >= c.pool_nfields[pu]) return -1;
    return @intCast(c.pool_fw[pu][fu]);
}

/// Schema vt tag for field f (0=fixed 1=int 2=bool 3=ang 4=f32 5=f64
/// 7=vec4fixed 8=i64 9=u64), -1 when (p, f) is outside the schema. Hosts label lanes
/// with the tag — an f64 plane mislabeled as an angle was the v23.1
/// typed-field hazard, so the tag rides verbatim instead of being derived.
export fn lila_pool_fvt(p: i32, f: i32) i32 {
    if (p < 0 or f < 0) return -1;
    const pu: u32 = @intCast(p);
    const fu: u32 = @intCast(f);
    if (pu >= c.n_pools or fu >= c.pool_nfields[pu]) return -1;
    return @intCast(c.pool_fvt[pu][fu]);
}

/// Column of field f within the pool's field plane (the width-aware prefix
/// sum the loader laid out), -1 when (p, f) is outside the schema.
export fn lila_pool_fcol(p: i32, f: i32) i32 {
    if (p < 0 or f < 0) return -1;
    const pu: u32 = @intCast(p);
    const fu: u32 = @intCast(f);
    if (pu >= c.n_pools or fu >= c.pool_nfields[pu]) return -1;
    return @intCast(c.pool_fcol[pu][fu]);
}

/// LINEAR address of one live cell (row `row`, lane `lane` of field f in
/// pool p), or -1 when the tuple does not address a live cell. Read-only
/// hosts can skip the checked exports and slice memory.buffer here.
export fn lila_pool_cell_addr(p: i32, f: i32, row: i32, lane: i32) i32 {
    if (p < 0 or f < 0 or row < 0 or lane < 0) return -1;
    const addr = c.poolCellAddr(@intCast(p), @intCast(f), @intCast(row), @intCast(lane)) orelse return -1;
    return @intCast(addr + @intFromPtr(&c.mem));
}

/// Checked cell read: the i32 cell value, 0 when the tuple does not
/// address a live cell (the stale-reads-zero contract).
export fn lila_pool_cell_read(p: i32, f: i32, row: i32, lane: i32) i32 {
    if (p < 0 or f < 0 or row < 0 or lane < 0) return 0;
    const addr = c.poolCellAddr(@intCast(p), @intCast(f), @intCast(row), @intCast(lane)) orelse return 0;
    return @bitCast(c.rd32(addr));
}

/// Checked cell write: 0 when the value landed (the game's next PL_LD of
/// this cell reads it), -1 when the tuple does not address a live cell.
/// Legal BETWEEN frames (the host owns the gaps); inside lila_frame it is
/// single-threaded-undefined, like every other host poke.
export fn lila_pool_cell_write(p: i32, f: i32, row: i32, lane: i32, v: i32) i32 {
    if (p < 0 or f < 0 or row < 0 or lane < 0) return -1;
    const addr = c.poolCellAddr(@intCast(p), @intCast(f), @intCast(row), @intCast(lane)) orelse return -1;
    c.wr32(addr, @bitCast(v));
    return 0;
}

// ---------------- ABI 5 (v23.7 part 3b): snapshots + screen (additive) ----------------
// The web-host session shipped without F5/F9 because these exports did not
// exist; the C host tier had them from day one. Same LSA1 contract, LINEAR
// wasm addresses for the host buffers (the lila_blob_ptr convention), and
// the audio_fill-class bounds checks so a bad host pointer cannot write
// through linear memory.

/// Exact LSA1 image size (44-byte header + the whole flat memory).
export fn lila_snapshot_size() i32 {
    return @intCast(tt.imageSize());
}

/// Serialize the ENTIRE engine state into the host buffer at LINEAR address
/// `dst`: 0 = ok, -1 = buffer too small or OVERLAPPING the engine's flat
/// window (a 2MB image cannot live inside the 2MB it images — self-
/// corruption). Any other wild pointer is the wasm trap's business, exactly
/// like every other host-buffer export.
export fn lila_snapshot_save(dst: i32, len: i32) i32 {
    const extra = tt.extraSize();
    const need: usize = 44 + @as(usize, c.MEM_SIZE) + extra;
    if (len < 0 or @as(usize, @intCast(len)) < need) return -1;
    const base: usize = @intFromPtr(&c.mem);
    const off: usize = @intCast(@as(u32, @bitCast(dst)));
    if (off + need > base and off < base + c.mem.len) return -1;
    const out = @as([*]u8, @ptrFromInt(off))[0..need];
    @memset(out[0..44], 0);
    std.mem.writeInt(u32, out[0..4], tt.SNAP_MAGIC, .little);
    std.mem.writeInt(u32, out[4..8], tt.SNAP_VERSION, .little);
    std.mem.writeInt(u32, out[8..12], c.rd32(c.ADDR_FRAME), .little);
    std.mem.writeInt(u32, out[12..16], c.MEM_SIZE, .little);
    std.mem.writeInt(u64, out[16..24], engine.computeSchemaSig(), .little);
    std.mem.writeInt(u32, out[24..28], @intCast(c.spawn_denied_total & 0xFFFFFFFF), .little);
    std.mem.writeInt(u32, out[28..32], @intCast(c.stream_drop_total & 0xFFFFFFFF), .little);
    std.mem.writeInt(u32, out[32..36], c.sram_dirty, .little);
    @memcpy(out[44 .. 44 + c.MEM_SIZE], c.mem[0..]);
    if (extra != 0) {
        if (tt.writeExtra(out[44 + c.MEM_SIZE ..]) != extra) return -1;
    }
    return 0;
}

/// Restore an LSA1 image from the LINEAR address `src`: returns the stored
/// frame number (>= 0), or -1 if rejected (magic/version/size/schema or the
/// image overlapping the engine window it restores over). lila_last_error
/// carries the G0.3 rejection code (ERR_SNAP_*).
export fn lila_snapshot_load(src: i32, len: i32) i32 {
    const min_need: usize = 44 + @as(usize, c.MEM_SIZE);
    if (len < 0 or @as(usize, @intCast(len)) < min_need) return -1;
    const image_len: usize = @intCast(len);
    const base: usize = @intFromPtr(&c.mem);
    const off: usize = @intCast(@as(u32, @bitCast(src)));
    if (off + image_len > base and off < base + c.mem.len) return -1;
    const image = @as([*]const u8, @ptrFromInt(off))[0..image_len];
    c.last_error = 0;
    const f = tt.deserializeInto(image) catch |e| {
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

/// The loaded game's screen dims (world dims are lila_world_w/h).
export fn lila_screen_w() i32 {
    return @intCast(c.game_w);
}
export fn lila_screen_h() i32 {
    return @intCast(c.game_h);
}

// ---------------- v23.13: determinism oracle ----------------
/// The chain hash over the CURRENT state (v25: the incremental Merkle
/// chain). This export only needs to be a deterministic PURE function of
/// engine state so hosts (the editor, editor_flow_test) can A/B two
/// scripted sessions for bit-identity — both sides call the same function,
/// so the definition may move with the engine (it moved in v25, and the
/// editor's comparisons are unaffected). The frame counter is INSIDE the
/// hashed image, so passing it out of the image keeps the function pure.
export fn lila_state_hash() u64 {
    return tt.stateHash(c.rd32(c.ADDR_FRAME));
}

// ---------------- Slice 4: time-travel debugger controls ----------------
export fn lila_timetravel_enable() i32 {
    timeline.enable();
    return 0;
}
export fn lila_timetravel_enabled() i32 {
    return if (timeline.isEnabled()) 1 else 0;
}
export fn lila_timetravel_disable() void {
    timeline.disable();
}
export fn lila_timetravel_pause() i32 {
    timeline.setPaused(true);
    return if (timeline.isPaused()) 1 else 0;
}
export fn lila_timetravel_resume() i32 {
    timeline.setPaused(false);
    return if (timeline.isPaused()) 1 else 0;
}
export fn lila_timetravel_toggle_pause() i32 {
    return if (timeline.togglePaused()) 1 else 0;
}
export fn lila_timetravel_step() i32 {
    if (!timeline.isEnabled() or !timeline.isPaused()) return -1;
    _ = timeline.takeStepRequest();
    if (!stepOnce()) return -1;
    return @intCast(timeline.live());
}
export fn lila_timetravel_scrub(frame: u32) i32 {
    return timeline.scrubTo(frame);
}
export fn lila_timetravel_paused() i32 {
    return if (timeline.isPaused()) 1 else 0;
}
export fn lila_timetravel_read_only() i32 {
    return if (timeline.isReadOnly()) 1 else 0;
}
export fn lila_timetravel_live_frame() i32 {
    return @intCast(timeline.live());
}
export fn lila_timetravel_view_frame() i32 {
    return @intCast(timeline.view());
}
export fn lila_timetravel_depth() i32 {
    return @intCast(timeline.depth());
}
export fn lila_timetravel_window_first() i32 {
    return @intCast(timeline.windowFirst());
}
export fn lila_timetravel_overlay(on: i32) i32 {
    if (on < 0) {
        _ = timeline.toggleOverlay();
    } else {
        timeline.setOverlay(on != 0);
    }
    return if (timeline.overlayOn()) 1 else 0;
}
export fn lila_timetravel_overlay_on() i32 {
    return if (timeline.overlayOn()) 1 else 0;
}
export fn lila_timetravel_ring_bytes() i32 {
    return @intCast(timeline.storageBytes());
}
export fn lila_timetravel_pool_bytes() i32 {
    return @intCast(timeline.poolBytes());
}
export fn lila_timetravel_pool_used() i32 {
    return @intCast(timeline.poolUsed());
}

// ---------------- v36: framebuffer-knob surface (the web tier's render pin) ------
// The five FRAMEBUFFER-ONLY fidelity knobs as one bitmask readout, plus the
// setter (the lila_set_light3d doctrine: a knob surface — engine config,
// never game state). v66: the CPU raster that once applied these is
// RETIRED (GPU-only — the minimum target is integrated graphics); the
// knob STATE is now purely HOST-ABI: the WebGL2/wgpu hosts render the
// stream contract and take the clear/sky/depth/post paths through their
// own shader arms, selected by this readout — the two-implementation pin
// (the JS side can never drift from engine_config's defaults — it READS
// them). Four of the five knobs
// (sky_dusk, dither, vignette, gamma_blend) are hash-INVARIANT: fb-only,
// never c.mem (the core.zig:1336 doctrine, pinned by the test block at
// the bottom of this file). zbuf3d is hash-invariant ONLY for 2D carts —
// it also arms tok3d (render3d), so 3D-emitted tokens carry the depth
// and a 3D-drawing cart's stream bytes (inside c.mem, stream section) hash
// differently under it — the test_v12 pin; the same policy class as
// light3d. engine.init never resets any of them: set once at boot, they
// persist across cart loads and hot-swaps exactly like the native
// runner's CLI flags.
//   bit 0: zbuf3d       (per-pixel Z vs painter's — the v12 profile knob)
//   bit 1: sky_dusk     (v16 dusk ramp vs the checker clear)
//   bit 2: dither       (v16 ordered dither on sky + gradient tris)
//   bit 3: vignette     (v16 radial post pass)
//   bit 4: gamma_blend  (v15 linear-light blending)
// light3d/fog3d are DELIBERATELY NOT here: they are STREAM-content knobs
// (the emitted vertex colors change, the hash chain changes with them) and
// the stream already carries their result — a stream renderer needs no
// knowledge of them (the wgpu host's --light3d is the same distinction).
export fn lila_render_knobs() u32 {
    return @as(u32, @intFromBool(c.zbuf3d)) |
        (@as(u32, @intFromBool(c.sky_dusk)) << 1) |
        (@as(u32, @intFromBool(c.dither)) << 2) |
        (@as(u32, @intFromBool(c.vignette)) << 3) |
        (@as(u32, @intFromBool(c.gamma_blend)) << 4);
}
/// Set/clear one knob (bit = the readout bit above, on = 0/1). Unknown
/// bits are no-ops: the knob set is closed, and a future engine knob gets
/// a new bit — old hosts keep working (the additive-ABI doctrine).
export fn lila_set_render_knob(bit: u32, on: u32) void {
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

// ---------------- v37: the atlas + instance-feed surface (tier parity) ------
// The C host tier's v27/v29 render-feed exports, mirrored for the browser
// host so the WebGL2 editor can play the HOST role for atlas content — the
// same boot flow as the wgpu host: parse the forgepack's ATL1 page + ATLS
// rows (host-side pixels), install the sprite->rect mapping through the
// ENGINE's plane, then render textured sprite draws from the instance feed.
// Every export here is a thin twin of the lila_c.zig original — zero new
// engine behavior, the additive-ABI doctrine. Addresses are LINEAR wasm
// addresses (the lila_stream_ptr convention). The texmap plane is UNHASHED
// state (test_v29texmap's red line): installs never move the chain, and
// every cart load clears it (ids are cart-local).
//
//   texture:    lila_texture_install/rect/count/clear   (v29 twins)
//   manifest:   lila_sprite_count/vert_count/verts      (Path B twins)
//   feed:       lila_drawlist_count/instances/dropped_frame/expand (v27 twins)
//   scratch:    lila_drawlist_scratch  (one instance's expansion buffer —
//               the engine provides it because wasm has no host malloc)
export fn lila_texture_install(sprite: u16, x: u16, y: u16, w: u16, h: u16) i32 {
    return texmap.install(sprite, x, y, w, h);
}

/// The impl the export and the native tests share (a wasm-linear i32 cannot
/// carry a native test's 64-bit stack address — the established split: the
/// impl is what tests pin, the export's address decode is what the browser
/// battery + the gate prove live).
fn texRectInto(sprite: u16, out: *[4]u32) i32 {
    const r = texmap.rect(sprite) orelse {
        out[0] = 0;
        out[1] = 0;
        out[2] = 0;
        out[3] = 0;
        return -1;
    };
    out[0] = r.x;
    out[1] = r.y;
    out[2] = r.w;
    out[3] = r.h;
    return 0;
}

/// Writes out[0..4] = x, y, w, h (u32s) at the LINEAR address `out`, then
/// returns 0 when installed / -1 when the sprite has no atlas rect (the C
/// contract verbatim: zeros land either way).
export fn lila_texture_rect(sprite: u16, out: i32) i32 {
    const off: usize = @intCast(@as(u32, @bitCast(out)));
    return texRectInto(sprite, @as([*]u32, @ptrFromInt(off))[0..4]);
}

export fn lila_texture_count() i32 {
    return @intCast(texmap.count());
}

export fn lila_texture_clear() void {
    texmap.reset();
}

// ---------------- v49 / wasm ABI 6: THE PACK TWINS (P26.1) ----------------
// Thin twins only — zero new engine behavior (the v37 doctrine): the
// browser host plays the wgpu host's role for a sealed .lilapak — load
// the bytes into linear memory at a 16-ALIGNED offset (the views are
// aligned casts; the engine verifies every digest before serving),
// then read the region manifest and the FGM1 views through the same
// contracts the C tier documents (lila.h ABI 7).

export fn lila_pak_load(ptr: [*]const u8, len: u32) i32 {
    return pak.load(ptr[0..len]);
}

export fn lila_pak_clear() void {
    pak.reset();
}

export fn lila_pak_region_count() i32 {
    return pak.regionCount();
}

/// 12 bytes at `out`: tag[4], index u32, len u32. 0 ok / negative named code.
export fn lila_pak_region(i: u32, out: i32) i32 {
    const off: usize = @intCast(@as(u32, @bitCast(out)));
    const dst = @as([*]u8, @ptrFromInt(off))[0..12];
    var tag: [4]u8 = undefined;
    var idx: u32 = 0;
    var len: u32 = 0;
    const rc = pak.region(i, &tag, &idx, &len);
    if (rc == 0) {
        @memcpy(dst[0..4], &tag);
        std.mem.writeInt(u32, dst[4..8], idx, .little);
        std.mem.writeInt(u32, dst[8..12], len, .little);
    }
    return rc;
}

/// LINEAR address of the verified region bytes, 0 = none. Region 0 is
/// always LMAN (the JSON manifest, host-interpreted).
export fn lila_pak_region_ptr(i: u32) i32 {
    const p = pak.regionPtr(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

export fn lila_pak_mesh_count() i32 {
    return pak.meshCount();
}

export fn lila_pak_mesh_region(i: u32) i32 {
    return pak.meshRegion(i);
}

export fn lila_pak_mesh_vert_count(i: u32) i32 {
    return pak.meshVertCount(i);
}

/// LINEAR address of the 12B packed vert rows, 0 = none.
export fn lila_pak_mesh_verts(i: u32) i32 {
    const p = pak.meshVerts(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

export fn lila_pak_mesh_tri_count(i: u32) i32 {
    return pak.meshTriCount(i);
}

export fn lila_pak_mesh_indices(i: u32) i32 {
    const p = pak.meshIndices(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

export fn lila_pak_mesh_meshlet_count(i: u32) i32 {
    return pak.meshMeshletCount(i);
}

/// LINEAR address of the 32B MeshletView rows, 0 = none.
export fn lila_pak_mesh_meshlets(i: u32) i32 {
    const p = pak.meshMeshlets(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

export fn lila_pak_mesh_lod_count(i: u32) i32 {
    return pak.meshLodCount(i);
}

/// LINEAR address of the 28B LodView rows, 0 = none.
export fn lila_pak_mesh_lods(i: u32) i32 {
    const p = pak.meshLods(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

export fn lila_pak_mesh_lod_ids(i: u32) i32 {
    const p = pak.meshLodIds(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

/// 24 bytes at `out`: bb_min f32[3], bb_extent f32[3] — the dequant box.
export fn lila_pak_mesh_bbox(i: u32, out: i32) i32 {
    const off: usize = @intCast(@as(u32, @bitCast(out)));
    var bmin: [3]f32 = undefined;
    var bext: [3]f32 = undefined;
    const rc = pak.meshBbox(i, &bmin, &bext);
    if (rc == 0) {
        const dst = @as([*]u8, @ptrFromInt(off))[0..24];
        for (0..3) |k| std.mem.writeInt(u32, dst[k * 4 ..][0..4], @bitCast(bmin[k]), .little);
        for (0..3) |k| std.mem.writeInt(u32, dst[12 + k * 4 ..][0..4], @bitCast(bext[k]), .little);
    }
    return rc;
}

// ---------------- v63: THE TYPED RIG VIEWS (the decoded-views backlog
// item) — the wasm twin of the C surface; pointer returns are LINEAR
// addresses (0 = none), exactly like the mesh views above ----------------

export fn lila_pak_rig_count() i32 {
    return pak.rigCount();
}

export fn lila_pak_rig_region(i: u32) i32 {
    return pak.rigRegion(i);
}

export fn lila_pak_rig_mesh(i: u32) i32 {
    return pak.rigMesh(i);
}

/// The rig completing mesh m, or -1 when the mesh is STATIC (the
/// mixed-file law's runtime face — the same "no answer" -1 the mesh
/// queries serve for not-loaded/OOB).
export fn lila_pak_mesh_rig(m: u32) i32 {
    return pak.meshRig(m);
}

export fn lila_pak_rig_joint_count(i: u32) i32 {
    return pak.rigJointCount(i);
}

export fn lila_pak_rig_vert_count(i: u32) i32 {
    return pak.rigVertCount(i);
}

/// LINEAR address of the i32 parent rows (joint_count; -1 = no parent in
/// this skin; PARENTS-FIRST), 0 = none.
export fn lila_pak_rig_parents(i: u32) i32 {
    const p = pak.rigParents(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

/// LINEAR address of the column-major IBM cells (joint_count x 16 f32),
/// 0 = none.
export fn lila_pak_rig_ibms(i: u32) i32 {
    const p = pak.rigIbms(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

/// LINEAR address of the rest translations (joint_count x 3 f32), 0 = none.
export fn lila_pak_rig_rest_tr(i: u32) i32 {
    const p = pak.rigRestTr(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

/// LINEAR address of the rest rotations (joint_count x 4 f32, xyzw), 0 = none.
export fn lila_pak_rig_rest_rq(i: u32) i32 {
    const p = pak.rigRestRq(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

/// LINEAR address of the 12B influence rows (vert_count x {4 u8 joints +
/// 4 u16 Q0.8 weights}), 0 = none.
export fn lila_pak_rig_influences(i: u32) i32 {
    const p = pak.rigInfluences(i) orelse return 0;
    return @intCast(@intFromPtr(p));
}

/// The named text for a lila_pak_* error code at `out` (NUL-terminated,
/// at most cap-1 bytes); returns the full length, -1 unknown.
export fn lila_pak_error_name(code: i32, out: i32, cap: u32) i32 {
    const off: usize = @intCast(@as(u32, @bitCast(out)));
    const dst = @as([*]u8, @ptrFromInt(off))[0..cap];
    return pak.errorName(code, dst);
}

/// Sprites the loader placed in flat memory (the hostopt.zig twins: same
/// 14B vert layout as the stream). Hosts derive sprite-local uv from these
/// rows' local bbox and the installed rect — the wgpu host's build_gpu
/// rewrite, exactly.
export fn lila_sprite_count() i32 {
    return @intCast(c.n_sprites);
}

export fn lila_sprite_vert_count(i: u32) i32 {
    if (i >= c.n_sprites) return -1;
    return @intCast(c.rd16(c.ADDR_SPRITES + i * c.SPRITE_STRIDE));
}

/// LINEAR address of sprite i's first 14B vert row, -1 when out of range.
export fn lila_sprite_verts(i: u32) i32 {
    if (i >= c.n_sprites) return -1;
    return @intCast(c.ADDR_SPRITES + i * c.SPRITE_STRIDE + 2 + @intFromPtr(&c.mem));
}

export fn lila_drawlist_count() i32 {
    return @intCast(drawlist.count());
}

/// LINEAR address of the raw 20B instance records IN DRAW ORDER (matches
/// the stream's sprite-draw order — the editor renders textured draws at
/// their capture order among themselves; interleaving with flat stream
/// content stays the documented composition choice).
export fn lila_drawlist_instances() i32 {
    return @intCast(@intFromPtr(drawlist.rawPtr()));
}

/// Nonzero: the list is INCOMPLETE this frame — fall back to the raw
/// stream (the host MUST honor this, C tier and wasm tier alike).
export fn lila_drawlist_dropped_frame() i32 {
    return @bitCast(drawlist.dropped_frame);
}

/// The oracle expansion: instance `idx` -> nv packed 14B verts at the
/// LINEAR address `dst` (any host buffer — the snapshot_save contract:
/// a wild pointer is the wasm trap's business). Returns bytes written
/// (nv*14) or 0 (bad index / cap too small).
export fn lila_drawlist_expand(idx: u32, dst: i32, cap: i32) i32 {
    if (cap < 0) return 0;
    const off: usize = @intCast(@as(u32, @bitCast(dst)));
    return @intCast(drawlist.expandInstance(idx, @as([*]u8, @ptrFromInt(off))[0..@intCast(cap)]));
}

/// LINEAR address of the engine-provided expansion scratch (one instance,
/// MAX_SPR_VERTS*14 bytes) — pass it to lila_drawlist_expand as dst.
export fn lila_drawlist_scratch() i32 {
    return @intCast(@intFromPtr(&expand_scratch));
}

/// Scratch size in bytes (the cap the scratch export guarantees).
export fn lila_drawlist_scratch_size() i32 {
    return @intCast(c.MAX_SPR_VERTS * 14);
}

// ---------------- v74 / ABI 8: the MOSAIC analytic feed twins ----------------
// Thin twins over lila_mosaic.zig (the ONE implementation the C tier serves
// too — zero new engine behavior, the v37 doctrine). The browser host sizes
// its CSR bins / spec rows / hit rows in its own linear-memory arena (the
// snapshot contract: hosts manage memory past the engine's window) and
// passes linear addresses; a wasm-linear i32 cannot carry a native test's
// 64-bit stack address, so the engine-side pins below exercise the mplane
// impls directly (the texRectInto split) — the export's address decode is
// the browser battery's proof.

export fn lila_mosaic_reset() void {
    mplane.reset();
}

/// Build from `n` LilaPrimSpec rows at the LINEAR address `specs` (the
/// extern layout lila.h documents — 60 B/row, 4-aligned).
export fn lila_mosaic_build(specs: i32, n: u32) i32 {
    const off: usize = @intCast(@as(u32, @bitCast(specs)));
    return mplane.build(@ptrCast(@alignCast(@as([*]const u8, @ptrFromInt(off)))), n);
}

export fn lila_mosaic_count() i32 {
    return @intCast(mplane.count());
}

/// LINEAR address of the resident hot rows (16 B/prim), 0 before a build.
export fn lila_mosaic_hot_ptr() i32 {
    const p = mplane.hotPtr() orelse return 0;
    return @intCast(@intFromPtr(p));
}

/// LINEAR address of the resident cold rows (48 B/prim), 0 before a build.
export fn lila_mosaic_cold_ptr() i32 {
    const p = mplane.coldPtr() orelse return 0;
    return @intCast(@intFromPtr(p));
}

export fn lila_mosaic_frame(w: u32, h: u32, ut: f32, vt: f32, camx: f32, camy: f32, camz: f32) i32 {
    return mplane.frame(w, h, ut, vt, camx, camy, camz);
}

/// Writes two u32 (ntx, nty) at the LINEAR address `out`.
export fn lila_mosaic_tiles(out: i32) void {
    const off: usize = @intCast(@as(u32, @bitCast(out)));
    const dst = @as([*]u32, @ptrFromInt(off))[0..2];
    mplane.tiles(&dst[0], &dst[1]);
}

/// LINEAR address of the per-frame prep rows (76 B/prim), 0 before frame().
export fn lila_mosaic_prep_ptr() i32 {
    const p = mplane.prepPtr() orelse return 0;
    return @intCast(@intFromPtr(p));
}

/// LINEAR address of the frame's draw order (n u16), 0 before frame().
export fn lila_mosaic_order_ptr() i32 {
    const p = mplane.orderPtr() orelse return 0;
    return @intCast(@intFromPtr(p));
}

export fn lila_mosaic_marks() i32 {
    return @intCast(mplane.markCount());
}

/// Fill the host's CSR walk lists (all LINEAR addresses; the lens are the
/// C contract's: counts ntx*nty, offsets ntx*nty+1, flat marks).
export fn lila_mosaic_bins(counts: i32, counts_len: u32, offsets: i32, offsets_len: u32, flat: i32, flat_len: u32) i32 {
    const c_off: usize = @intCast(@as(u32, @bitCast(counts)));
    const o_off: usize = @intCast(@as(u32, @bitCast(offsets)));
    const f_off: usize = @intCast(@as(u32, @bitCast(flat)));
    return mplane.bins(
        @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(c_off)))),
        counts_len,
        @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(o_off)))),
        offsets_len,
        @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(f_off)))),
        flat_len,
    );
}

/// The CPU oracle render into the host's LilaMosaicHit rows at the LINEAR
/// address `out` (cap rows). stats 0 = none, else 6 u64 lanes.
export fn lila_mosaic_render_tile(tx: u32, ty: u32, out: i32, cap: u32, stats: i32) i32 {
    const o_off: usize = @intCast(@as(u32, @bitCast(out)));
    const s_ptr: ?*mosaic.Stats = if (stats == 0) null else blk: {
        const s_off: usize = @intCast(@as(u32, @bitCast(stats)));
        break :blk @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(s_off))));
    };
    const o_ptr: [*]mosaic.Hit = @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(o_off))));
    return mplane.renderTile(tx, ty, o_ptr, cap, s_ptr);
}

/// EXACT raycast vs prim `id` (dir need not be normalized): writes f32 t +
/// u8 detail at the LINEAR addresses out_t / out_detail. 1 hit / 0 miss /
/// negative named code (glow = -10: emission field, not a surface).
export fn lila_mosaic_trace(id: u32, dx: f32, dy: f32, dz: f32, out_t: i32, out_detail: i32) i32 {
    const t_off: usize = @intCast(@as(u32, @bitCast(out_t)));
    const d_off: usize = @intCast(@as(u32, @bitCast(out_detail)));
    return mplane.trace(id, dx, dy, dz, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(t_off)))), @ptrCast(@as([*]u8, @ptrFromInt(d_off))));
}

/// The hit's world normal: writes 3 f32 at the LINEAR address `out_n`.
export fn lila_mosaic_normal(id: u32, dx: f32, dy: f32, dz: f32, t: f32, detail: u8, out_n: i32) i32 {
    const n_off: usize = @intCast(@as(u32, @bitCast(out_n)));
    return mplane.normal(id, dx, dy, dz, t, detail, @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(n_off)))));
}

export fn lila_mosaic_bad_row() i32 {
    return mplane.badRow();
}

export fn lila_mosaic_error_name(code: i32, out: i32, cap: u32) i32 {
    const o_off: usize = @intCast(@as(u32, @bitCast(out)));
    const dst = @as([*]u8, @ptrFromInt(o_off))[0..cap];
    return mplane.errorName(code, dst);
}

// ---------------- Turbo Rush browser host (v1.0.0 web demo) ----------------
// Two additive exports so web/turbo_rush.html can boot the current engine and
// draw the S3 Turbo Rush frame through the same turbo_boot path the native
// runner uses. Nothing here touches the VM, state hash or generated renderer.
//
//   lila_turbo_capture(on): turn on draw3d instance capture (isTurboCart's
//       dl.capture_plain) BEFORE the frames run; 1 = on, 0 = off.
//   lila_turbo_frame(out_ptr, w, h): render the LAST frame's Turbo Rush picture
//       into the linear RGBA buffer at out_ptr (w*h*4 bytes). Returns the row
//       count (0 = empty), or -2 on bad dimensions. cur_frame follows the
//       native runner's 0-based frame index (ADDR_FRAME is post-increment).

export fn lila_turbo_capture(on: i32) void {
    @import("drawlist.zig").capture_plain = on != 0;
}

export fn lila_turbo_frame(out_ptr: i32, w: u32, h: u32) i32 {
    if (w == 0 or h == 0) return -2;
    const off: usize = @intCast(@as(u32, @bitCast(out_ptr)));
    const out: []u8 = @as([*]u8, @ptrFromInt(off))[0 .. @as(usize, w) * h * 4];
    const turbo_boot = @import("turbo_boot.zig");
    const f = c.rd32(c.ADDR_FRAME);
    turbo_boot.cur_frame = if (f > 0) f - 1 else 0;
    const nr = turbo_boot.renderFrame(undefined, w, h, out) catch return -1;
    return @intCast(nr);
}

// ---------------- Slice E1: present-tail frame in the wasm tier ----------------
// Render the last frame's Mosaic plane through the SAME present.frameBinned
// law the runner's --ppm uses, into host linear memory. The caller provides
// two linear buffers: `hits` (w*h*40 B; scratch, overwritten) and `out_rgba`
// (w*h*4 B; the framebuffer, same RGBA bytes the runner converts to P6).
// Returns 0 on success, or a negative named code:
//   -1 no mosaic frame; -2 bad dimensions; -3 bins flat overflow.
var present_flat: [16384]u16 align(4) = undefined;

export fn lila_present_frame(hits_ptr: i32, out_ptr: i32, w: u32, h: u32) i32 {
    if (w == 0 or h == 0) return -2;
    const cold_p = mplane.coldPtr() orelse return -1;
    const prep_p = mplane.prepPtr() orelse return -1;
    const n = mplane.count();
    const cold = cold_p[0..n];
    const prep = prep_p[0..n];
    const hits_off: usize = @intCast(@as(u32, @bitCast(hits_ptr)));
    const hits: [*]mosaic.Hit = @ptrCast(@alignCast(@as([*]u8, @ptrFromInt(hits_off))));
    const out_off: usize = @intCast(@as(u32, @bitCast(out_ptr)));
    const out: []u8 = @as([*]u8, @ptrFromInt(out_off))[0 .. @as(usize, w) * h * 4];
    @memset(hits[0 .. @as(usize, w) * h], .{});
    var tx0: u32 = 0;
    var ty0: u32 = 0;
    mplane.tiles(&tx0, &ty0);
    var ty: u32 = 0;
    while (ty < ty0) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < tx0) : (tx += 1) {
            var tile: [1024]mosaic.Hit = undefined;
            const rows = mplane.renderTile(tx, ty, &tile, 1024, null);
            if (rows > 0) {
                const px0 = tx * 32;
                const py0 = ty * 32;
                const npx = @min(@as(u32, 32), w - px0);
                const npy = @min(@as(u32, 32), h - py0);
                var r: u32 = 0;
                while (r < npy) : (r += 1) {
                    var cc: u32 = 0;
                    while (cc < npx) : (cc += 1) {
                        hits[(py0 + r) * w + (px0 + cc)] = tile[r * npx + cc];
                    }
                }
            }
        }
    }
    const cam = mosaic.Camera{ .w = w, .h = h, .ut = 1.0, .vt = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(w)) };
    var st = present.defaults();
    const eff_pcss = softshadow.cart_pcss;
    if (eff_pcss or softshadow.saw_radius_op) {
        st.pcss = eff_pcss;
        if (softshadow.saw_radius_op) {
            st.light_radius_q = softshadow.cart_radius_raw;
            st.light_ang = @as(f32, @floatFromInt(softshadow.cart_radius_raw)) / 256.0;
        } else {
            st.light_radius_q = 0;
            st.light_ang = 0.0;
        }
    }
    const bins_u = present.buildStyleBinsScratch(present_flat[0..], cold, prep, &cam, &st);
    switch (bins_u) {
        .ok => |bins| {
            // E2: the same world-label extras the runner queues.
            softshadow.beginExtras();
            var wi: u32 = 0;
            while (wi < engine.worldCasterCount()) : (wi += 1) {
                const wc = engine.worldCasterAt(wi);
                softshadow.addExtraCasterQ(wc.x, wc.y, wc.z, wc.r);
            }
            present.frameBinned(hits[0 .. @as(usize, w) * h], cold, prep, &cam, &st, &bins, out[0 .. @as(usize, w) * h * 4]);
            // E2: the same label-glyph overlay the runner's PPM writer applies.
            const tw = @min(engine.ui_px_w, w);
            const th = @min(engine.ui_px_h, h);
            var yy: u32 = 0;
            while (yy < th) : (yy += 1) {
                var xx: u32 = 0;
                while (xx < tw) : (xx += 1) {
                    const v = engine.ui_text_px[@as(usize, yy) * engine.ui_px_w + xx];
                    if (v == 0) continue;
                    const o = (@as(usize, yy) * w + xx) * 4;
                    out[o] = @truncate(v >> 16);
                    out[o + 1] = @truncate(v >> 8);
                    out[o + 2] = @truncate(v);
                    out[o + 3] = 255;
                }
            }
            return 0;
        },
        .need_flat => return -3,
    }
}

// ---------------- v37: the atlas-surface pin (engine-side) ----------------

test "v37 wasm texture surface: round-trip, count, clear, init wipe" {
    const blob = @embedFile("test_v23_fixture.libyte");
    var outbuf: [4]u32 align(4) = undefined;

    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob, blob.len));
    try std.testing.expectEqual(@as(i32, 0), lila_texture_count());

    // round-trip: install -> rect reads the same bytes back; re-install
    // overwrites (the re-forge support contract)
    try std.testing.expectEqual(@as(i32, 0), lila_texture_install(3, 10, 20, 30, 40));
    try std.testing.expectEqual(@as(i32, 0), lila_texture_install(7, 1, 2, 3, 4));
    try std.testing.expectEqual(@as(i32, 0), lila_texture_install(3, 11, 22, 33, 44));
    try std.testing.expectEqual(@as(i32, 2), lila_texture_count());
    try std.testing.expectEqual(@as(i32, 0), texRectInto(3, &outbuf));
    try std.testing.expectEqualSlices(u32, &.{ 11, 22, 33, 44 }, &outbuf);
    try std.testing.expectEqual(@as(i32, 0), texRectInto(7, &outbuf));
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3, 4 }, &outbuf);

    // no rect installed: -1 + zeros land (the C contract)
    try std.testing.expectEqual(@as(i32, -1), texRectInto(5, &outbuf));
    try std.testing.expectEqualSlices(u32, &.{ 0, 0, 0, 0 }, &outbuf);
    // out-of-range sprite id: install rejects, rect rejects
    try std.testing.expectEqual(@as(i32, -1), lila_texture_install(@intCast(c.MAX_SPRITES), 0, 0, 1, 1));
    try std.testing.expectEqual(@as(i32, -1), texRectInto(@intCast(c.MAX_SPRITES), &outbuf));

    // init wipe: ids are cart-local, every cart load clears the plane
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob, blob.len));
    try std.testing.expectEqual(@as(i32, 0), lila_texture_count());
    try std.testing.expectEqual(@as(i32, -1), texRectInto(3, &outbuf));

    // the emergency wipe (lila_texture_clear) empties without a reload
    try std.testing.expectEqual(@as(i32, 0), lila_texture_install(2, 5, 6, 7, 8));
    try std.testing.expectEqual(@as(i32, 1), lila_texture_count());
    lila_texture_clear();
    try std.testing.expectEqual(@as(i32, 0), lila_texture_count());
    try std.testing.expectEqual(@as(i32, -1), texRectInto(2, &outbuf));
}

test "v37 wasm texture installs are hash-blind (the test_v29texmap red line, wasm surface)" {
    const blob = @embedFile("test_v23_fixture.libyte");
    var outbuf: [4]u32 align(4) = undefined;

    // baseline chain: 30 frames, hash after each
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob, blob.len));
    var base: [30]u64 = undefined;
    var f: u32 = 0;
    while (f < 30) : (f += 1) {
        lila_frame();
        base[f] = lila_state_hash();
    }

    // same boot + same frames with rects installed MID-TIMELINE (frame 5):
    // the plane is outside c.mem — never hashed, never snapshotted. The
    // chain must stay bit-identical. (Hosts still install at BOOT: a
    // mid-replay install changes what a GPU draws, the doc's caveat.)
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob, blob.len));
    f = 0;
    while (f < 30) : (f += 1) {
        lila_frame();
        if (f == 5) {
            try std.testing.expectEqual(@as(i32, 0), lila_texture_install(0, 8, 8, 16, 16));
            try std.testing.expectEqual(@as(i32, 0), lila_texture_install(1, 0, 0, 8, 8));
        }
        try std.testing.expectEqual(base[f], lila_state_hash());
    }
    try std.testing.expectEqual(@as(i32, 2), lila_texture_count());
    _ = texRectInto(0, &outbuf);
    try std.testing.expectEqualSlices(u32, &.{ 8, 8, 16, 16 }, &outbuf);
}

test "v37 wasm sprite manifest + draw-list surface: expand parity with the stream" {
    // voidrunner copy: a cart that DRAWS sprites (the v27 fixture)
    const blob = @embedFile("test_v27_fixture.libyte");
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob, blob.len));

    // the manifest: at least one sprite with geometry (Path B twins)
    const ns = lila_sprite_count();
    try std.testing.expect(ns > 0);
    var nv0: i32 = -1;
    var s: u32 = 0;
    while (s < ns) : (s += 1) {
        const nv = lila_sprite_vert_count(s);
        try std.testing.expect(nv >= 0);
        if (nv > 0 and nv0 < 0) nv0 = nv;
    }
    try std.testing.expect(nv0 > 0);

    // run frames; the draw-list captures the sprite draws every frame
    var found: usize = 0;
    var f: u32 = 0;
    while (f < 12) : (f += 1) {
        lila_frame();
        const dc = lila_drawlist_count();
        try std.testing.expectEqual(@as(i32, 0), lila_drawlist_dropped_frame());
        if (dc == 0) continue;
        found += 1;

        // per instance: the oracle expansion must be a VERBATIM contiguous
        // slice of this frame's stream (the capture-site contract — expand
        // reproduces the bytes drawSprite emitted; the two-implementation
        // differential is test_v27drawlist's independent re-implementation,
        // this pin is the wasm SURFACE parity: the export returns exactly
        // what the C twin returns for the same frame)
        const stream = lila_stream_count();
        try std.testing.expect(stream > 0);
        const sv: [*]const u8 = @ptrCast(@import("render.zig").vertBytes(0).?);
        var buf: [c.MAX_SPR_VERTS * 14]u8 = undefined;
        var i: u32 = 0;
        while (i < dc) : (i += 1) {
            // the impl the export wraps (a wasm-linear i32 cannot carry a
            // native test's 64-bit buffer address — the export's address
            // decode is the browser battery's proof)
            const nb = drawlist.expandInstance(i, &buf);
            try std.testing.expect(nb > 0);
            try std.testing.expect(@rem(nb, 14) == 0);
            const exp = buf[0..nb];
            // the expansion must appear somewhere in the stream (a linear
            // scan over the frame's stream slice)
            var hit = false;
            var o: usize = 0;
            while (o + nb <= @as(usize, @intCast(stream)) * 14) : (o += 2) {
                if (std.mem.eql(u8, sv[o .. o + nb], exp)) {
                    hit = true;
                    break;
                }
            }
            try std.testing.expect(hit);
        }
    }
    try std.testing.expect(found > 0); // the fixture actually draws sprites

    // bad inputs through the impl: expand(bad idx) = 0 (the C contract;
    // the export's cap guard is one line above it)
    var buf2: [c.MAX_SPR_VERTS * 14]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), drawlist.expandInstance(0xFFFF, &buf2));
}

// ---------------- v36: the knob-surface pin (engine-side) ----------------
// The wasm ABI's knob readout/setter against the core vars, the hash
// invariance of the four fb-only knobs on a REAL drawing cart, and the
// persistence across cart loads. The 3D emission effect of zbuf3d is
// test_v12's pin (tok3d); test_v23_fixture draws 2D only, so its chain
// must be identical under every knob state.
test "v36 wasm knob surface: round-trip, unknown-bit no-op, init persistence" {
    const blob = @embedFile("test_v23_fixture.libyte");
    // deterministic start: all five off (the engine_config defaults)
    var b: u32 = 0;
    while (b < 5) : (b += 1) lila_set_render_knob(b, 0);
    try std.testing.expectEqual(@as(u32, 0), lila_render_knobs());

    // round-trip each bit
    b = 0;
    while (b < 5) : (b += 1) {
        lila_set_render_knob(b, 1);
        try std.testing.expectEqual(@as(u32, 1) << @intCast(b), lila_render_knobs());
        lila_set_render_knob(b, 0);
    }
    try std.testing.expectEqual(@as(u32, 0), lila_render_knobs());

    // unknown bits are no-ops (the additive-ABI doctrine)
    lila_set_render_knob(5, 1);
    lila_set_render_knob(31, 1);
    lila_set_render_knob(0xFFFFFF, 1);
    try std.testing.expectEqual(@as(u32, 0), lila_render_knobs());

    // persistence across a cart load: engine.init never touches the knobs
    lila_set_render_knob(1, 1); // sky_dusk
    lila_set_render_knob(3, 1); // vignette
    try std.testing.expectEqual(@as(u32, 0b01010), lila_render_knobs());
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob, blob.len));
    try std.testing.expectEqual(@as(u32, 0b01010), lila_render_knobs());

    // restore the defaults for any test after this one
    b = 0;
    while (b < 5) : (b += 1) lila_set_render_knob(b, 0);
}

test "v36 wasm knob surface: the four fb-only knobs never touch the hash chain" {
    const blob = @embedFile("test_v23_fixture.libyte");
    var b: u32 = 0;
    while (b < 5) : (b += 1) lila_set_render_knob(b, 0);

    // baseline chain: 60 frames, hash after each
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob, blob.len));
    var base: [60]u64 = undefined;
    var f: u32 = 0;
    while (f < 60) : (f += 1) {
        lila_frame();
        base[f] = lila_state_hash();
    }

    // same boot + same frames with ALL FIVE knobs on (zbuf3d included:
    // the fixture is 2D-only, so tok3d never fires — the 2D invariance
    // half of the zbuf3d policy; the 3D half is test_v12's pin), then
    // mid-run flips: the chain must stay identical throughout
    b = 0;
    while (b < 5) : (b += 1) lila_set_render_knob(b, 1);
    try std.testing.expectEqual(@as(u32, 0b11111), lila_render_knobs());
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob, blob.len));
    f = 0;
    while (f < 40) : (f += 1) {
        lila_frame();
        try std.testing.expectEqual(base[f], lila_state_hash());
    }
    lila_set_render_knob(4, 0); // gamma off mid-run
    lila_set_render_knob(2, 0); // dither off mid-run
    try std.testing.expectEqual(@as(u32, 0b01011), lila_render_knobs());
    while (f < 60) : (f += 1) {
        lila_frame();
        try std.testing.expectEqual(base[f], lila_state_hash());
    }
    try std.testing.expect(base[0] != base[59]); // the chain actually moved

    // restore the defaults
    b = 0;
    while (b < 5) : (b += 1) lila_set_render_knob(b, 0);
}

test "v49 wasm pack surface: the committed .lilapak loads and serves" {
    // THE BROWSER TIER'S CONSUMER (P26.1): the same committed pack the C
    // tier's probe loads, through the wasm twins — the value twins
    // (load/counts/clear) run HERE (the v37 doctrine: a wasm-linear i32
    // cannot carry a native test's 64-bit stack address — the address
    // twins' decode is what the browser battery proves live, and the C
    // tier's probe + suite carry the full view contract).
    const pak_bytes = @embedFile("test_pak_fixture.lilapak");
    var buf: [pak_bytes.len]u8 align(16) = undefined;
    @memcpy(&buf, pak_bytes);

    try std.testing.expect(lila_pak_load(&buf, pak_bytes.len) > 0);
    try std.testing.expect(lila_pak_region_count() > 1);
    try std.testing.expect(lila_pak_mesh_count() >= 1);

    // the meshes: counts through the value twins
    const nm: u32 = @intCast(lila_pak_mesh_count());
    var m: u32 = 0;
    while (m < nm) : (m += 1) {
        try std.testing.expect(lila_pak_mesh_vert_count(m) > 0);
        try std.testing.expect(lila_pak_mesh_tri_count(m) > 0);
        try std.testing.expect(lila_pak_mesh_meshlet_count(m) > 0);
        try std.testing.expect(lila_pak_mesh_lod_count(m) >= 0);
        try std.testing.expect(lila_pak_mesh_region(m) > 0);
    }

    // a tampered byte fires BY NAME through the twin, nothing installed
    var bad: [pak_bytes.len]u8 align(16) = undefined;
    @memcpy(&bad, pak_bytes);
    bad[pak_bytes.len - 1] ^= 0xFF;
    try std.testing.expectEqual(pak.ERR_REGION_DIGEST, lila_pak_load(&bad, pak_bytes.len));
    try std.testing.expectEqual(pak.ERR_NOT_LOADED, lila_pak_region_count());

    // the clear twin drops a good load
    try std.testing.expect(lila_pak_load(&buf, pak_bytes.len) > 0);
    lila_pak_clear();
    try std.testing.expectEqual(pak.ERR_NOT_LOADED, lila_pak_mesh_count());
}

// ---------------- v74: the mosaic-feed pin (engine-side) ----------------
// The twin surface, pinned the texRectInto way: the pointer-free exports
// are exercised as themselves, the pointer-taking paths through the mplane
// impls they wrap (a wasm-linear i32 cannot carry a native test's stack
// address — the export's address decode is the browser battery's proof;
// the C tier's byte-parity differential is test_mosaic_abi's whole job).

test "v74 wasm mosaic surface: the feed end to end, glow loud, names round-trip" {
    // a small scene through the mplane impls: floor sphere + tilted box + glow
    mplane.reset();
    try std.testing.expectEqual(@as(i32, 0), lila_mosaic_count());
    const specs = [_]mosaic.PrimSpec{
        .{ .cz = 10, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 },
        .{ .cx = 0.5, .cy = 0.2, .cz = 8, .kind = .box, .a = 0.6, .b = 0.4, .c = 0.8, .qx = 0, .qy = 0, .qz = 0.3827, .qw = 0.9239 },
        .{ .cx = -0.5, .cy = 0.1, .cz = 9, .kind = .glow, .a = 0.6, .c = 1.2, .rgba = 0x80A0C0D0 },
    };
    try std.testing.expectEqual(mplane.ERR_OK, mplane.build(&specs, specs.len));
    try std.testing.expectEqual(@as(i32, 3), lila_mosaic_count());
    try std.testing.expect(mplane.hotPtr() != null);
    try std.testing.expect(mplane.coldPtr() != null);

    // frame through the twin (no pointers): returns MARKS. The camera sits
    // ON the sphere's axis (z = -0.5) so the probe pins below are hand-clean.
    const marks = lila_mosaic_frame(64, 48, 1.0, 0.75, 0, 0, -0.5);
    try std.testing.expect(marks > 0);
    try std.testing.expectEqual(marks, lila_mosaic_marks());
    try std.testing.expect(mplane.prepPtr() != null);
    try std.testing.expect(mplane.orderPtr() != null);
    var ntx: u32 = 0;
    var nty: u32 = 0;
    mplane.tiles(&ntx, &nty);
    try std.testing.expectEqual(@as(u32, 2), ntx); // 64/32, 48/32
    try std.testing.expectEqual(@as(u32, 2), nty);

    // bins into host-sized native buffers (the impl the export wraps)
    var counts: [4]u16 = undefined;
    var offsets: [5]u32 = undefined;
    const flat = try std.testing.allocator.alloc(u16, @intCast(marks));
    defer std.testing.allocator.free(flat);
    try std.testing.expectEqual(mplane.ERR_OK, mplane.bins(&counts, 4, &offsets, 5, flat.ptr, @intCast(flat.len)));
    try std.testing.expectEqual(@as(u32, @intCast(marks)), offsets[4]);

    // the oracle render (impl) on every tile + the probes
    var hits: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;
    var st: mosaic.Stats = undefined;
    var solid_pixels: u32 = 0;
    var sum_hits: u64 = 0;
    var sum_glow: u64 = 0;
    var ty: u32 = 0;
    while (ty < nty) : (ty += 1) {
        var tx: u32 = 0;
        while (tx < ntx) : (tx += 1) {
            const rows = mplane.renderTile(tx, ty, &hits, hits.len, &st);
            try std.testing.expect(rows > 0);
            sum_hits += st.solid_hits; // stats are per-call: accumulate
            sum_glow += st.glow_adds;
            for (hits[0..@intCast(rows)]) |h| {
                if (h.id != mosaic.NO_HIT) solid_pixels += 1;
            }
        }
    }
    try std.testing.expect(solid_pixels > 32); // the scene actually covers pixels
    try std.testing.expect(sum_hits > 0);
    try std.testing.expect(sum_glow > 0);

    var t: f32 = 0;
    var d: u8 = 0;
    try std.testing.expectEqual(@as(i32, 1), mplane.trace(0, 0, 0, 1, &t, &d));
    try std.testing.expectEqual(@as(f32, 9.5), t); // entry: (10 - 1) - (-0.5)
    var n3: [3]f32 = undefined;
    try std.testing.expectEqual(@as(i32, 0), mplane.normal(0, 0, 0, 1, t, d, &n3));
    try std.testing.expectEqual(@as(f32, -1.0), n3[2]); // facing the camera
    // glow is LOUD, not a lie (emission field, not a surface)
    try std.testing.expectEqual(mplane.ERR_GLOW, mplane.trace(2, 0, 0, 1, &t, &d));
    try std.testing.expectEqual(mplane.ERR_GLOW, mplane.normal(2, 0, 0, 1, 1, 0, &n3));
    // bad ids and the names (the twin surface contract)
    try std.testing.expectEqual(mplane.ERR_BAD_INDEX, mplane.trace(3, 0, 0, 1, &t, &d));
    var name: [16]u8 = undefined;
    try std.testing.expectEqualStrings("glow", name[0..@intCast(mplane.errorName(mplane.ERR_GLOW, &name))]);

    // reset + the not-built ordering (the C contract verbatim)
    lila_mosaic_reset();
    try std.testing.expectEqual(@as(i32, 0), lila_mosaic_count());
    try std.testing.expectEqual(mplane.ERR_NOT_BUILT, mplane.trace(0, 0, 0, 1, &t, &d));
}

test "v74 wasm mosaic installs are hash-blind (the texmap red line, mosaic surface)" {
    const blob = @embedFile("test_v23_fixture.libyte");
    var t: f32 = 0;
    var d: u8 = 0;
    var n3: [3]f32 = undefined;
    var hits: [mosaic.MOSAIC_TILE * mosaic.MOSAIC_TILE]mosaic.Hit = undefined;

    // baseline chain
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob.ptr, blob.len));
    var base: [24]u64 = undefined;
    var f: u32 = 0;
    while (f < 24) : (f += 1) {
        lila_frame();
        base[f] = lila_state_hash();
    }

    // same boot + same frames, with the FULL mosaic pipeline driven every
    // frame from frame 4 on: build, frame, bins (native scratch), oracle
    // render, probes. The plane is outside c.mem — the chain must not move.
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob.ptr, blob.len));
    const specs = [_]mosaic.PrimSpec{
        .{ .cz = 10, .kind = .ellipsoid, .a = 1, .b = 1, .c = 1 },
        .{ .cx = 0.5, .cy = 0.2, .cz = 8, .kind = .box, .a = 0.6, .b = 0.4, .c = 0.8 },
        .{ .cx = -0.5, .cy = 0.1, .cz = 9, .kind = .glow, .a = 0.6, .c = 1.2, .rgba = 0x80A0C0D0 },
    };
    var counts: [4]u16 = undefined;
    var offsets: [5]u32 = undefined;
    var flat: [64]u16 = undefined;
    f = 0;
    while (f < 24) : (f += 1) {
        lila_frame();
        if (f == 4) try std.testing.expectEqual(mplane.ERR_OK, mplane.build(&specs, specs.len));
        if (f >= 4) {
            const marks = lila_mosaic_frame(64, 48, 1.0, 0.75, 0, 0, -0.5);
            try std.testing.expect(marks > 0);
            try std.testing.expectEqual(mplane.ERR_OK, mplane.bins(&counts, 4, &offsets, 5, &flat, flat.len));
            _ = mplane.renderTile(0, 0, &hits, hits.len, null);
            _ = mplane.trace(0, 0.1, 0, 1, &t, &d);
            if (t > 0) _ = mplane.normal(0, 0.1, 0, 1, t, d, &n3);
        }
        try std.testing.expectEqual(base[f], lila_state_hash());
    }

    // the cart-load wipe (the texmap rule, wasm surface): ids are cart-local
    try std.testing.expectEqual(@as(i32, 3), lila_mosaic_count());
    try std.testing.expectEqual(@as(i32, c.ERR_OK), lila_init(blob.ptr, blob.len));
    try std.testing.expectEqual(@as(i32, 0), lila_mosaic_count());
    mplane.reset();
}

// ---------------- B2 texture rasterizer export surface -------------------
// Additive wasm exports used by the B2 textured gate to render the captured
// frame in the wasm tier and compare its RGBA framebuffer bytes with native.
// ---------------- Slice C1 HUD glyph plane export surface --------------
// Additive wasm export used by scripts/test_hud.sh to compare the dynamic
// label plane (outside c.mem) against the native runner's HUDPIN checksum.
export fn lila_hud_checksum() u64 {
    return @import("engine.zig").uiTextChecksum();
}

export fn lila_hud_ink() u32 {
    return @import("engine.zig").uiTextInk();
}

export fn lila_tex_capture(on: u32) void {
    @import("texraster.zig").capture = on != 0;
}

export fn lila_tex_render() void {
    @import("texraster.zig").renderFrame();
}

export fn lila_tex_checksum() u64 {
    return @import("texraster.zig").last_checksum;
}

export fn lila_tex_fb_ptr() i32 {
    return @intCast(@intFromPtr(@import("texraster.zig").fbSlice().ptr));
}

export fn lila_tex_fb_len() i32 {
    return @intCast(@import("texraster.zig").fbSlice().len);
}

// ---------------- Slice D1 mixer output export surface -----------------
// No audio device is needed in wasm: the cart's AUDIO_MIX calls fill the
// same deterministic stereo capture buffer as native, and the host reads it
// through these pointers and compares the WAV bytes with interp/AOT.
export fn lila_audio_reset_d1() void {
    audio.d1Reset();
}

export fn lila_audio_out_l_ptr() i32 {
    return @intCast(@intFromPtr(audio.d2OutL().ptr));
}

export fn lila_audio_out_r_ptr() i32 {
    return @intCast(@intFromPtr(audio.d2OutR().ptr));
}

export fn lila_audio_out_frames() i32 {
    return @intCast(audio.d2OutFrames());
}

export fn lila_audio_sample_bytes() i32 {
    return @intCast(audio.SAMPLE_BYTES);
}

export fn lila_audio_state_bytes() i32 {
    return @intCast(audio.d1VoiceBytes());
}

// ---------------- Slice 3a: UI host event / frame exports ----------------
// Additive exports used by web/ui_host.js and scripts/ui_host_test.mjs.
// They forward directly to runtime/src/ui_controls.zig (OutArena .ui state)
// and never change the cart/hidden-array ABI.
const ui_controls = @import("ui_controls.zig");
var ui_rgba: [ui_controls.W * ui_controls.H * 4]u8 align(4) = undefined;

export fn lila_ui_active() i32 {
    return if (ui_controls.active()) 1 else 0;
}
export fn lila_ui_width() i32 {
    return @intCast(ui_controls.W);
}
export fn lila_ui_height() i32 {
    return @intCast(ui_controls.H);
}
export fn lila_ui_pointer(x: f32, y: f32, down: i32) void {
    ui_controls.hostPointer(x, y, down);
}
export fn lila_ui_wheel(delta: f32) void {
    ui_controls.hostWheel(delta);
}
export fn lila_ui_hit(x: f32, y: f32) i32 {
    return ui_controls.hostHit(x, y);
}
export fn lila_ui_hit_is_scroll(x: f32, y: f32) i32 {
    const id = ui_controls.hostHit(x, y);
    return if (id >= 0 and ui_controls.hostKind(id) == 1) 1 else 0;
}
export fn lila_ui_focus() i32 {
    return ui_controls.hostFocus();
}
export fn lila_ui_focus_kind() i32 {
    return ui_controls.hostFocusKind();
}
export fn lila_ui_focus_is_text() i32 {
    return ui_controls.hostFocusIsText();
}
export fn lila_ui_kind(id: i32) i32 {
    return ui_controls.hostKind(id);
}
export fn lila_ui_text_char(id: i32, ch: i32) void {
    ui_controls.hostTextChar(id, ch);
}
export fn lila_ui_text_key(id: i32, code: i32) void {
    ui_controls.hostTextKey(id, code);
}
export fn lila_ui_text_shift(id: i32, down: i32) void {
    ui_controls.hostTextShift(id, down);
}
export fn lila_ui_scroll(id: i32) f32 {
    return ui_controls.hostScroll(id);
}
export fn lila_ui_scroll_max(id: i32) f32 {
    return ui_controls.hostScrollMax(id);
}
export fn lila_ui_slider(id: i32) f32 {
    return ui_controls.hostSlider(id);
}
export fn lila_ui_select_index(id: i32) i32 {
    return ui_controls.hostSelectIndex(id);
}
export fn lila_ui_select_open(id: i32) i32 {
    return ui_controls.hostSelectOpen(id);
}
export fn lila_ui_tab_index(id: i32) i32 {
    return ui_controls.hostTabIndex(id);
}
export fn lila_ui_text_len(id: i32) i32 {
    return ui_controls.hostTextLen(id);
}
export fn lila_ui_text_char_at(id: i32, pos: i32) i32 {
    return ui_controls.hostTextCharAt(id, pos);
}
export fn lila_ui_text_submitted(id: i32) i32 {
    return ui_controls.hostTextSubmitted(id);
}
export fn lila_ui_tree_index(id: i32) i32 {
    return ui_controls.hostTreeIndex(id);
}
export fn lila_ui_editor_dirty() i32 {
    return ui_controls.exec(102, &[_]i32{});
}
export fn lila_ui_gizmo_pointer_down(x: f32, y: f32) i32 {
    return ui_controls.hostGizmoDown(x, y);
}
export fn lila_ui_gizmo_pointer_move(x: f32, y: f32) i32 {
    return ui_controls.hostGizmoMove(x, y);
}
export fn lila_ui_gizmo_pointer_up() i32 {
    return ui_controls.hostGizmoUp();
}
export fn lila_ui_gizmo_axis() i32 {
    return ui_controls.hostGizmoAxis();
}
export fn lila_ui_gizmo_active() i32 {
    return ui_controls.hostGizmoActive();
}
export fn lila_ui_gizmo_origin_x() f32 {
    return ui_controls.hostGizmoOrigin(0);
}
export fn lila_ui_gizmo_origin_y() f32 {
    return ui_controls.hostGizmoOrigin(1);
}
export fn lila_ui_gizmo_origin_z() f32 {
    return ui_controls.hostGizmoOrigin(2);
}
export fn lila_ui_fsm_pan(dx: f32, dy: f32) void {
    ui_controls.hostFsmPan(dx, dy);
}

export fn lila_ui_fsm_sel_kind() i32 {
    return ui_controls.hostFsmSelKind();
}

export fn lila_ui_fsm_sel_index() i32 {
    return ui_controls.hostFsmSelIndex();
}

export fn lila_ui_fsm_dirty() i32 {
    return ui_controls.hostFsmDirty();
}

export fn lila_ui_fsm_set_node(i: i32, x: f32, y: f32) void {
    ui_controls.hostFsmSetNode(i, x, y);
}

export fn lila_ui_fsm_node_x(i: i32) f32 {
    return ui_controls.hostFsmNodeX(i);
}

export fn lila_ui_fsm_node_y(i: i32) f32 {
    return ui_controls.hostFsmNodeY(i);
}

// Slice 6b: animation timeline editor probes (all read/write unhashed UI state).
export fn lila_ui_anim_sel_kind() i32 {
    return ui_controls.hostAnimSelKind();
}
export fn lila_ui_anim_sel_index() i32 {
    return ui_controls.hostAnimSelIndex();
}
export fn lila_ui_anim_dirty() i32 {
    return ui_controls.hostAnimDirty();
}
export fn lila_ui_anim_track_count() i32 {
    return ui_controls.hostAnimTrackCount();
}
export fn lila_ui_anim_key_count() i32 {
    return ui_controls.hostAnimKeyCount();
}
export fn lila_ui_anim_duration() i32 {
    return ui_controls.hostAnimDuration();
}
export fn lila_ui_anim_playhead() i32 {
    return ui_controls.hostAnimPlayhead();
}
export fn lila_ui_anim_set_playhead(tick: i32) void {
    ui_controls.hostAnimSetPlayhead(tick);
}
export fn lila_ui_anim_kf_tick(i: i32) i32 {
    return ui_controls.hostAnimKfTick(i);
}
export fn lila_ui_anim_kf_value(i: i32) f32 {
    return ui_controls.hostAnimKfValue(i);
}
export fn lila_ui_anim_drag_active() i32 {
    return ui_controls.hostAnimDragActive();
}

export fn lila_ui_undo_steps() i32 {
    return ui_controls.hostUndoSteps();
}
export fn lila_ui_undo_cursor() i32 {
    return ui_controls.hostUndoCursor();
}
/// FNV-1a over every live entity's dense row (transform cells are inside).
/// Read-only on c.mem; the gizmo/undo gate uses it to prove Ctrl+Z restores
/// the scene transform cells byte-for-byte.
export fn lila_ui_transform_hash() u64 {
    // Slice 6a: hash the SceneNode transform rows only (entity type 0 in
    // scene-lowered carts), not other live entity types such as FsmState
    // whose clip/state advance every sim tick. UI selection/undo must leave
    // these scene transform cells byte-identical.
    const dense_base = @import("layout.zig").addr(.dense);
    const ents = @import("entity.zig");
    var h: u64 = 0xcbf29ce484222325;
    if (c.n_entities == 0) return h;
    var i: u32 = 0;
    while (i < c.MAX_ENT) : (i += 1) {
        if (!ents.isAlive(0, i)) continue;
        const base = dense_base + i * 64;
        for (c.mem[base .. base + 64]) |b| {
            h ^= b;
            h *%= 0x100000001b3;
        }
    }
    return h;
}
export fn lila_ui_editor_save_seq() i32 {
    return ui_controls.exec(115, &[_]i32{});
}
export fn lila_ui_editor_export_len() i32 {
    return ui_controls.editorExportLen();
}
export fn lila_ui_editor_export_ptr() i32 {
    const p = ui_controls.editorExportPtr() orelse return 0;
    return @intCast(@intFromPtr(p));
}
/// Convert the last drawn UI frame to RGBA8 in a static staging buffer and
/// return its linear wasm address (0 before the first dom_ui_draw frame).
export fn lila_ui_present_rgba() i32 {
    if (!ui_controls.packRgba(ui_rgba[0..])) return 0;
    return @intCast(@intFromPtr(&ui_rgba));
}

// ---------------- Slice 5: liblila_hal WASM ABI ----------------
const hal = @import("lila_hal.zig");
fn halPtr(off: i32) [*]u8 {
    const u: u32 = @bitCast(off);
    return @ptrFromInt(@as(usize, u));
}
export fn lila_hal_init(ptr: [*]const u8, len: u32) i32 {
    return hal.init(ptr[0..len]);
}
export fn lila_hal_version() i32 {
    return hal.version();
}
export fn lila_hal_submit_meshlets(off: i32, count: u32) i32 {
    return hal.submit_meshlets(halPtr(off)[0 .. @as(usize, count) * 28], count);
}
export fn lila_hal_submit_analytic(kind: i32, a: i32, b: i32, cc: i32, d: i32, rgba: u32) i32 {
    return hal.submit_analytic(kind, a, b, cc, d, rgba);
}
export fn lila_hal_submit_hud_glyphs(off: i32, count: u32) i32 {
    return hal.submit_hud_glyphs(halPtr(off)[0 .. @as(usize, count) * 20], count);
}
export fn lila_hal_submit_2d_quads(off: i32, count: u32) i32 {
    return hal.submit_2d_quads(halPtr(off)[0 .. @as(usize, count) * 20], count);
}
export fn lila_hal_present_rgba(off: i32, out_len: u32) i32 {
    return hal.present_rgba(halPtr(off)[0..@as(usize, out_len)]);
}
export fn lila_hal_play_spatial_voice(src_x: i32, src_z: i32, listen_x: i32, listen_z: i32, gain_q8: i32, wave: i32, freq_hz: i32, duration_ms: i32) i32 {
    return hal.play_spatial_voice(src_x, src_z, listen_x, listen_z, gain_q8, wave, freq_hz, duration_ms);
}
export fn lila_hal_pull_audio(off: i32, samples: u32) i32 {
    const p: [*]i16 = @ptrCast(@alignCast(halPtr(off)));
    return hal.pull_audio(p[0..@as(usize, samples)]);
}
export fn lila_hal_read_input() u32 {
    return hal.read_input();
}
export fn lila_hal_step_tick() i32 {
    return hal.step_tick();
}
export fn lila_hal_state_hash(frame: u32) u64 {
    return hal.state_hash(frame);
}
export fn lila_hal_snapshot_size() i32 {
    return @intCast(hal.snapshot_size());
}
export fn lila_hal_snapshot_save(off: i32, len: i32) i32 {
    if (len < 0) return -1;
    return hal.snapshot_save(halPtr(off)[0..@as(usize, @intCast(len))]);
}
export fn lila_hal_snapshot_load(off: i32, len: i32) i32 {
    if (len < 0) return -1;
    return hal.snapshot_load(halPtr(off)[0..@as(usize, @intCast(len))]);
}
