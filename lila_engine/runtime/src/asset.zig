//! asset.zig — the v24 ASSET PLANE (P24 plane split).
//!
//! THE ARCHITECTURE CLAIM THIS MODULE PROVES: bulk content does NOT have to
//! cost state. Everything in c.mem is hashed every frame (stateHash), copied
//! by every snapshot, restored by every rollback — the flat-image contract
//! that buys bit-exact time travel. That contract is PRICELESS for state,
//! and UNAFFORDABLE for content: at P24+ scale a world's textures, meshes
//! and streamed audio would dwarf the state image, and hashing them 60x a
//! second is pure waste — they are LOAD-TIME CONSTANTS, not timeline state.
//!
//! So the plane lives OUTSIDE c.mem, following the doctrine spatial.zig
//! already established for engine scratch ("never in c.mem, never hashed,
//! never snapshotted") — with one difference: it is CONTENT, persistent
//! across frames and host-visible, not per-frame scratch.
//!
//!   * never hashed    — stateHash covers c.mem only; filling the plane with
//!                       garbage cannot move a single hash-chain link.
//!   * never snapshotted — save-states stay 2MB regardless of content size;
//!                       rollback restores happen at frame-boundaries where
//!                       the plane's CONTENT is the same "cartridge identity"
//!                       before and after (like the code section: you do not
//!                       roll back the ROM to roll back the timeline).
//!   * loader-fed      — the v11 ASSET trailer copies the cartridge's
//!                       embedded blob here BEFORE init() runs; the game
//!                       reads it with asset(i) (OP_AREAD). The plane is
//!                       ZEROED at load first, so reads past the loaded
//!                       extent are deterministically 0 everywhere.
//!   * host-fed         — lila_asset_ptr/size let a host stream its own
//!                       content in (P25 GPU textures, P26 glTF imports).
//!                       Host writes belong at boot (before the first
//!                       frame), exactly like lila_write32's contract:
//!                       mid-timeline writes diverge recorded replays.
//!
//! P24's "don't just raise MEM_MB" rule is enforced structurally now: bulk
//! content has a PLACE TO LIVE that costs zero per-frame time, and the only
//! way into the hashed image remains the explicit address map in core.zig.

const std = @import("std");
const c = @import("core.zig");
const cfg = @import("engine_config.zig");

/// The plane. Sized once per profile (ASSET_MB knob; default 16, big 64,
/// huge 128). Static, engine-owned, outside c.mem — its address never
/// appears in any hash, snapshot, rollback or wire format.
pub var plane: [PLANE_SIZE]u8 align(16) = [_]u8{0} ** PLANE_SIZE;

pub const PLANE_SIZE: u32 = cfg.ASSET_MB * 1024 * 1024;

/// Loaded extent in BYTES (word-aligned). Loader-written; the host may
/// extend it after streaming its own content (lila_asset_len is
/// read-only). Reads past n_bytes land on zeroed bytes = deterministic 0.
pub var n_bytes: u32 = 0;

/// Zero the plane and install a blob at offset 0. Called by the loader's
/// v11 ASSET trailer (per cart load — one-time cost, not per frame).
/// Returns ERR_LIMIT_ASSET when the blob does not fit the profile's plane.
pub fn load(blob: []const u8) i32 {
    if (blob.len > PLANE_SIZE) return c.ERR_LIMIT_ASSET;
    @memset(plane[0..PLANE_SIZE], 0);
    @memcpy(plane[0..blob.len], blob);
    n_bytes = @intCast(blob.len);
    return 0;
}

/// OP_AREAD semantics: word i of the plane. Soft-lands to 0 past the loaded
/// extent (bytes there are zeroed at load) and past the plane itself
/// (bounds-checked against the static size — a runaway index can never read
/// adjacent memory). PURE: same plane bytes in, same word out, every call.
pub inline fn word(i: u32) u32 {
    // compare the WORD index (not a byte offset — i*4 can overflow u32 for
    // runaway indices, and a wrapped offset would alias word 0)
    if (i > (PLANE_SIZE - 4) / 4) return 0;
    const w = i * 4;
    return std.mem.readInt(u32, plane[w..][0..4], .little);
}

pub inline fn size() u32 {
    return PLANE_SIZE;
}
