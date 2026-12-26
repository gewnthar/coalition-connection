//! One planets read, step by step (roadmap core 75): a state machine a character's read
//! job (src/esi/character_reads.zig) drives with its own token, as the inventory's walk.
//!
//! Job:
//!   In order: take a new read number; ask for the list of colonies; ask for each colony's
//!   layout in turn, storing each colony with its pins as it comes; then switch the
//!   character to the new read. Requests go without stored ETags: a read is stored whole or
//!   not at all, so a 304 for one part would have nothing to stand for.
//!
//!   More colonies, pins or contents than the limits allow stop the read with a noted
//!   `too_many`; any other failed answer, or one that can't be read, stops it with
//!   `failed`: the shown set stays and nothing is asked again before ESI's Expires (an
//!   hour on at least, by the part's gap). A colony whose layout answers 404 went between
//!   the list and its layout: it is left out and the read goes on. A 403 marks the read
//!   refused until a new grant; a 401 counts as a failed answer, since one access token
//!   may run out mid-read. A store that fails ends the read with nothing noted; one that
//!   writes nothing means the character, its token or its tick went.
//!
//!   The walk never calls the queue or the store: `next` says what to do, and the job
//!   brings back each result exactly once.
//!
//! Inputs:
//!   ESI's answers (untrusted, parsed with named errors); store results; the wall clock.
//!
//! Outputs:
//!   Store jobs, ESI requests, and how the read ended.
//!
//! Limits (src/constants.zig):
//!   planets_colonies_max, planets_pins_max, planets_contents_max,
//!   planets_layout_contents_max.

const std = @import("std");
const assert = std.debug.assert;
const route = @import("route.zig");
const answer = @import("answer.zig");
const queue = @import("queue.zig");
const cache = @import("cache.zig");
const rate = @import("limits.zig");
const planets = @import("planets.zig");
const store = @import("planets_store.zig");

pub const colonies_max = planets.colonies_max;

/// What the store is asked to do. Every result is a row count: 0 means nothing was found
/// or written.
pub const Job = union(enum) {
    /// A new read number, decoded into `out`.
    begin: struct { character_id: u32, user_id: u64, out: *u64 },
    colony: struct { character_id: u32, user_id: u64, read: i64, colony: *const planets.Colony, layout: *const planets.Layout },
    switch_read: struct { character_id: u32, user_id: u64, read: i64, expires: i64 },
    stop: struct { character_id: u32, user_id: u64, read: i64, failure: store.Failure, expires: i64 },
    /// A 403: the read is refused until a new grant.
    refused: struct { character_id: u32, user_id: u64 },
};

/// How a read ended.
pub const Result = enum(u8) {
    /// Whole, and shown from now.
    switched,
    /// Given up with a noted failure.
    stopped,
    /// Refused by ESI: marked so until a new grant.
    refused,
    /// A store failed.
    store_failed,
    /// The character, its token or its tick went.
    gone,
};

pub const Ask = struct {
    route: route.Route,
    lane: rate.Lane,
    /// The colony route's planet; 0 for the list.
    planet: u32,
};

pub const Action = union(enum) {
    store: Job,
    ask: Ask,
};

const Step = enum(u8) { begin, list, layout, store_colony, switch_read, stop, refused, done };

pub const Walk = struct {
    character_id: u32 = 0,
    user_id: u64 = 0,
    lane: rate.Lane = .background,
    step: Step = .done,
    result: Result = .gone,
    /// An action is out: its result is awaited.
    out: bool = false,
    read: u64 = 0,
    /// The latest Expires of the read's answers, Unix seconds.
    expires: i64 = 0,
    failure: store.Failure = .failed,
    colonies_count: u8 = 0,
    /// The colony asked about or being stored.
    colony_at: u8 = 0,
    colonies: [colonies_max]planets.Colony = undefined,
    layout: planets.Layout = .{},

    /// Starts a read of `character_id`'s colonies in `lane`.
    pub fn start(walk: *Walk, character_id: u32, user_id: u64, lane: rate.Lane) void {
        assert(character_id >= 1 and character_id <= route.id_max);
        assert(user_id >= 1);
        walk.character_id = character_id;
        walk.user_id = user_id;
        walk.lane = lane;
        walk.step = .begin;
        walk.out = false;
        walk.read = 0;
        walk.expires = 0;
        walk.colonies_count = 0;
        walk.colony_at = 0;
        assert(walk.running());
    }

    pub fn running(walk: *const Walk) bool {
        assert(walk.colony_at <= walk.colonies_count and walk.colonies_count <= colonies_max);
        assert(walk.step != .done or !walk.out);
        return walk.step != .done;
    }

    fn readNumber(walk: *const Walk) i64 {
        assert(walk.step != .begin);
        assert(walk.read >= 1 and walk.read <= std.math.maxInt(i64));
        return @intCast(walk.read);
    }

    /// What to do now.
    pub fn next(walk: *Walk) Action {
        assert(walk.running());
        assert(!walk.out);
        const id = walk.character_id;
        const user = walk.user_id;
        const action: Action = switch (walk.step) {
            .begin => .{ .store = .{ .begin = .{ .character_id = id, .user_id = user, .out = &walk.read } } },
            .list => .{ .ask = .{ .route = .planets, .lane = walk.lane, .planet = 0 } },
            .layout => .{ .ask = .{ .route = .colony, .lane = walk.lane, .planet = walk.colonies[walk.colony_at].planet_id } },
            .store_colony => .{ .store = .{ .colony = .{
                .character_id = id,
                .user_id = user,
                .read = walk.readNumber(),
                .colony = &walk.colonies[walk.colony_at],
                .layout = &walk.layout,
            } } },
            .switch_read => .{ .store = .{ .switch_read = .{ .character_id = id, .user_id = user, .read = walk.readNumber(), .expires = walk.expires } } },
            .stop => .{ .store = .{ .stop = .{ .character_id = id, .user_id = user, .read = walk.readNumber(), .failure = walk.failure, .expires = walk.expires } } },
            .refused => .{ .store = .{ .refused = .{ .character_id = id, .user_id = user } } },
            .done => unreachable,
        };
        walk.out = true;
        return action;
    }

    /// The ask `next` gave couldn't be queued for good: the read stops as failed.
    pub fn onRefusedAsk(walk: *Walk) void {
        assert(walk.out);
        assert(walk.step == .list or walk.step == .layout);
        walk.out = false;
        walk.stop(.failed);
    }

    /// The store job `next` gave ended: its row count, or null when it failed.
    pub fn onStored(walk: *Walk, rows: ?u32) void {
        assert(walk.out and walk.running());
        assert(walk.step != .list and walk.step != .layout);
        walk.out = false;
        const count = rows orelse return walk.finish(.store_failed);
        // Every store finds its character, or it went.
        if (count == 0) return walk.finish(.gone);
        switch (walk.step) {
            .begin => {
                assert(walk.read >= 1);
                walk.step = .list;
            },
            .store_colony => {
                walk.colony_at += 1;
                walk.nextColony();
            },
            .switch_read => walk.finish(.switched),
            .stop => walk.finish(.stopped),
            .refused => walk.finish(.refused),
            .list, .layout, .done => unreachable,
        }
    }

    /// On to the colony at `colony_at`, or to the switch once none is left.
    fn nextColony(walk: *Walk) void {
        assert(walk.colony_at <= walk.colonies_count);
        assert(walk.read >= 1);
        walk.step = if (walk.colony_at == walk.colonies_count) .switch_read else .layout;
    }

    fn stop(walk: *Walk, failure: store.Failure) void {
        assert(walk.step == .list or walk.step == .layout);
        assert(walk.read >= 1 and !walk.out);
        walk.failure = failure;
        // Nothing is asked again before an hour on, whatever ESI's Expires said: the
        // part's gap sees to that (src/esi/character_parts.zig).
        walk.step = .stop;
    }

    fn finish(walk: *Walk, result: Result) void {
        assert(walk.running());
        assert(!walk.out);
        walk.result = result;
        walk.step = .done;
    }

    /// The answer to the ask `next` gave: its error, or its response, read at `wall`.
    pub fn onAnswer(walk: *Walk, response: queue.AnswerError!*const answer.Response, wall: i64) void {
        assert(walk.out and walk.running());
        assert(walk.step == .list or walk.step == .layout);
        walk.out = false;
        const got = response catch return walk.stop(.failed);
        if (got.status == 403) {
            walk.step = .refused;
            return;
        }
        // A colony gone between the list and its layout is left out.
        if (got.status == 404 and walk.step == .layout) {
            walk.colony_at += 1;
            return walk.nextColony();
        }
        if (got.status != 200) return walk.stop(.failed);
        walk.expires = @max(walk.expires, cache.expiresAt(got.headers.expires, wall));
        if (walk.step == .list) {
            walk.colonies_count = planets.parseColonies(got.body, &walk.colonies) catch |err| return walk.stop(failureOf(err));
            walk.colony_at = 0;
            return walk.nextColony();
        }
        planets.parseLayout(got.body, &walk.layout) catch |err| return walk.stop(failureOf(err));
        walk.step = .store_colony;
    }

    fn failureOf(err: planets.ParseError) store.Failure {
        const result: store.Failure = switch (err) {
            error.ColoniesTooMany, error.PinsTooMany, error.ContentsTooMany => .too_many,
            else => .failed,
        };
        assert(result == .too_many or result == .failed);
        assert(@backingInt(result) >= 1);
        return result;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const list_body =
    \\[{"last_update":"2026-12-24T10:00:00Z","num_pins":2,"owner_id":7,"planet_id":40000002,"planet_type":"plasma","solar_system_id":30000142,"upgrade_level":4},
    \\{"last_update":"2026-12-24T10:00:00Z","num_pins":1,"owner_id":7,"planet_id":40000003,"planet_type":"gas","solar_system_id":30000142,"upgrade_level":1}]
;
const layout_body =
    \\{"links":[],"routes":[],"pins":[{"pin_id":1,"type_id":2848,"latitude":0,"longitude":0,"contents":[{"type_id":2268,"amount":5}]}]}
;

fn respond(walk: *Walk, status: u16, body: []const u8) void {
    var response: answer.Response = .{ .status = status, .body = body, .headers = .{} };
    walk.onAnswer(&response, 1_800_000_000);
}

fn expectAsk(walk: *Walk, expected: route.Route, planet: u32) !void {
    const action = walk.next();
    try testing.expectEqual(expected, action.ask.route);
    try testing.expectEqual(planet, action.ask.planet);
}

fn expectStore(walk: *Walk, tag: std.meta.Tag(Job)) !Job {
    const action = walk.next();
    try testing.expectEqual(tag, std.meta.activeTag(action.store));
    return action.store;
}

test "planets walk: the list, each colony stored in turn, then the switch" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    walk.start(7, 3, .live);
    const began = try expectStore(walk, .begin);
    began.begin.out.* = 5;
    walk.onStored(1);
    try expectAsk(walk, .planets, 0);
    respond(walk, 200, list_body);
    try expectAsk(walk, .colony, 40000002);
    respond(walk, 200, layout_body);
    const first = try expectStore(walk, .colony);
    try testing.expectEqual(@as(u32, 40000002), first.colony.colony.planet_id);
    try testing.expectEqual(@as(i64, 5), first.colony.read);
    try testing.expectEqual(@as(u32, 1), first.colony.layout.pins_count);
    walk.onStored(1);
    try expectAsk(walk, .colony, 40000003);
    respond(walk, 200, layout_body);
    _ = try expectStore(walk, .colony);
    walk.onStored(1);
    const switched = try expectStore(walk, .switch_read);
    try testing.expect(switched.switch_read.expires > 1_800_000_000);
    walk.onStored(1);
    try testing.expect(!walk.running());
    try testing.expectEqual(Result.switched, walk.result);
}

test "planets walk: a colony gone before its layout is left out, and none at all switches at once" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    walk.start(7, 3, .background);
    (try expectStore(walk, .begin)).begin.out.* = 1;
    walk.onStored(1);
    _ = walk.next();
    respond(walk, 200, list_body);
    _ = walk.next();
    respond(walk, 404, "");
    try expectAsk(walk, .colony, 40000003);
    respond(walk, 404, "");
    _ = try expectStore(walk, .switch_read);
    walk.onStored(1);
    try testing.expectEqual(Result.switched, walk.result);
    // No colonies: nothing to ask about.
    walk.start(7, 3, .background);
    (try expectStore(walk, .begin)).begin.out.* = 2;
    walk.onStored(1);
    _ = walk.next();
    respond(walk, 200, "[]");
    _ = try expectStore(walk, .switch_read);
}

test "planets walk: too many, a failure, a refusal and a lost character each end the read" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    const Case = struct { list: u16, body: []const u8, layout: ?u16, ends: std.meta.Tag(Job), failure: store.Failure = .failed };
    const cases = [_]Case{
        .{ .list = 500, .body = "", .layout = null, .ends = .stop },
        .{ .list = 401, .body = "", .layout = null, .ends = .stop },
        .{ .list = 403, .body = "", .layout = null, .ends = .refused },
        .{ .list = 404, .body = "", .layout = null, .ends = .stop },
        .{ .list = 200, .body = "[{]", .layout = null, .ends = .stop },
        .{ .list = 200, .body = list_body, .layout = 403, .ends = .refused },
        .{ .list = 200, .body = list_body, .layout = 502, .ends = .stop },
    };
    for (cases) |case| {
        walk.start(7, 3, .live);
        (try expectStore(walk, .begin)).begin.out.* = 9;
        walk.onStored(1);
        _ = walk.next();
        respond(walk, case.list, case.body);
        if (case.layout) |status| {
            _ = walk.next();
            respond(walk, status, "");
        }
        const ended = try expectStore(walk, case.ends);
        if (case.ends == .stop) try testing.expectEqual(case.failure, ended.stop.failure);
        walk.onStored(1);
        try testing.expectEqual(if (case.ends == .stop) Result.stopped else Result.refused, walk.result);
    }
    // A store that writes nothing: the character went. One that fails: nothing noted.
    walk.start(7, 3, .live);
    _ = walk.next();
    walk.onStored(0);
    try testing.expectEqual(Result.gone, walk.result);
    walk.start(7, 3, .live);
    _ = walk.next();
    walk.onStored(null);
    try testing.expectEqual(Result.store_failed, walk.result);
    // No answer at all, and an ask the queue refused for good.
    walk.start(7, 3, .live);
    (try expectStore(walk, .begin)).begin.out.* = 9;
    walk.onStored(1);
    _ = walk.next();
    walk.onAnswer(error.DeadlinePassed, 1_800_000_000);
    _ = try expectStore(walk, .stop);
    walk.start(7, 3, .live);
    (try expectStore(walk, .begin)).begin.out.* = 9;
    walk.onStored(1);
    _ = walk.next();
    walk.onRefusedAsk();
    _ = try expectStore(walk, .stop);
}

test "planets walk: more colonies or pins than allowed is noted as too many" {
    const static = struct {
        var walk: Walk = .{};
        var text: [8 * 1024]u8 = undefined;
    };
    const walk = &static.walk;
    var at: usize = 0;
    at += (try std.fmt.bufPrint(static.text[at..], "{{\"pins\":[", .{})).len;
    for (0..planets.pins_max + 1) |index| {
        at += (try std.fmt.bufPrint(static.text[at..], "{s}{{\"pin_id\":{d},\"type_id\":2}}", .{ if (index == 0) "" else ",", index + 1 })).len;
    }
    at += (try std.fmt.bufPrint(static.text[at..], "]}}", .{})).len;
    walk.start(7, 3, .live);
    (try expectStore(walk, .begin)).begin.out.* = 9;
    walk.onStored(1);
    _ = walk.next();
    respond(walk, 200, list_body);
    _ = walk.next();
    respond(walk, 200, static.text[0..at]);
    const ended = try expectStore(walk, .stop);
    try testing.expectEqual(store.Failure.too_many, ended.stop.failure);
}
