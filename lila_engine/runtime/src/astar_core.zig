//! Shared deterministic 8-way A* grid planner (cost 10 straight, 14 diagonal,
//! octile heuristic, fixed (f, node) tie-break). Used by OP_ASTAR (vm21) and
//! the dom_js `liblila_sim.astar` bridge. Caller supplies a solid mask
//! (nonzero = blocked) and receives flat cell node indices START-ADJACENT
//! FIRST (the start cell is not emitted; the target is the last entry).
const c = @import("core.zig");

pub const N: u32 = c.MAX_ASTAR_NODES;
const ASTAR_INF: i32 = 0x7FFFFFFF;

threadlocal var as_g: [N]i32 = undefined;
threadlocal var as_from: [N]u16 = undefined;
threadlocal var as_closed: [N]u8 = undefined;
threadlocal var as_heapf: [N]i32 = undefined;
threadlocal var as_heapn: [N]u16 = undefined;
threadlocal var as_path: [N]u16 = undefined;

fn heur(dx: u32, dy: u32) i32 {
    const mx: u32 = @max(dx, dy);
    const mn: u32 = @min(dx, dy);
    return @intCast(10 * mx + 4 * mn);
}

/// Solve from (sx, sy) to (tx, ty) on a gw x gh row-major grid. `solid` must
/// have at least gw*gh entries (nonzero = blocked). Returns the waypoint count
/// written to `out` (truncated to out.len), or -1 unreachable, -2 too large,
/// -3 bad args.
pub fn solve(gw: i32, gh: i32, sx: i32, sy: i32, tx: i32, ty: i32, solid: []const u8, out: []u16) i32 {
    if (gw <= 0 or gh <= 0) return -3;
    const cells_u64 = @as(u64, @intCast(gw)) * @as(u64, @intCast(gh));
    if (cells_u64 > N) return -2;
    if (sx < 0 or sy < 0 or sx >= gw or sy >= gh) return -3;
    if (tx < 0 or ty < 0 or tx >= gw or ty >= gh) return -3;
    const start: u32 = @intCast(sy * gw + sx);
    const target: u32 = @intCast(ty * gw + tx);
    if (solid[target] != 0) return -1;
    if (start == target) return 0;
    const ncells: u32 = @intCast(gw * gh);
    @memset(as_g[0..ncells], ASTAR_INF);
    @memset(as_closed[0..ncells], 0);
    @memset(as_from[0..ncells], 0xFFFF);
    var heap_len: u32 = 0;
    as_g[start] = 0;
    as_heapf[0] = heur(@abs(sx - tx), @abs(sy - ty));
    as_heapn[0] = @intCast(start);
    heap_len = 1;
    while (heap_len > 0) {
        const n0 = as_heapn[0];
        heap_len -= 1;
        if (heap_len > 0) {
            as_heapf[0] = as_heapf[heap_len];
            as_heapn[0] = as_heapn[heap_len];
            var k: u32 = 0;
            while (true) {
                const l = 2 * k + 1;
                const r = l + 1;
                var m = k;
                if (l < heap_len and (as_heapf[l] < as_heapf[m] or
                    (as_heapf[l] == as_heapf[m] and as_heapn[l] < as_heapn[m]))) m = l;
                if (r < heap_len and (as_heapf[r] < as_heapf[m] or
                    (as_heapf[r] == as_heapf[m] and as_heapn[r] < as_heapn[m]))) m = r;
                if (m == k) break;
                const tf = as_heapf[k];
                const tn = as_heapn[k];
                as_heapf[k] = as_heapf[m];
                as_heapn[k] = as_heapn[m];
                as_heapf[m] = tf;
                as_heapn[m] = tn;
                k = m;
            }
        }
        if (as_closed[n0] != 0) continue;
        as_closed[n0] = 1;
        if (n0 == target) break;
        const nx: i32 = @rem(@as(i32, @intCast(n0)), gw);
        const ny: i32 = @divTrunc(@as(i32, @intCast(n0)), gw);
        var dy: i32 = -1;
        while (dy <= 1) : (dy += 1) {
            var dx: i32 = -1;
            while (dx <= 1) : (dx += 1) {
                if (dx == 0 and dy == 0) continue;
                const ax = nx + dx;
                const ay = ny + dy;
                if (ax < 0 or ay < 0 or ax >= gw or ay >= gh) continue;
                const nb: u32 = @intCast(ay * gw + ax);
                if (solid[nb] != 0) continue;
                const step_cost: i32 = if (dx != 0 and dy != 0) 14 else 10;
                const ng = as_g[n0] + step_cost;
                if (ng < as_g[nb]) {
                    as_g[nb] = ng;
                    as_from[nb] = n0;
                    if (heap_len < N) {
                        var k: u32 = heap_len;
                        as_heapf[k] = ng + heur(@abs(ax - tx), @abs(ay - ty));
                        as_heapn[k] = @intCast(nb);
                        heap_len += 1;
                        while (k > 0) {
                            const p = (k - 1) / 2;
                            if (as_heapf[p] < as_heapf[k] or
                                (as_heapf[p] == as_heapf[k] and as_heapn[p] < as_heapn[k])) break;
                            const tf = as_heapf[k];
                            const tn = as_heapn[k];
                            as_heapf[k] = as_heapf[p];
                            as_heapn[k] = as_heapn[p];
                            as_heapf[p] = tf;
                            as_heapn[p] = tn;
                            k = p;
                        }
                    }
                }
            }
        }
    }
    if (as_from[target] == 0xFFFF or as_closed[target] == 0) return -1;
    var len: u32 = 0;
    var cur: u32 = target;
    while (cur != start and len < N) : (len += 1) {
        as_path[len] = @intCast(cur);
        cur = as_from[cur];
    }
    const w: u32 = @min(len, @as(u32, @intCast(out.len)));
    var k: u32 = 0;
    while (k < w) : (k += 1) out[k] = as_path[len - 1 - k];
    return @intCast(w);
}
