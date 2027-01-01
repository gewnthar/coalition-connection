//! Workload for time in game (src/esi/time_in_game.zig): many characters of a few people,
//! read as the sweep reads them, against a model that knows their true sessions.
//!
//! Each character has a seeded list of true sessions: a login of a minute, under an hour,
//! around 90 minutes, or several hours, apart by hours, or by a relog of a few minutes.
//! A person's characters overlap and follow each other at random. Reads go in time order:
//! each character is due an hour after a read that saw it offline and half an hour after
//! one that saw it online, and each read is a little late. Some reads fail (the next
//! comes an hour on), some wait long behind a busy server or a restart, and some answers
//! lack the logout or the login. Each answer is what ESI would say at that moment, made
//! from the true sessions, and goes through the real `sessionOf` and `merge`.
//!
//! Invariants: after every read, neither kept date is later than the end of the latest
//! true stretch that long (sessions of a person's characters that overlap or lie at most
//! 5 minutes apart are one stretch). A session of 90 minutes or more whose end a later
//! read sees (offline) is credited with an hour as soon as that read lands: the hour was
//! raised to a date within its own true stretch, not merely by a later one. One of 95
//! minutes or more that ends in a relog no read saw is credited too, when its reads were
//! on time. A stretch made only of shorter sessions of several characters whose reads
//! land out of order may go uncredited: the kept dates are a lower bound, and only one
//! running stretch is kept. Every loop is bounded; a seed replays exactly.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const tig = cc.esi.time_in_game;
const parts = cc.esi.character_parts;

pub const Error = error{ InvariantBroken, OutOfBounds };

pub const Counts = struct {
    sessions: u64 = 0,
    reads: u64 = 0,
    failures: u64 = 0,
    busy: u64 = 0,
    unknown: u64 = 0,
    bound_checks: u64 = 0,
    credited_logout: u64 = 0,
    credited_relog: u64 = 0,
    disturbed: u64 = 0,
    hour_dates: u64 = 0,
    two_hour_dates: u64 = 0,
};

const people = 6;
const characters_per_person = 4;
const characters = people * characters_per_person;
const sessions_max = 96;
const days = 12;
const span_s: i64 = days * 86_400;
const start_at: i64 = 1_798_761_600; // 2027-01-01 00:00 UTC.
const late_max_s: i64 = 120;
const reads_max: u32 = characters * days * 24 * 2 + characters * 4;

const Character = struct {
    person: u8,
    sessions: [sessions_max]tig.Session = undefined,
    count: u32 = 0,
    due: i64 = 0,
    late: i64 = 0,
    /// Per session: a read of it failed, waited long or met an answer with no session.
    disturbed: [sessions_max]bool = @splat(false),
    /// Per session: whether its credit was checked.
    checked: [sessions_max]bool = @splat(false),
};

const history_max = 2048;

const World = struct {
    prng: std.Random.DefaultPrng,
    chars: [characters]Character,
    states: [people]tig.State,
    /// Every date each person's hour has been raised to, in order.
    hours: [people][history_max]i64,
    hours_len: [people]u32,
    counts: Counts,
};

fn random(w: *World, low: i64, high: i64) i64 {
    assert(low <= high);
    const value = w.prng.random().intRangeAtMost(i64, low, high);
    assert(value >= low and value <= high);
    return value;
}

/// A session's length: a minute's login, under an hour, around 90 minutes, or hours.
fn length(w: *World) i64 {
    const kind = random(w, 0, 9);
    const result = switch (kind) {
        0, 1 => random(w, 30, 300),
        2, 3 => random(w, 600, 3300),
        4, 5, 6 => random(w, 5300, 6400),
        else => random(w, 7000, 18_000),
    };
    assert(result > 0 and result <= 18_000);
    return result;
}

fn generate(w: *World, c: *Character) void {
    assert(c.count == 0);
    var at = start_at + random(w, 0, 20 * 3600);
    while (c.count < sessions_max and at < start_at + span_s) {
        const end = at + length(w);
        c.sessions[c.count] = .{ .start = at, .end = end };
        c.count += 1;
        // A relog of a few minutes now and then; otherwise hours apart.
        at = end + if (random(w, 0, 6) == 0) random(w, 20, 240) else random(w, 2 * 3600, 20 * 3600);
    }
    assert(c.count > 0 and c.count <= sessions_max);
}

/// What ESI says of `c` at `now`: online, and the latest login and logout before it.
fn answerAt(c: *const Character, now: i64) parts.Online {
    assert(c.count > 0);
    var answer: parts.Online = .{ .online = false };
    for (c.sessions[0..c.count]) |s| {
        if (s.start > now) break;
        answer.last_login = s.start;
        if (s.end <= now) answer.last_logout = s.end else answer.online = true;
    }
    assert(!answer.online or answer.last_login != null);
    return answer;
}

/// The session of `c` running at `now`, or the one whose login is the latest before it.
fn sessionIndex(c: *const Character, now: i64) ?u32 {
    assert(c.count > 0);
    var found: ?u32 = null;
    for (c.sessions[0..c.count], 0..) |s, index| {
        if (s.start > now) break;
        found = @intCast(index);
    }
    assert(found == null or c.sessions[found.?].start <= now);
    return found;
}

/// The end of the person's latest true stretch of `seconds` or more, by `now`: sessions
/// cut at `now`, joined when they overlap or lie at most `join_gap_s` apart.
fn truthLatest(w: *const World, person: u8, now: i64, seconds: i64) ?i64 {
    assert(seconds > 0 and person < people);
    var spans: [characters_per_person * sessions_max]tig.Session = undefined;
    var count: u32 = 0;
    for (&w.chars) |*c| {
        if (c.person != person) continue;
        for (c.sessions[0..c.count]) |s| {
            if (s.start > now) break;
            spans[count] = .{ .start = s.start, .end = @min(s.end, now) };
            count += 1;
        }
    }
    std.mem.sortUnstable(tig.Session, spans[0..count], {}, lessByStart);
    var latest: ?i64 = null;
    var index: u32 = 0;
    while (index < count) {
        var stretch = spans[index];
        index += 1;
        while (index < count and spans[index].start <= stretch.end + tig.join_gap_s) : (index += 1) {
            stretch.end = @max(stretch.end, spans[index].end);
        }
        if (stretch.end - stretch.start >= seconds) latest = stretch.end;
    }
    assert(latest == null or latest.? <= now);
    return latest;
}

/// The end of the person's true stretch, by `now`, that holds the moment `at`.
fn truthStretchEnd(w: *const World, person: u8, now: i64, at: i64) ?i64 {
    assert(person < people and at <= now);
    var spans: [characters_per_person * sessions_max]tig.Session = undefined;
    var count: u32 = 0;
    for (&w.chars) |*c| {
        if (c.person != person) continue;
        for (c.sessions[0..c.count]) |s| {
            if (s.start > now) break;
            spans[count] = .{ .start = s.start, .end = @min(s.end, now) };
            count += 1;
        }
    }
    std.mem.sortUnstable(tig.Session, spans[0..count], {}, lessByStart);
    var index: u32 = 0;
    while (index < count) {
        var stretch = spans[index];
        index += 1;
        while (index < count and spans[index].start <= stretch.end + tig.join_gap_s) : (index += 1) {
            stretch.end = @max(stretch.end, spans[index].end);
        }
        if (stretch.start <= at and at <= stretch.end) return stretch.end;
    }
    assert(index == count);
    return null;
}

/// Whether the person's hour was ever raised to a date within `low` to `high`: the
/// credit of one stretch, which no later stretch can stand in for.
fn credited(w: *const World, person: u8, low: i64, high: i64) bool {
    assert(person < people and w.hours_len[person] <= history_max);
    for (w.hours[person][0..w.hours_len[person]]) |date| {
        if (date >= low and date <= high) return true;
    }
    return false;
}

fn lessByStart(_: void, a: tig.Session, b: tig.Session) bool {
    return a.start < b.start;
}

/// The character whose read lands first, and when.
fn next(w: *const World) ?struct { index: u32, at: i64 } {
    var best: ?u32 = null;
    for (&w.chars, 0..) |*c, index| {
        if (c.due + c.late > start_at + span_s) continue;
        if (best == null or c.due + c.late < w.chars[best.?].due + w.chars[best.?].late) best = @intCast(index);
    }
    const index = best orelse return null;
    assert(index < characters);
    return .{ .index = index, .at = w.chars[index].due + w.chars[index].late };
}

/// A read at `now` that failed, came late or said nothing may have missed any session of
/// the three hours before it, the short and the long: all of them are marked.
fn markDisturbed(c: *Character, now: i64) void {
    assert(c.count > 0);
    assert(now >= start_at);
    for (c.sessions[0..c.count], 0..) |s, index| {
        if (s.start > now) break;
        if (s.end >= now - 3 * 3600) c.disturbed[index] = true;
    }
}

/// One read of character `index` at `now`, as the sweep and the store do it.
fn read(w: *World, index: u32, now: i64) Error!void {
    const c = &w.chars[index];
    assert(now >= c.due);
    w.counts.reads += 1;
    const roll = random(w, 0, 199);
    if (roll < 2) {
        // The read failed: the claim moved it an hour on.
        w.counts.failures += 1;
        markDisturbed(c, now);
        c.due = now + tig.offline_due_s;
        c.late = random(w, 0, late_max_s);
        return;
    }
    var answer = answerAt(c, now);
    if (roll < 4) {
        // An answer missing a time: unknown, and the time kept as ever.
        if (answer.online) answer.last_login = null else answer.last_logout = null;
    }
    const before = w.states[c.person];
    if (tig.sessionOf(answer, now)) |session| {
        w.states[c.person] = tig.merge(before, session);
    } else |err| switch (err) {
        error.LoginMissing, error.LoginAhead, error.LogoutMissing, error.LogoutBeforeLogin => {
            w.counts.unknown += 1;
            markDisturbed(c, now);
        },
    }
    const after = w.states[c.person];
    if ((after.hour_end orelse 0) > (before.hour_end orelse 0)) {
        if (w.hours_len[c.person] == history_max) return error.OutOfBounds;
        w.hours[c.person][w.hours_len[c.person]] = after.hour_end.?;
        w.hours_len[c.person] += 1;
    }
    w.counts.hour_dates += @intFromBool((after.hour_end orelse 0) > (before.hour_end orelse 0));
    w.counts.two_hour_dates += @intFromBool((after.two_hours_end orelse 0) > (before.two_hours_end orelse 0));
    try checkBound(w, c.person, now);
    try checkCredit(w, index, now);
    c.due = now + if (answer.online) tig.online_due_s else tig.offline_due_s;
    c.late = random(w, 0, late_max_s);
    if (random(w, 0, 99) == 0) {
        // Behind a busy server or a restart: this one waits long.
        w.counts.busy += 1;
        c.late = random(w, 600, 1800);
        markDisturbed(c, c.due + c.late);
    }
}

fn checkBound(w: *World, person: u8, now: i64) Error!void {
    assert(person < people);
    w.counts.bound_checks += 1;
    const state = w.states[person];
    if (state.hour_end) |kept| {
        const truth = truthLatest(w, person, now, tig.hour_s) orelse return error.InvariantBroken;
        if (kept > truth) return error.InvariantBroken;
    }
    if (state.two_hours_end) |kept| {
        const truth = truthLatest(w, person, now, tig.two_hours_s) orelse return error.InvariantBroken;
        if (kept > truth) return error.InvariantBroken;
    }
    assert(state.hour_end == null or state.hour_end.? <= now);
}

/// Sessions of character `index` that ended before `now` and were not yet checked: each
/// long enough has had the person's hour raised to a date within its own true stretch by
/// now, unless its reads were disturbed.
fn checkCredit(w: *World, index: u32, now: i64) Error!void {
    const c = &w.chars[index];
    assert(c.count > 0);
    const kept = w.states[c.person].hour_end orelse 0;
    for (c.sessions[0..c.count], 0..) |s, at| {
        if (s.end > now or c.checked[at]) continue;
        c.checked[at] = true;
        const relogged = at + 1 < c.count and c.sessions[at + 1].start <= now;
        // A logout this read sees: the answer's latest logout is this session's end.
        const seen_end = !relogged;
        if (seen_end and s.end - s.start >= 90 * 60) {
            if (c.disturbed[at]) {
                w.counts.disturbed += 1;
                continue;
            }
            const end = truthStretchEnd(w, c.person, now, s.start) orelse return error.InvariantBroken;
            if (!credited(w, c.person, s.start + tig.hour_s, end)) return error.InvariantBroken;
            w.counts.credited_logout += 1;
        } else if (relogged and s.end - s.start >= 95 * 60) {
            if (c.disturbed[at]) {
                w.counts.disturbed += 1;
                continue;
            }
            const end = truthStretchEnd(w, c.person, now, s.start) orelse return error.InvariantBroken;
            if (!credited(w, c.person, s.start + tig.hour_s, end)) return error.InvariantBroken;
            w.counts.credited_relog += 1;
        }
    }
    assert(kept >= 0);
}

pub fn run(seed: u64) Error!Counts {
    const static = struct {
        var world: World = undefined;
    };
    const w = &static.world;
    w.* = .{ .prng = .init(seed ^ 0x7169_0000_7169_0000), .chars = undefined, .states = @splat(.{}), .hours = undefined, .hours_len = @splat(0), .counts = .{} };
    for (&w.chars, 0..) |*c, index| {
        c.* = .{ .person = @intCast(index / characters_per_person) };
        generate(w, c);
        w.counts.sessions += c.count;
        c.due = start_at + random(w, 0, 3600);
        c.late = random(w, 0, late_max_s);
    }
    var reads: u32 = 0;
    while (next(w)) |due| : (reads += 1) {
        if (reads >= reads_max) return error.OutOfBounds;
        try read(w, due.index, due.at);
    }
    assert(w.counts.reads == reads);
    assert(w.counts.bound_checks == w.counts.reads - w.counts.failures);
    return w.counts;
}

test "time in game workload: seeds 1 to 3 hold every invariant" {
    for (1..4) |seed| {
        const counts = try run(seed);
        try std.testing.expect(counts.credited_logout > 0 and counts.reads > 0);
    }
}
