//! v93 slice 8 — AUDIO v2: a ONE-WAY queue from the game to the mixer.
//!
//! The game PUSHES an sfx request and returns at once; the mixer PULLS when
//! its next block is due. There is no wait, no lock and no allocation on
//! either side: the queue is a fixed ring of `CAP` slots in static memory
//! (outside c.mem, so it is never hashed and never snapshotted).
//!
//! FULL QUEUE: the OLDEST event is DROPPED and `dropped` counts it. That is
//! the contract: a slow mixer loses old sounds, never new ones, and the game
//! never stalls.
//!
//! OLD PATH: `audio.triggerSfx` is untouched. A cart that never turns the v2
//! path on goes through it exactly as before; the queue stays empty.

pub const CAP: u32 = 64;

pub const Event = struct {
    prog: u32 = 0,
    vol: u32 = 0,
};

var ring: [CAP]Event = [_]Event{.{}} ** CAP;
var head: u32 = 0; // next read
var count: u32 = 0;

/// Total events accepted (pushed).
pub var pushed: u64 = 0;
/// Total events dropped because the queue was full.
pub var dropped: u64 = 0;
/// Total events the mixer took out.
pub var pulled: u64 = 0;
/// High-water mark of `count`.
pub var peak: u32 = 0;

/// The new path is OFF until a host turns it on (`runner --audio-v2`), so
/// every existing cart keeps the old immediate path.
pub var enabled: bool = false;

pub fn reset() void {
    head = 0;
    count = 0;
    pushed = 0;
    dropped = 0;
    pulled = 0;
    peak = 0;
}

pub fn depth() u32 {
    return count;
}

/// Push one sfx request. Never blocks and never allocates. When the ring is
/// full, the OLDEST event is overwritten (dropped) and counted.
pub fn push(prog: u32, vol: u32) void {
    pushed +%= 1;
    if (count == CAP) {
        // full: advance the read cursor, dropping the oldest event
        head = (head + 1) % CAP;
        count -= 1;
        dropped +%= 1;
    }
    const idx = (head + count) % CAP;
    ring[idx] = .{ .prog = prog, .vol = vol };
    count += 1;
    if (count > peak) peak = count;
}

/// Mixer side: take the oldest event, or null when the queue is empty.
pub fn pull() ?Event {
    if (count == 0) return null;
    const e = ring[head];
    head = (head + 1) % CAP;
    count -= 1;
    pulled +%= 1;
    return e;
}

/// Peek the oldest event without taking it (diagnostics/tests).
pub fn peekOldest() ?Event {
    if (count == 0) return null;
    return ring[head];
}

/// Peek the newest event without taking it.
pub fn peekNewest() ?Event {
    if (count == 0) return null;
    return ring[(head + count - 1) % CAP];
}
