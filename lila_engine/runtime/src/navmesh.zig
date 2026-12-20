//! Slice 8b: runtime NavMesh path finding and fixed-step path following.
//!
//! The mesh is loaded once at cart init from compiler-baked global arrays.
//! Agent state (position, velocity, waypoint index, path length, goal and
//! path waypoints) lives in a hashed global array in SimArena `c.mem`.
//! Scratch A* arrays are module statics outside `c.mem` and never hashed.

const std = @import("std");
const c = @import("core.zig");

pub const MAX_CELLS: usize = 512;
pub const MAX_AGENTS: usize = 8;
pub const MAX_PATH: usize = 16;
pub const STATE_STRIDE: usize = 41;
pub const STATE_WORDS: usize = MAX_AGENTS * STATE_STRIDE;
pub const MAX_NODES: i32 = 256;
pub const MAX_LOS_CELLS: usize = 512;

pub const NAV_OK: i32 = 0;
pub const NAV_ERR_BAD: i32 = -1;
pub const NAV_ERR_UNREACHABLE: i32 = -2;
pub const NAV_ERR_BUDGET: i32 = -3;

const SPEED: f32 = 4.0;

var loaded: bool = false;
var state_arr: i32 = -1;
var m_cols: i32 = 0;
var m_rows: i32 = 0;
var m_ox: f32 = 0.0;
var m_oz: f32 = 0.0;
var m_cell: f32 = 1.0;
var m_radius: f32 = 0.25;
var m_height: f32 = 2.0;
var m_slope: f32 = 45.0;
var n_cells: usize = 0;
var c_col: [MAX_CELLS]i32 = [_]i32{0} ** MAX_CELLS;
var c_row: [MAX_CELLS]i32 = [_]i32{0} ** MAX_CELLS;
var c_links: [MAX_CELLS][4]i32 = [_][4]i32{.{ -1, -1, -1, -1 }} ** MAX_CELLS;
var c_height: [MAX_CELLS]f32 = [_]f32{0.0} ** MAX_CELLS;
var c_slope: [MAX_CELLS]i32 = [_]i32{0} ** MAX_CELLS;

var gscore: [MAX_CELLS]i32 = [_]i32{0} ** MAX_CELLS;
var fscore: [MAX_CELLS]i32 = [_]i32{0} ** MAX_CELLS;
var parent: [MAX_CELLS]i32 = [_]i32{0} ** MAX_CELLS;
var closed: [MAX_CELLS]bool = [_]bool{false} ** MAX_CELLS;
var open: [MAX_CELLS]i32 = [_]i32{0} ** MAX_CELLS;

pub fn reset() void {
    loaded = false;
    state_arr = -1;
    n_cells = 0;
}

inline fn arrAddr(id: i32, idx: i32) u32 {
    const aid: u32 = @as(u32, @bitCast(id)) & 0xFF;
    return c.arr_base[aid] + c.arrIndex(aid, idx) * 4;
}

inline fn rdF(id: i32, idx: i32) f32 {
    return @bitCast(c.rd32(arrAddr(id, idx)));
}

inline fn stF(idx: usize, v: f32) void {
    c.wr32(arrAddr(state_arr, @intCast(idx)), @bitCast(v));
}

inline fn ldF(idx: usize) f32 {
    return @bitCast(c.rd32(arrAddr(state_arr, @intCast(idx))));
}

inline fn stateIdx(agent: i32, off: usize) usize {
    return @as(usize, @intCast(agent)) * STATE_STRIDE + off;
}

inline fn fixedToF32(raw: i32) f32 {
    return @as(f32, @floatFromInt(raw)) / 256.0;
}

inline fn f32ToFixed(f: f32) i32 {
    const v = f * 256.0;
    const r = if (v >= 0.0) v + 0.5 else v - 0.5;
    return @intFromFloat(r);
}

pub fn load(cols: i32, rows: i32, ox_raw: i32, oz_raw: i32, cell_raw: i32, radius_raw: i32, height_raw: i32, slope_raw: i32, n: i32, cells_arr: i32, st_arr: i32) i32 {
    const sid: u32 = @as(u32, @bitCast(st_arr)) & 0xFF;
    const cid: u32 = @as(u32, @bitCast(cells_arr)) & 0xFF;
    if (cols <= 0 or rows <= 0 or n <= 0 or @as(usize, @intCast(n)) > MAX_CELLS) return NAV_ERR_BAD;
    if (cid >= c.n_arrs or sid >= c.n_arrs) return NAV_ERR_BAD;
    if (c.arr_ent[cid] != 0xFF or c.arr_ent[sid] != 0xFF) return NAV_ERR_BAD;
    m_cols = cols;
    m_rows = rows;
    m_ox = fixedToF32(ox_raw);
    m_oz = fixedToF32(oz_raw);
    m_cell = fixedToF32(cell_raw);
    m_radius = fixedToF32(radius_raw);
    m_height = fixedToF32(height_raw);
    m_slope = fixedToF32(slope_raw);
    n_cells = @intCast(n);
    var i: usize = 0;
    while (i < n_cells) : (i += 1) {
        const base: i32 = @intCast(i * 9);
        c_col[i] = @intFromFloat(rdF(cells_arr, base));
        c_row[i] = @intFromFloat(rdF(cells_arr, base + 1));
        c_height[i] = rdF(cells_arr, base + 2);
        c_slope[i] = if (rdF(cells_arr, base + 3) != 0.0) 1 else 0;
        var d: usize = 0;
        while (d < 4) : (d += 1) {
            c_links[i][d] = @intFromFloat(rdF(cells_arr, base + 4 + @as(i32, @intCast(d))));
        }
    }
    state_arr = st_arr;
    loaded = true;
    return NAV_OK;
}

inline fn cellAt(col: i32, row: i32) i32 {
    var i: usize = 0;
    while (i < n_cells) : (i += 1) {
        if (c_col[i] == col and c_row[i] == row) return @intCast(i);
    }
    return -1;
}

inline fn cellFromWorld(x: f32, z: f32) i32 {
    if (m_cell <= 0.0) return -1;
    const cf = @floor((x - m_ox) / m_cell);
    const rf = @floor((z - m_oz) / m_cell);
    const col: i32 = @intFromFloat(cf);
    const row: i32 = @intFromFloat(rf);
    if (col < 0 or row < 0 or col >= m_cols or row >= m_rows) return -1;
    return cellAt(col, row);
}

fn losCell(a: i32, b: i32) bool {
    if (a == b) return true;
    if (a < 0 or b < 0 or a >= @as(i32, @intCast(n_cells)) or b >= @as(i32, @intCast(n_cells))) return false;
    var x: i32 = c_col[@intCast(a)];
    var y: i32 = c_row[@intCast(a)];
    const x1: i32 = c_col[@intCast(b)];
    const y1: i32 = c_row[@intCast(b)];
    const dx: i32 = if (x1 >= x) x1 - x else x - x1;
    const dy: i32 = if (y1 >= y) y1 - y else y - y1;
    const sx: i32 = if (x < x1) 1 else -1;
    const sy: i32 = if (y < y1) 1 else -1;
    var err: i32 = dx - dy;
    var guard: usize = 0;
    while (guard < MAX_LOS_CELLS) : (guard += 1) {
        if (x == x1 and y == y1) return true;
        const e2 = 2 * err;
        const move_x = e2 > -dy;
        const move_y = e2 < dx;
        const ox = x;
        const oy = y;
        if (move_x) {
            err -= dy;
            x += sx;
        }
        if (move_y) {
            err += dx;
            y += sy;
        }
        if (move_x and move_y) {
            // Do not cut a blocked corner: both orthogonal cells must exist.
            if (cellAt(x, oy) < 0 or cellAt(ox, y) < 0) return false;
        }
        if (cellAt(x, y) < 0) return false;
    }
    return false;
}

fn smoothPath(cpath: []const i32, count: usize, gx: f32, gz: f32, out_wp: *[MAX_PATH * 2]f32) i32 {
    var wcount: usize = 0;
    if (count == 0) return NAV_ERR_BAD;
    var anchor: usize = 0;
    while (anchor < count - 1) {
        var best: usize = anchor + 1;
        var k: usize = count - 1;
        while (k > anchor) : (k -= 1) {
            if (losCell(cpath[anchor], cpath[k])) {
                best = k;
                break;
            }
        }
        if (wcount >= MAX_PATH) return NAV_ERR_BUDGET;
        if (best == count - 1) {
            out_wp[wcount * 2] = gx;
            out_wp[wcount * 2 + 1] = gz;
        } else {
            const ci: usize = @intCast(cpath[best]);
            out_wp[wcount * 2] = m_ox + (@as(f32, @floatFromInt(c_col[ci])) + 0.5) * m_cell;
            out_wp[wcount * 2 + 1] = m_oz + (@as(f32, @floatFromInt(c_row[ci])) + 0.5) * m_cell;
        }
        wcount += 1;
        anchor = best;
    }
    return @intCast(wcount);
}

fn findPath(start: i32, goal: i32, gx: f32, gz: f32, out_wp: *[MAX_PATH * 2]f32) i32 {
    var i: usize = 0;
    while (i < n_cells) : (i += 1) {
        gscore[i] = -1;
        closed[i] = false;
        parent[i] = -1;
    }
    const gcol = c_col[@intCast(goal)];
    const grow = c_row[@intCast(goal)];
    var open_len: usize = 1;
    open[0] = start;
    gscore[@intCast(start)] = 0;
    fscore[@intCast(start)] = (if (c_col[@intCast(start)] >= gcol) c_col[@intCast(start)] - gcol else gcol - c_col[@intCast(start)]) +
        (if (c_row[@intCast(start)] >= grow) c_row[@intCast(start)] - grow else grow - c_row[@intCast(start)]);
    var nodes: i32 = 0;
    var found = false;
    while (open_len > 0) {
        var bi: usize = 0;
        var k: usize = 1;
        while (k < open_len) : (k += 1) {
            const ci = open[k];
            const cb = open[bi];
            const fi = fscore[@intCast(ci)];
            const fb = fscore[@intCast(cb)];
            if (fi < fb or (fi == fb and (c_row[@intCast(ci)] < c_row[@intCast(cb)] or (c_row[@intCast(ci)] == c_row[@intCast(cb)] and (c_col[@intCast(ci)] < c_col[@intCast(cb)] or (c_col[@intCast(ci)] == c_col[@intCast(cb)] and ci < cb)))))) {
                bi = k;
            }
        }
        const cur = open[bi];
        open_len -= 1;
        open[bi] = open[open_len];
        if (closed[@intCast(cur)]) continue;
        closed[@intCast(cur)] = true;
        nodes += 1;
        if (nodes > MAX_NODES) return NAV_ERR_BUDGET;
        if (cur == goal) {
            found = true;
            break;
        }
        var d: usize = 0;
        while (d < 4) : (d += 1) {
            const nb = c_links[@intCast(cur)][d];
            if (nb < 0 or nb >= @as(i32, @intCast(n_cells))) continue;
            if (closed[@intCast(nb)]) continue;
            const ng = gscore[@intCast(cur)] + 1;
            const old = gscore[@intCast(nb)];
            if (old < 0 or ng < old) {
                gscore[@intCast(nb)] = ng;
                parent[@intCast(nb)] = cur;
                const ncol = c_col[@intCast(nb)];
                const nrow = c_row[@intCast(nb)];
                const h = (if (ncol >= gcol) ncol - gcol else gcol - ncol) + (if (nrow >= grow) nrow - grow else grow - nrow);
                fscore[@intCast(nb)] = ng + h;
                var in_list = false;
                var q: usize = 0;
                while (q < open_len) : (q += 1) {
                    if (open[q] == nb) {
                        in_list = true;
                        break;
                    }
                }
                if (!in_list) {
                    if (open_len >= MAX_CELLS) return NAV_ERR_BUDGET;
                    open[open_len] = nb;
                    open_len += 1;
                }
            }
        }
    }
    if (!found) return NAV_ERR_UNREACHABLE;
    var rev: [MAX_CELLS]i32 = undefined;
    var rn: usize = 0;
    var at = goal;
    while (at >= 0 and rn <= n_cells) {
        rev[rn] = at;
        rn += 1;
        if (at == start) break;
        at = parent[@intCast(at)];
    }
    if (at != start) return NAV_ERR_UNREACHABLE;
    var cpath: [MAX_CELLS]i32 = undefined;
    var q: usize = 0;
    while (q < rn) : (q += 1) {
        cpath[q] = rev[rn - 1 - q];
    }
    return smoothPath(cpath[0..rn], rn, gx, gz, out_wp);
}

pub fn agentInit(id: i32, x_raw: i32, z_raw: i32) i32 {
    if (!loaded or id < 0 or id >= @as(i32, @intCast(MAX_AGENTS))) return NAV_ERR_BAD;
    const x = fixedToF32(x_raw);
    const z = fixedToF32(z_raw);
    stF(stateIdx(id, 0), x);
    stF(stateIdx(id, 1), z);
    stF(stateIdx(id, 2), 0.0);
    stF(stateIdx(id, 3), 0.0);
    stF(stateIdx(id, 4), 0.0);
    stF(stateIdx(id, 5), 0.0);
    stF(stateIdx(id, 6), 0.0);
    stF(stateIdx(id, 7), 0.0);
    var k: usize = 8;
    while (k < STATE_STRIDE - 1) : (k += 1) stF(stateIdx(id, k), 0.0);
    stF(stateIdx(id, STATE_STRIDE - 1), 1.0);
    return NAV_OK;
}

pub fn setGoal(id: i32, gx_raw: i32, gz_raw: i32) i32 {
    if (!loaded or id < 0 or id >= @as(i32, @intCast(MAX_AGENTS))) return NAV_ERR_BAD;
    if (ldF(stateIdx(id, STATE_STRIDE - 1)) < 0.5) return NAV_ERR_BAD;
    const x = ldF(stateIdx(id, 0));
    const z = ldF(stateIdx(id, 1));
    const gx = fixedToF32(gx_raw);
    const gz = fixedToF32(gz_raw);
    const start = cellFromWorld(x, z);
    if (start < 0) return NAV_ERR_BAD;
    const goal = cellFromWorld(gx, gz);
    if (goal < 0) return NAV_ERR_UNREACHABLE;
    var got: [MAX_PATH * 2]f32 = undefined;
    const res = findPath(start, goal, gx, gz, &got);
    if (res < 0) return res;
    const nwp: usize = @intCast(res);
    stF(stateIdx(id, 2), 0.0);
    stF(stateIdx(id, 3), 0.0);
    stF(stateIdx(id, 4), 0.0);
    stF(stateIdx(id, 5), @floatFromInt(nwp));
    stF(stateIdx(id, 6), gx);
    stF(stateIdx(id, 7), gz);
    var k: usize = 8;
    while (k < STATE_STRIDE - 1) : (k += 1) stF(stateIdx(id, k), 0.0);
    var w: usize = 0;
    while (w < nwp and w < MAX_PATH) : (w += 1) {
        stF(stateIdx(id, 8 + w * 2), got[w * 2]);
        stF(stateIdx(id, 9 + w * 2), got[w * 2 + 1]);
    }
    return NAV_OK;
}

pub fn pathLen(id: i32) i32 {
    if (!loaded or id < 0 or id >= @as(i32, @intCast(MAX_AGENTS))) return -1;
    if (ldF(stateIdx(id, STATE_STRIDE - 1)) < 0.5) return -1;
    return @intFromFloat(ldF(stateIdx(id, 5)));
}

pub fn agentRead(id: i32, k: i32) i32 {
    if (!loaded or id < 0 or id >= @as(i32, @intCast(MAX_AGENTS)) or k < 0 or k > 7) return f32ToFixed(-1.0);
    if (ldF(stateIdx(id, STATE_STRIDE - 1)) < 0.5) return f32ToFixed(-1.0);
    return f32ToFixed(ldF(stateIdx(id, @intCast(k))));
}

pub fn step(dt: f32) void {
    if (!loaded) return;
    var id: i32 = 0;
    while (id < @as(i32, @intCast(MAX_AGENTS))) : (id += 1) {
        if (ldF(stateIdx(id, STATE_STRIDE - 1)) < 0.5) continue;
        const wn = ldF(stateIdx(id, 5));
        const wpi = ldF(stateIdx(id, 4));
        const nwp: i32 = @intFromFloat(wn);
        const wi: i32 = @intFromFloat(wpi);
        if (wi >= nwp or wi < 0) continue;
        const wu: usize = @intCast(wi);
        var x = ldF(stateIdx(id, 0));
        var z = ldF(stateIdx(id, 1));
        const tx = ldF(stateIdx(id, 8 + wu * 2));
        const tz = ldF(stateIdx(id, 9 + wu * 2));
        const dx = tx - x;
        const dz = tz - z;
        const dist = @sqrt(dx * dx + dz * dz);
        const max_step = SPEED * dt;
        if (dist <= max_step or dist <= 0.0001) {
            x = tx;
            z = tz;
            stF(stateIdx(id, 0), x);
            stF(stateIdx(id, 1), z);
            stF(stateIdx(id, 2), 0.0);
            stF(stateIdx(id, 3), 0.0);
            stF(stateIdx(id, 4), @floatFromInt(wi + 1));
        } else {
            const vx = (dx / dist) * SPEED;
            const vz = (dz / dist) * SPEED;
            x += vx * dt;
            z += vz * dt;
            stF(stateIdx(id, 0), x);
            stF(stateIdx(id, 1), z);
            stF(stateIdx(id, 2), vx);
            stF(stateIdx(id, 3), vz);
        }
    }
}
