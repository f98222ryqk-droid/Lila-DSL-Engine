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
// SPEC_HASH 0xff64b19f961f5260 — FNV-1a over the spec's canonical form; the SAME
// constant is stamped into every artifact and cross-pinned by the gates.
// SYNTHESIZED GATE HARNESS (R3). Imported by test_render_gen.zig's
// unnamed test block — the render gate runs these beside RG1-RG7.
const std = @import("std");
const testing = std.testing;
const reg = @import("gen_spec_registry.zig");
const mosaic = @import("mosaic.zig");
const drawq = @import("drawq_plane.zig");
const core = @import("core.zig"); // the interpreter-side OP_* constants + opName

test "SPEC-1: every primitive wire byte matches the HANDWRITTEN mosaic.Kind (the drift alarm)" {
    // comptime already stops a mismatch; this re-pin prints WHICH entry
    // (the spec line) so a failure reads like a spec error, not a Zig one
    // [spec/render_spec.toml:1587] primitive sphere (wire 0)
    try testing.expectEqual(@as(u8, 0), @intFromEnum(mosaic.Kind.ellipsoid));
    // [spec/render_spec.toml:1597] primitive glow (wire 7)
    try testing.expectEqual(@as(u8, 7), @intFromEnum(mosaic.Kind.glow));
    // [spec/render_spec.toml:1607] primitive capsule (wire 8)
    try testing.expectEqual(@as(u8, 8), @intFromEnum(mosaic.Kind.capsule));
    // [spec/render_spec.toml:1617] primitive box (wire 5)
    try testing.expectEqual(@as(u8, 5), @intFromEnum(mosaic.Kind.box));
    // [spec/render_spec.toml:1627] primitive cylinder (wire 1)
    try testing.expectEqual(@as(u8, 1), @intFromEnum(mosaic.Kind.cylinder));
    // [spec/render_spec.toml:1647] primitive glyph (wire 10)
    try testing.expectEqual(@as(u8, 10), @intFromEnum(mosaic.Kind.text));
    // [spec/render_spec.toml:1658] primitive mesh (wire 9)
    try testing.expectEqual(@as(u8, 9), @intFromEnum(mosaic.Kind.mesh));
}

test "SPEC-2: the primitive vocabulary round-trips name <-> wire" {
    // [spec/render_spec.toml:1587] sphere
    {
        const by_name = reg.byName("sphere").?;
        try testing.expectEqual(@as(u8, 0), by_name.wire);
        try testing.expectEqual(reg.byWire(0).?, by_name);
    }
    // [spec/render_spec.toml:1597] glow
    {
        const by_name = reg.byName("glow").?;
        try testing.expectEqual(@as(u8, 7), by_name.wire);
        try testing.expectEqual(reg.byWire(7).?, by_name);
    }
    // [spec/render_spec.toml:1607] capsule
    {
        const by_name = reg.byName("capsule").?;
        try testing.expectEqual(@as(u8, 8), by_name.wire);
        try testing.expectEqual(reg.byWire(8).?, by_name);
    }
    // [spec/render_spec.toml:1617] box
    {
        const by_name = reg.byName("box").?;
        try testing.expectEqual(@as(u8, 5), by_name.wire);
        try testing.expectEqual(reg.byWire(5).?, by_name);
    }
    // [spec/render_spec.toml:1627] cylinder
    {
        const by_name = reg.byName("cylinder").?;
        try testing.expectEqual(@as(u8, 1), by_name.wire);
        try testing.expectEqual(reg.byWire(1).?, by_name);
    }
    // [spec/render_spec.toml:1647] glyph
    {
        const by_name = reg.byName("glyph").?;
        try testing.expectEqual(@as(u8, 10), by_name.wire);
        try testing.expectEqual(reg.byWire(10).?, by_name);
    }
    // [spec/render_spec.toml:1658] mesh
    {
        const by_name = reg.byName("mesh").?;
        try testing.expectEqual(@as(u8, 9), by_name.wire);
        try testing.expectEqual(reg.byWire(9).?, by_name);
    }
    try testing.expect(reg.byWire(0xFF) == null);
}

test "SPEC-3: the drawq row ABI is the spec's 24 B packed row" {
    const Row = drawq.Row;
    try testing.expectEqual(@as(usize, 24), @sizeOf(Row));
    try testing.expectEqual(@as(usize, 0), @offsetOf(Row, "cx"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(Row, "cy"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Row, "cz"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(Row, "r"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Row, "rgba"));
    try testing.expectEqual(@as(usize, 20), @offsetOf(Row, "token"));
}

test "SPEC-4: the drawq plane carries every spec kind (configure/append/read)" {
    // one slot per spec primitive, capacity 2 each
    const kinds = [7]u8{
        0, // [spec/render_spec.toml:1587] sphere
        7, // [spec/render_spec.toml:1597] glow
        8, // [spec/render_spec.toml:1607] capsule
        5, // [spec/render_spec.toml:1617] box
        1, // [spec/render_spec.toml:1627] cylinder
        10, // [spec/render_spec.toml:1647] glyph
        9, // [spec/render_spec.toml:1658] mesh
    };
    const caps = [7]u16{
        2, // [spec/render_spec.toml:1587] sphere
        2, // [spec/render_spec.toml:1597] glow
        2, // [spec/render_spec.toml:1607] capsule
        2, // [spec/render_spec.toml:1617] box
        2, // [spec/render_spec.toml:1627] cylinder
        2, // [spec/render_spec.toml:1647] glyph
        2, // [spec/render_spec.toml:1658] mesh
    };
    drawq.configure(&kinds, &caps);
    drawq.beginFrame();
    for (0..kinds.len) |i| {
        drawq.append(@intCast(i), .{ .cx = 1, .cy = 2, .cz = 3, .r = 4, .rgba = 0x11223344, .token = 5 });
        try testing.expectEqual(kinds[i], drawq.slotKind(@intCast(i)));
        try testing.expectEqual(@as(u32, 1), drawq.slotCount(@intCast(i)));
        const rows = drawq.slotRows(@intCast(i));
        try testing.expectEqual(@as(usize, 1), rows.len);
        try testing.expectEqual(@as(u16, 5), rows[0].token);
    }
    try testing.expectEqual(@as(u32, 7), drawq.totalRows());
    try testing.expect(!drawq.overflowed());
    // overflow is LOUD (the manifest's capacities are HARD ring limits)
    drawq.append(0, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 });
    drawq.append(0, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 });
    drawq.append(0, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 });
    try testing.expect(drawq.overflowed());
    drawq.resetOnLoad();
}

test "SPEC-5: SPEC_HASH is the Rust registry's hash (the shared pin)" {
    // the literal below is generated FROM the same hash that stamped
    // compiler/src/gen_spec_registry.rs; gen_spec_gates.rs re-reads the
    // Zig file off disk — both directions covered, one source of truth
    try testing.expectEqual(@as(u64, 0xff64b19f961f5260), reg.SPEC_HASH);
}

test "SPEC-6: the style-node and opcode routing tables are the spec's" {
    try testing.expectEqual(@as(usize, 5), reg.style_nodes.len);
    try testing.expectEqual(@as(usize, 240), reg.opcodes.len);
    // [spec/render_spec.toml:1813] style_node light
    try testing.expect(std.mem.eql(u8, reg.style_nodes[0].dsl_field, "light"));
    // [spec/render_spec.toml:1826] style_node sun
    try testing.expect(std.mem.eql(u8, reg.style_nodes[1].dsl_field, "sun"));
    // [spec/render_spec.toml:1835] style_node ramp
    try testing.expect(std.mem.eql(u8, reg.style_nodes[2].dsl_field, "ramp"));
    // [spec/render_spec.toml:1841] style_node fog
    try testing.expect(std.mem.eql(u8, reg.style_nodes[3].dsl_field, "fog"));
    // [spec/render_spec.toml:1851] style_node quantize
    try testing.expect(std.mem.eql(u8, reg.style_nodes[4].dsl_field, "quantize"));
    // every opcode row: name -> code -> back (v81: the full table)
    for (&reg.opcodes) |*oc| {
        try testing.expect(reg.opByCode(oc.code) == oc);
        try testing.expect(!oc.reserved or std.mem.eql(u8, oc.tier, "bridge"));
    }
}

test "SPEC-7: every opcode's code IS core.zig's OP_* constant (the interpreter-side pin)" {
    comptime {
        for (reg.opcodes) |oc| {
            if (oc.reserved) continue; // the reserved slot: no interpreter constant by design
            const cname = "OP_" ++ oc.name;
            if (!@hasDecl(core, cname))
                @compileError("SPEC-7: spec opcode '" ++ oc.name ++ "' has no core.zig OP_* constant (see gen_spec_registry.zig's comptime pin)");
            if (@field(core, cname) != oc.code)
                @compileError("SPEC-7: spec opcode '" ++ oc.name ++ "' code != core.zig." ++ cname);
        }
    }
}

test "SPEC-8: core.opName names every spec opcode (the Zig mnemonic pin)" {
    for (&reg.opcodes) |*oc| {
        const n = core.opName(oc.code);
        if (oc.reserved) {
            try testing.expect(n == null); // the reserved slot is unnamed on the wire
        } else {
            try testing.expect(n != null);
            try testing.expect(std.mem.eql(u8, n.?, oc.name));
        }
    }
}
