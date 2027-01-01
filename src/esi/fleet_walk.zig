//! One read of a commander's fleet, step by step (roadmap core 93): a state machine a
//! character's read job (src/esi/character_reads.zig) drives with its own token, when the
//! commander presses Record.
//!
//! Job:
//!   In order: ask which fleet the character is in and who its boss is; if the character
//!   is the boss, ask for the members once; then store how the read ended, with the
//!   members when it recorded. Every read ends in exactly one store, so the ask never
//!   waits on a read that went wrong: a 404 for the fleet is `not_in_fleet`; a boss that
//!   isn't the character, or a 403 or 404 for the members, is `not_boss`; no answer, any
//!   other status, or an answer that can't be read is `no_answer`. A store that fails
//!   ends the read with nothing more; the page then says EVE didn't answer once the ask's
//!   wait is over.
//!
//!   The walk never calls the queue or the store: `next` says what to do, and the job
//!   brings back each result exactly once.
//!
//! Inputs:
//!   ESI's answers (untrusted, parsed with named errors); store results.
//!
//! Outputs:
//!   ESI requests, one store job, and how the read ended.
//!
//! Limits (src/constants.zig): fleet_members_max.

const std = @import("std");
const assert = std.debug.assert;
const route = @import("route.zig");
const answer = @import("answer.zig");
const queue = @import("queue.zig");
const rate = @import("limits.zig");
const fleet = @import("fleet.zig");
const fats = @import("../users/fats.zig");

pub const members_max = fleet.members_max;
pub const Outcome = fats.Outcome;

/// The store job: end character `character_id`'s ask with `outcome`, a read of fleet
/// `fleet_id` (0 for none) whose members are `members` (empty unless it recorded).
pub const Job = struct {
    character_id: u32,
    fleet_id: u64,
    outcome: Outcome,
    members: []const u32,
    /// Unix seconds of the store, set by the read job as it submits it: the walk keeps
    /// no clock.
    wall: i64 = 0,
};

pub const Ask = struct {
    route: route.Route,
    lane: rate.Lane,
    /// The fleet the members' route names; 0 for the character's fleet.
    fleet_id: u64,
};

pub const Action = union(enum) {
    store: Job,
    ask: Ask,
};

/// How a read ended: stored (with the outcome it stored), or the store failed.
pub const Result = enum(u8) { stored, store_failed };

const Step = enum(u8) { fleet_ask, members_ask, store, done };

pub const Walk = struct {
    character_id: u32 = 0,
    lane: rate.Lane = .live,
    step: Step = .done,
    result: Result = .store_failed,
    /// An action is out: its result is awaited.
    out: bool = false,
    fleet_id: u64 = 0,
    outcome: Outcome = .no_answer,
    members_count: u32 = 0,
    members: [members_max]u32 = undefined,

    /// Starts a read of `character_id`'s fleet, in `lane`.
    pub fn start(walk: *Walk, character_id: u32, lane: rate.Lane) void {
        assert(character_id >= 1 and character_id <= route.id_max);
        assert(!walk.out);
        walk.character_id = character_id;
        walk.lane = lane;
        walk.step = .fleet_ask;
        walk.fleet_id = 0;
        walk.outcome = .no_answer;
        walk.members_count = 0;
        assert(walk.running());
    }

    pub fn running(walk: *const Walk) bool {
        assert(walk.members_count <= members_max);
        assert(walk.step != .done or !walk.out);
        return walk.step != .done;
    }

    /// What to do now.
    pub fn next(walk: *Walk) Action {
        assert(walk.running());
        assert(!walk.out);
        const action: Action = switch (walk.step) {
            .fleet_ask => .{ .ask = .{ .route = .fleet, .lane = walk.lane, .fleet_id = 0 } },
            .members_ask => .{ .ask = .{ .route = .fleet_members, .lane = walk.lane, .fleet_id = walk.fleet_id } },
            .store => .{ .store = .{
                .character_id = walk.character_id,
                .fleet_id = walk.fleet_id,
                .outcome = walk.outcome,
                .members = walk.members[0..walk.members_count],
            } },
            .done => unreachable,
        };
        walk.out = true;
        return action;
    }

    fn asking(walk: *const Walk) bool {
        assert(walk.step != .done or !walk.out);
        return walk.step == .fleet_ask or walk.step == .members_ask;
    }

    /// The ask `next` gave couldn't be queued for good: EVE didn't answer.
    pub fn onRefusedAsk(walk: *Walk) void {
        assert(walk.out and walk.asking());
        walk.out = false;
        walk.storeOutcome(.no_answer);
    }

    /// The store job `next` gave ended: its row count, or null when it failed. No row
    /// means the ask had gone or was too old: the read is over all the same.
    pub fn onStored(walk: *Walk, rows: ?u32) void {
        assert(walk.out and walk.step == .store);
        walk.out = false;
        walk.result = if (rows == null) .store_failed else .stored;
        walk.step = .done;
        assert(!walk.running());
    }

    /// The answer to the ask `next` gave: its error, or its response.
    pub fn onAnswer(walk: *Walk, response: queue.AnswerError!*const answer.Response) void {
        assert(walk.out and walk.asking());
        walk.out = false;
        const got = response catch return walk.storeOutcome(.no_answer);
        switch (walk.step) {
            .fleet_ask => walk.onFleet(got),
            .members_ask => walk.onMembers(got),
            .store, .done => unreachable,
        }
        assert(walk.step == .members_ask or walk.step == .store);
    }

    fn onFleet(walk: *Walk, got: *const answer.Response) void {
        assert(walk.step == .fleet_ask and !walk.out);
        if (got.status == 404) return walk.storeOutcome(.not_in_fleet);
        if (got.status == 401 or got.status == 403) return walk.storeOutcome(.no_access);
        if (got.status != 200) return walk.storeOutcome(.no_answer);
        const read = fleet.parseFleet(got.body) catch return walk.storeOutcome(.no_answer);
        walk.fleet_id = read.fleet_id;
        if (read.boss_id != walk.character_id) return walk.storeOutcome(.not_boss);
        walk.step = .members_ask;
        assert(walk.fleet_id >= 1 and walk.members_count == 0);
    }

    fn onMembers(walk: *Walk, got: *const answer.Response) void {
        assert(walk.step == .members_ask and !walk.out);
        assert(walk.fleet_id >= 1);
        if (got.status == 403 or got.status == 404) return walk.storeOutcome(.not_boss);
        if (got.status != 200) return walk.storeOutcome(.no_answer);
        walk.members_count = fleet.parseMembers(got.body, &walk.members) catch return walk.storeOutcome(.no_answer);
        walk.storeOutcome(.recorded);
    }

    fn storeOutcome(walk: *Walk, outcome: Outcome) void {
        assert(walk.asking() and !walk.out);
        // Only a read of the members records; every other way ends with none kept.
        if (outcome != .recorded) walk.members_count = 0;
        assert(outcome != .recorded or walk.step == .members_ask);
        walk.outcome = outcome;
        walk.step = .store;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn respond(walk: *Walk, status: u16, body: []const u8) void {
    var response: answer.Response = .{ .status = status, .body = body, .headers = .{} };
    walk.onAnswer(&response);
}

fn expectStore(walk: *Walk, outcome: Outcome, fleet_id: u64, members: []const u32) !void {
    const action = walk.next();
    try testing.expect(action == .store);
    try testing.expectEqual(outcome, action.store.outcome);
    try testing.expectEqual(fleet_id, action.store.fleet_id);
    try testing.expectEqual(@as(u32, 7), action.store.character_id);
    try testing.expectEqualSlices(u32, members, action.store.members);
    walk.onStored(1);
    try testing.expect(!walk.running());
    try testing.expectEqual(Result.stored, walk.result);
}

test "fleet walk: the boss's read asks for the fleet, then its members once, and stores them" {
    const Static = struct {
        var walk: Walk = .{};
    };
    const walk = &Static.walk;
    walk.start(7, .live);
    const first = walk.next();
    try testing.expectEqual(route.Route.fleet, first.ask.route);
    respond(walk, 200, "{\"fleet_id\":55,\"fleet_boss_id\":7,\"role\":\"fleet_commander\",\"squad_id\":-1,\"wing_id\":-1}");
    const second = walk.next();
    try testing.expectEqual(route.Route.fleet_members, second.ask.route);
    try testing.expectEqual(@as(u64, 55), second.ask.fleet_id);
    respond(walk, 200, "[{\"character_id\":7},{\"character_id\":9}]");
    try expectStore(walk, .recorded, 55, &.{ 7, 9 });
}

test "fleet walk: each way it fails ends in its own outcome, with no members kept" {
    const Static = struct {
        var walk: Walk = .{};
    };
    const walk = &Static.walk;
    // In no fleet.
    walk.start(7, .live);
    _ = walk.next();
    respond(walk, 404, "{\"error\":\"not found\"}");
    try expectStore(walk, .not_in_fleet, 0, &.{});
    // Another character is the boss: the members are never asked for.
    walk.start(7, .live);
    _ = walk.next();
    respond(walk, 200, "{\"fleet_id\":55,\"fleet_boss_id\":8}");
    try expectStore(walk, .not_boss, 55, &.{});
    // ESI refuses the members.
    walk.start(7, .live);
    _ = walk.next();
    respond(walk, 200, "{\"fleet_id\":55,\"fleet_boss_id\":7}");
    _ = walk.next();
    respond(walk, 404, "{}");
    try expectStore(walk, .not_boss, 55, &.{});
    // No answer, a server error, an unreadable answer, or an ask that couldn't go.
    walk.start(7, .live);
    _ = walk.next();
    walk.onAnswer(error.DeadlinePassed);
    try expectStore(walk, .no_answer, 0, &.{});
    walk.start(7, .live);
    _ = walk.next();
    respond(walk, 503, "");
    try expectStore(walk, .no_answer, 0, &.{});
    walk.start(7, .live);
    _ = walk.next();
    respond(walk, 200, "{\"fleet_id\":55,\"fleet_boss_id\":7}");
    _ = walk.next();
    respond(walk, 200, "[{\"character_id\":9},{\"character_id\":9}]");
    try expectStore(walk, .no_answer, 55, &.{});
    walk.start(7, .live);
    _ = walk.next();
    walk.onRefusedAsk();
    try expectStore(walk, .no_answer, 0, &.{});
    // The token refused for the fleet: no access, in words of its own.
    for ([_]u16{ 401, 403 }) |status| {
        walk.start(7, .live);
        _ = walk.next();
        respond(walk, status, "{\"error\":\"token not valid for scope\"}");
        try expectStore(walk, .no_access, 0, &.{});
    }
}

test "fleet walk: a store that fails ends the read" {
    const Static = struct {
        var walk: Walk = .{};
    };
    const walk = &Static.walk;
    walk.start(7, .background);
    try testing.expectEqual(rate.Lane.background, walk.next().ask.lane);
    respond(walk, 404, "");
    _ = walk.next();
    walk.onStored(null);
    try testing.expect(!walk.running());
    try testing.expectEqual(Result.store_failed, walk.result);
}
