//! Fuzz target for the startup allocator (`cc.StartupAllocator`).
//!
//! Each run makes a fresh allocator with a small budget drawn from the seed, over a child
//! allocator written here. The child keeps one fixed slot per live block, refuses on
//! request, and sometimes moves a block on remap. It checks that every call it gets names a
//! block it handed out, with that block's length and alignment.
//!
//! The run takes a bounded number of steps. Each one is an alloc, resize, remap or free of
//! a live block picked at random. Lengths are drawn so that many land exactly at, one byte
//! under or one byte over the room left. Some are so large that adding them to the live
//! bytes would overflow. A model with a fixed array of live blocks predicts every answer
//! with its own arithmetic (an overflow-checked sum, not the allocator's room-left
//! subtraction):
//!
//!   - A request that doesn't fit is refused, changes nothing, and never reaches the child.
//!   - A request that fits goes to the child exactly once. If the child refuses, nothing
//!     changes. If it agrees, the block takes the child's pointer and the live bytes move
//!     by exactly the difference in length.
//!   - After every step, the allocator's live bytes equal the model's and the child's, and
//!     every live block's length and alignment match the child's slot.
//!
//! Every run then ends startup and checks that allocation is no longer allowed. It begins
//! shutdown and frees every block back to zero. Many runs end startup with blocks still
//! live.
//!
//! An alloc, resize or remap after startup stops the process by design, so this target
//! never makes one. The startup trip cases in sim/ cover those stops.
//!
//! The run fails with `error.LimitMissed` unless each of these came up for every kind of
//! request: a grant, an exact fit beside another live block, a refusal one byte over and a
//! refusal of an overflowing length (both beside another live block), and a child
//! refusal. Also required: a shrink granted on resize and on remap, a remap that moved,
//! and an end of startup with blocks live. Every loop is bounded, and a failing seed
//! replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const StartupAllocator = cc.StartupAllocator;
const Alignment = std.mem.Alignment;

pub const Error = error{ Mismatch, LimitMissed };

/// Live blocks at once, and the child's room for each. A slot is larger than any budget, so
/// the child only refuses when told to.
const blocks_max: u32 = 8;
const slot_bytes: u32 = 4096;
const budget_max: u32 = 2048;
const steps_per_run_max: u32 = 48;
const steps_total_max: u32 = cc.constants.fuzz_iterations_max;
/// The child refuses one call in this many that reach it, and moves one remap in this many.
const child_refuse_every: u8 = 8;
const child_move_every: u8 = 3;
const kinds: u32 = 3;

comptime {
    assert(budget_max < slot_bytes);
    assert(budget_max <= cc.constants.memory_budget_bytes);
    assert(slot_bytes % 16 == 0); // Every slot keeps the largest alignment drawn.
}

/// A test stand-in for the process allocator: one fixed slot per live block. A call that
/// names no live block of ours, or the wrong length or alignment, sets `broken`, and the
/// step then fails. `calls` counts the calls that reach it; `refuse` fails the next one,
/// and `move` makes a remap move its block to a free slot.
const Child = struct {
    slots: [blocks_max][slot_bytes]u8 align(16),
    lens: [blocks_max]u32,
    alignments: [blocks_max]Alignment,
    bytes_live: u64,
    calls: u32,
    refuse: bool,
    move: bool,
    broken: bool,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn reset(self: *Child) void {
        self.lens = @splat(0);
        self.alignments = @splat(.@"1");
        self.bytes_live = 0;
        self.calls = 0;
        self.refuse = false;
        self.move = false;
        self.broken = false;
    }

    fn allocator(self: *Child) std.mem.Allocator {
        assert(self.bytes_live == 0);
        assert(self.calls == 0);
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn fromContext(context: *anyopaque) *Child {
        const self: *Child = @ptrCast(@alignCast(context));
        assert(self.bytes_live <= @as(u64, blocks_max) * slot_bytes);
        assert(self.calls < std.math.maxInt(u32));
        self.calls += 1;
        return self;
    }

    /// The slot that holds `memory`, if it is a live block of that length and alignment.
    fn slotOf(self: *Child, memory: []u8, alignment: Alignment) ?u32 {
        var index: u32 = 0;
        while (index < blocks_max) : (index += 1) {
            if (memory.ptr != &self.slots[index]) continue;
            if (self.lens[index] == 0 or self.lens[index] != memory.len) break;
            if (self.alignments[index] != alignment) break;
            return index;
        }
        self.broken = true;
        return null;
    }

    fn freeSlot(self: *const Child) ?u32 {
        var index: u32 = 0;
        while (index < blocks_max) : (index += 1) {
            if (self.lens[index] == 0) return index;
        }
        return null;
    }

    fn alloc(context: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        const self = fromContext(context);
        if (len == 0 or len > slot_bytes or alignment.toByteUnits() > 16) self.broken = true;
        if (self.broken or self.refuse) return null;
        const index = self.freeSlot() orelse {
            self.broken = true; // The model keeps fewer than blocks_max blocks live.
            return null;
        };
        self.lens[index] = @intCast(len);
        self.alignments[index] = alignment;
        self.bytes_live += len;
        return &self.slots[index];
    }

    /// Resizes `memory` to `new_len`, in place or, when `may_move` and `move` are set and a
    /// slot is free, by moving it. Returns the block's pointer, or null when refused.
    fn change(self: *Child, memory: []u8, alignment: Alignment, new_len: usize, may_move: bool) ?[*]u8 {
        const from = self.slotOf(memory, alignment) orelse return null;
        if (new_len == 0 or new_len > slot_bytes) self.broken = true;
        if (self.broken or self.refuse) return null;
        var to = from;
        if (may_move and self.move) {
            if (self.freeSlot()) |free_index| {
                to = free_index;
                const kept: usize = @min(memory.len, new_len);
                @memcpy(self.slots[to][0..kept], self.slots[from][0..kept]);
                self.lens[from] = 0;
            }
        }
        self.lens[to] = @intCast(new_len);
        self.alignments[to] = alignment;
        self.bytes_live = self.bytes_live - memory.len + new_len;
        return &self.slots[to];
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        _ = ret_addr;
        return fromContext(context).change(memory, alignment, new_len, false) != null;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = ret_addr;
        return fromContext(context).change(memory, alignment, new_len, true);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        _ = ret_addr;
        const self = fromContext(context);
        const index = self.slotOf(memory, alignment) orelse return;
        self.bytes_live -= memory.len;
        self.lens[index] = 0;
    }

    /// The slot index a pointer from this child names.
    fn indexOf(self: *const Child, ptr: [*]u8) u32 {
        const offset = @intFromPtr(ptr) - @intFromPtr(&self.slots[0]);
        assert(offset % slot_bytes == 0);
        assert(offset / slot_bytes < blocks_max);
        return @intCast(offset / slot_bytes);
    }
};

const Block = struct {
    ptr: [*]u8,
    len: u32,
    alignment: Alignment,
};

const Kind = enum(u8) { alloc, resize, remap };

/// How a length was drawn, against the room left for it.
const Draw = enum(u8) { exact, under, over, overflow, any };

const Drawn = struct { len: usize, draw: Draw };

/// Outcomes, per kind of request, so the run can show it reached each one. "Beside" means
/// another block was live, so the room left is less than the budget.
const Counts = struct {
    steps: u32 = 0,
    runs: u32 = 0,
    granted: [kinds]u32 = @splat(0),
    exact_beside: [kinds]u32 = @splat(0),
    over_beside: [kinds]u32 = @splat(0),
    overflow_beside: [kinds]u32 = @splat(0),
    child_refused: [kinds]u32 = @splat(0),
    shrunk: [kinds]u32 = @splat(0),
    moved: u32 = 0,
    frees: u32 = 0,
    finished_with_live: u32 = 0,
};

const Run = struct {
    random: std.Random,
    startup: *StartupAllocator,
    gpa: std.mem.Allocator,
    child: *Child,
    budget: u64,
    blocks: [blocks_max]?Block,
    /// The model's live bytes: the sum of the blocks' lengths.
    live: u64,
    counts: *Counts,
};

/// Draws a request's length against `room`, the bytes it may take: exactly the room, one
/// under, one over, a length near the top of usize that would overflow if added to the
/// live bytes, or any length up to a little past the largest budget. Never zero.
fn drawLength(random: std.Random, room: u64) Drawn {
    assert(room <= budget_max);
    const pick = random.uintLessThan(u8, 8);
    const result: Drawn = switch (pick) {
        0, 1 => if (room > 0) .{ .len = @intCast(room), .draw = .exact } else .{ .len = 1, .draw = .over },
        2 => if (room > 1) .{ .len = @intCast(room - 1), .draw = .under } else .{ .len = @intCast(room + 1), .draw = .over },
        3, 4 => .{ .len = @intCast(room + 1), .draw = .over },
        5 => .{ .len = std.math.maxInt(usize) - @as(usize, random.uintLessThan(u32, 16)), .draw = .overflow },
        else => .{ .len = 1 + random.uintLessThan(u32, budget_max + 8), .draw = .any },
    };
    assert(result.len > 0);
    assert(result.draw != .exact or result.len == room);
    return result;
}

fn liveBlocks(r: *const Run) u32 {
    var count: u32 = 0;
    for (r.blocks) |block| {
        if (block != null) count += 1;
    }
    assert(count <= blocks_max);
    assert((count == 0) == (r.live == 0));
    return count;
}

/// A live block picked at random; there must be one.
fn pickBlock(r: *Run) u32 {
    const live = liveBlocks(r);
    assert(live > 0);
    var skip = r.random.uintLessThan(u32, live);
    var index: u32 = 0;
    while (index < blocks_max) : (index += 1) {
        if (r.blocks[index] == null) continue;
        if (skip == 0) break;
        skip -= 1;
    }
    assert(index < blocks_max); // skip < live, so the loop stopped on a live block.
    assert(r.blocks[index] != null);
    return index;
}

/// The allocator, the model and the child agree on the live bytes and on every block.
fn checkBooks(r: *const Run) Error!void {
    assert(r.live <= r.budget);
    assert(r.startup.bytes_budget == r.budget);
    if (r.child.broken) return error.Mismatch;
    if (r.startup.bytes_live != r.live) return error.Mismatch;
    if (r.child.bytes_live != r.live) return error.Mismatch;
    var sum: u64 = 0;
    var held: u32 = 0;
    for (r.blocks) |maybe| {
        const block = maybe orelse continue;
        const slot = r.child.indexOf(block.ptr);
        if (r.child.lens[slot] != block.len) return error.Mismatch;
        if (r.child.alignments[slot] != block.alignment) return error.Mismatch;
        sum += block.len;
        held += 1;
    }
    var slots_used: u32 = 0;
    for (r.child.lens) |len| {
        if (len != 0) slots_used += 1;
    }
    if (sum != r.live or held != slots_used) return error.Mismatch;
}

/// One alloc, resize or remap at `index`, its answer checked against the model.
fn request(r: *Run, kind: Kind, index: u32) Error!void {
    assert(r.startup.allocationAllowed());
    assert((kind == .alloc) == (r.blocks[index] == null));
    const old: ?Block = r.blocks[index];
    const old_len: u64 = if (old) |block| block.len else 0;
    const kept = r.live - old_len;
    const drawn = drawLength(r.random, r.budget - kept);
    // The model's own test: the new total, summed with an overflow check, within the budget.
    const total = @addWithOverflow(kept, @as(u64, drawn.len));
    const fits = total[1] == 0 and total[0] <= r.budget;
    const refuse = r.random.uintLessThan(u8, child_refuse_every) == 0;
    r.child.refuse = refuse;
    r.child.move = r.random.uintLessThan(u8, child_move_every) == 0;
    const calls_before = r.child.calls;
    const alignment = if (old) |block| block.alignment else Alignment.fromByteUnits(@as(usize, 1) << r.random.uintLessThan(u3, 5));
    const new_ptr: ?[*]u8 = switch (kind) {
        .alloc => r.gpa.rawAlloc(drawn.len, alignment, 0),
        .resize => if (r.gpa.rawResize(old.?.ptr[0..old.?.len], alignment, drawn.len, 0)) old.?.ptr else null,
        .remap => r.gpa.rawRemap(old.?.ptr[0..old.?.len], alignment, drawn.len, 0),
    };
    r.child.refuse = false;
    r.child.move = false;
    // A request that doesn't fit never reaches the child; one that fits reaches it once.
    if (r.child.calls != calls_before + @intFromBool(fits)) return error.Mismatch;
    if ((new_ptr != null) != (fits and !refuse)) return error.Mismatch;
    record(r.counts, kind, drawn, .{ .fits = fits, .refuse = refuse, .beside = kept > 0, .old_len = old_len });
    if (new_ptr) |ptr| {
        if (kind == .remap and ptr != old.?.ptr) r.counts.moved += 1;
        r.blocks[index] = .{ .ptr = ptr, .len = @intCast(drawn.len), .alignment = alignment };
        r.live = kept + drawn.len;
    }
    try checkBooks(r);
}

const Outcome = struct { fits: bool, refuse: bool, beside: bool, old_len: u64 };

fn record(counts: *Counts, kind: Kind, drawn: Drawn, outcome: Outcome) void {
    const k = @backingInt(kind);
    assert(outcome.fits or drawn.draw != .exact); // Exactly the room always fits.
    assert(outcome.fits or drawn.draw != .under);
    if (!outcome.fits) {
        if (outcome.beside and drawn.draw == .over) counts.over_beside[k] += 1;
        if (outcome.beside and drawn.draw == .overflow) counts.overflow_beside[k] += 1;
    } else if (outcome.refuse) {
        counts.child_refused[k] += 1;
    } else {
        counts.granted[k] += 1;
        if (outcome.beside and drawn.draw == .exact) counts.exact_beside[k] += 1;
        if (drawn.len < outcome.old_len) counts.shrunk[k] += 1;
    }
}

fn freeBlock(r: *Run, index: u32) Error!void {
    assert(r.startup.phase != .running);
    const block = r.blocks[index].?;
    assert(r.live >= block.len);
    const calls_before = r.child.calls;
    r.gpa.rawFree(block.ptr[0..block.len], block.alignment, 0);
    if (r.child.calls != calls_before + 1) return error.Mismatch;
    r.blocks[index] = null;
    r.live -= block.len;
    r.counts.frees += 1;
    try checkBooks(r);
}

/// One step of startup: an alloc into a free place, or a resize, remap or free of a live
/// block.
fn step(r: *Run) Error!void {
    assert(r.startup.allocationAllowed());
    const live = liveBlocks(r);
    const pick = r.random.uintLessThan(u8, 4);
    if (live == 0 or (pick == 0 and live < blocks_max)) {
        var index: u32 = 0;
        while (index < blocks_max and r.blocks[index] != null) : (index += 1) {}
        assert(index < blocks_max); // live < blocks_max, so a place is free.
        return request(r, .alloc, index);
    }
    const index = pickBlock(r);
    switch (pick) {
        0, 1 => try request(r, .resize, index),
        2 => try request(r, .remap, index),
        else => try freeBlock(r, index),
    }
}

/// One allocator's life: `steps` steps of startup, the end of startup, then shutdown with
/// every block freed.
fn runOnce(r: *Run, steps: u32) Error!void {
    assert(steps > 0 and steps <= steps_per_run_max);
    assert(r.live == 0);
    var taken: u32 = 0;
    while (taken < steps) : (taken += 1) try step(r);
    r.startup.finishStartup();
    if (r.live > 0) r.counts.finished_with_live += 1;
    // Startup is over: allocation isn't allowed, during shutdown either, and nothing moved.
    if (r.startup.allocationAllowed()) return error.Mismatch;
    try checkBooks(r);
    r.startup.beginShutdown();
    if (r.startup.allocationAllowed()) return error.Mismatch;
    var index: u32 = 0;
    while (index < blocks_max) : (index += 1) {
        if (r.blocks[index] != null) try freeBlock(r, index);
    }
    if (r.live != 0 or r.startup.bytes_live != 0 or r.child.bytes_live != 0) return error.Mismatch;
}

fn reachedAll(counts: *const Counts) bool {
    assert(counts.runs > 0);
    assert(counts.granted[@backingInt(Kind.alloc)] >= counts.frees); // Every free was of a grant.
    var k: u32 = 0;
    while (k < kinds) : (k += 1) {
        if (counts.granted[k] == 0 or counts.exact_beside[k] == 0) return false;
        if (counts.over_beside[k] == 0 or counts.overflow_beside[k] == 0) return false;
        if (counts.child_refused[k] == 0) return false;
    }
    if (counts.shrunk[@backingInt(Kind.resize)] == 0 or counts.shrunk[@backingInt(Kind.remap)] == 0) return false;
    return counts.moved > 0 and counts.frees > 0 and counts.finished_with_live > 0;
}

fn report(counts: *const Counts, seed: u64) void {
    assert(counts.runs > 0);
    assert(counts.steps >= counts.runs);
    const names = [kinds][]const u8{ "alloc", "resize", "remap" };
    for (names, 0..) |name, k| {
        std.debug.print("fuzz startup_allocator: seed={d} {s} granted={d} exact_beside={d} shrunk={d}\n", .{
            seed, name, counts.granted[k], counts.exact_beside[k], counts.shrunk[k],
        });
        std.debug.print("fuzz startup_allocator: seed={d} {s} over_beside={d} overflow_beside={d} child_refused={d}\n", .{
            seed, name, counts.over_beside[k], counts.overflow_beside[k], counts.child_refused[k],
        });
    }
    std.debug.print("fuzz startup_allocator: seed={d} runs={d} moved={d} frees={d} finished_with_live={d}\n", .{
        seed, counts.runs, counts.moved, counts.frees, counts.finished_with_live,
    });
}

pub fn run(seed: u64) Error!void {
    comptime assert(steps_total_max >= steps_per_run_max);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    // The child's slots take 32 KiB, so it lives in static memory rather than on the stack.
    const static = struct {
        var child: Child = undefined;
    };
    var counts: Counts = .{};
    // Every run takes at least one step, so there are never more runs than steps.
    while (counts.steps < steps_total_max) {
        assert(counts.runs < steps_total_max);
        static.child.reset();
        const budget: u64 = 1 + random.uintLessThan(u32, budget_max);
        var startup = StartupAllocator.init(static.child.allocator(), budget);
        var state: Run = .{
            .random = random,
            .startup = &startup,
            .gpa = startup.allocator(),
            .child = &static.child,
            .budget = budget,
            .blocks = @splat(null),
            .live = 0,
            .counts = &counts,
        };
        const steps = 1 + random.uintLessThan(u32, steps_per_run_max);
        runOnce(&state, steps) catch |err| {
            std.debug.print("fuzz startup_allocator: seed={d} failed in run {d}, budget {d}\n", .{ seed, counts.runs, budget });
            return err;
        };
        counts.steps += steps;
        counts.runs += 1;
    }
    report(&counts, seed);
    if (!reachedAll(&counts)) {
        std.debug.print("fuzz startup_allocator: seed={d} missed an outcome\n", .{seed});
        return error.LimitMissed;
    }
    std.debug.print("fuzz startup_allocator: seed={d} steps={d} ok\n", .{ seed, counts.steps });
}
