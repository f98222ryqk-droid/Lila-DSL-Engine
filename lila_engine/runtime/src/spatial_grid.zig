//! v92 PHASE 5.2 — deterministic spatial grid (standalone module).
//!
//! A fixed-cell XZ hash over the entity positions, rebuilt every tick by a
//! counting sort. No allocation after `init`: every array lives in the
//! caller's `OutArena` buffer (transient, never hashed, never snapshotted).
//!
//! DETERMINISM: the cell list is a stable counting sort of entity indices by
//! bucket, so within a bucket the indices ascend. Every query emits entity
//! indices in ascending order (insertion sort on the small result), so the
//! output bytes are reproducible for the same input, always.
//!
//! BORDER RULE: a cell coordinate is `@divFloor(pos, CELL)`, so a point that
//! lies exactly on a cell edge belongs to exactly one cell (the higher one).
//! It is never stored twice and never lost.
//!
//! NOT WIRED: `vm21.zig` does not call this yet (next step).

const std = @import("std");

/// World units per cell (the engine's fixed-point unit).
pub const CELL: i32 = 64;
/// Fixed bucket count. A power of two keeps the hash a mask.
pub const BUCKETS: u32 = 256;

const WORD_BITS = 64;
const MASK_WORDS = BUCKETS / WORD_BITS;

pub const Grid = struct {
    n: u32,
    cell_of: []u32,
    counts: []u32, // BUCKETS + 1 prefix offsets
    items: []u32, // entity indices, grouped by bucket, ascending inside
    mask: []u64, // occupancy bits, set per bucket
    pairs: []u64, // pair candidates, scratch owned by the arena
    pair_n: u32,
    /// the caller's position slice, kept for the query calls
    positions: []const [2]i32,

    /// Bytes needed for `entity_count` entities, pairs included. The caller
    /// slices one `OutArena` span and hands it over once.
    pub fn requiredBytes(entity_count: u32) usize {
        const n: usize = entity_count;
        var off: usize = 0;
        off += n * @sizeOf(u32); // cell_of
        off += (BUCKETS + 1) * @sizeOf(u32); // counts
        off += n * @sizeOf(u32); // items
        off = std.mem.alignForward(usize, off, @alignOf(u64));
        off += MASK_WORDS * @sizeOf(u64); // mask
        off = std.mem.alignForward(usize, off, @alignOf(u64));
        off += pairCapacity(entity_count) * @sizeOf(u64); // pairs
        return off;
    }

    /// Room for a bounded candidate set: n * 8 pairs is enough for the
    /// wired use (query one radius at a time); the count is honest when the
    /// cap is hit (`pairCandidates` returns the written count).
    pub fn pairCapacity(entity_count: u32) usize {
        return @as(usize, entity_count) * 8;
    }

    /// Carve the arena buffer. `buf.len` must be >= `requiredBytes(n)`.
    pub fn init(buf: []u8, entity_count: u32) Grid {
        const n: usize = entity_count;
        var off: usize = 0;
        const cell_of = @as([]u32, @alignCast(std.mem.bytesAsSlice(u32, buf[off .. off + n * 4])));
        off += n * 4;
        const counts = @as([]u32, @alignCast(std.mem.bytesAsSlice(u32, buf[off .. off + (BUCKETS + 1) * 4])));
        off += (BUCKETS + 1) * 4;
        const items = @as([]u32, @alignCast(std.mem.bytesAsSlice(u32, buf[off .. off + n * 4])));
        off += n * 4;
        off = std.mem.alignForward(usize, off, 8);
        const mask = @as([]u64, @alignCast(std.mem.bytesAsSlice(u64, buf[off .. off + MASK_WORDS * 8])));
        off += MASK_WORDS * 8;
        off = std.mem.alignForward(usize, off, 8);
        const cap = pairCapacity(entity_count);
        const pairs = @as([]u64, @alignCast(std.mem.bytesAsSlice(u64, buf[off .. off + cap * 8])));
        return .{
            .n = entity_count,
            .cell_of = cell_of,
            .counts = counts,
            .items = items,
            .mask = mask,
            .pairs = pairs,
            .pair_n = 0,
            .positions = &.{},
        };
    }

    /// Fixed spatial hash of a cell (XZ). Same cell -> same bucket always.
    fn bucketOf(pos: [2]i32) u32 {
        const cx = @divFloor(pos[0], CELL);
        const cz = @divFloor(pos[1], CELL);
        const ux: u32 = @bitCast(cx);
        const uz: u32 = @bitCast(cz);
        const h = (ux *% 73856093) ^ (uz *% 19349663);
        return h & (BUCKETS - 1);
    }

    /// Rebuild the cell list from positions. Stable counting sort, so the
    /// order inside a bucket is ascending entity index.
    pub fn rebuild(self: *Grid, positions: []const [2]i32, count: u32) void {
        std.debug.assert(count <= self.n);
        self.positions = positions;
        @memset(self.counts, 0);
        @memset(self.mask, 0);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const b = bucketOf(positions[i]);
            self.cell_of[i] = b;
            self.counts[b + 1] += 1;
        }
        var b: u32 = 0;
        while (b < BUCKETS) : (b += 1) {
            self.counts[b + 1] += self.counts[b];
        }
        // stable placement: sweep ascending, use a cursor per bucket
        var cursor: [BUCKETS]u32 = undefined;
        b = 0;
        while (b < BUCKETS) : (b += 1) {
            cursor[b] = self.counts[b];
            if (self.counts[b + 1] != self.counts[b]) {
                self.mask[b / WORD_BITS] |= @as(u64, 1) << @intCast(b % WORD_BITS);
            }
        }
        i = 0;
        while (i < count) : (i += 1) {
            const bb = self.cell_of[i];
            const at = cursor[bb];
            self.items[at] = i;
            cursor[bb] = at + 1;
        }
    }

    /// Bucket collisions mean two cells in a query range can share a bucket;
    /// a scan can then see the same entity twice. Sorted + compact = one copy.
    fn dedupe(ids: []u32, n: u32) u32 {
        var w: u32 = 0;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            if (w == 0 or ids[w - 1] != ids[i]) {
                ids[w] = ids[i];
                w += 1;
            }
        }
        return w;
    }

    fn sortAscending(ids: []u32, n: u32) void {
        var i: u32 = 1;
        while (i < n) : (i += 1) {
            const v = ids[i];
            var j = i;
            while (j > 0 and ids[j - 1] > v) : (j -= 1) {
                ids[j] = ids[j - 1];
            }
            ids[j] = v;
        }
    }

    /// Entities whose position lies inside the circle, ascending index order.
    /// Returns the count written to `out` (never more than `out.len`).
    pub fn queryCircle(self: *Grid, x: i32, z: i32, r: i32, out: []u32) u32 {
        const positions = self.positions;
        const r2 = @as(i64, r) * @as(i64, r);
        var n: u32 = 0;
        // walk only OCCUPIED buckets via ctz; a cell hash can collide, so a
        // per-cell walk would see one entity many times. The predicate is
        // exact, so every entity is tested once and the result has no dupes.
        var w: u32 = 0;
        while (w < MASK_WORDS) : (w += 1) {
            var bits = self.mask[w];
            while (bits != 0) {
                const bit: u32 = @ctz(bits);
                bits &= bits - 1;
                const b = w * WORD_BITS + bit;
                var k = self.counts[b];
                while (k < self.counts[b + 1]) : (k += 1) {
                    const id = self.items[k];
                    const p = positions[id];
                    const dx = @as(i64, p[0]) - x;
                    const dz = @as(i64, p[1]) - z;
                    if (dx * dx + dz * dz <= r2) {
                        if (n < out.len) {
                            out[n] = id;
                            n += 1;
                        }
                    }
                }
            }
        }
        sortAscending(out, n);
        return n;
    }

    /// Entities whose position lies inside the axis-aligned box, ascending.
    pub fn queryBox(self: *Grid, minx: i32, minz: i32, maxx: i32, maxz: i32, out: []u32) u32 {
        const positions = self.positions;
        var n: u32 = 0;
        // same ctz walk: exact predicate, one test per entity, no dupes
        var w: u32 = 0;
        while (w < MASK_WORDS) : (w += 1) {
            var bits = self.mask[w];
            while (bits != 0) {
                const bit: u32 = @ctz(bits);
                bits &= bits - 1;
                const b = w * WORD_BITS + bit;
                var k = self.counts[b];
                while (k < self.counts[b + 1]) : (k += 1) {
                    const id = self.items[k];
                    const p = positions[id];
                    if (p[0] >= minx and p[0] <= maxx and p[1] >= minz and p[1] <= maxz) {
                        if (n < out.len) {
                            out[n] = id;
                            n += 1;
                        }
                    }
                }
            }
        }
        sortAscending(out, n);
        return n;
    }

    /// Pairs inside the same bucket, packed `(a << 32) | b` with a < b,
    /// ascending. Returns the written count; candidates are capped.
    pub fn pairCandidates(self: *Grid) u32 {
        var n: u32 = 0;
        var w: u32 = 0;
        while (w < MASK_WORDS) : (w += 1) {
            var bits = self.mask[w];
            while (bits != 0) {
                const bit: u32 = @ctz(bits);
                bits &= bits - 1;
                const b = w * WORD_BITS + bit;
                const s = self.counts[b];
                const e = self.counts[b + 1];
                var i = s;
                while (i < e) : (i += 1) {
                    var j = i + 1;
                    while (j < e) : (j += 1) {
                        const a = self.items[i];
                        const c = self.items[j];
                        if (n < self.pairs.len) {
                            self.pairs[n] = (@as(u64, a) << 32) | @as(u64, c);
                            n += 1;
                        }
                    }
                }
            }
        }
        sortPairsAscending(self.pairs, n);
        self.pair_n = n;
        return n;
    }

    fn sortPairsAscending(v: []u64, n: u32) void {
        var i: u32 = 1;
        while (i < n) : (i += 1) {
            const x = v[i];
            var j = i;
            while (j > 0 and v[j - 1] > x) : (j -= 1) {
                v[j] = v[j - 1];
            }
            v[j] = x;
        }
    }
};

fn hashCell(cx: i32, cz: i32) u32 {
    const ux: u32 = @bitCast(cx);
    const uz: u32 = @bitCast(cz);
    return ((ux *% 73856093) ^ (uz *% 19349663)) & (BUCKETS - 1);
}
