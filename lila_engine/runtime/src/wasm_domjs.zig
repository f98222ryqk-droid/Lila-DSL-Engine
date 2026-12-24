//! General wasm entry for browser-JS (DOM_OP / js_front) carts.
//!
//! Build: zig build-exe src/wasm_domjs.zig -target wasm32-freestanding
//!        -mcpu=generic+simd128 -fno-entry -rdynamic -O ReleaseSmall
//! It exports the complete standard LILA wasm ABI (through wasm.zig) plus
//! the frame the browser-JS runtime draws (the general DOM/WebGL frame of
//! `dom_js.zig`), so any web host can present it:
//!   lila_js_frame_ptr() -> linear address of 512x384 RGB bytes
//!   lila_js_frame_w()   -> frame width
//!   lila_js_frame_h()   -> frame height
//!   lila_js_active()    -> 1 when the loaded cart uses the browser-JS runtime
//! These are thin getters over dom_js.zig; no game logic lives here.

comptime {
    _ = @import("wasm.zig");
}

const js = @import("dom_js.zig");

/// Linear address of the current RGB frame (w*h*3 bytes, row-major, top first).
export fn lila_js_frame_ptr() i32 {
    return @intCast(@intFromPtr(js.frameRGB().ptr));
}

export fn lila_js_frame_w() i32 {
    return @intCast(js.frameWidth());
}

export fn lila_js_frame_h() i32 {
    return @intCast(js.frameHeight());
}

export fn lila_js_active() i32 {
    return if (js.isActive()) 1 else 0;
}
