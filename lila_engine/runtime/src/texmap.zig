//! texmap.zig — v29 TEXTURE MAPPING PLANE.
//!
//! THE ARCHITECTURE CLAIM THIS MODULE PROVES: render interpretation is not
//! simulation state. FORGE decides each sprite's texture (atlas rect, PGX
//! geometry, host-block bytes) at FORGE time — but the cartridge is
//! byte-identical forever (the manifest carries libyte_sha256; re-forging
//! never touches a simulation byte). The GPU host owns the atlas pixels and
//! the PGX quads; what the ENGINE can own, cheaply and safely, is the
//! sprite -> atlas-rect MAPPING the host installs at boot so the render
//! loop never parses a manifest per frame.
//!
//! So the plane follows the v23 pointer-overlay doctrine exactly:
//!   * OUTSIDE c.mem — static, never hashed, never snapshotted, never on
//!     the wire. stateHash cannot see it (pinned by test_v29texmap).
//!   * host-installed at boot (before the first frame, like overlay
//!     installs); a fresh cart load CLEARS it (a stale rect mapping a new
//!     cart's sprite ids would be a silent content bug, so the loader
//!     resets the plane on every load).
//!   * read-only for the engine: drawSprite does NOT consult it (the
//!     stream keeps painting flat polys — no CPU renderer exists since
//!     v66; the stream IS the record); only hosts read the rects. The
//!     engine merely STORES the mapping,
//!     the same way it stores overlay pointers without rendering with
//!     them.
//!
//! WHERE THE PIXELS LIVE: not here. The atlas page is a host-owned GPU
//! upload (or any host texture store) built from the forgepack's ATL1
//! section; this plane only maps sprite ids to rects in that page. PGX
//! sprites never install a rect (their texture IS geometry — the host
//! builds quads from the PGX1 section instead).

const std = @import("std");
const c = @import("core.zig");

/// One atlas placement: the sprite's texture occupies this rect of the
/// host's page. Extern-C: hosts read it back through lila_texture_rect.
pub const Rect = extern struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

comptime {
    if (@sizeOf(Rect) != 8) @compileError("Rect must be 8 bytes (host ABI)");
}

var rects: [c.MAX_SPRITES]Rect = undefined;
var installed: [c.MAX_SPRITES]bool = [_]bool{false} ** c.MAX_SPRITES;
var n_installed: u32 = 0;

/// Loader hook: every cart load clears the plane. Installs belong to the
/// (manifest, forgepack) pairing of the PREVIOUS cart — ids are
/// meaningless across loads. Called from loader.loadInner.
pub fn reset() void {
    @memset(&installed, false);
    n_installed = 0;
}

/// Host install (boot-time): sprite -> rect in the host's atlas page.
/// rc 0 ok; -1 bad sprite id. Re-install overwrites (re-forge support).
/// NOTE: like overlay installs, writes belong at boot — a mid-timeline
/// install does not diverge the hash chain (nothing here is hashed), but
/// it changes what the GPU draws mid-replay, so hosts install at boot.
pub fn install(sprite: u16, x: u16, y: u16, w: u16, h: u16) i32 {
    if (sprite >= c.MAX_SPRITES) return -1;
    if (!installed[sprite]) n_installed += 1;
    installed[sprite] = true;
    rects[sprite] = .{ .x = x, .y = y, .w = w, .h = h };
    return 0;
}

/// Host read: the rect for `sprite`, or null. The engine never calls
/// this in its own frame path — it exists so C hosts avoid per-frame
/// manifest lookups (the same "engine stores, host renders" split as
/// the overlay plane).
pub fn rect(sprite: u16) ?Rect {
    if (sprite >= c.MAX_SPRITES) return null;
    if (!installed[sprite]) return null;
    return rects[sprite];
}

pub fn count() u32 {
    return n_installed;
}
