//! C7 — deterministic world chunk streaming.
//!
//! A fixed-capacity chunk manager. It does not own a heap and it never places
//! chunk content inside `c.mem`: resident chunks live in a fixed slot table
//! outside the simulation state image, like the asset and pak planes.
//!
//! The streaming law:
//!   * one fixed `chunk_size` in world units; chunks are a `grid_w x grid_h`
//!     row-major grid, id = cy * grid_w + cx;
//!   * a chunk enters the load queue only when its centre is within
//!     `load_radius` of the camera;
//!   * it leaves only when its centre is farther than `unload_radius`
//!     (hysteresis: `unload_radius >= load_radius`);
//!   * unloads happen first, in ascending chunk id order;
//!   * at most ONE chunk is under construction at a time. By default the next
//!     chunk is the lowest non-resident id that is inside `load_radius`, so
//!     the load order is independent of slot order, hash-map order and frame
//!     rate. With `Manager.priority = .nearest` the next chunk is the nearest
//!     non-resident chunk inside `load_radius` (ties: lowest id); C7b added
//!     this option and kept `.lowest_id` as the default so the C7 hashes do
//!     not move;
//!   * `frame_budget` work units are spent per tick. Work is staged into the
//!     slot, but `visible()` returns the declared placeholder until the chunk
//!     is fully built; a half-built chunk is never visible.
//!
//! All streaming math (centres, squared distances, radii, hashing) is f32,
//! per the LILA-SSA rule. The fixture camera path keeps its position
//! accumulator in f64 and rounds to f32 once, at the manager boundary.

const std = @import("std");

pub const MAX_CHUNKS: u32 = 256;
pub const MAX_RESIDENT: u32 = 32;
pub const MAX_EVENTS_PER_TICK: usize = 128;
pub const NO_CHUNK: u32 = 0xFFFF_FFFF;

// ---------------- error codes (the loud contract, by name) ----------------

pub const ERR_OK: i32 = 0;
pub const ERR_NOT_INIT: i32 = -1;
pub const ERR_BAD_OPTIONS: i32 = -2;
pub const ERR_WORLD_TOO_LARGE: i32 = -3;
pub const ERR_SPEC_MISMATCH: i32 = -4;
pub const ERR_RESIDENT_CAP: i32 = -5;
pub const ERR_BAD_CAMERA: i32 = -6;
pub const ERR_EVENT_CAP: i32 = -7;

const ERR_NAMES = [_][]const u8{
    "world stream: ok",
    "world stream: manager is not initialized",
    "world stream: bad options (finite positive sizes, unload_radius >= load_radius, frame_budget > 0, 1 <= max_resident <= 32)",
    "world stream: world grid is empty or has more than 256 chunks",
    "world stream: chunk specs do not match the grid (count, ids, or zero build cost)",
    "world stream: resident slot cap reached (raise max_resident or shrink load_radius)",
    "world stream: camera position is not finite",
    "world stream: event buffer is too small for this tick",
};

pub fn errorName(code: i32) []const u8 {
    if (code > 0 or code < -@as(i32, @intCast(ERR_NAMES.len)) + 1) {
        return "world stream: unknown error";
    }
    return ERR_NAMES[@intCast(-code)];
}

// ---------------- options ----------------

/// C7b: how the manager picks the next chunk to build. `.lowest_id` is the
/// C7 law (default, keeps every C7 hash pinned). `.nearest` builds the chunk
/// closest to the camera first; equal squared distances break by lowest id,
/// so the order stays deterministic.
pub const Priority = enum(u8) {
    lowest_id = 0,
    nearest = 1,
};

/// Every option has a fixed default so the fixture and hosts agree. All sizes
/// are world units; all streaming math is f32.
pub const Options = struct {
    world_w: f32 = 128.0,
    world_h: f32 = 128.0,
    chunk_size: f32 = 16.0,
    load_radius: f32 = 28.0,
    unload_radius: f32 = 36.0,
    frame_budget: u32 = 8,
    max_resident: u32 = 24,
};

// ---------------- visible chunk records ----------------

/// One of the fixed visual features in a chunk. 16 bytes, exact.
pub const Feature = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    kind: u32 = 0,
    param: u32 = 0,
};

/// The complete visible record of one chunk. 80 bytes, no padding. While a
/// chunk is absent or loading, the manager returns the fixture-declared
/// placeholder record; once loaded it returns this full content record.
pub const VisibleChunk = extern struct {
    terrain: u32 = 0,
    rgba: u32 = 0,
    flags: u32 = 0,
    height: f32 = 0,
    features: [4]Feature = [_]Feature{.{}} ** 4,
};

comptime {
    if (@sizeOf(Feature) != 16) @compileError("Feature must be 16 bytes");
    if (@sizeOf(VisibleChunk) != 80) @compileError("VisibleChunk must be 80 bytes");
}

/// One chunk in the fixture world. `build_cost` is work units; the fixture
/// data lives in static storage, never in `c.mem`.
pub const ChunkSpec = struct {
    id: u32,
    build_cost: u32,
    placeholder: VisibleChunk,
    content: VisibleChunk,
};

// ---------------- events and state ----------------

pub const EventKind = enum(u8) {
    load,
    unload,
};

pub const Event = struct {
    kind: EventKind,
    id: u32,
};

pub const SlotState = enum(u8) {
    loading,
    loaded,
};

/// One resident slot. `content` is a staging buffer while the chunk is
/// loading; `visible()` never exposes it in that state.
pub const Slot = struct {
    id: u32 = 0,
    state: SlotState = .loading,
    progress: u32 = 0,
    content: VisibleChunk = .{},
};

pub const Manager = struct {
    opts: Options = .{},
    specs: []const ChunkSpec = &.{},
    grid_w: u32 = 0,
    grid_h: u32 = 0,
    initialized: bool = false,
    priority: Priority = .lowest_id,
    slots: [MAX_RESIDENT]Slot = [_]Slot{.{}} ** MAX_RESIDENT,
    n_slots: u32 = 0,
    active_id: u32 = NO_CHUNK,
    active_progress: u32 = 0,
    peak_resident: u32 = 0,
    ticks: u64 = 0,
};

pub const TickResult = struct {
    status: i32 = ERR_OK,
    n_events: u32 = 0,
};

// ---------------- hashing (FNV-1a 64, explicit little-endian fields) ----------------

const Hasher = struct {
    h: u64 = 14695981039346656037,

    fn byte(self: *Hasher, b: u8) void {
        self.h ^= b;
        self.h *%= 1099511628211;
    }

    fn u32le(self: *Hasher, x: u32) void {
        var v = x;
        var i: u32 = 0;
        while (i < 4) : (i += 1) {
            self.byte(@truncate(v));
            v >>= 8;
        }
    }

    fn u64le(self: *Hasher, x: u64) void {
        var v = x;
        var i: u32 = 0;
        while (i < 8) : (i += 1) {
            self.byte(@truncate(v));
            v >>= 8;
        }
    }

    fn f32le(self: *Hasher, x: f32) void {
        self.u32le(@bitCast(x));
    }

    fn visible(self: *Hasher, v: VisibleChunk) void {
        self.u32le(v.terrain);
        self.u32le(v.rgba);
        self.u32le(v.flags);
        self.f32le(v.height);
        for (v.features) |f| {
            self.f32le(f.x);
            self.f32le(f.y);
            self.u32le(f.kind);
            self.u32le(f.param);
        }
    }
};

// ---------------- manager ----------------

pub fn init(self: *Manager, opts: Options, specs: []const ChunkSpec) i32 {
    if (!std.math.isFinite(opts.world_w) or !std.math.isFinite(opts.world_h) or
        !std.math.isFinite(opts.chunk_size) or !std.math.isFinite(opts.load_radius) or
        !std.math.isFinite(opts.unload_radius))
    {
        return ERR_BAD_OPTIONS;
    }
    if (opts.world_w <= 0 or opts.world_h <= 0 or opts.chunk_size <= 0 or
        opts.load_radius < 0 or opts.unload_radius < opts.load_radius or
        opts.frame_budget == 0 or opts.max_resident == 0 or opts.max_resident > MAX_RESIDENT)
    {
        return ERR_BAD_OPTIONS;
    }
    const gw_f = @ceil(opts.world_w / opts.chunk_size);
    const gh_f = @ceil(opts.world_h / opts.chunk_size);
    if (!std.math.isFinite(gw_f) or !std.math.isFinite(gh_f) or gw_f < 1 or gh_f < 1 or gw_f > 64 or gh_f > 64) {
        return ERR_WORLD_TOO_LARGE;
    }
    const gw: u32 = @intFromFloat(gw_f);
    const gh: u32 = @intFromFloat(gh_f);
    const count64: u64 = @as(u64, gw) * @as(u64, gh);
    if (count64 == 0 or count64 > MAX_CHUNKS) return ERR_WORLD_TOO_LARGE;
    const count: u32 = @intCast(count64);
    if (specs.len != @as(usize, count)) return ERR_SPEC_MISMATCH;
    for (specs, 0..) |s, i| {
        if (s.id != @as(u32, @intCast(i)) or s.build_cost == 0) return ERR_SPEC_MISMATCH;
    }
    self.* = .{
        .opts = opts,
        .specs = specs,
        .grid_w = gw,
        .grid_h = gh,
        .initialized = true,
        .n_slots = 0,
        .active_id = NO_CHUNK,
        .active_progress = 0,
        .peak_resident = 0,
        .ticks = 0,
    };
    return ERR_OK;
}

pub fn chunkCount(self: *const Manager) u32 {
    return self.grid_w * self.grid_h;
}

pub fn chunkCenter(self: *const Manager, id: u32) [2]f32 {
    const cx = id % self.grid_w;
    const cy = id / self.grid_w;
    const cs = self.opts.chunk_size;
    return .{
        (@as(f32, @floatFromInt(cx)) + 0.5) * cs,
        (@as(f32, @floatFromInt(cy)) + 0.5) * cs,
    };
}

fn dist2(self: *const Manager, id: u32, cam_x: f32, cam_y: f32) f32 {
    const p = chunkCenter(self, id);
    const dx = p[0] - cam_x;
    const dy = p[1] - cam_y;
    return dx * dx + dy * dy;
}

fn findSlot(self: *const Manager, id: u32) ?usize {
    var i: usize = 0;
    while (i < @as(usize, self.n_slots)) : (i += 1) {
        if (self.slots[i].id == id) return i;
    }
    return null;
}

pub fn isResident(self: *const Manager, id: u32) bool {
    return findSlot(self, id) != null;
}

pub fn chunkState(self: *const Manager, id: u32) ?SlotState {
    const si = findSlot(self, id) orelse return null;
    return self.slots[si].state;
}

fn insertSlot(self: *Manager, id: u32, state: SlotState, progress: u32) void {
    var pos: usize = 0;
    while (pos < @as(usize, self.n_slots) and self.slots[pos].id < id) : (pos += 1) {}
    var j: usize = @as(usize, self.n_slots);
    while (j > pos) : (j -= 1) {
        self.slots[j] = self.slots[j - 1];
    }
    self.slots[pos] = .{ .id = id, .state = state, .progress = progress, .content = .{} };
    self.n_slots += 1;
    if (self.n_slots > self.peak_resident) self.peak_resident = self.n_slots;
}

fn removeSlot(self: *Manager, pos: usize) u32 {
    const id = self.slots[pos].id;
    var j: usize = pos;
    while (j + 1 < @as(usize, self.n_slots)) : (j += 1) {
        self.slots[j] = self.slots[j + 1];
    }
    self.n_slots -= 1;
    if (self.active_id == id) {
        self.active_id = NO_CHUNK;
        self.active_progress = 0;
    }
    return id;
}

/// Stable unload index. The clean law keeps ascending chunk-id order (slots
/// are sorted by id, so `to_unload` is already ascending). A sabotage leg
/// patches this single line to reverse the unload order.
fn unloadIndex(nu: u32, order: u32) u32 {
    _ = nu;
    return order;
}

/// Stage a partial build into the slot's private buffer. The number of
/// features written rises with progress; `visible()` ignores this buffer
/// until the state becomes `.loaded`.
fn stagePartial(slot: *Slot, spec: ChunkSpec) void {
    slot.content = spec.placeholder;
    slot.content.terrain = spec.content.terrain;
    slot.content.rgba = spec.content.rgba;
    slot.content.flags = spec.content.flags | 0x8000_0000; // partial marker, never visible
    slot.content.height = spec.content.height;
    const n_feat: u32 = @min(4, (slot.progress * 4) / spec.build_cost);
    var fi: u32 = 0;
    while (fi < 4) : (fi += 1) {
        slot.content.features[fi] = if (fi < n_feat) spec.content.features[fi] else .{};
    }
}

/// Advance one tick: unload (ascending id), then spend `frame_budget` work
/// units. `events[0..result.n_events]` records every completed load and every
/// unload in their exact order.
pub fn tick(self: *Manager, cam_x: f32, cam_y: f32, events: []Event) TickResult {
    if (!self.initialized) return .{ .status = ERR_NOT_INIT };
    if (!std.math.isFinite(cam_x) or !std.math.isFinite(cam_y)) return .{ .status = ERR_BAD_CAMERA };

    var ne: u32 = 0;
    const unload_r2 = self.opts.unload_radius * self.opts.unload_radius;
    const load_r2 = self.opts.load_radius * self.opts.load_radius;
    const count = chunkCount(self, );

    // 1. Unload pass. Slots are sorted by id; collect ids beyond unload_radius.
    var to_unload: [MAX_RESIDENT]u32 = undefined;
    var nu: u32 = 0;
    var si: u32 = 0;
    while (si < self.n_slots) : (si += 1) {
        const id = self.slots[si].id;
        if (dist2(self, id, cam_x, cam_y) > unload_r2) {
            to_unload[nu] = id;
            nu += 1;
        }
    }
    if (nu > events.len) return .{ .status = ERR_EVENT_CAP };
    var order: u32 = 0;
    while (order < nu) : (order += 1) {
        const id = to_unload[unloadIndex(nu, order)];
        const idx = findSlot(self, id) orelse continue;
        _ = removeSlot(self, idx);
        events[ne] = .{ .kind = .unload, .id = id };
        ne += 1;
    }

    // 2. Load pass. One active build at a time; choose the lowest needed id.
    var budget: u32 = self.opts.frame_budget;
    while (budget > 0) {
        if (self.active_id == NO_CHUNK) {
            var next: u32 = NO_CHUNK;
            var best_d2: f32 = 0;
            var id: u32 = 0;
            while (id < count) : (id += 1) {
                if (isResident(self, id)) continue;
                const d2 = dist2(self, id, cam_x, cam_y);
                if (d2 <= load_r2) {
                    if (self.priority == .nearest) {
                        if (next == NO_CHUNK or d2 < best_d2) {
                            next = id;
                            best_d2 = d2;
                        }
                    } else {
                        next = id;
                        break;
                    }
                }
            }
            if (next == NO_CHUNK) break;
            if (self.n_slots >= self.opts.max_resident) return .{ .status = ERR_RESIDENT_CAP, .n_events = ne };
            insertSlot(self, next, .loading, 0);
            self.active_id = next;
            self.active_progress = 0;
        }
        const ai = findSlot(self, self.active_id) orelse {
            self.active_id = NO_CHUNK;
            self.active_progress = 0;
            continue;
        };
        const spec = self.specs[@intCast(self.active_id)];
        const need = spec.build_cost - self.active_progress;
        const spend = @min(budget, need);
        self.active_progress += spend;
        self.slots[ai].progress = self.active_progress;
        budget -= spend;
        if (self.active_progress >= spec.build_cost) {
            if (ne >= events.len) return .{ .status = ERR_EVENT_CAP, .n_events = ne };
            self.slots[ai].content = spec.content;
            self.slots[ai].state = .loaded;
            events[ne] = .{ .kind = .load, .id = self.active_id };
            ne += 1;
            self.active_id = NO_CHUNK;
            self.active_progress = 0;
        } else {
            stagePartial(&self.slots[ai], spec);
        }
    }
    self.ticks += 1;
    return .{ .status = ERR_OK, .n_events = ne };
}

/// The visible record of a chunk. Absent AND loading chunks both return the
/// declared placeholder; only a fully loaded slot returns its content.
pub fn visible(self: *const Manager, id: u32) VisibleChunk {
    if (id >= chunkCount(self, )) return .{};
    if (findSlot(self, id)) |si| {
        if (self.slots[si].state == .loaded) return self.slots[si].content;
    }
    return self.specs[@intCast(id)].placeholder;
}

/// True when a slot is resident (loading or loaded).
pub fn residentCount(self: *const Manager) u32 {
    return self.n_slots;
}

pub fn loadedCount(self: *const Manager) u32 {
    var n: u32 = 0;
    var i: u32 = 0;
    while (i < self.n_slots) : (i += 1) {
        if (self.slots[i].state == .loaded) n += 1;
    }
    return n;
}

pub fn residentSlotBytes(self: *const Manager) u32 {
    return self.n_slots * @as(u32, @sizeOf(Slot));
}

/// Hash of the visible frame at a fixed tick: frame number, f32 camera
/// position, and every chunk's visible record in id order. Resident/loading
/// counts are NOT hashed, so starting a build cannot change the picture.
pub fn frameHash(self: *const Manager, cam_x: f32, cam_y: f32, frame: u64) u64 {
    var h = Hasher{};
    h.u64le(frame);
    h.f32le(cam_x);
    h.f32le(cam_y);
    const n = chunkCount(self, );
    h.u32le(n);
    var id: u32 = 0;
    while (id < n) : (id += 1) {
        h.visible(visible(self, id));
    }
    return h.h;
}
