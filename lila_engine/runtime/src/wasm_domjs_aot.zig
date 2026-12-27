//! Slice E7: browser-JS engine wasm with the AOT-compiled cart linked in.
//!
//! Same runtime exports/memory/table as `wasm_domjs.zig`; the generated cart
//! (from `lilac aot` -> C -> wasm32) is linked into the same module so its
//! compiled functions work directly on the live linear-arena state.  The host
//! calls `lila_cart_aot_install()` before `lila_init()`: every Lila function
//! call now goes through `aotInvoke`, which invokes the generated table entry
//! (and pops the frame exactly once).  Non-lowered opcodes keep the universal
//! interpreter fallback inside the same module.
//!
//! Build: scripts/build_web_js_wasm.sh --glreal (see scripts/wasm_aot_build.py).
comptime {
    _ = @import("wasm_domjs.zig");
}
const vm = @import("vm.zig");
const ent = @import("entity.zig");

extern fn lila_aot_call(fi: i32, st: *anyopaque) callconv(.c) i32;
extern fn lila_aot_cart_len() callconv(.c) u32;
extern fn lila_aot_cart_hash_lo() callconv(.c) u32;
extern fn lila_aot_cart_hash_hi() callconv(.c) u32;

/// Identity of the cart bytes the linked AOT table was generated for. The
/// host compares the loaded .libyte bytes with these before installing AOT;
/// a different cart uses the interpreter fallback in the same module.
export fn lila_cart_aot_cart_len() u32 { return lila_aot_cart_len(); }
export fn lila_cart_aot_cart_hash_lo() u32 { return lila_aot_cart_hash_lo(); }
export fn lila_cart_aot_cart_hash_hi() u32 { return lila_aot_cart_hash_hi(); }

fn aotInvoke(fi: u32) callconv(.c) void {
    const s = vm.statePtr();
    const native = lila_aot_call(@intCast(fi), @ptrCast(s));
    if (native != 0) vm.pop_frame();
}

/// Install the linked cart AOT table as the VM dispatch hook. Returns 1.
export fn lila_cart_aot_install() i32 {
    vm.aot_invoke = &aotInvoke;
    return 1;
}

export fn lila_cart_aot_uninstall() void {
    vm.aot_invoke = null;
}

// 32-bit typed-global helpers the generated C calls; lila_c.zig is not part
// of the wasm_domjs module, so provide the same two leaves here.
export fn lila_global_read(tf: u32) i32 { return ent.globalLoad(tf); }
export fn lila_global_write(tf: u32, v: i32) void { ent.globalStore(tf, v); }
