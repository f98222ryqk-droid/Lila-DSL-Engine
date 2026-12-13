//! Mosaic slice 2 — the ROTOR + OCTAHEDRAL NORMAL end-to-end draw probe.
//!
//! One quad, rotated by a composed unit rotor (rotor.zig), fed to the REAL
//! mesh draw path (`render3d.draw3di`) with yaw 0 — the rotor IS the
//! rotation, the matrix never runs. Each face normal goes through the
//! two-byte octahedral codec (octa_normal.zig) and comes back unit.
//!
//! The probe prints one stable line for the bash gate:
//!
//!   ROTOR_OCTA draw tris=2 verts=<n> normal_err_deg=<v> rotor_norm_err=<v> ok=1
//!
//! `verts` is the number of screen verts the real draw path emitted (0 would
//! mean the draw was culled — the probe then prints ok=0 and fails).
//!
//! Run it: `zig run src/draw_rotor_octa.zig`

const std = @import("std");
const c = @import("core.zig");
const render = @import("render.zig");
const render3d = @import("render3d.zig");
const rotor = @import("rotor.zig");
const octa = @import("octa_normal.zig");

const V_ARR: u32 = 0;
const I_ARR: u32 = 1;

/// A scratch block at the very end of c.mem (nothing else lives there).
fn scratchAddr() u32 {
    return c.MEM_SIZE - 4096;
}

fn putFixed(addr: u32, units: f32) void {
    c.wr32(addr, @bitCast(@as(i32, @intFromFloat(units * 256.0))));
}

fn cross(a: rotor.Vec3, b: rotor.Vec3) rotor.Vec3 {
    return .{
        .x = a.y * b.z - a.z * b.y,
        .y = a.z * b.x - a.x * b.z,
        .z = a.x * b.y - a.y * b.x,
    };
}

pub fn probe() !void {
    // ---- 1. the rotation: compose rotors, never a matrix -------------------
    const axis = rotor.vec3(0.0, 1.0, 0.0);
    var r = rotor.Rotor3.fromAxisAngle(axis, 0.35);
    r = rotor.Rotor3.compose(r, rotor.Rotor3.fromAxisAngle(rotor.vec3(1, 0, 0), 0.25));
    r = rotor.Rotor3.compose(r, rotor.Rotor3.fromAxisAngle(rotor.vec3(0, 0, 1), 0.15));
    r = r.normalise();
    const rn = @sqrt(r.w * r.w + r.x * r.x + r.y * r.y + r.z * r.z);
    const rotor_norm_err = @abs(rn - 1.0);

    // ---- 2. one quad, rotated by the rotor --------------------------------
    // a floor quad in the x-z plane (the fixed-angle 3D camera looks along
    // +z, so a plane facing it edge-on would project to a line and cull)
    const local = [_]rotor.Vec3{
        rotor.vec3(-100.0, 0.0, -100.0),
        rotor.vec3(100.0, 0.0, -100.0),
        rotor.vec3(100.0, 0.0, 100.0),
        rotor.vec3(-100.0, 0.0, 100.0),
    };
    var world: [4]rotor.Vec3 = undefined;
    for (local, 0..) |v, i| world[i] = r.rotate(v);

    // ---- 3. the two face normals through the 2-byte codec ------------------
    var worst: f64 = 0;
    inline for (.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }) |tri| {
        const fn0 = cross(
            .{
                .x = world[tri[1]].x - world[tri[0]].x,
                .y = world[tri[1]].y - world[tri[0]].y,
                .z = world[tri[1]].z - world[tri[0]].z,
            },
            .{
                .x = world[tri[2]].x - world[tri[0]].x,
                .y = world[tri[2]].y - world[tri[0]].y,
                .z = world[tri[2]].z - world[tri[0]].z,
            },
        );
        const e = octa.encode(fn0.x, fn0.y, fn0.z);
        const d = octa.decode(e);
        const err = octa.angleDeg(.{ fn0.x, fn0.y, fn0.z }, d);
        if (err > worst) worst = err;
    }

    // ---- 4. the REAL draw path: draw3di with the rotor-rotated verts -------
    const vbase = scratchAddr();
    const ibase = vbase + 64;
    const camera_z: f32 = -300.0;
    c.game_w = 512;
    c.game_h = 512;
    c.wr32(c.ADDR_CAM3_X, 0);
    c.wr32(c.ADDR_CAM3_Y, 0);
    c.wr32(c.ADDR_CAM3_Z, @bitCast(@as(i32, @intFromFloat(camera_z * 256.0))));
    c.wr32(c.ADDR_CAM3_YAW, 0);
    c.wr32(c.ADDR_CAM3_PITCH, 0);

    for (world, 0..) |v, i| {
        putFixed(vbase + @as(u32, @intCast(i)) * 12, v.x);
        putFixed(vbase + @as(u32, @intCast(i)) * 12 + 4, v.y);
        putFixed(vbase + @as(u32, @intCast(i)) * 12 + 8, v.z + 0.0);
    }
    // the model translation keeps the quad in front of the camera at z = 0
    c.n_arrs = 2;
    c.arr_ent[V_ARR] = 0xFF;
    c.arr_ent[I_ARR] = 0xFF;
    c.arr_cap[V_ARR] = 12; // CELLS: 3 per vertex
    c.arr_cap[I_ARR] = 6;
    c.arr_base[V_ARR] = vbase;
    c.arr_base[I_ARR] = ibase;
    const idx = [_]u32{ 0, 1, 2, 0, 2, 3 };
    for (idx, 0..) |v, i| c.wr32(ibase + @as(u32, @intCast(i)) * 4, v);

    render.streamReset();
    // yaw 0: the rotor already applied the rotation to every vertex
    render3d.draw3di(V_ARR, I_ARR, 4, 6, 0, 0, 0, 0, 0xFF00FFFF);
    var verts = render.streamCount();
    if (verts == 0) {
        // the screen-winding cull may reject the quad's first winding; try
        // the reversed index order once (still no matrix anywhere)
        const rev = [_]u32{ 0, 2, 1, 0, 3, 2 };
        for (rev, 0..) |v, i| c.wr32(ibase + @as(u32, @intCast(i)) * 4, v);
        render.streamReset();
        render3d.draw3di(V_ARR, I_ARR, 4, 6, 0, 0, 0, 0, 0xFF00FFFF);
        verts = render.streamCount();
    }

    // ---- 5. the vertex cells the real draw read ARE the rotor's output ----
    var mem_ok = true;
    for (world, 0..) |v, i| {
        const bx = vbase + @as(u32, @intCast(i)) * 12;
        const gx: i32 = @bitCast(c.rd32(bx));
        const gy: i32 = @bitCast(c.rd32(bx + 4));
        const gz: i32 = @bitCast(c.rd32(bx + 8));
        const ex: i32 = @intFromFloat(v.x * 256.0);
        const ey: i32 = @intFromFloat(v.y * 256.0);
        const ez: i32 = @intFromFloat(v.z * 256.0);
        if (@abs(gx - ex) > 1 or @abs(gy - ey) > 1 or @abs(gz - ez) > 1) mem_ok = false;
    }

    const ok = verts > 0 and worst <= 0.4 and rotor_norm_err <= 1e-6 and mem_ok;
    std.debug.print(
        "ROTOR_OCTA draw tris=2 verts={d} normal_err_deg={d:.6} rotor_norm_err={d:.9} mem_ok={d} ok={d}\n",
        .{ verts, worst, rotor_norm_err, @intFromBool(mem_ok), @intFromBool(ok) },
    );
    // leave c.mem's array schema as we found it (a standalone probe process,
    // but a test-run sibling must not inherit this scratch scene)
    c.n_arrs = 0;
    render.streamReset();
    if (verts == 0) return error.DrawCulled;
    if (!mem_ok) return error.VerticesNotRotated;
    if (worst > 0.4) return error.NormalErrorTooBig;
    if (rotor_norm_err > 1e-6) return error.RotorDrift;
}

pub fn main() !void {
    try probe();
}

test "the probe runs the real draw path" {
    try probe();
}
