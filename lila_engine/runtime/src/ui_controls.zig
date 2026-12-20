//! Slice 2b — editor UI controls on the existing layout pass.
//!
//! EVERY byte of UI state (rects, scroll offsets, text edit state, dropdown
//! open/selection, slider value, tab page, focus graph, pointer/wheel state
//! and the 64x48 presentation framebuffer) lives in the OutArena `.ui`
//! section. Nothing here writes c.mem, so UI interaction cannot move the
//! sim state hash and the existing game hash goldens stay untouched.
//!
//! Controls are placed by the existing vbox/hbox/anchor layout pass:
//! `engine.uiLayoutPass` calls `setLayout()` for every entity that carries
//! the `control:` / `ctl_id:` pseudo fields. Drawing goes through the DOM
//! bridge: `dom_webgl.exec` routes selectors 66..99 here and `dom_2d.paintQuad`
//! rasterizes the widgets into the OutArena framebuffer.

const std = @import("std");
const c = @import("core.zig");
const out_arena = @import("out_arena.zig");
const strings = @import("strings.zig");
const dom_2d = @import("dom_2d.zig");
const hal = @import("lila_hal.zig");
const timeline = @import("timeline.zig");

pub const UI_BYTES: usize = 64 * 1024;
pub const W: u32 = 64;
pub const H: u32 = 48;
pub const MAX_CTRL: usize = 16;

pub const K_NONE: u8 = 0;
pub const K_SCROLL: u8 = 1;
pub const K_TEXT: u8 = 2;
pub const K_RICH: u8 = 3;
pub const K_SELECT: u8 = 4;
pub const K_SLIDER: u8 = 5;
pub const K_TABS: u8 = 6;
pub const K_TREE: u8 = 7;
pub const K_GRAPH: u8 = 8;
pub const K_TIMELINE: u8 = 9;
pub const MAX_GRAPH_NODES: usize = 16;
pub const MAX_GRAPH_TRANS: usize = 16;
pub const MAX_ANIM_TRACKS: usize = 4;
pub const MAX_ANIM_KEYS: usize = 32;

const MAGIC: u32 = 0x55494354; // "UICT"

// Slice 3d: gizmo geometry / picking constants. Presentation only (UI state).
pub const GIZMO_LEN: f32 = 8.0; // origin -> handle centre (scene units)
pub const GIZMO_HANDLE_HALF: f32 = 0.7; // handle box half extent
pub const GIZMO_LINE_HALF: f32 = 0.12; // axis line half thickness
pub const GIZMO_TOL_PX: f32 = 9.0; // screen pick radius in game pixels
pub const MAX_UNDO: usize = 64;
pub const UNDO_NAME_MAX: usize = 48;

const UndoStep = extern struct {
    field: i32, // 0 name, 1 position, 2 rotation, 3 scale, 4 colour, -1 empty
    node: i32,
    before: [3]i32,
    after: [3]i32,
    before_name: [UNDO_NAME_MAX]u8,
    after_name: [UNDO_NAME_MAX]u8,
    before_len: i32,
    after_len: i32,
    source: i32, // 0 inspector, 1 gizmo drag
    frame: u32,
};

// Gate tooth: --corrupt-ui-clamp bypasses the scroll clamp on purpose.
pub var sabotage_clamp: bool = false;
pub var sabotage_clamp_landed: bool = false;

const Ctrl = extern struct {
    kind: u8,
    multiline: u8,
    submitted: u8,
    selecting: u8,
    open: u8,
    dragging: u8,
    scrollbar: u8,
    pad0: u8,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    str_id: i32,
    caret: i32,
    anchor: i32,
    scroll: f32,
    content_h: f32,
    selected: i32,
    item_count: i32,
    value: f32,
    step: f32,
    tab: i32,
    tab_count: i32,
    changed: i32,
    drag_start_y: f32,
    drag_start_scroll: f32,
};

const State = extern struct {
    magic: u32,
    frame: u32,
    focus: i32,
    hover: i32,
    press_id: i32,
    pointer_down: u8,
    pointer_prev: u8,
    stick_active: u8,
    pad0: u8,
    pointer_x: f32,
    pointer_y: f32,
    stick_x: f32,
    stick_y: f32,
    editor_dirty: i32,
    save_seq: i32,
    export_len: i32,
    ctrls: [MAX_CTRL]Ctrl,
    export_buf: [4096]u8,
    fb: [W * H * 3]f32,
    // ---- Slice 3d: undo/redo stack + gizmo drag + picking (all unhashed) ----
    undo: [MAX_UNDO]UndoStep,
    undo_count: i32,
    undo_cursor: i32,
    pending: UndoStep,
    pending_active: i32,
    applied_field: i32,
    applied_node: i32,
    applied_vals: [3]i32,
    applied_name: [UNDO_NAME_MAX]u8,
    applied_len: i32,
    gizmo_sel: i32,
    gizmo_axis: i32,
    gizmo_drag: i32,
    gizmo_released: i32,
    gizmo_snap: i32,
    gizmo_node: [3]i32,
    gizmo_before: [3]i32,
    gizmo_after: [3]i32,
    gizmo_unsnapped: [3]i32,
    gizmo_plane_n: i32,
    gizmo_plane_c: f32,
    gizmo_start_param: f32,
    // ---- Slice 6a: FSM graph editor data (all unhashed OutArena UI state) ----
    graph_nodes_x: [MAX_GRAPH_NODES]f32,
    graph_nodes_y: [MAX_GRAPH_NODES]f32,
    graph_edges_from: [MAX_GRAPH_TRANS]i32,
    graph_edges_to: [MAX_GRAPH_TRANS]i32,
    graph_state_count: i32,
    graph_trans_count: i32,
    graph_current: i32,
    graph_sel_kind: i32,
    graph_sel_idx: i32,
    graph_sel_changed: i32,
    graph_dirty: i32,
    graph_pan_x: f32,
    graph_pan_y: f32,
    // ---- Slice 6b: animation timeline editor data (all unhashed UI state) ----
    anim_track_count: i32,
    anim_key_count: i32,
    anim_duration: i32,
    anim_playhead: i32,
    anim_track_start: [MAX_ANIM_TRACKS]i32,
    anim_track_len: [MAX_ANIM_TRACKS]i32,
    anim_kf_tick: [MAX_ANIM_KEYS]i32,
    anim_kf_val: [MAX_ANIM_KEYS]i32,
    anim_sel_kind: i32,
    anim_sel_idx: i32,
    anim_sel_changed: i32,
    anim_dirty: i32,
    anim_drag_active: i32,
    anim_drag_idx: i32,
    anim_drag_before: i32,
    anim_drag_tick: i32,
    anim_drag_finished: i32,
};

comptime {
    if (@sizeOf(State) > UI_BYTES) @compileError("ui_controls.State exceeds the 64 KiB OutArena .ui section");
}

fn statePtr() ?*State {
    if (out_arena.reservedBytes(.ui) < UI_BYTES) {
        out_arena.reserve(.ui, UI_BYTES) catch return null;
    }
    const p = out_arena.ptr(.ui, 0) catch return null;
    return @ptrCast(@alignCast(p));
}

fn stateDefaults(p: *State) void {
    p.focus = -1;
    p.hover = -1;
    p.press_id = -1;
    p.gizmo_sel = -1;
    p.gizmo_axis = -1;
    p.applied_node = -1;
    p.applied_field = -1;
    p.pending.field = -1;
    p.pending.node = -1;
    p.graph_current = -1;
    p.graph_sel_kind = 0;
    p.graph_sel_idx = -1;
    p.anim_sel_kind = 0;
    p.anim_sel_idx = -1;
    p.anim_duration = 1;
    p.anim_drag_idx = -1;
}

fn st() ?*State {
    const p = statePtr() orelse return null;
    if (p.magic != MAGIC) {
        const bytes: [*]u8 = @ptrCast(p);
        @memset(bytes[0..@sizeOf(State)], 0);
        p.magic = MAGIC;
        stateDefaults(p);
    }
    return p;
}

pub fn reset() void {
    sabotage_clamp_landed = false;
    if (statePtr()) |p| {
        const bytes: [*]u8 = @ptrCast(p);
        @memset(bytes[0..@sizeOf(State)], 0);
        p.magic = MAGIC;
        stateDefaults(p);
    }
}

pub fn active() bool {
    const p = statePtr() orelse return false;
    return p.magic == MAGIC and p.frame > 0;
}

fn ctrlAt(p: *State, id: i32) ?*Ctrl {
    if (id < 0 or id >= @as(i32, @intCast(MAX_CTRL))) return null;
    return &p.ctrls[@intCast(id)];
}

fn isFocusable(kind: u8) bool {
    return kind == K_SCROLL or kind == K_TEXT or kind == K_SELECT or kind == K_SLIDER or kind == K_TABS or kind == K_TREE;
}

fn firstFocusable(p: *State) i32 {
    var i: usize = 0;
    while (i < MAX_CTRL) : (i += 1) {
        if (isFocusable(p.ctrls[i].kind)) return @intCast(i);
    }
    return -1;
}

fn ensureFocus(p: *State) i32 {
    if (p.focus >= 0 and p.focus < @as(i32, @intCast(MAX_CTRL))) {
        const c0 = &p.ctrls[@intCast(p.focus)];
        if (isFocusable(c0.kind)) return p.focus;
    }
    p.focus = firstFocusable(p);
    return p.focus;
}

fn strLen(id: i32) usize {
    return strings.visibleLen(@intCast(id));
}

fn strByte(id: i32, idx: usize) u8 {
    return strings.byteAt(@intCast(id), idx);
}

fn copyStr(id: i32, dst: []u8) usize {
    const n = @min(strLen(id), dst.len);
    var i: usize = 0;
    while (i < n) : (i += 1) dst[i] = strByte(id, i);
    return n;
}

fn clampi(v: i32, lo: i32, hi: i32) i32 {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

fn clampf(v: f32, lo: f32, hi: f32) f32 {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

fn scrollMax(q: *const Ctrl) f32 {
    const m = q.content_h - q.h;
    return if (m > 0.0) m else 0.0;
}

fn setScrollRaw(q: *Ctrl, v: f32, use_clamp: bool) void {
    if (use_clamp and !sabotage_clamp) {
        q.scroll = clampf(v, 0.0, scrollMax(q));
    } else {
        // sabotage tooth (--corrupt-ui-clamp) bypasses the clamp; the gate
        // asserts the landed notice before expecting its checks to fail.
        q.scroll = v;
        if (sabotage_clamp and (v < 0.0 or v > scrollMax(q))) sabotage_clamp_landed = true;
    }
}

fn snapValue(v: f32, step: f32) f32 {
    const s = if (step > 0.0) step else 0.25;
    const q = @round(clampf(v, 0.0, 1.0) / s);
    return clampf(q * s, 0.0, 1.0);
}

fn countItems(id: i32) i32 {
    const n = strLen(id);
    if (n == 0) return 0;
    var cnt: i32 = 1;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (strByte(id, i) == '|') cnt += 1;
    }
    return cnt;
}

const Span = struct { start: usize, end: usize };

fn itemSpan(id: i32, idx: i32) Span {
    const n = strLen(id);
    var cur: i32 = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i <= n) : (i += 1) {
        const at_end = i == n;
        if (at_end or strByte(id, i) == '|') {
            if (cur == idx) return .{ .start = start, .end = i };
            cur += 1;
            start = i + 1;
        }
    }
    return .{ .start = n, .end = n };
}

fn itemCopy(id: i32, idx: i32, dst: []u8) usize {
    const sp = itemSpan(id, idx);
    var out: usize = 0;
    var k = sp.start;
    while (k < sp.end and out < dst.len) : (k += 1) {
        const b = strByte(id, k);
        if (b == '=') break;
        dst[out] = b;
        out += 1;
    }
    return out;
}

fn pageCopy(id: i32, idx: i32, dst: []u8) usize {
    const sp = itemSpan(id, idx);
    var k = sp.start;
    var out: usize = 0;
    while (k < sp.end) : (k += 1) {
        if (strByte(id, k) == '=') {
            k += 1;
            while (k < sp.end and out < dst.len) : (k += 1) {
                dst[out] = strByte(id, k);
                out += 1;
            }
            return out;
        }
    }
    return itemCopy(id, idx, dst);
}

fn layoutRect(id: i32) ?Ctrl {
    const p = st() orelse return null;
    const q = ctrlAt(p, id) orelse return null;
    return q.*;
}

// ---------------------------------------------------------------------------
// Layout hook (engine.uiLayoutPass)
// ---------------------------------------------------------------------------
pub fn setLayout(id: i32, kind: u8, x: f32, y: f32, w: f32, h: f32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    q.kind = kind;
    q.x = x;
    q.y = y;
    q.w = w;
    q.h = h;
    if (kind == K_SCROLL) setScrollRaw(q, q.scroll, true);
}

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------
fn setText(id: i32, sid: i32, multiline: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    q.kind = K_TEXT;
    q.str_id = clampi(sid, 0, 63);
    q.multiline = if (multiline != 0) 1 else 0;
    q.caret = @intCast(strLen(q.str_id));
    q.anchor = q.caret;
    q.submitted = 0;
    q.selecting = 0;
    if (p.focus < 0) p.focus = firstFocusable(p);
}

fn setRich(id: i32, sid: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    q.kind = K_RICH;
    q.str_id = clampi(sid, 0, 63);
}

fn setSelect(id: i32, sid: i32, selected: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    q.kind = K_SELECT;
    q.str_id = clampi(sid, 0, 63);
    q.item_count = countItems(q.str_id);
    q.selected = if (q.item_count > 0) clampi(selected, 0, q.item_count - 1) else 0;
    q.open = 0;
}

fn setSlider(id: i32, value: f32, step: f32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    q.kind = K_SLIDER;
    q.step = if (step > 0.0) step else 0.25;
    q.value = snapValue(value, q.step);
    q.dragging = 0;
}

fn setTabs(id: i32, sid: i32, act: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    q.kind = K_TABS;
    q.str_id = clampi(sid, 0, 63);
    q.tab_count = countItems(q.str_id);
    q.tab = if (q.tab_count > 0) clampi(act, 0, q.tab_count - 1) else 0;
}

fn setTree(id: i32, sid: i32, selected: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    q.kind = K_TREE;
    q.str_id = clampi(sid, 0, 63);
    q.item_count = countItems(q.str_id);
    q.selected = if (selected < 0 or q.item_count <= 0) -1 else clampi(selected, 0, q.item_count - 1);
}

fn setScroll(id: i32, content_h: f32, scrollbar: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    q.kind = K_SCROLL;
    q.content_h = if (content_h > 0.0) content_h else 0.0;
    q.scrollbar = if (scrollbar != 0) 1 else 0;
    q.scroll = 0.0;
    setScrollRaw(q, q.scroll, true);
}

// ---------------------------------------------------------------------------
// Text editing
// ---------------------------------------------------------------------------
fn selectionBounds(q: *const Ctrl) struct { lo: usize, hi: usize, ok: bool } {
    const len: i32 = @intCast(strLen(q.str_id));
    const a = clampi(q.anchor, 0, len);
    const b = clampi(q.caret, 0, len);
    if (a == b) return .{ .lo = 0, .hi = 0, .ok = false };
    return .{ .lo = @intCast(@min(a, b)), .hi = @intCast(@max(a, b)), .ok = true };
}

fn deleteSelection(q: *Ctrl) bool {
    const sel = selectionBounds(q);
    if (!sel.ok) return false;
    var n = sel.hi - sel.lo;
    while (n > 0) : (n -= 1) strings.deleteAt(q.str_id, @intCast(sel.lo));
    q.caret = @intCast(sel.lo);
    q.anchor = q.caret;
    return true;
}

fn textChar(id: i32, ch: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    if (q.kind != K_TEXT) return;
    if (ch != 10 and (ch < 32 or ch > 126)) return;
    if (ch == 10 and q.multiline == 0) return;
    _ = deleteSelection(q);
    const len: i32 = @intCast(strLen(q.str_id));
    if (len >= @as(i32, @intCast(strings.MAX_LEN))) return;
    const at = clampi(q.caret, 0, len);
    strings.insertChar(q.str_id, @intCast(at), @intCast(ch));
    q.caret = at + 1;
    q.anchor = q.caret;
    q.submitted = 0;
}

fn textKey(id: i32, code: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    if (q.kind != K_TEXT) return;
    const len: i32 = @intCast(strLen(q.str_id));
    switch (code) {
        1 => { // backspace
            if (!deleteSelection(q)) {
                if (q.caret > 0 and q.caret <= len) {
                    strings.deleteAt(q.str_id, @intCast(q.caret - 1));
                    q.caret -= 1;
                }
            }
            q.anchor = q.caret;
            q.submitted = 0;
        },
        2 => { // delete
            if (!deleteSelection(q)) {
                if (q.caret >= 0 and q.caret < len) strings.deleteAt(q.str_id, @intCast(q.caret));
            }
            q.anchor = q.caret;
            q.submitted = 0;
        },
        3 => { // left
            if (q.selecting != 0) {
                if (q.caret > 0) q.caret -= 1;
            } else {
                if (q.caret > 0) q.caret -= 1;
                q.anchor = q.caret;
            }
        },
        4 => { // right
            if (q.selecting != 0) {
                if (q.caret < len) q.caret += 1;
            } else {
                if (q.caret < len) q.caret += 1;
                q.anchor = q.caret;
            }
        },
        5 => { // home
            q.caret = 0;
            if (q.selecting == 0) q.anchor = q.caret;
        },
        6 => { // end
            q.caret = len;
            if (q.selecting == 0) q.anchor = q.caret;
        },
        7 => { // enter -> submit
            q.submitted = 1;
        },
        else => {},
    }
}

fn textShift(id: i32, down: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    if (q.kind != K_TEXT) return;
    if (down != 0) {
        if (q.selecting == 0) q.anchor = q.caret;
        q.selecting = 1;
    } else {
        q.selecting = 0;
    }
}

// ---------------------------------------------------------------------------
// Focus + pointer
// ---------------------------------------------------------------------------
fn nav(dir: i32) void {
    const p = st() orelse return;
    const had = p.focus >= 0 and p.focus < @as(i32, @intCast(MAX_CTRL)) and isFocusable(p.ctrls[@intCast(p.focus)].kind);
    if (!had) {
        _ = ensureFocus(p);
        return;
    }
    const fwd = dir == 0 or dir == 3 or dir == 5;
    var step: i32 = 1;
    var id = p.focus;
    var guard: i32 = 0;
    while (guard < @as(i32, @intCast(MAX_CTRL * 2))) : (guard += 1) {
        id += if (fwd) step else -step;
        if (id >= @as(i32, @intCast(MAX_CTRL))) id = 0;
        if (id < 0) id = @as(i32, @intCast(MAX_CTRL - 1));
        if (isFocusable(p.ctrls[@intCast(id)].kind)) {
            p.focus = id;
            return;
        }
        step = 1;
    }
}

fn navStick(x: f32, y: f32) void {
    const p = st() orelse return;
    const ax = if (x > 0.5) x else if (x < -0.5) -x else 0.0;
    const ay = if (y > 0.5) y else if (y < -0.5) -y else 0.0;
    const active_now = ax > 0.0 or ay > 0.0;
    if (active_now and p.stick_active == 0) {
        if (ax >= ay) {
            nav(if (x > 0.0) 3 else 2);
        } else {
            nav(if (y > 0.0) 5 else 4);
        }
    }
    p.stick_active = if (active_now) 1 else 0;
    p.stick_x = x;
    p.stick_y = y;
}

fn focusSet(id: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    if (isFocusable(q.kind)) p.focus = id;
}

fn accept() void {
    const p = st() orelse return;
    const fid = ensureFocus(p);
    if (fid < 0) return;
    const q = &p.ctrls[@intCast(fid)];
    switch (q.kind) {
        K_TEXT => textKey(fid, 7),
        K_SELECT => {
            if (q.open != 0) {
                q.open = 0;
            } else {
                q.open = 1;
            }
        },
        K_TABS => {
            if (q.tab_count > 0) q.tab = @mod(q.tab + 1, q.tab_count);
        },
        K_SLIDER => {
            const nv = q.value + q.step;
            q.value = if (nv > 1.0 + 0.0001) 0.0 else snapValue(nv, q.step);
        },
        else => {},
    }
}

fn tabStep(id: i32, delta: i32) void {
    const p = st() orelse return;
    const q = ctrlAt(p, id) orelse return;
    if (q.kind != K_TABS or q.tab_count <= 0) return;
    q.tab = @mod(q.tab + delta, q.tab_count);
}

fn pointIn(q: *const Ctrl, x: f32, y: f32) bool {
    return x >= q.x and x < q.x + q.w and y >= q.y and y < q.y + q.h;
}

fn hitTest(p: *State, x: f32, y: f32) i32 {
    // open dropdown list gets first claim (drawn on top)
    var i: usize = 0;
    while (i < MAX_CTRL) : (i += 1) {
        const q = &p.ctrls[i];
        if (q.kind == K_SELECT and q.open != 0) {
            if (x >= q.x and x < q.x + q.w and y >= q.y and y < q.y + q.h * @as(f32, @floatFromInt(q.item_count + 1))) {
                return @intCast(i);
            }
        }
    }
    while (i > 0) {
        i -= 1;
        if (pointIn(&p.ctrls[i], x, y)) return @intCast(i);
    }
    return -1;
}

fn sliderFromPointer(q: *Ctrl, x: f32) void {
    if (q.w <= 0.0) return;
    const frac = clampf((x - q.x) / q.w, 0.0, 1.0);
    q.value = snapValue(frac, q.step);
}

fn closeOpenSelects(p: *State, except_id: i32) void {
    var i: usize = 0;
    while (i < MAX_CTRL) : (i += 1) {
        if (@as(i32, @intCast(i)) != except_id and p.ctrls[i].kind == K_SELECT) p.ctrls[i].open = 0;
    }
}

fn pointer(x: f32, y: f32, down: i32) void {
    const p = st() orelse return;
    p.pointer_x = x;
    p.pointer_y = y;
    const d: u8 = if (down != 0) 1 else 0;
    const hit = hitTest(p, x, y);
    p.hover = hit;
    const rising = d != 0 and p.pointer_prev == 0;
    const falling = d == 0 and p.pointer_prev != 0;

    if (rising) {
        p.press_id = hit;
        if (hit < 0 or p.ctrls[@intCast(hit)].kind != K_SELECT) closeOpenSelects(p, -1);
        if (hit >= 0) {
            const q = &p.ctrls[@intCast(hit)];
            if (isFocusable(q.kind)) p.focus = hit;
            switch (q.kind) {
                K_SCROLL => {
                    q.dragging = 1;
                    q.drag_start_y = y;
                    q.drag_start_scroll = q.scroll;
                },
                K_SLIDER => {
                    q.dragging = 1;
                    sliderFromPointer(q, x);
                },
                K_SELECT => {
                    // an open dropdown: list row click selects, same-rect click closes
                    if (q.open != 0) {
                        if (y >= q.y + q.h and y < q.y + q.h * @as(f32, @floatFromInt(q.item_count + 1))) {
                            const rowf = (y - (q.y + q.h)) / q.h;
                            q.selected = clampi(@intFromFloat(rowf), 0, if (q.item_count > 0) q.item_count - 1 else 0);
                            q.open = 0;
                        } else {
                            q.open = 0;
                        }
                    } else {
                        closeOpenSelects(p, hit);
                        q.open = 1;
                    }
                },
                K_TABS => {
                    if (q.tab_count > 0 and q.w > 0.0) {
                        const seg = q.w / @as(f32, @floatFromInt(q.tab_count));
                        var idx: i32 = @intFromFloat(@floor((x - q.x) / seg));
                        idx = clampi(idx, 0, q.tab_count - 1);
                        q.tab = idx;
                    }
                },
                K_TREE => {
                    if (q.item_count > 0 and q.h > 0.0) {
                        const rowf = (y - q.y) / (q.h / @as(f32, @floatFromInt(q.item_count)));
                        var idx: i32 = @intFromFloat(@floor(rowf));
                        idx = clampi(idx, 0, q.item_count - 1);
                        q.selected = idx;
                        q.changed = 1;
                    }
                },
                K_TEXT => {
                    // caret by rough 6px advance inside the box
                    const off = clampf(x - (q.x + 1.0), 0.0, q.w);
                    const ci: i32 = @intFromFloat(off / 6.0);
                    const len: i32 = @intCast(strLen(q.str_id));
                    q.caret = clampi(ci, 0, len);
                    q.anchor = q.caret;
                },
                K_GRAPH => {
                    graphSelectAt(p, x, y);
                },
                K_TIMELINE => {
                    timelinePointerDown(p, q, x, y);
                },
                else => {},
            }
        } else {
            closeOpenSelects(p, -1);
        }
    }

    if (d != 0 and p.pointer_prev != 0 and p.press_id >= 0) {
        const q = &p.ctrls[@intCast(p.press_id)];
        if (q.kind == K_SCROLL and q.dragging != 0) {
            const target = q.drag_start_scroll - (y - q.drag_start_y);
            setScrollRaw(q, target, true);
        } else if (q.kind == K_SLIDER and q.dragging != 0) {
            sliderFromPointer(q, x);
        } else if (q.kind == K_TIMELINE and p.anim_drag_active != 0) {
            timelineDragTo(p, q, x);
        }
    }
    if (falling) {
        if (p.press_id >= 0) {
            const q = &p.ctrls[@intCast(p.press_id)];
            if (q.kind == K_TIMELINE) timelinePointerUp(p, q);
            q.dragging = 0;
        }
        p.press_id = -1;
    }
    p.pointer_prev = d;
}

fn wheel(delta: f32) void {
    const p = st() orelse return;
    var id = p.hover;
    if (id < 0 or p.ctrls[@intCast(id)].kind != K_SCROLL) {
        if (p.focus >= 0 and p.ctrls[@intCast(p.focus)].kind == K_SCROLL) {
            id = p.focus;
        } else {
            id = -1;
            var i: usize = 0;
            while (i < MAX_CTRL) : (i += 1) {
                if (p.ctrls[i].kind == K_SCROLL) {
                    id = @intCast(i);
                    break;
                }
            }
        }
    }
    if (id < 0) return;
    const q = &p.ctrls[@intCast(id)];
    setScrollRaw(q, q.scroll + delta, true);
}

// ---------------------------------------------------------------------------
// Drawing through dom_2d.paintQuad into the OutArena framebuffer
// ---------------------------------------------------------------------------
fn fillRect(fb: []f32, x: f32, y: f32, w: f32, h: f32, col: [4]f32) void {
    if (w <= 0.0 or h <= 0.0) return;
    dom_2d.paintQuad(fb, 0.0, col, .{ 1, 0, 0, 1, x, y }, w, h, 0.0);
}

fn fillRectClip(fb: []f32, x: f32, y: f32, w: f32, h: f32, col: [4]f32, cx: f32, cy: f32, cw: f32, ch: f32) void {
    const x0 = @max(x, cx);
    const y0 = @max(y, cy);
    const x1 = @min(x + w, cx + cw);
    const y1 = @min(y + h, cy + ch);
    if (x1 > x0 and y1 > y0) fillRect(fb, x0, y0, x1 - x0, y1 - y0, col);
}

fn drawGlyphPixel(fb: []f32, x: f32, y: f32, col: [4]f32, bold: bool) void {
    fillRect(fb, x, y, 1.0, 1.0, col);
    if (bold) fillRect(fb, x + 1.0, y, 1.0, 1.0, col);
}

fn drawGlyph(fb: []f32, cp: u32, x: f32, y: f32, col: [4]f32, bold: bool, clip: ?[4]f32) void {
    const rows = hal.glyphRows(cp) orelse return;
    var row: u32 = 0;
    while (row < 7) : (row += 1) {
        var colm: u32 = 0;
        while (colm < 5) : (colm += 1) {
            if (((rows[row] >> @intCast(4 - colm)) & 1) == 0) continue;
            const px = x + @as(f32, @floatFromInt(colm));
            const py = y + @as(f32, @floatFromInt(row));
            if (clip) |cl| {
                if (px < cl[0] or px >= cl[0] + cl[2] or py < cl[1] or py >= cl[1] + cl[3]) continue;
            }
            drawGlyphPixel(fb, px, py, col, bold);
        }
    }
}

fn drawText(fb: []f32, bytes: []const u8, x0: f32, y0: f32, col: [4]f32, bold: bool, clip: ?[4]f32, max_chars: usize) void {
    var k: usize = 0;
    var x = x0;
    while (k < bytes.len and k < max_chars) : (k += 1) {
        const b = bytes[k];
        if (b == 10) continue;
        if (b < 32 or b > 126) continue;
        drawGlyph(fb, b, x, y0, col, bold, clip);
        x += 6.0;
    }
}

fn drawRich(fb: []f32, q: *const Ctrl, rx: f32, ry: f32, rw: f32, rh: f32) void {
    var buf: [64]u8 = undefined;
    const n = copyStr(q.str_id, &buf);
    const clip = [4]f32{ rx, ry, rw, rh };
    const default_col = [4]f32{ 0.92, 0.92, 0.96, 1.0 };
    var col = default_col;
    var bold = false;
    var x = rx;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (buf[i] == '<') {
            if (i + 15 <= n and std.mem.eql(u8, buf[i .. i + 8], "<color=#") and buf[i + 14] == '>') {
                const r = hexVal(buf[i + 8]) * 16 + hexVal(buf[i + 9]);
                const g = hexVal(buf[i + 10]) * 16 + hexVal(buf[i + 11]);
                const bl = hexVal(buf[i + 12]) * 16 + hexVal(buf[i + 13]);
                col = .{ @as(f32, @floatFromInt(r)) / 255.0, @as(f32, @floatFromInt(g)) / 255.0, @as(f32, @floatFromInt(bl)) / 255.0, 1.0 };
                i += 14;
                continue;
            }
            if (i + 8 <= n and std.mem.eql(u8, buf[i .. i + 8], "</color>")) {
                col = default_col;
                i += 7;
                continue;
            }
            if (i + 3 <= n and std.mem.eql(u8, buf[i .. i + 3], "<b>")) {
                bold = true;
                i += 2;
                continue;
            }
            if (i + 4 <= n and std.mem.eql(u8, buf[i .. i + 4], "</b>")) {
                bold = false;
                i += 3;
                continue;
            }
        }
        const ch = buf[i];
        if (ch >= 32 and ch <= 126) {
            drawGlyph(fb, ch, x, ry, col, bold, clip);
            x += 6.0;
            if (x >= rx + rw) break;
        }
    }
}

fn hexVal(ch: u8) u32 {
    if (ch >= '0' and ch <= '9') return ch - '0';
    if (ch >= 'a' and ch <= 'f') return ch - 'a' + 10;
    if (ch >= 'A' and ch <= 'F') return ch - 'A' + 10;
    return 0;
}

fn drawSelectPopup(fb: []f32, q: *const Ctrl, rx: f32, ry: f32, rw: f32, rh: f32) void {
    if (q.open == 0 or q.item_count <= 0) return;
    var buf: [32]u8 = undefined;
    var i: i32 = 0;
    while (i < q.item_count) : (i += 1) {
        const cell_y = ry + rh * @as(f32, @floatFromInt(i + 1));
        const bg = if (i == q.selected) [4]f32{ 0.30, 0.36, 0.55, 1.0 } else [4]f32{ 0.16, 0.18, 0.28, 1.0 };
        fillRect(fb, rx, cell_y, rw, rh, bg);
        const tn = itemCopy(q.str_id, i, &buf);
        drawText(fb, buf[0..tn], rx + 1.0, cell_y, .{ 0.95, 0.95, 0.95, 1.0 }, false, [4]f32{ rx, cell_y, rw, rh }, 5);
    }
}

fn graphNodePos(p: *const State, idx: i32, out_x: *f32, out_y: *f32) bool {
    if (idx < 0 or idx >= p.graph_state_count or idx >= @as(i32, @intCast(MAX_GRAPH_NODES))) return false;
    const i: usize = @intCast(idx);
    out_x.* = p.graph_nodes_x[i] + p.graph_pan_x;
    out_y.* = p.graph_nodes_y[i] + p.graph_pan_y;
    return true;
}

fn graphSelectAt(p: *State, x: f32, y: f32) void {
    var kind: i32 = 0;
    var idx: i32 = -1;
    var si: i32 = @min(p.graph_state_count, @as(i32, @intCast(MAX_GRAPH_NODES))) - 1;
    while (si >= 0) : (si -= 1) {
        var nx: f32 = 0.0;
        var ny: f32 = 0.0;
        if (!graphNodePos(p, si, &nx, &ny)) continue;
        if (x >= nx - 3.0 and x < nx + 4.0 and y >= ny - 2.0 and y < ny + 3.0) {
            kind = 1;
            idx = si;
            break;
        }
    }
    if (kind == 0) {
        var best: f32 = 1.25;
        var ti: i32 = 0;
        const nt = @min(p.graph_trans_count, @as(i32, @intCast(MAX_GRAPH_TRANS)));
        while (ti < nt) : (ti += 1) {
            const t: usize = @intCast(ti);
            var ax: f32 = 0.0;
            var ay: f32 = 0.0;
            var bx: f32 = 0.0;
            var by: f32 = 0.0;
            if (!graphNodePos(p, p.graph_edges_from[t], &ax, &ay)) continue;
            if (!graphNodePos(p, p.graph_edges_to[t], &bx, &by)) continue;
            const dx = bx - ax;
            const dy = by - ay;
            const len2 = dx * dx + dy * dy;
            var u: f32 = 0.0;
            if (len2 > 0.0001) u = clampf(((x - ax) * dx + (y - ay) * dy) / len2, 0.0, 1.0);
            const px = ax + dx * u;
            const py = ay + dy * u;
            const ddx = x - px;
            const ddy = y - py;
            const d = @sqrt(ddx * ddx + ddy * ddy);
            if (d < best) {
                best = d;
                kind = 2;
                idx = ti;
            }
        }
    }
    if (kind != p.graph_sel_kind or idx != p.graph_sel_idx) {
        p.graph_sel_kind = kind;
        p.graph_sel_idx = idx;
        p.graph_sel_changed = 1;
    }
}

fn timelineRowY(p: *const State, q: *const Ctrl, track: i32) f32 {
    const n: f32 = @floatFromInt(@max(1, @min(p.anim_track_count, @as(i32, @intCast(MAX_ANIM_TRACKS)))));
    return q.y + (@as(f32, @floatFromInt(track)) + 0.5) * q.h / n;
}

fn timelineTickX(p: *const State, q: *const Ctrl, tick: i32) f32 {
    const dur = @max(1, p.anim_duration);
    const f = @as(f32, @floatFromInt(clampi(tick, 0, dur))) / @as(f32, @floatFromInt(dur));
    return q.x + 1.0 + f * @max(q.w - 2.0, 1.0);
}

fn timelineTickAtX(p: *const State, q: *const Ctrl, x: f32) i32 {
    const dur = @max(1, p.anim_duration);
    const span = @max(q.w - 2.0, 1.0);
    const f = clampf((x - (q.x + 1.0)) / span, 0.0, 1.0);
    return clampi(@intFromFloat(@floor(f * @as(f32, @floatFromInt(dur)) + 0.5)), 0, dur);
}

fn timelineClampTick(p: *const State, idx: i32, tick: i32) i32 {
    if (idx < 0 or idx >= p.anim_key_count) return tick;
    const nt = @min(p.anim_track_count, @as(i32, @intCast(MAX_ANIM_TRACKS)));
    var ti: i32 = 0;
    while (ti < nt) : (ti += 1) {
        const start = p.anim_track_start[@intCast(ti)];
        const len = p.anim_track_len[@intCast(ti)];
        if (idx >= start and idx < start + len) {
            if (idx == start) return 0;
            if (idx == start + len - 1) return p.anim_duration;
            const lo = p.anim_kf_tick[@intCast(idx - 1)] + 1;
            const hi = p.anim_kf_tick[@intCast(idx + 1)] - 1;
            return clampi(tick, lo, @max(lo, hi));
        }
    }
    return clampi(tick, 0, p.anim_duration);
}

fn timelinePointerDown(p: *State, q: *const Ctrl, x: f32, y: f32) void {
    var kind: i32 = 0;
    var idx: i32 = -1;
    var best: f32 = 1.6;
    const nt = @min(p.anim_track_count, @as(i32, @intCast(MAX_ANIM_TRACKS)));
    const row_h = q.h / @as(f32, @floatFromInt(@max(1, nt)));
    var ti: i32 = 0;
    while (ti < nt) : (ti += 1) {
        const start = p.anim_track_start[@intCast(ti)];
        const len = p.anim_track_len[@intCast(ti)];
        const ry = timelineRowY(p, q, ti);
        if (@abs(y - ry) <= row_h * 0.6 + 0.2) {
            var j: i32 = 0;
            while (j < len) : (j += 1) {
                const ki = start + j;
                if (ki < 0 or ki >= p.anim_key_count) continue;
                const kx = timelineTickX(p, q, p.anim_kf_tick[@intCast(ki)]);
                const dx = @abs(x - kx);
                if (dx <= best) {
                    best = dx;
                    kind = 1;
                    idx = ki;
                }
            }
        }
    }
    if (kind != p.anim_sel_kind or idx != p.anim_sel_idx) {
        p.anim_sel_kind = kind;
        p.anim_sel_idx = idx;
        p.anim_sel_changed = 1;
    }
    if (kind == 1 and idx >= 0) {
        p.anim_drag_active = 1;
        p.anim_drag_idx = idx;
        p.anim_drag_before = p.anim_kf_tick[@intCast(idx)];
        p.anim_drag_tick = p.anim_drag_before;
    } else {
        p.anim_drag_active = 0;
        p.anim_drag_idx = -1;
    }
}

fn timelineDragTo(p: *State, q: *const Ctrl, x: f32) void {
    if (p.anim_drag_active == 0) return;
    const idx = p.anim_drag_idx;
    if (idx < 0 or idx >= p.anim_key_count) return;
    const t = timelineClampTick(p, idx, timelineTickAtX(p, q, x));
    p.anim_drag_tick = t;
    p.anim_kf_tick[@intCast(idx)] = t;
}

fn timelinePointerUp(p: *State, q: *const Ctrl) void {
    _ = q;
    if (p.anim_drag_active == 0) return;
    const idx = p.anim_drag_idx;
    p.anim_drag_active = 0;
    p.anim_drag_finished = 1;
    if (idx < 0 or idx >= p.anim_key_count) return;
    const before = p.anim_drag_before;
    const after = p.anim_drag_tick;
    if (after == before) return;
    var step: UndoStep = undefined;
    zeroStep(&step);
    step.node = idx;
    step.field = 5; // timeline keyframe tick
    step.source = 2;
    step.before[0] = before;
    step.after[0] = after;
    undoPush(p, step);
    p.anim_kf_tick[@intCast(idx)] = after;
    p.anim_dirty = 1;
}

fn drawTimeline(fb: []f32, p: *const State, q: *const Ctrl, rx: f32, ry: f32, rw: f32, rh: f32) void {
    fillRect(fb, rx, ry, rw, rh, .{ 0.06, 0.085, 0.13, 1.0 });
    fillRect(fb, rx, ry, rw, 1.0, .{ 0.35, 0.40, 0.55, 1.0 });
    const gw: f32 = if (c.game_w > 0) @floatFromInt(c.game_w) else @floatFromInt(W);
    const gh: f32 = if (c.game_h > 0) @floatFromInt(c.game_h) else @floatFromInt(H);
    const sx = @as(f32, @floatFromInt(W)) / gw;
    const sy = @as(f32, @floatFromInt(H)) / gh;
    const nt = @min(p.anim_track_count, @as(i32, @intCast(MAX_ANIM_TRACKS)));
    var ti: i32 = 0;
    while (ti < nt) : (ti += 1) {
        const y = timelineRowY(p, q, ti) * sy;
        fillRectClip(fb, rx + 1.0, @round(y), @max(rw - 2.0, 1.0), 1.0, .{ 0.16, 0.20, 0.30, 1.0 }, rx, ry, rw, rh);
    }
    // Playhead at the current tick (clamped to the active clip duration).
    const dur = @max(1, p.anim_duration);
    const ph = timelineTickX(p, q, clampi(p.anim_playhead, 0, dur)) * sx;
    fillRectClip(fb, @round(ph), ry + 1.0, 1.0, @max(rh - 1.0, 1.0), .{ 1.0, 0.95, 0.30, 1.0 }, rx, ry, rw, rh);
    // Keyframe markers: one row per channel, x = tick.
    ti = 0;
    while (ti < nt) : (ti += 1) {
        const start = p.anim_track_start[@intCast(ti)];
        const len = p.anim_track_len[@intCast(ti)];
        var j: i32 = 0;
        while (j < len) : (j += 1) {
            const ki = start + j;
            if (ki < 0 or ki >= p.anim_key_count) continue;
            const mx = timelineTickX(p, q, p.anim_kf_tick[@intCast(ki)]) * sx;
            const my = timelineRowY(p, q, ti) * sy;
            const sel = p.anim_sel_kind == 1 and p.anim_sel_idx == ki;
            const col = if (sel) [4]f32{ 0.30, 0.85, 1.0, 1.0 } else [4]f32{ 1.0, 0.55, 0.20, 1.0 };
            fillRectClip(fb, @round(mx) - 1.0, @round(my) - 1.0, 2.0, 2.0, col, rx, ry, rw, rh);
        }
    }
}

fn drawGraph(fb: []f32, p: *const State, rx: f32, ry: f32, rw: f32, rh: f32) void {
    fillRect(fb, rx, ry, rw, rh, .{ 0.05, 0.07, 0.11, 1.0 });
    fillRect(fb, rx, ry, rw, 1.0, .{ 0.35, 0.40, 0.55, 1.0 });
    // Graph node/pan coordinates are in logical (layout) units; the panel
    // framebuffer maps the game's logical layout into 64x48 pixels. Convert
    // every node and arrow point with the same sx/sy as drawAll's control
    // rects, then clip to the graph control's panel rect.
    const gw: f32 = if (c.game_w > 0) @floatFromInt(c.game_w) else @floatFromInt(W);
    const gh: f32 = if (c.game_h > 0) @floatFromInt(c.game_h) else @floatFromInt(H);
    const sx = @as(f32, @floatFromInt(W)) / gw;
    const sy = @as(f32, @floatFromInt(H)) / gh;
    const nt = @min(p.graph_trans_count, @as(i32, @intCast(MAX_GRAPH_TRANS)));
    var ti: i32 = 0;
    while (ti < nt) : (ti += 1) {
        const t: usize = @intCast(ti);
        var ax0: f32 = 0.0;
        var ay0: f32 = 0.0;
        var bx0: f32 = 0.0;
        var by0: f32 = 0.0;
        if (!graphNodePos(p, p.graph_edges_from[t], &ax0, &ay0)) continue;
        if (!graphNodePos(p, p.graph_edges_to[t], &bx0, &by0)) continue;
        const ax = ax0 * sx;
        const ay = ay0 * sy;
        const bx = bx0 * sx;
        const by = by0 * sy;
        const sel = p.graph_sel_kind == 2 and p.graph_sel_idx == ti;
        const col = if (sel) [4]f32{ 1.0, 0.25, 0.85, 1.0 } else [4]f32{ 0.55, 0.62, 0.78, 1.0 };
        var k: i32 = 1;
        while (k <= 24) : (k += 1) {
            const u = @as(f32, @floatFromInt(k)) / 24.0;
            const px = ax + (bx - ax) * u;
            const py = ay + (by - ay) * u;
            fillRectClip(fb, @round(px), @round(py), if (sel) 2.0 else 1.0, 1.0, col, rx, ry, rw, rh);
        }
        const dx = bx - ax;
        const dy = by - ay;
        const dl = @max(0.001, @sqrt(dx * dx + dy * dy));
        const ux = dx / dl;
        const uy = dy / dl;
        const hx = bx - ux * 3.0;
        const hy = by - uy * 3.0;
        fillRectClip(fb, @round(hx - uy * 1.0), @round(hy + ux * 1.0), 1.0, 1.0, col, rx, ry, rw, rh);
        fillRectClip(fb, @round(hx + uy * 1.0), @round(hy - ux * 1.0), 1.0, 1.0, col, rx, ry, rw, rh);
    }
    const ns = @min(p.graph_state_count, @as(i32, @intCast(MAX_GRAPH_NODES)));
    var si: i32 = 0;
    while (si < ns) : (si += 1) {
        var nx0: f32 = 0.0;
        var ny0: f32 = 0.0;
        if (!graphNodePos(p, si, &nx0, &ny0)) continue;
        const nx = @round(nx0 * sx);
        const ny = @round(ny0 * sy);
        const cur = p.graph_current == si;
        const sel = p.graph_sel_kind == 1 and p.graph_sel_idx == si;
        const fill = if (cur) [4]f32{ 1.0, 0.85, 0.10, 1.0 } else if (sel) [4]f32{ 0.30, 0.85, 1.0, 1.0 } else [4]f32{ 0.22, 0.32, 0.52, 1.0 };
        fillRectClip(fb, nx - 3.0, ny - 2.0, 7.0, 5.0, fill, rx, ry, rw, rh);
        if (sel) {
            const border = [4]f32{ 1.0, 1.0, 1.0, 1.0 };
            fillRectClip(fb, nx - 3.0, ny - 3.0, 7.0, 1.0, border, rx, ry, rw, rh);
            fillRectClip(fb, nx - 3.0, ny + 2.0, 7.0, 1.0, border, rx, ry, rw, rh);
            fillRectClip(fb, nx - 3.0, ny - 2.0, 1.0, 5.0, border, rx, ry, rw, rh);
            fillRectClip(fb, nx + 3.0, ny - 2.0, 1.0, 5.0, border, rx, ry, rw, rh);
        }
    }
}

fn drawAll(p: *State) void {
    const fb: []f32 = p.fb[0..];
    @memset(fb, 0.0);
    const gw: f32 = if (c.game_w > 0) @floatFromInt(c.game_w) else @floatFromInt(W);
    const gh: f32 = if (c.game_h > 0) @floatFromInt(c.game_h) else @floatFromInt(H);
    const sx = @as(f32, @floatFromInt(W)) / gw;
    const sy = @as(f32, @floatFromInt(H)) / gh;
    // background
    fillRect(fb, 0, 0, @floatFromInt(W), @floatFromInt(H), .{ 0.035, 0.045, 0.075, 1.0 });

    var buf: [64]u8 = undefined;
    var open_select: i32 = -1;
    var id: usize = 0;
    while (id < MAX_CTRL) : (id += 1) {
        const q = &p.ctrls[id];
        if (q.kind == K_NONE) continue;
        const rx = q.x * sx;
        const ry = q.y * sy;
        const rw = q.w * sx;
        const rh = q.h * sy;
        switch (q.kind) {
            K_SCROLL => {
                fillRect(fb, rx, ry, rw, rh, .{ 0.07, 0.09, 0.14, 1.0 });
                fillRect(fb, rx, ry, rw, 1.0, .{ 0.45, 0.55, 0.75, 1.0 });
                const line_h: f32 = 8.0 * sy;
                const scroll_px = q.scroll * sy;
                var line: i32 = 0;
                var k: usize = 0;
                const n = strLen(q.str_id);
                const lx = rx + 1.0;
                var start: usize = 0;
                while (k <= n) : (k += 1) {
                    const at_end = k == n;
                    const sep = at_end or strByte(q.str_id, k) == '|' or strByte(q.str_id, k) == 10;
                    if (sep) {
                        const ly = ry + @as(f32, @floatFromInt(line)) * line_h - scroll_px;
                        var out: usize = 0;
                        var j = start;
                        while (j < k and out < buf.len) : (j += 1) {
                            buf[out] = strByte(q.str_id, j);
                            out += 1;
                        }
                        drawText(fb, buf[0..out], lx, ly, .{ 0.20, 0.90, 1.0, 1.0 }, false, [4]f32{ rx, ry, rw, rh }, 4);
                        line += 1;
                        start = k + 1;
                    }
                }
                if (q.scrollbar != 0) {
                    fillRect(fb, rx + rw - 1.0, ry, 1.0, rh, .{ 0.20, 0.24, 0.32, 1.0 });
                    const maxs = scrollMax(q);
                    const frac = if (maxs > 0.0) q.scroll / maxs else 0.0;
                    const thumb_h = @max(2.0, rh * (rh / @max(q.content_h * sy, rh)));
                    const thumb_y = ry + (rh - thumb_h) * frac;
                    fillRect(fb, rx + rw - 1.0, thumb_y, 1.0, thumb_h, .{ 0.85, 0.85, 0.90, 1.0 });
                }
            },
            K_TREE => {
                fillRect(fb, rx, ry, rw, rh, .{ 0.07, 0.09, 0.14, 1.0 });
                fillRect(fb, rx, ry, rw, 1.0, .{ 0.45, 0.55, 0.75, 1.0 });
                const row_h = if (q.item_count > 0) rh / @as(f32, @floatFromInt(q.item_count)) else rh;
                var i: i32 = 0;
                while (i < q.item_count) : (i += 1) {
                    const cy = ry + @as(f32, @floatFromInt(i)) * row_h;
                    if (i == q.selected) {
                        fillRect(fb, rx + 1.0, cy, rw - 2.0, row_h, .{ 0.30, 0.36, 0.55, 1.0 });
                    }
                    const tn = itemCopy(q.str_id, i, &buf);
                    drawText(fb, buf[0..tn], rx + 1.0, cy, .{ 0.92, 0.92, 0.96, 1.0 }, false, [4]f32{ rx, cy, rw, row_h }, 64);
                }
            },
            K_TEXT => {
                fillRect(fb, rx, ry, rw, rh, .{ 0.12, 0.14, 0.20, 1.0 });
                fillRect(fb, rx, ry, rw, 1.0, .{ 0.50, 0.60, 0.80, 1.0 });
                fillRect(fb, rx, ry + rh - 1.0, rw, 1.0, .{ 0.50, 0.60, 0.80, 1.0 });
                const n = copyStr(q.str_id, &buf);
                const max_chars: usize = @intFromFloat(@max(1.0, @floor((rw - 2.0) / 6.0)));
                drawText(fb, buf[0..n], rx + 1.0, ry, .{ 0.95, 0.95, 0.95, 1.0 }, false, [4]f32{ rx, ry, rw, rh }, max_chars);
                const caret_x = rx + 1.0 + @as(f32, @floatFromInt(clampi(q.caret, 0, @as(i32, @intCast(max_chars))))) * 6.0;
                if (caret_x < rx + rw - 1.0) fillRect(fb, caret_x, ry + 1.0, 1.0, @max(rh - 2.0, 1.0), .{ 1.0, 1.0, 1.0, 1.0 });
                const sel = selectionBounds(q);
                if (sel.ok) {
                    const a = @as(f32, @floatFromInt(clampi(@intCast(sel.lo), 0, @as(i32, @intCast(max_chars)))));
                    const b = @as(f32, @floatFromInt(clampi(@intCast(sel.hi), 0, @as(i32, @intCast(max_chars)))));
                    fillRect(fb, rx + 1.0 + a * 6.0, ry + rh - 2.0, @max((b - a) * 6.0, 1.0), 1.0, .{ 0.30, 0.55, 1.0, 1.0 });
                }
            },
            K_RICH => {
                fillRect(fb, rx, ry, rw, rh, .{ 0.09, 0.10, 0.14, 1.0 });
                drawRich(fb, q, rx + 1.0, ry, rw - 2.0, rh);
            },
            K_SELECT => {
                fillRect(fb, rx, ry, rw, rh, .{ 0.14, 0.16, 0.24, 1.0 });
                fillRect(fb, rx, ry, rw, 1.0, .{ 0.60, 0.65, 0.85, 1.0 });
                if (q.item_count > 0) {
                    const tn = itemCopy(q.str_id, q.selected, &buf);
                    drawText(fb, buf[0..tn], rx + 1.0, ry, .{ 0.95, 0.95, 0.95, 1.0 }, false, [4]f32{ rx, ry, rw, rh }, 4);
                }
                fillRect(fb, rx + rw - 5.0, ry + 2.0, 3.0, 1.0, .{ 0.80, 0.85, 0.95, 1.0 });
                fillRect(fb, rx + rw - 4.0, ry + 3.0, 1.0, 1.0, .{ 0.80, 0.85, 0.95, 1.0 });
                if (q.open != 0) open_select = @intCast(id);
            },
            K_TABS => {
                fillRect(fb, rx, ry, rw, rh, .{ 0.10, 0.12, 0.18, 1.0 });
                if (q.tab_count > 0) {
                    const seg = rw / @as(f32, @floatFromInt(q.tab_count));
                    var t: i32 = 0;
                    while (t < q.tab_count) : (t += 1) {
                        const on = t == q.tab;
                        const tx = rx + seg * @as(f32, @floatFromInt(t));
                        const col = if (on) [4]f32{ 0.95, 0.85, 0.25, 1.0 } else [4]f32{ 0.28, 0.32, 0.42, 1.0 };
                        fillRect(fb, tx, ry, seg - 1.0, 1.0, col);
                    }
                    const tn = pageCopy(q.str_id, q.tab, &buf);
                    const tcol = switch (@mod(q.tab, 3)) {
                        0 => [4]f32{ 1.0, 0.25, 0.25, 1.0 },
                        1 => [4]f32{ 0.25, 1.0, 0.25, 1.0 },
                        else => [4]f32{ 0.35, 0.45, 1.0, 1.0 },
                    };
                    drawText(fb, buf[0..tn], rx + 1.0, ry + 1.0, tcol, false, [4]f32{ rx, ry + 1.0, rw, rh - 1.0 }, 4);
                }
            },
            K_SLIDER => {
                fillRect(fb, rx, ry, rw, rh, .{ 0.12, 0.13, 0.18, 1.0 });
                const tw = @max(rw - 4.0, 1.0);
                fillRect(fb, rx + 1.0, ry + @max(rh * 0.5 - 0.5, 0.0), tw, 1.0, .{ 0.35, 0.37, 0.45, 1.0 });
                fillRect(fb, rx + 1.0, ry + @max(rh * 0.5 - 0.5, 0.0), tw * q.value, 1.0, .{ 0.85, 0.30, 0.85, 1.0 });
                const kx = rx + 1.0 + tw * q.value;
                fillRect(fb, kx, ry, 2.0, rh, .{ 0.95, 0.95, 1.0, 1.0 });
            },
            K_GRAPH => drawGraph(fb, p, rx, ry, rw, rh),
            K_TIMELINE => drawTimeline(fb, p, q, rx, ry, rw, rh),
            else => {},
        }
    }
    if (open_select >= 0) {
        const q = &p.ctrls[@intCast(open_select)];
        drawSelectPopup(fb, q, q.x * sx, q.y * sy, q.w * sx, q.h * sy);
    }
    // focus ring: ONLY the focused control
    const fid = ensureFocus(p);
    if (fid >= 0) {
        const q = &p.ctrls[@intCast(fid)];
        const rx = q.x * sx;
        const ry = q.y * sy;
        const rw = q.w * sx;
        const rh = q.h * sy;
        const ring = [4]f32{ 1.0, 0.85, 0.0, 1.0 };
        fillRect(fb, rx - 1.0, ry - 1.0, rw + 2.0, 1.0, ring);
        fillRect(fb, rx - 1.0, ry + rh, rw + 2.0, 1.0, ring);
        fillRect(fb, rx - 1.0, ry, 1.0, rh, ring);
        fillRect(fb, rx + rw, ry, 1.0, rh, ring);
    }
    p.frame += 1;
}

// ---------------------------------------------------------------------------
// Selector dispatch (DOM_OP 66..99, routed by dom_webgl.exec)
// ---------------------------------------------------------------------------
pub fn argCount(sel: u8) usize {
    return switch (sel) {
        66, 76, 77, 78, 79, 82, 100, 155, 156, 165, 166, 167 => 3,
        67, 68, 69, 71, 75, 80, 81, 85, 87, 91, 99, 104, 105, 106, 107, 108, 109, 118, 119, 121, 131, 132, 154, 162 => 2,
        70, 72, 73, 74, 83, 84, 88, 92, 93, 94, 95, 96, 97, 98, 101, 103, 111, 112, 113, 115, 116, 120, 129, 133, 134, 140, 141, 142, 146, 147, 157, 163, 168, 178, 179 => 1,
        86, 89, 90, 102, 110, 114, 117, 123, 124, 125, 126, 127, 128, 135, 136, 137, 138, 139, 143, 144, 145, 148, 149, 150, 151, 152, 153, 158, 159, 160, 161, 164, 169, 170, 171, 172, 173, 174, 175, 176, 177, 180, 181 => 0,
        122 => 4,
        130 => 3,
        else => 0,
    };
}

pub fn returnsInt(sel: u8) bool {
    return sel == 70 or sel == 71 or sel == 72 or sel == 73 or sel == 74 or sel == 90 or sel == 95 or sel == 96 or sel == 97 or sel == 98 or sel == 99 or sel == 101 or sel == 102 or sel == 105 or sel == 115 or sel == 116 or sel == 118 or sel == 126 or sel == 127 or sel == 128 or sel == 136 or sel == 137 or sel == 138 or sel == 139 or sel == 141 or sel == 144 or sel == 147 or sel == 148 or sel == 149 or sel == 150 or sel == 151 or sel == 152 or sel == 153 or sel == 158 or sel == 159 or sel == 160 or sel == 164 or sel == 169 or sel == 170 or sel == 171 or sel == 172 or sel == 174 or sel == 175 or sel == 176 or sel == 177 or sel == 178 or sel == 180 or sel == 181;
}

pub fn returnsFloat(sel: u8) bool {
    return sel == 91 or sel == 92 or sel == 93 or sel == 94 or sel == 104 or sel == 123 or sel == 124 or sel == 125 or sel == 140 or sel == 179;
}

fn af(raw: i32) f32 {
    return @bitCast(raw);
}
fn ai(raw: i32) i32 {
    const v = af(raw);
    if (v != v) return 0;
    if (v >= 2147483648.0) return std.math.maxInt(i32);
    if (v < -2147483648.0) return std.math.minInt(i32);
    return @intFromFloat(v);
}

fn parseComponent(sid: i32, comp: i32, out_fixed: bool) i32 {
    // Parse the `comp`-th comma-separated decimal from runtime string `sid`.
    // Returns raw Q24.8 bits when out_fixed, else the integer value.
    const n: usize = strLen(sid);
    var part: i32 = 0;
    var i: usize = 0;
    var start: usize = 0;
    while (i <= n) : (i += 1) {
        const at_end = i == n;
        if (at_end or strByte(sid, i) == ',') {
            if (part == comp) {
                var neg = false;
                var k = start;
                while (k < i and (strByte(sid, k) == ' ' or strByte(sid, k) == '\t')) : (k += 1) {}
                if (k < i and strByte(sid, k) == '-') {
                    neg = true;
                    k += 1;
                } else if (k < i and strByte(sid, k) == '+') {
                    k += 1;
                }
                var whole: i64 = 0;
                var any = false;
                while (k < i and strByte(sid, k) >= '0' and strByte(sid, k) <= '9') : (k += 1) {
                    whole = whole * 10 + @as(i64, strByte(sid, k) - '0');
                    any = true;
                }
                if (out_fixed) {
                    var frac: i64 = 0;
                    var scale: i64 = 1;
                    if (k < i and strByte(sid, k) == '.') {
                        k += 1;
                        while (k < i and strByte(sid, k) >= '0' and strByte(sid, k) <= '9' and scale < 100000000) : (k += 1) {
                            frac = frac * 10 + @as(i64, strByte(sid, k) - '0');
                            scale *= 10;
                        }
                    }
                    if (!any and frac == 0) return 0;
                    // value in Q24.8 units: round((whole + frac/scale) * 256)
                    var units: i64 = whole * 256;
                    if (scale > 1) {
                        const num = frac * 256 * 2 + scale;
                        units += @divTrunc(num, scale * 2);
                    }
                    if (neg) units = -units;
                    if (units > 2147483647) units = 2147483647;
                    if (units < -2147483648) units = -2147483648;
                    return @intCast(units);
                }
                if (!any) return 0;
                if (neg) whole = -whole;
                if (whole > 2147483647) whole = 2147483647;
                if (whole < -2147483648) whole = -2147483648;
                return @intCast(whole);
            }
            part += 1;
            start = i + 1;
        }
    }
    return 0;
}

fn exportAppendByte(p: *State, b: u8) void {
    if (p.export_len < 0 or @as(usize, @intCast(p.export_len)) >= p.export_buf.len) return;
    p.export_buf[@intCast(p.export_len)] = b;
    p.export_len += 1;
}

fn exportAppendStr(p: *State, sid: i32) void {
    const n: usize = strLen(sid);
    var i: usize = 0;
    while (i < n) : (i += 1) exportAppendByte(p, strByte(sid, i));
}

fn exportAppendInt(p: *State, value: i32) void {
    var tmp: [32]u8 = undefined;
    var rev: [16]u8 = undefined;
    var dn: usize = 0;
    const neg = value < 0;
    var mag: u32 = if (neg) @intCast(-@as(i64, value)) else @as(u32, @intCast(value));
    if (mag == 0) {
        rev[0] = '0';
        dn = 1;
    } else {
        while (mag > 0) : (mag /= 10) {
            rev[dn] = @intCast('0' + (mag % 10));
            dn += 1;
        }
    }
    var n: usize = 0;
    if (neg) {
        tmp[n] = '-';
        n += 1;
    }
    var k: usize = dn;
    while (k > 0) : (k -= 1) {
        tmp[n] = rev[k - 1];
        n += 1;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) exportAppendByte(p, tmp[i]);
}

fn exportAppendHex2(p: *State, value: i32) void {
    const v: u32 = @intCast(@as(u32, @bitCast(value)) & 0xff);
    const digits = "0123456789ABCDEF";
    exportAppendByte(p, digits[(v >> 4) & 0xf]);
    exportAppendByte(p, digits[v & 0xf]);
}

fn strEqual(a: i32, b: i32) bool {
    const na = strLen(a);
    const nb = strLen(b);
    if (na != nb) return false;
    var i: usize = 0;
    while (i < na) : (i += 1) {
        if (strByte(a, i) != strByte(b, i)) return false;
    }
    return true;
}

fn exportAppendFixedF32(p: *State, v: f32) void {
    if (!(v == v)) return;
    const scaled = @round(v * 256.0);
    var raw: i64 = @intFromFloat(clampf(@floatCast(scaled), -2147483648.0, 2147483647.0));
    if (raw < -2147483648) raw = -2147483648;
    if (raw > 2147483647) raw = 2147483647;
    const neg = raw < 0;
    const a: u64 = @intCast(if (neg) -raw else raw);
    const whole: u64 = a >> 8;
    const frac: u64 = a & 0xff;
    const frac8: u64 = frac * 390625;
    var tmp: [48]u8 = undefined;
    var n: usize = 0;
    if (neg) {
        tmp[n] = '-';
        n += 1;
    }
    var rev: [24]u8 = undefined;
    var dn: usize = 0;
    var w = whole;
    if (w == 0) {
        rev[0] = '0';
        dn = 1;
    } else {
        while (w > 0) : (w /= 10) {
            rev[dn] = @intCast('0' + (w % 10));
            dn += 1;
        }
    }
    var k: usize = dn;
    while (k > 0) : (k -= 1) {
        tmp[n] = rev[k - 1];
        n += 1;
    }
    tmp[n] = '.';
    n += 1;
    var digs: [8]u8 = undefined;
    var f = frac8;
    var j: usize = 8;
    while (j > 0) : (j -= 1) {
        digs[j - 1] = @intCast('0' + (f % 10));
        f /= 10;
    }
    var fl: usize = 8;
    while (fl > 1 and digs[fl - 1] == '0') : (fl -= 1) {}
    var t: usize = 0;
    while (t < fl) : (t += 1) {
        tmp[n] = digs[t];
        n += 1;
    }
    var i: usize = 0;
    while (i < n) : (i += 1) exportAppendByte(p, tmp[i]);
}

fn rawFixed(v: f32) i32 {
    return @intFromFloat(clampf(@round(v * 256.0), -2147483648.0, 2147483647.0));
}

fn rawInt(v: f32) i32 {
    return @intFromFloat(clampf(@round(v), -2147483648.0, 2147483647.0));
}

fn rawToF32(raw: i32) f32 {
    return @as(f32, @floatFromInt(raw)) / 256.0;
}

fn snapRaw(raw: i32) i32 {
    const q: i64 = @divFloor(@as(i64, raw) + 32, 64);
    return @intCast(q * 64);
}

fn zeroStep(s: *UndoStep) void {
    const bytes: [*]u8 = @ptrCast(s);
    @memset(bytes[0..@sizeOf(UndoStep)], 0);
    s.field = -1;
    s.node = -1;
}

fn copyNameToStep(dst: *[UNDO_NAME_MAX]u8, dst_len: *i32, str_id: i32) void {
    const n = @min(strLen(str_id), UNDO_NAME_MAX);
    var i: usize = 0;
    while (i < UNDO_NAME_MAX) : (i += 1) dst[i] = 0;
    i = 0;
    while (i < n) : (i += 1) dst[i] = strByte(str_id, i);
    dst_len.* = @intCast(n);
}

fn undoPush(p: *State, step_in: UndoStep) void {
    var step = step_in;
    if (p.undo_cursor < p.undo_count) p.undo_count = p.undo_cursor;
    if (step.source == 0 and p.undo_count > 0 and p.undo_cursor == p.undo_count) {
        const top = &p.undo[@intCast(p.undo_count - 1)];
        if (top.source == 0 and top.node == step.node and top.field == step.field and step.frame -% top.frame <= 2) {
            top.after = step.after;
            top.after_name = step.after_name;
            top.after_len = step.after_len;
            top.frame = step.frame;
            return;
        }
    }
    if (p.undo_count >= @as(i32, @intCast(MAX_UNDO))) {
        var i: usize = 1;
        while (i < MAX_UNDO) : (i += 1) p.undo[i - 1] = p.undo[i];
        p.undo_count = @intCast(MAX_UNDO - 1);
    }
    step.frame = p.frame;
    p.undo[@intCast(p.undo_count)] = step;
    p.undo_count += 1;
    p.undo_cursor = p.undo_count;
}

fn undoBegin(p: *State, node: i32, field: i32, source: i32) void {
    zeroStep(&p.pending);
    p.pending.node = node;
    p.pending.field = field;
    p.pending.source = source;
    p.pending.frame = p.frame;
    p.pending_active = 1;
}

fn undoSetVal(p: *State, which: i32, comp: i32, val_raw: i32) void {
    if (p.pending_active == 0) return;
    if (comp < 0 or comp >= 3) return;
    if (which == 0) p.pending.before[@intCast(comp)] = val_raw else p.pending.after[@intCast(comp)] = val_raw;
}

fn undoCommit(p: *State) void {
    if (p.pending_active == 0) return;
    p.pending_active = 0;
    undoPush(p, p.pending);
}

fn undoPop(p: *State, redo: bool) i32 {
    if (p.gizmo_drag != 0) return 0;
    var step: *const UndoStep = undefined;
    if (!redo) {
        if (p.undo_cursor <= 0) return 0;
        p.undo_cursor -= 1;
        step = &p.undo[@intCast(p.undo_cursor)];
        p.applied_vals = step.before;
        p.applied_name = step.before_name;
        p.applied_len = step.before_len;
    } else {
        if (p.undo_cursor >= p.undo_count) return 0;
        step = &p.undo[@intCast(p.undo_cursor)];
        p.undo_cursor += 1;
        p.applied_vals = step.after;
        p.applied_name = step.after_name;
        p.applied_len = step.after_len;
    }
    p.applied_node = step.node;
    p.applied_field = step.field;
    return 1;
}

fn camPos() [3]f32 {
    return .{
        @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_X))))) / 256.0,
        @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_Y))))) / 256.0,
        @as(f32, @floatFromInt(@as(i32, @bitCast(c.rd32(c.ADDR_CAM3_Z))))) / 256.0,
    };
}

/// Closed-form inverse of the pinhole view-projection matrix documented in
/// docs/EDITOR_GIZMO.md: ray origin = camera, direction = (u, v, 1).
fn screenRay(px: f32, py: f32, w: f32, h: f32) [3]f32 {
    const ut: f32 = 1.0;
    const vt: f32 = h / w;
    const du: f32 = 2.0 * ut / w;
    const dv: f32 = 2.0 * vt / h;
    return .{ -ut + du * (px + 0.5), vt - dv * (py + 0.5), 1.0 };
}

fn projectPoint(cam: [3]f32, p: [3]f32, w: f32, h: f32) ?[2]f32 {
    const dz = p[2] - cam[2];
    if (dz <= 0.0001) return null;
    const ut: f32 = 1.0;
    const vt: f32 = h / w;
    const du: f32 = 2.0 * ut / w;
    const dv: f32 = 2.0 * vt / h;
    const u = (p[0] - cam[0]) / dz;
    const v = (p[1] - cam[1]) / dz;
    return .{ (u + ut) / du - 0.5, (vt - v) / dv - 0.5 };
}

fn gizmoOrigin(p: *const State) [3]f32 {
    return .{ rawToF32(p.gizmo_node[0]), rawToF32(p.gizmo_node[1]), rawToF32(p.gizmo_node[2]) };
}

fn gizmoHandleCenter(p: *const State, axis: i32) [3]f32 {
    const o = gizmoOrigin(p);
    var ctr = o;
    if (axis >= 0 and axis < 3) ctr[@intCast(axis)] += GIZMO_LEN;
    return ctr;
}

fn gizmoPickAxis(p: *const State, px: f32, py: f32) i32 {
    if (p.gizmo_sel < 0) return -1;
    const wf: f32 = @floatFromInt(c.game_w);
    const hf: f32 = @floatFromInt(c.game_h);
    if (!(wf > 0.0 and hf > 0.0)) return -1;
    const cam = camPos();
    var best: i32 = -1;
    var best_d2: f32 = GIZMO_TOL_PX * GIZMO_TOL_PX;
    var a: i32 = 0;
    while (a < 3) : (a += 1) {
        const ctr = gizmoHandleCenter(p, a);
        const sp = projectPoint(cam, ctr, wf, hf) orelse continue;
        const dx = sp[0] - px;
        const dy = sp[1] - py;
        const d2 = dx * dx + dy * dy;
        if (d2 <= best_d2) {
            best_d2 = d2;
            best = a;
        }
    }
    return best;
}

fn rayPlaneParam(cam: [3]f32, dir: [3]f32, axis: i32, plane_n: i32, plane_c: f32) ?f32 {
    const dn = dir[@intCast(plane_n)];
    if (@abs(dn) < 0.000001) return null;
    const t = (plane_c - cam[@intCast(plane_n)]) / dn;
    if (t <= 0.0) return null;
    _ = axis;
    return t;
}

fn gizmoPointerDown(p: *State, px: f32, py: f32) i32 {
    if (p.gizmo_sel < 0 or p.gizmo_drag != 0) return -1;
    const axis = gizmoPickAxis(p, px, py);
    if (axis < 0) return -1;
    const wf: f32 = @floatFromInt(c.game_w);
    const hf: f32 = @floatFromInt(c.game_h);
    if (!(wf > 0.0 and hf > 0.0)) return -1;
    const cam = camPos();
    const dir = screenRay(px, py, wf, hf);
    const o = gizmoOrigin(p);
    var plane_n: i32 = 2;
    if (axis == 2) {
        plane_n = if (@abs(dir[0]) >= @abs(dir[1])) 0 else 1;
    }
    const plane_c = o[@intCast(plane_n)];
    const t = rayPlaneParam(cam, dir, axis, plane_n, plane_c) orelse return -1;
    const hit: [3]f32 = .{ cam[0] + t * dir[0], cam[1] + t * dir[1], cam[2] + t * dir[2] };
    const start_param = hit[@intCast(axis)];
    p.gizmo_axis = axis;
    p.gizmo_drag = 1;
    p.gizmo_released = 0;
    p.gizmo_before = p.gizmo_node;
    p.gizmo_after = p.gizmo_node;
    p.gizmo_unsnapped = p.gizmo_node;
    p.gizmo_plane_n = plane_n;
    p.gizmo_plane_c = plane_c;
    p.gizmo_start_param = start_param;
    return axis;
}

fn gizmoPointerMove(p: *State, px: f32, py: f32) i32 {
    if (p.gizmo_drag == 0 or p.gizmo_released != 0) return 0;
    const wf: f32 = @floatFromInt(c.game_w);
    const hf: f32 = @floatFromInt(c.game_h);
    if (!(wf > 0.0 and hf > 0.0)) return 0;
    const cam = camPos();
    const dir = screenRay(px, py, wf, hf);
    const t = rayPlaneParam(cam, dir, p.gizmo_axis, p.gizmo_plane_n, p.gizmo_plane_c) orelse return 0;
    const hit = [3]f32{ cam[0] + t * dir[0], cam[1] + t * dir[1], cam[2] + t * dir[2] };
    const axis: usize = @intCast(p.gizmo_axis);
    const before_w = rawToF32(p.gizmo_before[axis]);
    const delta = hit[axis] - p.gizmo_start_param;
    const cand = before_w + delta;
    p.gizmo_unsnapped = p.gizmo_before;
    p.gizmo_unsnapped[axis] = rawFixed(cand);
    p.gizmo_after = p.gizmo_unsnapped;
    if (p.gizmo_snap != 0) p.gizmo_after[axis] = snapRaw(p.gizmo_unsnapped[axis]);
    return 1;
}

fn gizmoSetSnap(p: *State, on: i32) void {
    p.gizmo_snap = if (on != 0) 1 else 0;
    if (p.gizmo_drag != 0 and p.gizmo_axis >= 0 and p.gizmo_axis < 3) {
        const axis: usize = @intCast(p.gizmo_axis);
        p.gizmo_after = p.gizmo_unsnapped;
        if (p.gizmo_snap != 0) p.gizmo_after[axis] = snapRaw(p.gizmo_unsnapped[axis]);
    }
}

fn gizmoFinish(p: *State) i32 {
    if (p.gizmo_drag == 0 or p.gizmo_released == 0) return 0;
    var step: UndoStep = undefined;
    zeroStep(&step);
    step.node = p.gizmo_sel;
    step.field = 1;
    step.source = 1;
    step.before = p.gizmo_before;
    step.after = p.gizmo_after;
    undoPush(p, step);
    p.gizmo_drag = 0;
    p.gizmo_released = 0;
    p.gizmo_axis = -1;
    return 1;
}

pub fn exec(sel: u8, args: []const i32) i32 {
    @setFloatMode(.strict);
    const p = st() orelse return 0;
    switch (sel) {
        66 => { // set_text(id, str_id, multiline)
            setText(ai(args[0]), ai(args[1]), ai(args[2]));
            return 0;
        },
        67 => { // text_char(id, ch)
            textChar(ai(args[0]), ai(args[1]));
            return 0;
        },
        68 => { // text_key(id, code)
            textKey(ai(args[0]), ai(args[1]));
            return 0;
        },
        69 => { // text_shift(id, down)
            textShift(ai(args[0]), ai(args[1]));
            return 0;
        },
        70 => { // text_len(id)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return @intCast(strLen(q.str_id));
        },
        71 => { // text_char_at(id, idx)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            const idx = ai(args[1]);
            if (q.kind != K_TEXT or idx < 0 or idx >= @as(i32, @intCast(strLen(q.str_id)))) return 0;
            return @intCast(strByte(q.str_id, @intCast(idx)));
        },
        72 => { // text_caret(id)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return q.caret;
        },
        73 => { // text_sel(id)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            const sb = selectionBounds(q);
            return if (sb.ok) @intCast(sb.hi - sb.lo) else 0;
        },
        74 => { // text_submitted(id)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return if (q.submitted != 0) 1 else 0;
        },
        75 => { // set_rich(id, str_id)
            setRich(ai(args[0]), ai(args[1]));
            return 0;
        },
        76 => { // set_select(id, str_id, selected)
            setSelect(ai(args[0]), ai(args[1]), ai(args[2]));
            return 0;
        },
        77 => { // set_slider(id, value, step)
            setSlider(ai(args[0]), af(args[1]), af(args[2]));
            return 0;
        },
        78 => { // set_tabs(id, str_id, active)
            setTabs(ai(args[0]), ai(args[1]), ai(args[2]));
            return 0;
        },
        79 => { // set_scroll(id, content_h, scrollbar)
            setScroll(ai(args[0]), af(args[1]), ai(args[2]));
            return 0;
        },
        80 => { // scroll_to(id, y)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            if (q.kind == K_SCROLL) setScrollRaw(q, af(args[1]), true);
            return 0;
        },
        81 => { // scroll_by(id, dy)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            if (q.kind == K_SCROLL) setScrollRaw(q, q.scroll + af(args[1]), true);
            return 0;
        },
        82 => { // pointer(x, y, down)
            pointer(af(args[0]), af(args[1]), ai(args[2]));
            return 0;
        },
        83 => { // wheel(dy)
            wheel(af(args[0]));
            return 0;
        },
        84 => { // nav(dir)
            nav(ai(args[0]));
            return 0;
        },
        85 => { // nav_stick(x, y)
            navStick(af(args[0]), af(args[1]));
            return 0;
        },
        86 => { // accept()
            accept();
            return 0;
        },
        87 => { // tab_step(id, delta)
            tabStep(ai(args[0]), ai(args[1]));
            return 0;
        },
        88 => { // focus_set(id)
            focusSet(ai(args[0]));
            return 0;
        },
        89 => { // draw()
            drawAll(p);
            return 0;
        },
        90 => { // focus()
            return ensureFocus(p);
        },
        91 => { // rect(id, comp) -> f32 bits
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            const comp = ai(args[1]);
            const v: f32 = switch (comp) {
                0 => q.x,
                1 => q.y,
                2 => q.w,
                else => q.h,
            };
            return @bitCast(v);
        },
        92 => { // scroll_of(id) -> f32 bits
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return @bitCast(q.scroll);
        },
        93 => { // scroll_max(id) -> f32 bits
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return @bitCast(scrollMax(q));
        },
        94 => { // slider_value(id) -> f32 bits
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return @bitCast(q.value);
        },
        95 => { // select_index(id)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return q.selected;
        },
        96 => { // select_open(id)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return if (q.open != 0) 1 else 0;
        },
        97 => { // tab_index(id)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return q.tab;
        },
        98 => { // tree_index(id)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            return q.selected;
        },
        99 => { // tree_step(id, delta)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            if (q.kind != K_TREE or q.item_count <= 0) return -1;
            const delta = ai(args[1]);
            var tsel = if (q.selected < 0) (if (delta < 0) q.item_count - 1 else 0) else q.selected + delta;
            tsel = clampi(tsel, 0, q.item_count - 1);
            if (tsel != q.selected) {
                q.selected = tsel;
                q.changed = 1;
            }
            return q.selected;
        },
        100 => { // set_tree(id, str_id, selected)
            setTree(ai(args[0]), ai(args[1]), ai(args[2]));
            return 0;
        },
        101 => { // tree_changed(id) (latch clears on read)
            const q = ctrlAt(p, ai(args[0])) orelse return 0;
            const v: i32 = if (q.changed != 0) 1 else 0;
            q.changed = 0;
            return v;
        },
        102 => { // editor_dirty()
            return if (p.editor_dirty != 0) @as(i32, 1) else @as(i32, 0);
        },
        103 => { // editor_set_dirty(v)
            p.editor_dirty = if (ai(args[0]) != 0) 1 else 0;
            return 0;
        },
        104 => { // parse_fixed(str_id, comp) -> f32 bits
            const raw = parseComponent(ai(args[0]), ai(args[1]), true);
            const v: f32 = @as(f32, @floatFromInt(raw)) / 256.0;
            return @bitCast(v);
        },
        105 => { // parse_int(str_id, comp) -> int
            return parseComponent(ai(args[0]), ai(args[1]), false);
        },
        106 => { // copy_str(dst, src)
            strings.copyRow(ai(args[0]), ai(args[1]));
            return 0;
        },
        107 => { // append_str(dst, src)
            strings.appendRow(ai(args[0]), ai(args[1]));
            return 0;
        },
        108 => { // append_int(str_id, v)
            strings.appendInt(ai(args[0]), ai(args[1]));
            return 0;
        },
        109 => { // append_fixed(str_id, value f32)
            const v = af(args[1]);
            const raw: i32 = @intFromFloat(clampf(@round(v * 256.0), -2147483648.0, 2147483647.0));
            strings.appendFixed(ai(args[0]), raw);
            return 0;
        },
        110 => { // export_begin()
            p.export_len = 0;
            return 0;
        },
        111 => { // export_str(str_id)
            exportAppendStr(p, ai(args[0]));
            return 0;
        },
        112 => { // export_int(v)
            exportAppendInt(p, ai(args[0]));
            return 0;
        },
        113 => { // export_fixed(value f32)
            exportAppendFixedF32(p, af(args[0]));
            return 0;
        },
        114 => { // editor_save_done()
            p.editor_dirty = 0;
            p.save_seq +%= 1;
            return 0;
        },
        115 => { // editor_save_seq()
            return p.save_seq;
        },
        116 => { // editor_export_len()
            return p.export_len;
        },
        117 => { // export_nl()
            exportAppendByte(p, '\n');
            return 0;
        },
        118 => { // str_eq(a, b)
            return if (strEqual(ai(args[0]), ai(args[1]))) @as(i32, 1) else @as(i32, 0);
        },
        119 => { // str_append_char(str_id, ch)
            const ch: u8 = @intCast(@as(u32, @bitCast(ai(args[1]))) & 0xff);
            const row_id = ai(args[0]);
            const n: i32 = @intCast(strLen(row_id));
            // appendRaw helper is private in strings; reuse putInt? add via insertChar at end.
            strings.insertChar(row_id, n, ch);
            return 0;
        },
        120 => { // export_hex2(v)
            exportAppendHex2(p, ai(args[0]));
            return 0;
        },
        121 => { // str_append_hex2(str_id, v)
            const sid = ai(args[0]);
            const v: u32 = @intCast(@as(u32, @bitCast(ai(args[1]))) & 0xff);
            const digits = "0123456789ABCDEF";
            const n: i32 = @intCast(strLen(sid));
            strings.insertChar(sid, n, digits[(v >> 4) & 0xf]);
            strings.insertChar(sid, n + 1, digits[v & 0xf]);
            return 0;
        },
        122 => { // gizmo_set_node(sel, x, y, z)
            const sel_i = ai(args[0]);
            p.gizmo_sel = if (sel_i >= 0) sel_i else -1;
            if (p.gizmo_drag == 0) {
                p.gizmo_node[0] = rawFixed(af(args[1]));
                p.gizmo_node[1] = rawFixed(af(args[2]));
                p.gizmo_node[2] = rawFixed(af(args[3]));
            }
            return 0;
        },
        123 => return @bitCast(rawToF32(p.gizmo_after[0])),
        124 => return @bitCast(rawToF32(p.gizmo_after[1])),
        125 => return @bitCast(rawToF32(p.gizmo_after[2])),
        126 => return if (p.gizmo_drag != 0) @as(i32, 1) else @as(i32, 0),
        127 => return if (p.gizmo_released != 0) @as(i32, 1) else @as(i32, 0),
        128 => return gizmoFinish(p),
        129 => { // gizmo_set_snap(on)
            gizmoSetSnap(p, ai(args[0]));
            return 0;
        },
        130 => { // undo_begin(node, field, source)
            undoBegin(p, ai(args[0]), ai(args[1]), ai(args[2]));
            return 0;
        },
        131 => { // undo_before(comp, value)
            const comp = ai(args[0]);
            const f = p.pending.field;
            const val = if (f == 1 or f == 3 or f == 6) rawFixed(af(args[1])) else rawInt(af(args[1]));
            undoSetVal(p, 0, comp, val);
            return 0;
        },
        132 => { // undo_after(comp, value)
            const comp = ai(args[0]);
            const f = p.pending.field;
            const val = if (f == 1 or f == 3 or f == 6) rawFixed(af(args[1])) else rawInt(af(args[1]));
            undoSetVal(p, 1, comp, val);
            return 0;
        },
        133 => { // undo_name_before(str_id)
            if (p.pending_active != 0) copyNameToStep(&p.pending.before_name, &p.pending.before_len, ai(args[0]));
            return 0;
        },
        134 => { // undo_name_after(str_id)
            if (p.pending_active != 0) copyNameToStep(&p.pending.after_name, &p.pending.after_len, ai(args[0]));
            return 0;
        },
        135 => { // undo_commit()
            undoCommit(p);
            return 0;
        },
        136 => return undoPop(p, false),
        137 => return undoPop(p, true),
        138 => return p.applied_node,
        139 => return p.applied_field,
        140 => { // applied_fixed(comp)
            const comp = ai(args[0]);
            if (comp < 0 or comp >= 3) return 0;
            return @bitCast(rawToF32(p.applied_vals[@intCast(comp)]));
        },
        141 => { // applied_int(comp)
            const comp = ai(args[0]);
            if (comp < 0 or comp >= 3) return 0;
            return p.applied_vals[@intCast(comp)];
        },
        142 => { // applied_copy_name(str_id)
            const dst = ai(args[0]);
            strings.clear(dst);
            const n = @min(p.applied_len, @as(i32, @intCast(UNDO_NAME_MAX)));
            var i: i32 = 0;
            while (i < n) : (i += 1) strings.insertChar(dst, i, p.applied_name[@intCast(i)]);
            return 0;
        },
        143 => { // applied_clear()
            p.applied_node = -1;
            p.applied_field = -1;
            p.applied_len = 0;
            return 0;
        },
        144 => return if (timeline.togglePaused()) @as(i32, 1) else @as(i32, 0),
        145 => { // tt_step()
            timeline.requestStep();
            return 0;
        },
        146 => { // tt_scrub(delta)
            timeline.requestScrubDelta(ai(args[0]));
            return 0;
        },
        147 => { // tt_overlay(mode) -1 toggle, 0 off, 1 on
            const mode = ai(args[0]);
            if (mode < 0) {
                _ = timeline.toggleOverlay();
            } else {
                timeline.setOverlay(mode != 0);
            }
            return if (timeline.overlayOn()) @as(i32, 1) else @as(i32, 0);
        },
        148 => return if (timeline.overlayOn()) @as(i32, 1) else @as(i32, 0),
        149 => return if (timeline.isReadOnly()) @as(i32, 1) else @as(i32, 0),
        150 => return @intCast(timeline.live()),
        151 => return @intCast(timeline.view()),
        152 => return @intCast(timeline.depth()),
        153 => return if (timeline.isPaused()) @as(i32, 1) else @as(i32, 0),
        154 => { // fsm_set_counts(states, transitions)
            p.graph_state_count = clampi(ai(args[0]), 0, @as(i32, @intCast(MAX_GRAPH_NODES)));
            p.graph_trans_count = clampi(ai(args[1]), 0, @as(i32, @intCast(MAX_GRAPH_TRANS)));
            return 0;
        },
        155 => { // fsm_set_node(i, x, y)
            const i = ai(args[0]);
            if (i >= 0 and i < @as(i32, @intCast(MAX_GRAPH_NODES))) {
                p.graph_nodes_x[@intCast(i)] = af(args[1]);
                p.graph_nodes_y[@intCast(i)] = af(args[2]);
            }
            return 0;
        },
        156 => { // fsm_set_edge(t, from, to)
            const t = ai(args[0]);
            if (t >= 0 and t < @as(i32, @intCast(MAX_GRAPH_TRANS))) {
                p.graph_edges_from[@intCast(t)] = clampi(ai(args[1]), -1, @as(i32, @intCast(MAX_GRAPH_NODES)) - 1);
                p.graph_edges_to[@intCast(t)] = clampi(ai(args[2]), -1, @as(i32, @intCast(MAX_GRAPH_NODES)) - 1);
            }
            return 0;
        },
        157 => { // fsm_set_current(state)
            p.graph_current = ai(args[0]);
            return 0;
        },
        158 => return p.graph_sel_kind,
        159 => return p.graph_sel_idx,
        160 => return p.graph_dirty,
        161 => { // fsm_clear_dirty()
            p.graph_dirty = 0;
            return 0;
        },
        162 => { // fsm_pan(dx, dy)
            p.graph_pan_x += af(args[0]);
            p.graph_pan_y += af(args[1]);
            return 0;
        },
        163 => { // fsm_set_dirty(v)
            p.graph_dirty = if (ai(args[0]) != 0) 1 else 0;
            return 0;
        },
        164 => { // fsm_sel_changed() (latch clears on read)
            const v = if (p.graph_sel_changed != 0) @as(i32, 1) else @as(i32, 0);
            p.graph_sel_changed = 0;
            return v;
        },
        165 => { // anim_set_info(tracks, keys, duration)
            p.anim_track_count = clampi(ai(args[0]), 0, @as(i32, @intCast(MAX_ANIM_TRACKS)));
            p.anim_key_count = clampi(ai(args[1]), 0, @as(i32, @intCast(MAX_ANIM_KEYS)));
            p.anim_duration = @max(1, ai(args[2]));
            return 0;
        },
        166 => { // anim_set_track(t, start, len)
            const t = ai(args[0]);
            if (t >= 0 and t < @as(i32, @intCast(MAX_ANIM_TRACKS))) {
                p.anim_track_start[@intCast(t)] = clampi(ai(args[1]), 0, @as(i32, @intCast(MAX_ANIM_KEYS)));
                p.anim_track_len[@intCast(t)] = clampi(ai(args[2]), 0, @as(i32, @intCast(MAX_ANIM_KEYS)));
            }
            return 0;
        },
        167 => { // anim_set_kf(i, tick, value f32 -> fixed raw)
            const i = ai(args[0]);
            if (i >= 0 and i < @as(i32, @intCast(MAX_ANIM_KEYS))) {
                p.anim_kf_tick[@intCast(i)] = ai(args[1]);
                p.anim_kf_val[@intCast(i)] = rawFixed(af(args[2]));
            }
            return 0;
        },
        168 => { // anim_set_playhead(tick)
            p.anim_playhead = @max(0, ai(args[0]));
            return 0;
        },
        169 => return p.anim_sel_kind,
        170 => return p.anim_sel_idx,
        171 => { // anim_sel_changed() (latch clears on read)
            const v = if (p.anim_sel_changed != 0) @as(i32, 1) else @as(i32, 0);
            p.anim_sel_changed = 0;
            return v;
        },
        172 => return p.anim_dirty,
        173 => { // anim_clear_dirty()
            p.anim_dirty = 0;
            return 0;
        },
        174 => return if (p.anim_drag_active != 0) @as(i32, 1) else @as(i32, 0),
        175 => return p.anim_drag_idx,
        176 => return p.anim_drag_tick,
        177 => { // anim_drag_finished() (latch clears on read)
            const v = if (p.anim_drag_finished != 0) @as(i32, 1) else @as(i32, 0);
            p.anim_drag_finished = 0;
            return v;
        },
        178 => { // anim_kf_tick(i)
            const i = ai(args[0]);
            if (i < 0 or i >= p.anim_key_count or i >= @as(i32, @intCast(MAX_ANIM_KEYS))) return 0;
            return p.anim_kf_tick[@intCast(i)];
        },
        179 => { // anim_kf_value(i) -> f32 bits
            const i = ai(args[0]);
            if (i < 0 or i >= p.anim_key_count or i >= @as(i32, @intCast(MAX_ANIM_KEYS))) return 0;
            return @bitCast(rawToF32(p.anim_kf_val[@intCast(i)]));
        },
        180 => return p.anim_key_count,
        181 => return p.anim_playhead,
        else => return 0,
    }
}

// ---------------------------------------------------------------------------
// Read-only probe dump (runner --probe)
// ---------------------------------------------------------------------------
fn dumpStr(id: i32, dst: []u8) []const u8 {
    const n = copyStr(id, dst);
    return dst[0..n];
}

pub fn dump() void {
    const p = statePtr() orelse return;
    if (p.magic != MAGIC or p.frame == 0) return;
    const fid = p.focus;
    var ring_id: i32 = -1;
    if (fid >= 0 and fid < @as(i32, @intCast(MAX_CTRL))) {
        const q = &p.ctrls[@intCast(fid)];
        if (isFocusable(q.kind)) ring_id = fid;
    }
    std.debug.print("ui: frame={d} focus={d} ring={d} pointer=({d:.2},{d:.2},{d}) hover={d}\n", .{
        p.frame, p.focus, ring_id, p.pointer_x, p.pointer_y, p.pointer_down, p.hover,
    });
    var id: usize = 0;
    var buf: [64]u8 = undefined;
    while (id < MAX_CTRL) : (id += 1) {
        const q = &p.ctrls[id];
        if (q.kind == K_NONE) continue;
        const name: []const u8 = switch (q.kind) {
            K_SCROLL => "scroll",
            K_TEXT => "text",
            K_RICH => "rich",
            K_SELECT => "select",
            K_SLIDER => "slider",
            K_TABS => "tabs",
            else => "?",
        };
        switch (q.kind) {
            K_SCROLL => std.debug.print(
                "ui: id={d} kind={d} name={s} rect=({d:.2},{d:.2},{d:.2},{d:.2}) scroll={d:.4} max={d:.4} content={d:.2} scrollbar={d}\n",
                .{ id, q.kind, name, q.x, q.y, q.w, q.h, q.scroll, scrollMax(q), q.content_h, q.scrollbar },
            ),
            K_TEXT => {
                const s = dumpStr(q.str_id, &buf);
                const sel = selectionBounds(q);
                const slen: i32 = if (sel.ok) @intCast(sel.hi - sel.lo) else 0;
                std.debug.print(
                    "ui: id={d} kind={d} name={s} rect=({d:.2},{d:.2},{d:.2},{d:.2}) text={s} len={d} caret={d} sel={d} submitted={d} multiline={d}\n",
                    .{ id, q.kind, name, q.x, q.y, q.w, q.h, s, strLen(q.str_id), q.caret, slen, q.submitted, q.multiline },
                );
            },
            K_RICH => {
                const s = dumpStr(q.str_id, &buf);
                std.debug.print(
                    "ui: id={d} kind={d} name={s} rect=({d:.2},{d:.2},{d:.2},{d:.2}) text={s}\n",
                    .{ id, q.kind, name, q.x, q.y, q.w, q.h, s },
                );
            },
            K_SELECT => {
                const s = dumpStr(q.str_id, &buf);
                std.debug.print(
                    "ui: id={d} kind={d} name={s} rect=({d:.2},{d:.2},{d:.2},{d:.2}) open={d} selected={d} items={d} raw={s}\n",
                    .{ id, q.kind, name, q.x, q.y, q.w, q.h, q.open, q.selected, q.item_count, s },
                );
            },
            K_SLIDER => std.debug.print(
                "ui: id={d} kind={d} name={s} rect=({d:.2},{d:.2},{d:.2},{d:.2}) value={d:.6} step={d:.6}\n",
                .{ id, q.kind, name, q.x, q.y, q.w, q.h, q.value, q.step },
            ),
            K_TABS => {
                const page = dumpStr(q.str_id, &buf);
                _ = page;
                var pb: [32]u8 = undefined;
                const pn = pageCopy(q.str_id, q.tab, &pb);
                std.debug.print(
                    "ui: id={d} kind={d} name={s} rect=({d:.2},{d:.2},{d:.2},{d:.2}) tab={d} pages={d} page={s}\n",
                    .{ id, q.kind, name, q.x, q.y, q.w, q.h, q.tab, q.tab_count, pb[0..pn] },
                );
            },
            else => {},
        }
    }
}

// ---------------------------------------------------------------------------
// Slice 3a: host bridge exports (web/Wasm + Node synthetic-event gate)
// ---------------------------------------------------------------------------
// These wrappers expose the same control state as dom_ui_* without needing
// the VM (the web host calls them through wasm.zig exports). They keep all
// state in the OutArena `.ui` plane and never touch c.mem.

pub fn hostPointer(x: f32, y: f32, down: i32) void {
    pointer(x, y, down);
}

pub fn hostWheel(delta: f32) void {
    wheel(delta);
}

pub fn hostHit(x: f32, y: f32) i32 {
    const p = st() orelse return -1;
    return hitTest(p, x, y);
}

pub fn hostFocus() i32 {
    const p = st() orelse return -1;
    return ensureFocus(p);
}

pub fn hostKind(id: i32) i32 {
    const p = st() orelse return 0;
    const q = ctrlAt(p, id) orelse return 0;
    return q.kind;
}

pub fn hostFocusKind() i32 {
    const p = st() orelse return 0;
    const id = ensureFocus(p);
    if (id < 0) return 0;
    return p.ctrls[@intCast(id)].kind;
}

pub fn hostFocusIsText() i32 {
    return if (hostFocusKind() == K_TEXT) 1 else 0;
}

pub fn hostTextChar(id: i32, ch: i32) void {
    textChar(id, ch);
}

pub fn hostTextKey(id: i32, code: i32) void {
    textKey(id, code);
}

pub fn hostTextShift(id: i32, down: i32) void {
    textShift(id, down);
}

pub fn hostScroll(id: i32) f32 {
    const p = st() orelse return 0.0;
    const q = ctrlAt(p, id) orelse return 0.0;
    return q.scroll;
}

pub fn hostScrollMax(id: i32) f32 {
    const p = st() orelse return 0.0;
    const q = ctrlAt(p, id) orelse return 0.0;
    return scrollMax(q);
}

pub fn hostSlider(id: i32) f32 {
    const p = st() orelse return 0.0;
    const q = ctrlAt(p, id) orelse return 0.0;
    return q.value;
}

pub fn hostSelectIndex(id: i32) i32 {
    const p = st() orelse return 0;
    const q = ctrlAt(p, id) orelse return 0;
    return q.selected;
}

pub fn hostSelectOpen(id: i32) i32 {
    const p = st() orelse return 0;
    const q = ctrlAt(p, id) orelse return 0;
    return if (q.open != 0) 1 else 0;
}

pub fn hostTabIndex(id: i32) i32 {
    const p = st() orelse return 0;
    const q = ctrlAt(p, id) orelse return 0;
    return q.tab;
}

pub fn hostTextLen(id: i32) i32 {
    const p = st() orelse return 0;
    const q = ctrlAt(p, id) orelse return 0;
    if (q.kind != K_TEXT) return 0;
    return @intCast(strLen(q.str_id));
}

pub fn hostTextCharAt(id: i32, pos: i32) i32 {
    const p = st() orelse return 0;
    const q = ctrlAt(p, id) orelse return 0;
    if (q.kind != K_TEXT) return 0;
    const n = strLen(q.str_id);
    if (pos < 0 or @as(usize, @intCast(pos)) >= n) return 0;
    return @intCast(strByte(q.str_id, @intCast(pos)));
}

pub fn hostTextSubmitted(id: i32) i32 {
    const p = st() orelse return 0;
    const q = ctrlAt(p, id) orelse return 0;
    return if (q.submitted != 0) 1 else 0;
}

pub fn hostTreeIndex(id: i32) i32 {
    const p = st() orelse return -1;
    const q = ctrlAt(p, id) orelse return -1;
    return q.selected;
}

pub fn hostGizmoDown(x: f32, y: f32) i32 {
    const p = st() orelse return -1;
    return gizmoPointerDown(p, x, y);
}

pub fn hostGizmoMove(x: f32, y: f32) i32 {
    const p = st() orelse return 0;
    return gizmoPointerMove(p, x, y);
}

pub fn hostGizmoUp() i32 {
    const p = st() orelse return 0;
    if (p.gizmo_drag == 0) return 0;
    p.gizmo_released = 1;
    return 1;
}

pub fn hostGizmoAxis() i32 {
    const p = st() orelse return -1;
    return p.gizmo_axis;
}

pub fn hostGizmoActive() i32 {
    const p = st() orelse return 0;
    return if (p.gizmo_drag != 0) 1 else 0;
}

pub fn hostGizmoOrigin(comp: i32) f32 {
    const p = st() orelse return 0.0;
    if (comp < 0 or comp >= 3) return 0.0;
    return rawToF32(p.gizmo_node[@intCast(comp)]);
}

pub fn hostUndoSteps() i32 {
    const p = st() orelse return 0;
    return p.undo_count;
}

pub fn hostUndoCursor() i32 {
    const p = st() orelse return 0;
    return p.undo_cursor;
}

pub fn editorExportLen() i32 {
    const p = st() orelse return 0;
    if (p.editor_dirty == 0 and p.export_len == 0) return 0;
    return p.export_len;
}

pub fn editorExportPtr() ?[*]const u8 {
    const p = st() orelse return null;
    return p.export_buf[0..];
}

pub fn hostFsmPan(dx: f32, dy: f32) void {
    const p = st() orelse return;
    p.graph_pan_x += dx;
    p.graph_pan_y += dy;
}

pub fn hostFsmSelKind() i32 {
    const p = st() orelse return 0;
    return p.graph_sel_kind;
}

pub fn hostFsmSelIndex() i32 {
    const p = st() orelse return -1;
    return p.graph_sel_idx;
}

pub fn hostFsmDirty() i32 {
    const p = st() orelse return 0;
    return p.graph_dirty;
}

pub fn hostFsmSetNode(i: i32, x: f32, y: f32) void {
    const p = st() orelse return;
    if (i < 0 or i >= @as(i32, @intCast(MAX_GRAPH_NODES))) return;
    p.graph_nodes_x[@intCast(i)] = x;
    p.graph_nodes_y[@intCast(i)] = y;
}

pub fn hostFsmNodeX(i: i32) f32 {
    const p = st() orelse return 0.0;
    if (i < 0 or i >= p.graph_state_count or i >= @as(i32, @intCast(MAX_GRAPH_NODES))) return 0.0;
    return p.graph_nodes_x[@intCast(i)] + p.graph_pan_x;
}

pub fn hostFsmNodeY(i: i32) f32 {
    const p = st() orelse return 0.0;
    if (i < 0 or i >= p.graph_state_count or i >= @as(i32, @intCast(MAX_GRAPH_NODES))) return 0.0;
    return p.graph_nodes_y[@intCast(i)] + p.graph_pan_y;
}

pub fn hostAnimSelKind() i32 {
    const p = st() orelse return 0;
    return p.anim_sel_kind;
}

pub fn hostAnimSelIndex() i32 {
    const p = st() orelse return -1;
    return p.anim_sel_idx;
}

pub fn hostAnimDirty() i32 {
    const p = st() orelse return 0;
    return p.anim_dirty;
}

pub fn hostAnimTrackCount() i32 {
    const p = st() orelse return 0;
    return p.anim_track_count;
}

pub fn hostAnimKeyCount() i32 {
    const p = st() orelse return 0;
    return p.anim_key_count;
}

pub fn hostAnimDuration() i32 {
    const p = st() orelse return 1;
    return p.anim_duration;
}

pub fn hostAnimPlayhead() i32 {
    const p = st() orelse return 0;
    return p.anim_playhead;
}

pub fn hostAnimSetPlayhead(tick: i32) void {
    const p = st() orelse return;
    p.anim_playhead = @max(0, tick);
}

pub fn hostAnimKfTick(i: i32) i32 {
    const p = st() orelse return 0;
    if (i < 0 or i >= p.anim_key_count or i >= @as(i32, @intCast(MAX_ANIM_KEYS))) return 0;
    return p.anim_kf_tick[@intCast(i)];
}

pub fn hostAnimKfValue(i: i32) f32 {
    const p = st() orelse return 0.0;
    if (i < 0 or i >= p.anim_key_count or i >= @as(i32, @intCast(MAX_ANIM_KEYS))) return 0.0;
    return rawToF32(p.anim_kf_val[@intCast(i)]);
}

pub fn hostAnimDragActive() i32 {
    const p = st() orelse return 0;
    return if (p.anim_drag_active != 0) 1 else 0;
}

/// Pack the last drawn 64x48 f32 RGB frame into RGBA8 for a browser canvas.
/// Returns false until dom_ui_draw has produced at least one frame.
pub fn packRgba(dst: []u8) bool {
    @setFloatMode(.strict);
    const p = statePtr() orelse return false;
    if (p.magic != MAGIC or p.frame == 0) return false;
    if (dst.len < @as(usize, W) * H * 4) return false;
    var i: usize = 0;
    const npix: usize = @as(usize, W) * H;
    while (i < npix) : (i += 1) {
        var ch: usize = 0;
        while (ch < 3) : (ch += 1) {
            const v = clampf(p.fb[i * 3 + ch], 0.0, 1.0);
            dst[i * 4 + ch] = @intFromFloat(@round(v * 255.0));
        }
        dst[i * 4 + 3] = 255;
    }
    return true;
}

/// PPM bytes for the last drawn UI frame (runner --ppm).
pub fn framePpm(arena: std.mem.Allocator) ![]u8 {
    const p = statePtr() orelse return error.OutOfMemory;
    if (p.magic != MAGIC or p.frame == 0) return error.OutOfMemory;
    const npix: usize = @as(usize, W) * H;
    const rgb = try arena.alloc(u8, npix * 3);
    var i: usize = 0;
    while (i < npix) : (i += 1) {
        var ch: usize = 0;
        while (ch < 3) : (ch += 1) {
            const v = clampf(p.fb[i * 3 + ch], 0.0, 1.0);
            rgb[i * 3 + ch] = @intFromFloat(@round(v * 255.0));
        }
    }
    const hdr = try std.fmt.allocPrint(arena, "P6\n{d} {d}\n255\n", .{ W, H });
    return std.mem.concat(arena, u8, &.{ hdr, rgb });
}
