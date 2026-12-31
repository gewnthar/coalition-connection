//! A colony's state in one word (roadmap core 86), judged once for the planets page and the
//! industry overview from the planets job's lines (src/users/planets.zig).
//!
//!   The worst comes first: an extractor stopped (its end passed, or it has none), storage
//!   full (a storage facility or launchpad whose contents take all of its capacity),
//!   factories idle, an extractor that stops within 24 hours, and running. Storage and
//!   factories are as of the last time EVE worked the colony out, when its pilot opened it
//!   in the game; extractors' ends are as of the last read, which needs no visit.
//!
//! Inputs:
//!   One colony's lines, its own line first; the Unix time now.
//!
//! Outputs:
//!   The colony's `State`, and where the next colony's lines start.

const std = @import("std");
const assert = std.debug.assert;
const pl = @import("planets.zig");

const Line = pl.Line;

/// Seconds ahead in which an extractor's end counts as soon.
pub const soon_s: i64 = 24 * 60 * 60;

/// A colony's state, the worst first.
pub const State = enum(u8) {
    extractor_stopped,
    storage_full,
    factories_idle,
    stops_soon,
    running,

    pub fn text(state: State) []const u8 {
        return state_texts[@backingInt(state)];
    }

    /// Whether the pilot has to go and restart it.
    pub fn needsRestart(state: State) bool {
        return state == .extractor_stopped;
    }
};

const state_texts = [_][]const u8{ "extractor stopped", "storage full", "factories idle", "stops within 24 hours", "running" };

comptime {
    assert(state_texts.len == std.enums.values(State).len);
}

/// The index past the lines of the colony whose own line is `lines[start]`.
pub fn colonyEnd(lines: []const Line, start: usize) usize {
    assert(start < lines.len);
    assert(lines[start].kind == .colony);
    var end = start + 1;
    while (end < lines.len and lines[end].kind != .colony) : (end += 1) {
        assert(end - start <= lines.len);
    }
    assert(end > start and end <= lines.len);
    return end;
}

/// The state of the colony whose lines are `colony`, its own line first.
pub fn judge(colony: []const Line, now: i64) State {
    assert(colony.len > 0 and colony[0].kind == .colony);
    assert(now >= 0);
    var worst: State = .running;
    for (colony[1..]) |*line| {
        assert(line.planet_id == colony[0].planet_id and line.character_id == colony[0].character_id);
        const state: State = switch (line.kind) {
            .colony => unreachable, // A colony's lines hold one colony line, its first.
            .extractor => if (line.at) |at|
                (if (at <= now) .extractor_stopped else if (at - now <= soon_s) .stops_soon else .running)
            else
                .extractor_stopped,
            .storage => if (line.capacity_m3 > 0 and line.used_m3 >= line.capacity_m3) .storage_full else .running,
            .factories => if (line.idle > 0) .factories_idle else .running,
            .content => .running,
        };
        if (@backingInt(state) < @backingInt(worst)) worst = state;
    }
    return worst;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn testLine(kind: pl.Kind) Line {
    return .{
        .kind = kind,
        .character_id = 7,
        .planet_id = 40000002,
        .planet_type = @fromBackingInt(0),
        .system_id = 30000142,
        .level = 4,
        .last_update = 1_000,
        .first_end = null,
        .pin_id = if (kind == .colony) 0 else 9,
        .item = if (kind == .colony) 0 else 2268,
        .item_name = .{},
        .amount = 1,
        .cycle_s = 0,
        .at = null,
        .used_m3 = 0,
        .capacity_m3 = 0,
        .idle = 0,
    };
}

test "colony state: each state from its line, the worst first" {
    const now: i64 = 1_000_000;
    var lines: [5]Line = .{ testLine(.colony), testLine(.extractor), testLine(.storage), testLine(.factories), testLine(.content) };
    lines[1].at = now + soon_s + 1;
    lines[2].capacity_m3 = 500;
    lines[2].used_m3 = 499;
    lines[3].amount = 3;
    try testing.expectEqual(State.running, judge(&lines, now));
    lines[1].at = now + soon_s;
    try testing.expectEqual(State.stops_soon, judge(&lines, now));
    lines[3].idle = 1;
    try testing.expectEqual(State.factories_idle, judge(&lines, now));
    lines[2].used_m3 = 500;
    try testing.expectEqual(State.storage_full, judge(&lines, now));
    lines[1].at = now;
    try testing.expectEqual(State.extractor_stopped, judge(&lines, now));
    // An extractor with no end isn't extracting; storage with no capacity is never full.
    lines[1].at = null;
    lines[2].capacity_m3 = 0;
    lines[3].idle = 0;
    try testing.expectEqual(State.extractor_stopped, judge(&lines, now));
    try testing.expectEqual(State.running, judge(lines[0..1], now));
    try testing.expect(State.extractor_stopped.needsRestart() and !State.storage_full.needsRestart());
}

test "colony state: a colony's lines end where the next colony's own line starts" {
    const lines = [_]Line{ testLine(.colony), testLine(.extractor), testLine(.storage), testLine(.colony), testLine(.factories) };
    try testing.expectEqual(@as(usize, 3), colonyEnd(&lines, 0));
    try testing.expectEqual(@as(usize, 5), colonyEnd(&lines, 3));
}
