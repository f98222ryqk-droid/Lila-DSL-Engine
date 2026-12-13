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
// SPEC_HASH 0x87220a7cb387dbd8 — FNV-1a over the spec's canonical form; the SAME
// constant is stamped into every artifact and cross-pinned by the gates.

const std = @import("std");
const mosaic = @import("mosaic.zig");
const drawq = @import("drawq_plane.zig");
const core = @import("core.zig"); // the interpreter-side OP_* constants (the cross-pin target)

/// FNV-1a over the spec's canonical form — the SAME constant as
/// compiler/src/gen_spec_registry.rs (gen_spec_gates.rs reads this file
/// off disk and compares; render_gate.sh step 0 greps both).
pub const SPEC_HASH: u64 = 0x87220a7cb387dbd8;
pub const SPEC_HASH_HEX: []const u8 = "87220a7cb387dbd8";

pub const TokenSemantics = enum {
    // `ignored` — first used by [spec/render_spec.toml:1461] sphere
    ignored,
    // `half_length_q8` — first used by [spec/render_spec.toml:1481] capsule
    half_length_q8,
};

pub const BinStrategy = enum {
    // `exact_conic` — [spec/render_spec.toml:1461] sphere
    exact_conic,
    // `sphere_exact` — [spec/render_spec.toml:1471] glow
    sphere_exact,
    // `capsule_union` — [spec/render_spec.toml:1481] capsule
    capsule_union,
    // `box_hull` — [spec/render_spec.toml:1491] box
    box_hull,
};

/// One primitive's registry row — routing only (R4: the math is
/// handwritten in mosaic.zig at `zig_solver`)
pub const PrimSpec = struct {
    name: []const u8,
    /// the ABI-8 wire byte — cross-pinned against mosaic.Kind below
    wire: u8,
    /// the mosaic.zig Kind member name (the cross-pin target)
    zig_kind: []const u8,
    zig_solver: []const u8,
    wgsl_solver: []const u8,
    bin: BinStrategy,
    token: TokenSemantics,
    /// false for a mesh archetype (the meshlet path, no analytic solve)
    analytic: bool,
    spec_line: u32,
};

/// the primitive vocabulary, in spec order (6 primitives)
pub const prims = [6]PrimSpec{
    // [spec/render_spec.toml:1461] primitive sphere (wire 0)
    // the ellipsoid kind under the a == b == c archetype contract
    .{ .name = "sphere", .wire = 0, .zig_kind = "ellipsoid", .zig_solver = "mosaic.solveQuad", .wgsl_solver = "solve_quad", .bin = .exact_conic, .token = .ignored, .analytic = true, .spec_line = 1461 },
    // [spec/render_spec.toml:1471] primitive glow (wire 7)
    // the emission field — deliberately unoccluded (starfield doctrine)
    .{ .name = "glow", .wire = 7, .zig_kind = "glow", .zig_solver = "mosaic.renderTileCore", .wgsl_solver = "glow_sums", .bin = .sphere_exact, .token = .ignored, .analytic = true, .spec_line = 1471 },
    // [spec/render_spec.toml:1481] primitive capsule (wire 8)
    // the spherocylinder — characters/lasers (wave 2)
    .{ .name = "capsule", .wire = 8, .zig_kind = "capsule", .zig_solver = "mosaic.capsuleTraceVec", .wgsl_solver = "capsule_union", .bin = .capsule_union, .token = .half_length_q8, .analytic = true, .spec_line = 1481 },
    // [spec/render_spec.toml:1491] primitive box (wire 5)
    // the oriented architectural primitive — walls/floors (wave 2)
    .{ .name = "box", .wire = 5, .zig_kind = "box", .zig_solver = "mosaic.boxTraceVec", .wgsl_solver = "box_slabs", .bin = .box_hull, .token = .ignored, .analytic = true, .spec_line = 1491 },
    // [spec/render_spec.toml:1501] primitive cylinder (wire 1)
    // the analytic cylinder under the r == a == b archetype contract
    .{ .name = "cylinder", .wire = 1, .zig_kind = "cylinder", .zig_solver = "mosaic.tracePrim", .wgsl_solver = "cylinder_quad", .bin = .exact_conic, .token = .ignored, .analytic = true, .spec_line = 1501 },
    // [spec/render_spec.toml:1511] primitive mesh (wire 9)
    // a mesh archetype drawn through the meshlet path (no analytic solve)
    .{ .name = "mesh", .wire = 9, .zig_kind = "mesh", .zig_solver = "render3d.draw3d", .wgsl_solver = "mesh_surface", .bin = .box_hull, .token = .ignored, .analytic = false, .spec_line = 1511 },
};

/// the drawq row's packed size (spec/render_spec.toml:1528)
pub const DRAWQ_ROW_BYTES: u32 = 64;
/// the row alignment: every row starts on this boundary
pub const DRAWQ_ROW_ALIGN: u32 = 64;
/// the .libyte version that carries the 64 B row (older carts keep 24 B)
pub const DRAWQ_ROW_WIRE_VER: u8 = 19;
pub const DrawqKindSpec = struct { name: []const u8, id: u8, prim: []const u8, spec_line: u32 };

/// the six row kinds, in spec order (6 kinds)
pub const drawq_kinds = [6]DrawqKindSpec{
    // [spec/render_spec.toml:1541] drawq_kind sphere
    .{ .name = "sphere", .id = 0, .prim = "sphere", .spec_line = 1541 },
    // [spec/render_spec.toml:1547] drawq_kind glow
    .{ .name = "glow", .id = 1, .prim = "glow", .spec_line = 1547 },
    // [spec/render_spec.toml:1553] drawq_kind box
    .{ .name = "box", .id = 2, .prim = "box", .spec_line = 1553 },
    // [spec/render_spec.toml:1559] drawq_kind cylinder
    .{ .name = "cylinder", .id = 3, .prim = "cylinder", .spec_line = 1559 },
    // [spec/render_spec.toml:1565] drawq_kind capsule
    .{ .name = "capsule", .id = 4, .prim = "capsule", .spec_line = 1565 },
    // [spec/render_spec.toml:1571] drawq_kind mesh
    .{ .name = "mesh", .id = 5, .prim = "mesh", .spec_line = 1571 },
};

/// look up a row kind's wire id by name
pub fn drawqKindId(n: []const u8) ?u8 {
    for (drawq_kinds) |k| { if (std.mem.eql(u8, k.name, n)) return k.id; }
    return null;
}

/// the mosaic Kind a row kind routes to (null for mesh)
pub fn drawqKindPrim(id: u8) ?[]const u8 {
    for (drawq_kinds) |k| { if (k.id == id) return k.prim; }
    return null;
}

/// one IR type spelling: generated name, the .lila spelling, the storage width
pub const IrTypeSpec = struct { name: []const u8, lila: []const u8, storage: []const u8, spec_line: u32 };

/// every declared IR type spelling, in spec order (1 types)
pub const ir_types = [1]IrTypeSpec{
    // [spec/render_spec.toml:1585] ir_type sector_f32
    .{ .name = "sector_f32", .lila = "sector_f32", .storage = "f32", .spec_line = 1585 },
};

/// the front-end's f32 position spelling (spec/render_spec.toml:1585)
pub const sector_f32_spelling = "sector_f32";
/// the scalar width behind that spelling
pub const sector_f32_storage = "f32";

comptime {
    // the 64 B row IS the runtime struct: size, alignment and kind offset
    if (@sizeOf(drawq.Row64) != DRAWQ_ROW_BYTES)
        @compileError("drawq.Row64 drifted from the spec's drawq_row bytes");
    if (@sizeOf(drawq.Row64) % DRAWQ_ROW_ALIGN != 0)
        @compileError("drawq.Row64's size is not a multiple of the spec's drawq_row align");
    if (@offsetOf(drawq.Row64, "kind") != 22)
        @compileError("drawq.Row64.kind drifted from offset 22");
    for (drawq_kinds, 0..) |a, i| {
        if (a.id >= 64) @compileError("drawq kind id must leave 63..255 free");
        for (drawq_kinds[i + 1 ..]) |b| if (a.id == b.id)
            @compileError("spec/render_spec.toml: duplicate drawq kind id");
    }
}

/// look up by wire byte (the drawq plane's slotKind consumer)
pub fn byWire(w: u8) ?*const PrimSpec {
    for (&prims) |*p| {
        if (p.wire == w) return p;
    }
    return null;
}

/// look up by DSL name
pub fn byName(n: []const u8) ?*const PrimSpec {
    for (&prims) |*p| {
        if (std.mem.eql(u8, p.name, n)) return p;
    }
    return null;
}

/// One style node's routing row (the kernel math is render_emit.rs — R4)
pub const StyleNodeSpec = struct {
    name: []const u8,
    dsl_field: []const u8,
    kernel: bool,
    spec_line: u32,
};

/// the style node set, in spec order (5 nodes)
pub const style_nodes = [5]StyleNodeSpec{
    // [spec/render_spec.toml:1604] style_node light
    // flat = no shaping; cel = the multi-band toon step (thresholds squared-form, sign-guarded)
    .{ .name = "light", .dsl_field = "light", .kernel = true, .spec_line = 1604 },
    // [spec/render_spec.toml:1617] style_node sun
    // the integer direction, f64-normalized, rounded once at emission (S7)
    .{ .name = "sun", .dsl_field = "sun", .kernel = true, .spec_line = 1617 },
    // [spec/render_spec.toml:1626] style_node ramp
    // the piecewise-linear curve baked to three per-channel LUTs (S8)
    .{ .name = "ramp", .dsl_field = "ramp", .kernel = true, .spec_line = 1626 },
    // [spec/render_spec.toml:1632] style_node fog
    // the depth blend — surface law, the no-winner branch stays unfogged
    .{ .name = "fog", .dsl_field = "fog", .kernel = true, .spec_line = 1632 },
    // [spec/render_spec.toml:1642] style_node quantize
    // the output posterize — gr..gb only, alpha is coverage (never quantized)
    .{ .name = "quantize", .dsl_field = "quantize", .kernel = true, .spec_line = 1642 },
};

pub const OpcodeSpec = struct {
    name: []const u8,
    code: u8,
    /// the AOT posture: "all" | "c" | "llvm" | "bridge"
    tier: []const u8,
    /// a reserved slot (never emitted, no core.zig OP_* const)
    reserved: bool,
    wire_min_ver: u32,
    spec_line: u32,
};

/// the opcode set, in spec order (225 opcodes — v81: the full table)
pub const opcodes = [225]OpcodeSpec{
    // [spec/render_spec.toml:75] opcode NOP (0x00)
    .{ .name = "NOP", .code = 0, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 75 },
    // [spec/render_spec.toml:81] opcode PUSH_S8 (0x01)
    .{ .name = "PUSH_S8", .code = 1, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 81 },
    // [spec/render_spec.toml:87] opcode PUSH_POOL (0x02)
    .{ .name = "PUSH_POOL", .code = 2, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 87 },
    // [spec/render_spec.toml:93] opcode LD_LOCAL (0x03)
    .{ .name = "LD_LOCAL", .code = 3, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 93 },
    // [spec/render_spec.toml:100] opcode ST_LOCAL (0x04)
    .{ .name = "ST_LOCAL", .code = 4, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 100 },
    // [spec/render_spec.toml:107] opcode LD_GLBL (0x05)
    .{ .name = "LD_GLBL", .code = 5, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 107 },
    // [spec/render_spec.toml:114] opcode ST_GLBL (0x06)
    .{ .name = "ST_GLBL", .code = 6, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 114 },
    // [spec/render_spec.toml:121] opcode LD_ENT (0x07)
    .{ .name = "LD_ENT", .code = 7, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 121 },
    // [spec/render_spec.toml:128] opcode ST_ENT (0x08)
    .{ .name = "ST_ENT", .code = 8, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 128 },
    // [spec/render_spec.toml:135] opcode ADD_F (0x09)
    .{ .name = "ADD_F", .code = 9, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 135 },
    // [spec/render_spec.toml:141] opcode SUB_F (0x0A)
    .{ .name = "SUB_F", .code = 10, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 141 },
    // [spec/render_spec.toml:147] opcode MUL_F (0x0B)
    .{ .name = "MUL_F", .code = 11, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 147 },
    // [spec/render_spec.toml:153] opcode DIV_F (0x0C)
    .{ .name = "DIV_F", .code = 12, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 153 },
    // [spec/render_spec.toml:159] opcode ADD_I (0x0D)
    .{ .name = "ADD_I", .code = 13, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 159 },
    // [spec/render_spec.toml:165] opcode SUB_I (0x0E)
    .{ .name = "SUB_I", .code = 14, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 165 },
    // [spec/render_spec.toml:171] opcode MUL_I (0x0F)
    .{ .name = "MUL_I", .code = 15, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 171 },
    // [spec/render_spec.toml:177] opcode DIV_I (0x10)
    .{ .name = "DIV_I", .code = 16, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 177 },
    // [spec/render_spec.toml:183] opcode MOD_I (0x11)
    .{ .name = "MOD_I", .code = 17, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 183 },
    // [spec/render_spec.toml:189] opcode AND_I (0x12)
    .{ .name = "AND_I", .code = 18, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 189 },
    // [spec/render_spec.toml:195] opcode OR_I (0x13)
    .{ .name = "OR_I", .code = 19, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 195 },
    // [spec/render_spec.toml:201] opcode XOR_I (0x14)
    .{ .name = "XOR_I", .code = 20, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 201 },
    // [spec/render_spec.toml:207] opcode SHL (0x15)
    .{ .name = "SHL", .code = 21, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 207 },
    // [spec/render_spec.toml:213] opcode SHR (0x16)
    .{ .name = "SHR", .code = 22, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 213 },
    // [spec/render_spec.toml:219] opcode AND_B (0x17)
    .{ .name = "AND_B", .code = 23, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 219 },
    // [spec/render_spec.toml:225] opcode OR_B (0x18)
    .{ .name = "OR_B", .code = 24, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 225 },
    // [spec/render_spec.toml:231] opcode NOT_B (0x19)
    .{ .name = "NOT_B", .code = 25, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 231 },
    // [spec/render_spec.toml:237] opcode NEG (0x1A)
    .{ .name = "NEG", .code = 26, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 237 },
    // [spec/render_spec.toml:243] opcode EQ_F (0x1B)
    .{ .name = "EQ_F", .code = 27, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 243 },
    // [spec/render_spec.toml:249] opcode NE_F (0x1C)
    .{ .name = "NE_F", .code = 28, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 249 },
    // [spec/render_spec.toml:255] opcode LT_F (0x1D)
    .{ .name = "LT_F", .code = 29, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 255 },
    // [spec/render_spec.toml:261] opcode GT_F (0x1E)
    .{ .name = "GT_F", .code = 30, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 261 },
    // [spec/render_spec.toml:267] opcode LE_F (0x1F)
    .{ .name = "LE_F", .code = 31, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 267 },
    // [spec/render_spec.toml:273] opcode GE_F (0x20)
    .{ .name = "GE_F", .code = 32, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 273 },
    // [spec/render_spec.toml:279] opcode EQ_I (0x21)
    .{ .name = "EQ_I", .code = 33, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 279 },
    // [spec/render_spec.toml:285] opcode NE_I (0x22)
    .{ .name = "NE_I", .code = 34, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 285 },
    // [spec/render_spec.toml:291] opcode LT_I (0x23)
    .{ .name = "LT_I", .code = 35, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 291 },
    // [spec/render_spec.toml:297] opcode GT_I (0x24)
    .{ .name = "GT_I", .code = 36, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 297 },
    // [spec/render_spec.toml:303] opcode LE_I (0x25)
    .{ .name = "LE_I", .code = 37, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 303 },
    // [spec/render_spec.toml:309] opcode GE_I (0x26)
    .{ .name = "GE_I", .code = 38, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 309 },
    // [spec/render_spec.toml:315] opcode SIN (0x27)
    .{ .name = "SIN", .code = 39, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 315 },
    // [spec/render_spec.toml:321] opcode COS (0x28)
    .{ .name = "COS", .code = 40, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 321 },
    // [spec/render_spec.toml:327] opcode RAND_MAX (0x29)
    .{ .name = "RAND_MAX", .code = 41, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 327 },
    // [spec/render_spec.toml:333] opcode ANIM (0x2A)
    .{ .name = "ANIM", .code = 42, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 333 },
    // [spec/render_spec.toml:339] opcode KEY (0x2B)
    .{ .name = "KEY", .code = 43, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 339 },
    // [spec/render_spec.toml:345] opcode JMP (0x2C)
    .{ .name = "JMP", .code = 44, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 345 },
    // [spec/render_spec.toml:351] opcode JZ (0x2D)
    .{ .name = "JZ", .code = 45, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 351 },
    // [spec/render_spec.toml:357] opcode JNZ (0x2E)
    .{ .name = "JNZ", .code = 46, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 357 },
    // [spec/render_spec.toml:363] opcode FOR_BGN (0x2F)
    .{ .name = "FOR_BGN", .code = 47, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 363 },
    // [spec/render_spec.toml:369] opcode FOR_ADV (0x30)
    .{ .name = "FOR_ADV", .code = 48, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 369 },
    // [spec/render_spec.toml:375] opcode SPAWN (0x31)
    .{ .name = "SPAWN", .code = 49, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 375 },
    // [spec/render_spec.toml:381] opcode KILL (0x32)
    .{ .name = "KILL", .code = 50, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 381 },
    // [spec/render_spec.toml:387] opcode SFX (0x33)
    .{ .name = "SFX", .code = 51, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 387 },
    // [spec/render_spec.toml:393] opcode MUSIC (0x34)
    .{ .name = "MUSIC", .code = 52, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 393 },
    // [spec/render_spec.toml:399] opcode STOP_MUSIC (0x35)
    .{ .name = "STOP_MUSIC", .code = 53, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 399 },
    // [spec/render_spec.toml:405] opcode GOTO (0x36)
    .{ .name = "GOTO", .code = 54, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 405 },
    // [spec/render_spec.toml:411] opcode DRAW (0x37)
    .{ .name = "DRAW", .code = 55, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 411 },
    // [spec/render_spec.toml:417] opcode DRAW_TEXT (0x38)
    .{ .name = "DRAW_TEXT", .code = 56, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 417 },
    // [spec/render_spec.toml:423] opcode DRAW_NUM (0x39)
    .{ .name = "DRAW_NUM", .code = 57, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 423 },
    // [spec/render_spec.toml:429] opcode CALL_TBL (0x3A)
    .{ .name = "CALL_TBL", .code = 58, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 429 },
    // [spec/render_spec.toml:435] opcode COUNT (0x3B)
    .{ .name = "COUNT", .code = 59, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 435 },
    // [spec/render_spec.toml:441] opcode RET (0x3C)
    .{ .name = "RET", .code = 60, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 441 },
    // [spec/render_spec.toml:447] opcode CALL_FN (0x3D)
    .{ .name = "CALL_FN", .code = 61, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 447 },
    // [spec/render_spec.toml:453] opcode I2F (0x3E)
    .{ .name = "I2F", .code = 62, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 453 },
    // [spec/render_spec.toml:459] opcode F2I (0x3F)
    .{ .name = "F2I", .code = 63, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 459 },
    // [spec/render_spec.toml:465] opcode SHAKE (0x40)
    .{ .name = "SHAKE", .code = 64, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 465 },
    // [spec/render_spec.toml:471] opcode CAMERA (0x41)
    .{ .name = "CAMERA", .code = 65, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 471 },
    // [spec/render_spec.toml:477] opcode MUSIC_VOL (0x42)
    .{ .name = "MUSIC_VOL", .code = 66, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 477 },
    // [spec/render_spec.toml:483] opcode SAVE (0x43)
    .{ .name = "SAVE", .code = 67, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 483 },
    // [spec/render_spec.toml:489] opcode SAVED (0x44)
    .{ .name = "SAVED", .code = 68, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 489 },
    // [spec/render_spec.toml:495] opcode DIST (0x45)
    .{ .name = "DIST", .code = 69, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 495 },
    // [spec/render_spec.toml:501] opcode ATAN2 (0x46)
    .{ .name = "ATAN2", .code = 70, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 501 },
    // [spec/render_spec.toml:507] opcode CAM_X (0x47)
    .{ .name = "CAM_X", .code = 71, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 507 },
    // [spec/render_spec.toml:513] opcode CAM_Y (0x48)
    .{ .name = "CAM_Y", .code = 72, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 513 },
    // [spec/render_spec.toml:519] opcode SWEPT (0x49)
    .{ .name = "SWEPT", .code = 73, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 519 },
    // [spec/render_spec.toml:525] opcode COLLIDE_MASK (0x4A)
    .{ .name = "COLLIDE_MASK", .code = 74, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 525 },
    // [spec/render_spec.toml:531] opcode FOR_MASK_BGN (0x4B)
    .{ .name = "FOR_MASK_BGN", .code = 75, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 531 },
    // [spec/render_spec.toml:537] opcode FOR_MASK_ADV (0x4C)
    .{ .name = "FOR_MASK_ADV", .code = 76, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 537 },
    // [spec/render_spec.toml:543] opcode FSM_NEXT (0x4D)
    .{ .name = "FSM_NEXT", .code = 77, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 543 },
    // [spec/render_spec.toml:549] opcode SEL (0x4E)
    .{ .name = "SEL", .code = 78, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 549 },
    // [spec/render_spec.toml:555] opcode LD_GARR (0x4F)
    .{ .name = "LD_GARR", .code = 79, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 555 },
    // [spec/render_spec.toml:561] opcode ST_GARR (0x50)
    .{ .name = "ST_GARR", .code = 80, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 561 },
    // [spec/render_spec.toml:567] opcode LD_EARR (0x51)
    .{ .name = "LD_EARR", .code = 81, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 567 },
    // [spec/render_spec.toml:573] opcode ST_EARR (0x52)
    .{ .name = "ST_EARR", .code = 82, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 573 },
    // [spec/render_spec.toml:579] opcode DUP (0x53)
    .{ .name = "DUP", .code = 83, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 579 },
    // [spec/render_spec.toml:585] opcode CAM3 (0x54)
    .{ .name = "CAM3", .code = 84, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 585 },
    // [spec/render_spec.toml:591] opcode PROJ3 (0x55)
    .{ .name = "PROJ3", .code = 85, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 591 },
    // [spec/render_spec.toml:597] opcode PROJ_X (0x56)
    .{ .name = "PROJ_X", .code = 86, .tier = "llvm", .reserved = false, .wire_min_ver = 0, .spec_line = 597 },
    // [spec/render_spec.toml:603] opcode PROJ_Y (0x57)
    .{ .name = "PROJ_Y", .code = 87, .tier = "llvm", .reserved = false, .wire_min_ver = 0, .spec_line = 603 },
    // [spec/render_spec.toml:609] opcode PROJ_OK (0x58)
    .{ .name = "PROJ_OK", .code = 88, .tier = "llvm", .reserved = false, .wire_min_ver = 0, .spec_line = 609 },
    // [spec/render_spec.toml:615] opcode DRAW3D (0x59)
    .{ .name = "DRAW3D", .code = 89, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 615 },
    // [spec/render_spec.toml:621] opcode QUAT_AA (0x5A)
    .{ .name = "QUAT_AA", .code = 90, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 621 },
    // [spec/render_spec.toml:627] opcode Q_MUL (0x5B)
    .{ .name = "Q_MUL", .code = 91, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 627 },
    // [spec/render_spec.toml:633] opcode M4_QT (0x5C)
    .{ .name = "M4_QT", .code = 92, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 633 },
    // [spec/render_spec.toml:639] opcode M4_MUL (0x5D)
    .{ .name = "M4_MUL", .code = 93, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 639 },
    // [spec/render_spec.toml:645] opcode SKIN3 (0x5E)
    .{ .name = "SKIN3", .code = 94, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 645 },
    // [spec/render_spec.toml:651] opcode DRAW3DI (0x5F)
    .{ .name = "DRAW3DI", .code = 95, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 651 },
    // [spec/render_spec.toml:657] opcode RET_V (0x60)
    .{ .name = "RET_V", .code = 96, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 657 },
    // [spec/render_spec.toml:663] opcode RET_GET (0x61)
    .{ .name = "RET_GET", .code = 97, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 663 },
    // [spec/render_spec.toml:669] opcode ITER_POP (0x62)
    .{ .name = "ITER_POP", .code = 98, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 669 },
    // [spec/render_spec.toml:675] opcode KEY_EDGE (0x63)
    .{ .name = "KEY_EDGE", .code = 99, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 675 },
    // [spec/render_spec.toml:681] opcode DIST_NEAR (0x64)
    .{ .name = "DIST_NEAR", .code = 100, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 681 },
    // [spec/render_spec.toml:687] opcode M4_LOOK (0x65)
    .{ .name = "M4_LOOK", .code = 101, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 687 },
    // [spec/render_spec.toml:693] opcode F32_ADD (0x66)
    .{ .name = "F32_ADD", .code = 102, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 693 },
    // [spec/render_spec.toml:699] opcode F32_SUB (0x67)
    .{ .name = "F32_SUB", .code = 103, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 699 },
    // [spec/render_spec.toml:705] opcode F32_MUL (0x68)
    .{ .name = "F32_MUL", .code = 104, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 705 },
    // [spec/render_spec.toml:711] opcode F32_DIV (0x69)
    .{ .name = "F32_DIV", .code = 105, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 711 },
    // [spec/render_spec.toml:717] opcode F32_SQRT (0x6A)
    .{ .name = "F32_SQRT", .code = 106, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 717 },
    // [spec/render_spec.toml:723] opcode F32_EQ (0x6B)
    .{ .name = "F32_EQ", .code = 107, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 723 },
    // [spec/render_spec.toml:729] opcode F32_NE (0x6C)
    .{ .name = "F32_NE", .code = 108, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 729 },
    // [spec/render_spec.toml:735] opcode F32_LT (0x6D)
    .{ .name = "F32_LT", .code = 109, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 735 },
    // [spec/render_spec.toml:741] opcode F32_GT (0x6E)
    .{ .name = "F32_GT", .code = 110, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 741 },
    // [spec/render_spec.toml:747] opcode F32_LE (0x6F)
    .{ .name = "F32_LE", .code = 111, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 747 },
    // [spec/render_spec.toml:753] opcode F32_GE (0x70)
    .{ .name = "F32_GE", .code = 112, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 753 },
    // [spec/render_spec.toml:759] opcode I2F32 (0x71)
    .{ .name = "I2F32", .code = 113, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 759 },
    // [spec/render_spec.toml:765] opcode F322I (0x72)
    .{ .name = "F322I", .code = 114, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 765 },
    // [spec/render_spec.toml:771] opcode FIX2F32 (0x73)
    .{ .name = "FIX2F32", .code = 115, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 771 },
    // [spec/render_spec.toml:777] opcode F322FIX (0x74)
    .{ .name = "F322FIX", .code = 116, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 777 },
    // [spec/render_spec.toml:791] opcode FMA_F32 (0xE6)
    .{ .name = "FMA_F32", .code = 230, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 791 },
    // [spec/render_spec.toml:797] opcode PL_PUSH (0x76)
    .{ .name = "PL_PUSH", .code = 118, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 797 },
    // [spec/render_spec.toml:803] opcode PL_REM (0x77)
    .{ .name = "PL_REM", .code = 119, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 803 },
    // [spec/render_spec.toml:809] opcode PL_LEN (0x78)
    .{ .name = "PL_LEN", .code = 120, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 809 },
    // [spec/render_spec.toml:815] opcode PL_LD (0x79)
    .{ .name = "PL_LD", .code = 121, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 815 },
    // [spec/render_spec.toml:821] opcode PL_ST (0x7A)
    .{ .name = "PL_ST", .code = 122, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 821 },
    // [spec/render_spec.toml:827] opcode PL_FOR_BGN (0x7B)
    .{ .name = "PL_FOR_BGN", .code = 123, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 827 },
    // [spec/render_spec.toml:833] opcode PL_FOR_ADV (0x7C)
    .{ .name = "PL_FOR_ADV", .code = 124, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 833 },
    // [spec/render_spec.toml:839] opcode AGG (0x7D)
    .{ .name = "AGG", .code = 125, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 839 },
    // [spec/render_spec.toml:845] opcode SIGNAL (0x7E)
    .{ .name = "SIGNAL", .code = 126, .tier = "bridge", .reserved = true, .wire_min_ver = 0, .spec_line = 845 },
    // [spec/render_spec.toml:854] opcode PSORT (0x7F)
    .{ .name = "PSORT", .code = 127, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 854 },
    // [spec/render_spec.toml:860] opcode M_PUT (0x80)
    .{ .name = "M_PUT", .code = 128, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 860 },
    // [spec/render_spec.toml:866] opcode M_GET (0x81)
    .{ .name = "M_GET", .code = 129, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 866 },
    // [spec/render_spec.toml:872] opcode M_DEL (0x82)
    .{ .name = "M_DEL", .code = 130, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 872 },
    // [spec/render_spec.toml:878] opcode M_LEN (0x83)
    .{ .name = "M_LEN", .code = 131, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 878 },
    // [spec/render_spec.toml:884] opcode RAY (0x84)
    .{ .name = "RAY", .code = 132, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 884 },
    // [spec/render_spec.toml:890] opcode RAY_X (0x85)
    .{ .name = "RAY_X", .code = 133, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 890 },
    // [spec/render_spec.toml:896] opcode RAY_Y (0x86)
    .{ .name = "RAY_Y", .code = 134, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 896 },
    // [spec/render_spec.toml:902] opcode ASTAR (0x87)
    .{ .name = "ASTAR", .code = 135, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 902 },
    // [spec/render_spec.toml:908] opcode FRAME (0x88)
    .{ .name = "FRAME", .code = 136, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 908 },
    // [spec/render_spec.toml:914] opcode DRAW_NUMZ (0x89)
    .{ .name = "DRAW_NUMZ", .code = 137, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 914 },
    // [spec/render_spec.toml:920] opcode NOISE1 (0x8A)
    .{ .name = "NOISE1", .code = 138, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 920 },
    // [spec/render_spec.toml:926] opcode NOISE2 (0x8B)
    .{ .name = "NOISE2", .code = 139, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 926 },
    // [spec/render_spec.toml:932] opcode M_NEXT (0x8C)
    .{ .name = "M_NEXT", .code = 140, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 932 },
    // [spec/render_spec.toml:938] opcode M_NEXT_V (0x8D)
    .{ .name = "M_NEXT_V", .code = 141, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 938 },
    // [spec/render_spec.toml:944] opcode M_NEXT_C (0x8E)
    .{ .name = "M_NEXT_C", .code = 142, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 944 },
    // [spec/render_spec.toml:950] opcode QPUSH (0x8F)
    .{ .name = "QPUSH", .code = 143, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 950 },
    // [spec/render_spec.toml:956] opcode QPOP (0x90)
    .{ .name = "QPOP", .code = 144, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 956 },
    // [spec/render_spec.toml:962] opcode QLEN (0x91)
    .{ .name = "QLEN", .code = 145, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 962 },
    // [spec/render_spec.toml:968] opcode SPUSH (0x92)
    .{ .name = "SPUSH", .code = 146, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 968 },
    // [spec/render_spec.toml:974] opcode SPOP (0x93)
    .{ .name = "SPOP", .code = 147, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 974 },
    // [spec/render_spec.toml:980] opcode SLEN (0x94)
    .{ .name = "SLEN", .code = 148, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 980 },
    // [spec/render_spec.toml:986] opcode SPEEK (0x95)
    .{ .name = "SPEEK", .code = 149, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 986 },
    // [spec/render_spec.toml:992] opcode AFILL (0x96)
    .{ .name = "AFILL", .code = 150, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 992 },
    // [spec/render_spec.toml:998] opcode ACOPY (0x97)
    .{ .name = "ACOPY", .code = 151, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 998 },
    // [spec/render_spec.toml:1004] opcode ASHUF (0x98)
    .{ .name = "ASHUF", .code = 152, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1004 },
    // [spec/render_spec.toml:1010] opcode AFIND (0x99)
    .{ .name = "AFIND", .code = 153, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1010 },
    // [spec/render_spec.toml:1016] opcode ACOUNT (0x9A)
    .{ .name = "ACOUNT", .code = 154, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1016 },
    // [spec/render_spec.toml:1022] opcode F64_ADD (0xA0)
    .{ .name = "F64_ADD", .code = 160, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1022 },
    // [spec/render_spec.toml:1028] opcode F64_SUB (0xA1)
    .{ .name = "F64_SUB", .code = 161, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1028 },
    // [spec/render_spec.toml:1034] opcode F64_MUL (0xA2)
    .{ .name = "F64_MUL", .code = 162, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1034 },
    // [spec/render_spec.toml:1040] opcode F64_DIV (0xA3)
    .{ .name = "F64_DIV", .code = 163, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1040 },
    // [spec/render_spec.toml:1046] opcode F64_SQRT (0xA4)
    .{ .name = "F64_SQRT", .code = 164, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1046 },
    // [spec/render_spec.toml:1052] opcode F64_EQ (0xA5)
    .{ .name = "F64_EQ", .code = 165, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1052 },
    // [spec/render_spec.toml:1058] opcode F64_NE (0xA6)
    .{ .name = "F64_NE", .code = 166, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1058 },
    // [spec/render_spec.toml:1064] opcode F64_LT (0xA7)
    .{ .name = "F64_LT", .code = 167, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1064 },
    // [spec/render_spec.toml:1070] opcode F64_GT (0xA8)
    .{ .name = "F64_GT", .code = 168, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1070 },
    // [spec/render_spec.toml:1076] opcode F64_LE (0xA9)
    .{ .name = "F64_LE", .code = 169, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1076 },
    // [spec/render_spec.toml:1082] opcode F64_GE (0xAA)
    .{ .name = "F64_GE", .code = 170, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1082 },
    // [spec/render_spec.toml:1088] opcode I2F64 (0xAB)
    .{ .name = "I2F64", .code = 171, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1088 },
    // [spec/render_spec.toml:1094] opcode F642I (0xAC)
    .{ .name = "F642I", .code = 172, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1094 },
    // [spec/render_spec.toml:1100] opcode FIX2F64 (0xAD)
    .{ .name = "FIX2F64", .code = 173, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1100 },
    // [spec/render_spec.toml:1106] opcode F642FIX (0xAE)
    .{ .name = "F642FIX", .code = 174, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1106 },
    // [spec/render_spec.toml:1112] opcode F322F64 (0xAF)
    .{ .name = "F322F64", .code = 175, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1112 },
    // [spec/render_spec.toml:1118] opcode F642F32 (0xB0)
    .{ .name = "F642F32", .code = 176, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1118 },
    // [spec/render_spec.toml:1124] opcode VEC4F_ADD (0xB1)
    .{ .name = "VEC4F_ADD", .code = 177, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1124 },
    // [spec/render_spec.toml:1130] opcode VEC4F_SUB (0xB2)
    .{ .name = "VEC4F_SUB", .code = 178, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1130 },
    // [spec/render_spec.toml:1136] opcode VEC4F_MUL (0xB3)
    .{ .name = "VEC4F_MUL", .code = 179, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1136 },
    // [spec/render_spec.toml:1142] opcode VEC4F_DOT (0xB4)
    .{ .name = "VEC4F_DOT", .code = 180, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1142 },
    // [spec/render_spec.toml:1148] opcode VEC4U_ADD (0xB5)
    .{ .name = "VEC4U_ADD", .code = 181, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1148 },
    // [spec/render_spec.toml:1154] opcode VEC4U_PACK (0xB6)
    .{ .name = "VEC4U_PACK", .code = 182, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1154 },
    // [spec/render_spec.toml:1160] opcode VEC4U_UNPACK (0xB7)
    .{ .name = "VEC4U_UNPACK", .code = 183, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1160 },
    // [spec/render_spec.toml:1166] opcode TRY (0xB8)
    .{ .name = "TRY", .code = 184, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1166 },
    // [spec/render_spec.toml:1172] opcode TRY_END (0xB9)
    .{ .name = "TRY_END", .code = 185, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1172 },
    // [spec/render_spec.toml:1178] opcode THROW (0xBA)
    .{ .name = "THROW", .code = 186, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1178 },
    // [spec/render_spec.toml:1184] opcode DROP (0xBB)
    .{ .name = "DROP", .code = 187, .tier = "llvm", .reserved = false, .wire_min_ver = 0, .spec_line = 1184 },
    // [spec/render_spec.toml:1190] opcode PL_LD64 (0xBC)
    .{ .name = "PL_LD64", .code = 188, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1190 },
    // [spec/render_spec.toml:1196] opcode PL_ST64 (0xBD)
    .{ .name = "PL_ST64", .code = 189, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1196 },
    // [spec/render_spec.toml:1202] opcode SEL_W (0xBE)
    .{ .name = "SEL_W", .code = 190, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1202 },
    // [spec/render_spec.toml:1208] opcode VEC4F_DIV (0xBF)
    .{ .name = "VEC4F_DIV", .code = 191, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1208 },
    // [spec/render_spec.toml:1214] opcode PL_LD4 (0xC0)
    .{ .name = "PL_LD4", .code = 192, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1214 },
    // [spec/render_spec.toml:1220] opcode PL_ST4 (0xC1)
    .{ .name = "PL_ST4", .code = 193, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1220 },
    // [spec/render_spec.toml:1226] opcode SPATSCAN (0xC2)
    .{ .name = "SPATSCAN", .code = 194, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 1226 },
    // [spec/render_spec.toml:1232] opcode AREAD (0xC3)
    .{ .name = "AREAD", .code = 195, .tier = "c", .reserved = false, .wire_min_ver = 0, .spec_line = 1232 },
    // [spec/render_spec.toml:1238] opcode SPATSCAN_MERGED (0xC4)
    .{ .name = "SPATSCAN_MERGED", .code = 196, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1238 },
    // [spec/render_spec.toml:1244] opcode DRAW3DIT (0xC5)
    .{ .name = "DRAW3DIT", .code = 197, .tier = "bridge", .reserved = false, .wire_min_ver = 0, .spec_line = 1244 },
    // [spec/render_spec.toml:1250] opcode I64_ADD (0xC6)
    .{ .name = "I64_ADD", .code = 198, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1250 },
    // [spec/render_spec.toml:1256] opcode I64_SUB (0xC7)
    .{ .name = "I64_SUB", .code = 199, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1256 },
    // [spec/render_spec.toml:1262] opcode I64_MUL (0xC8)
    .{ .name = "I64_MUL", .code = 200, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1262 },
    // [spec/render_spec.toml:1268] opcode I64_DIV_S (0xC9)
    .{ .name = "I64_DIV_S", .code = 201, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1268 },
    // [spec/render_spec.toml:1274] opcode I64_DIV_U (0xCA)
    .{ .name = "I64_DIV_U", .code = 202, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1274 },
    // [spec/render_spec.toml:1280] opcode I64_MOD_S (0xCB)
    .{ .name = "I64_MOD_S", .code = 203, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1280 },
    // [spec/render_spec.toml:1286] opcode I64_MOD_U (0xCC)
    .{ .name = "I64_MOD_U", .code = 204, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1286 },
    // [spec/render_spec.toml:1292] opcode I64_NEG (0xCD)
    .{ .name = "I64_NEG", .code = 205, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1292 },
    // [spec/render_spec.toml:1298] opcode I64_SHL (0xCE)
    .{ .name = "I64_SHL", .code = 206, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1298 },
    // [spec/render_spec.toml:1304] opcode I64_SHR_S (0xCF)
    .{ .name = "I64_SHR_S", .code = 207, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1304 },
    // [spec/render_spec.toml:1310] opcode I64_SHR_U (0xD0)
    .{ .name = "I64_SHR_U", .code = 208, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1310 },
    // [spec/render_spec.toml:1316] opcode I64_AND (0xD1)
    .{ .name = "I64_AND", .code = 209, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1316 },
    // [spec/render_spec.toml:1322] opcode I64_OR (0xD2)
    .{ .name = "I64_OR", .code = 210, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1322 },
    // [spec/render_spec.toml:1328] opcode I64_XOR (0xD3)
    .{ .name = "I64_XOR", .code = 211, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1328 },
    // [spec/render_spec.toml:1334] opcode I64_EQ (0xD4)
    .{ .name = "I64_EQ", .code = 212, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1334 },
    // [spec/render_spec.toml:1340] opcode I64_NE (0xD5)
    .{ .name = "I64_NE", .code = 213, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1340 },
    // [spec/render_spec.toml:1346] opcode I64_LT_S (0xD6)
    .{ .name = "I64_LT_S", .code = 214, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1346 },
    // [spec/render_spec.toml:1352] opcode I64_LT_U (0xD7)
    .{ .name = "I64_LT_U", .code = 215, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1352 },
    // [spec/render_spec.toml:1358] opcode I64_GT_S (0xD8)
    .{ .name = "I64_GT_S", .code = 216, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1358 },
    // [spec/render_spec.toml:1364] opcode I64_GT_U (0xD9)
    .{ .name = "I64_GT_U", .code = 217, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1364 },
    // [spec/render_spec.toml:1370] opcode I64_LE_S (0xDA)
    .{ .name = "I64_LE_S", .code = 218, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1370 },
    // [spec/render_spec.toml:1376] opcode I64_LE_U (0xDB)
    .{ .name = "I64_LE_U", .code = 219, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1376 },
    // [spec/render_spec.toml:1382] opcode I64_GE_S (0xDC)
    .{ .name = "I64_GE_S", .code = 220, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1382 },
    // [spec/render_spec.toml:1388] opcode I64_GE_U (0xDD)
    .{ .name = "I64_GE_U", .code = 221, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1388 },
    // [spec/render_spec.toml:1394] opcode I2I64 (0xDE)
    .{ .name = "I2I64", .code = 222, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1394 },
    // [spec/render_spec.toml:1400] opcode I642I (0xDF)
    .{ .name = "I642I", .code = 223, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1400 },
    // [spec/render_spec.toml:1406] opcode U2I64 (0xE0)
    .{ .name = "U2I64", .code = 224, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1406 },
    // [spec/render_spec.toml:1412] opcode F642I64 (0xE1)
    .{ .name = "F642I64", .code = 225, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1412 },
    // [spec/render_spec.toml:1418] opcode I642F64 (0xE2)
    .{ .name = "I642F64", .code = 226, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1418 },
    // [spec/render_spec.toml:1424] opcode U642F64 (0xE3)
    .{ .name = "U642F64", .code = 227, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1424 },
    // [spec/render_spec.toml:1430] opcode F642U64 (0xE4)
    .{ .name = "F642U64", .code = 228, .tier = "all", .reserved = false, .wire_min_ver = 0, .spec_line = 1430 },
    // [spec/render_spec.toml:1436] opcode DRAWQ (0xE5)
    .{ .name = "DRAWQ", .code = 229, .tier = "all", .reserved = false, .wire_min_ver = 18, .spec_line = 1436 },
};

/// look up an opcode by wire byte (the gates' consumer)
pub fn opByCode(c: u8) ?*const OpcodeSpec {
    for (&opcodes) |*oc| {
        if (oc.code == c) return oc;
    }
    return null;
}

// ---------------------------------------------------------------------------
// THE CROSS-PINS (R3): if the spec and the handwritten runtime ever
// disagree, the BUILD stops here — not at a rendered pixel
// ---------------------------------------------------------------------------
comptime {
    // every spec wire byte IS the mosaic.Kind discriminant named by
    // zig_kind — the drift alarm between spec and solver
    for (prims) |p| {
        if (!p.analytic) continue; // mesh: the meshlet path, no analytic Kind
        if (@intFromEnum(@field(mosaic.Kind, p.zig_kind)) != p.wire)
            @compileError("spec/render_spec.toml: primitive '" ++ p.name ++ "' wire byte != mosaic.Kind." ++ p.zig_kind ++ "'s discriminant (spec line " ++ std.fmt.comptimePrint("{d}", .{p.spec_line}) ++ ")");
    }
    // unique wire bytes + unique names
    for (prims, 0..) |a, i| {
        for (prims[i + 1 ..]) |b| {
            if (a.wire == b.wire)
                @compileError("spec/render_spec.toml: duplicate primitive wire byte (" ++ std.fmt.comptimePrint("{d}", .{a.wire}) ++ ")");
            if (std.mem.eql(u8, a.name, b.name))
                @compileError("spec/render_spec.toml: duplicate primitive name '" ++ a.name ++ "'");
        }
    }
    // the drawq row ABI: 24 B packed, the token at offset 20 (the
    // Staged-B contract — pinned here AND in drawq_plane.zig)
    if (@sizeOf(drawq.Row) != 24)
        @compileError("drawq.Row drifted from the spec's 24 B packed row ABI");
    if (@offsetOf(drawq.Row, "token") != 20)
        @compileError("drawq.Row.token drifted from offset 20 (the 24 B packed row ABI)");
    // v81: every NON-RESERVED spec opcode's code IS core.zig's OP_*
    // constant — the drift alarm between the generated table and the
    // handwritten interpreter-side constants (Rust and Zig both keep a
    // full OP table; the manifest is the one source of both)
    for (opcodes) |oc| {
        if (oc.reserved) continue;
        const cname = "OP_" ++ oc.name;
        if (!@hasDecl(core, cname))
            @compileError("spec/render_spec.toml: opcode '" ++ oc.name ++ "' (line " ++ std.fmt.comptimePrint("{d}", .{oc.spec_line}) ++ ") has no core.zig OP_* constant — add the interpreter-side constant or mark the slot reserved");
        if (@field(core, cname) != oc.code)
            @compileError("spec/render_spec.toml: opcode '" ++ oc.name ++ "' code != core.zig." ++ cname ++ " (spec line " ++ std.fmt.comptimePrint("{d}", .{oc.spec_line}) ++ ")");
    }
}
