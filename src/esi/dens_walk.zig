//! One read of a character's mercenary dens, step by step (roadmap core 77): a state
//! machine a character's read job (src/esi/character_reads.zig) drives with its own token.
//!
//! Job:
//!   In order: ask the store whether the dens' list is due (hourly); if so, read it and
//!   store it whole; ask which dens' details are due, at most `details_max`, and read and
//!   store each; read the operations' list and store it whole; ask which operations'
//!   details are due, and read and store each; then mark the read whole. The dens' list and
//!   each den's detail share ESI's 30 requests in 15 minutes, so a round reads at most
//!   eleven of them, and the details left wait for the next round.
//!
//!   More dens or operations than allowed stop the read with a noted `too_many`, which the
//!   dens page tells; a list that fails or can't be read stops it with `failed`, and what
//!   was stored stays. A detail that fails, can't be read, names another den or operation
//!   than the one asked for, or is gone (a 404) is skipped: its old words stay until the
//!   next round. A 403 marks the read refused until a new grant. A store that fails ends
//!   the read with nothing noted; one that writes nothing means the character, its token or
//!   its tick went.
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
//! Limits (src/constants.zig): dens_max, den_operations_max, dens_details_max.

const std = @import("std");
const assert = std.debug.assert;
const route = @import("route.zig");
const answer = @import("answer.zig");
const queue = @import("queue.zig");
const rate = @import("limits.zig");
const cache = @import("cache.zig");
const dens = @import("dens.zig");
const store = @import("dens_store.zig");

pub const details_max = store.details_max;
pub const operations_max = store.operations_max;
pub const uuid_size = dens.uuid_size;

comptime {
    assert(details_max >= 1 and details_max <= dens.dens_max);
    assert(operations_max >= 1 and operations_max <= std.math.maxInt(u8));
}

pub const Who = struct { character_id: u32, user_id: u64 };

/// What the store is asked to do. Every result is a row count: 0 means the character, its
/// token or its tick went.
pub const Job = union(enum) {
    /// Whether the dens' list is due, decoded into `out`.
    begin: struct { who: Who, out: *bool },
    list: struct { who: Who, rows: []const dens.Listed },
    due_dens: struct { who: Who, out: *store.DueDenList },
    den: struct { who: Who, den_id: u64, den: *const dens.Den },
    operations: struct { who: Who, rows: []const dens.OperationListed },
    due_operations: struct { who: Who, out: *store.DueOperationList },
    operation: struct { who: Who, id: *const [uuid_size]u8, operation: *const dens.Operation },
    switch_read: struct { who: Who, expires: i64 },
    stop: struct { who: Who, failure: store.Failure, expires: i64 },
    /// A 403: the read is refused until a new grant.
    refused: struct { who: Who },
};

/// How a read ended.
pub const Result = enum(u8) { switched, stopped, refused, store_failed, gone };

pub const Ask = struct {
    route: route.Route,
    lane: rate.Lane,
    /// The den a detail names; 0 for none.
    den: u64,
    /// The operation a detail names; null for none.
    operation: ?*const [uuid_size]u8,
};

pub const Action = union(enum) {
    store: Job,
    ask: Ask,
};

const Step = enum(u8) {
    begin,
    list_ask,
    list_store,
    due_dens,
    den_ask,
    den_store,
    operations_ask,
    operations_store,
    due_operations,
    operation_ask,
    operation_store,
    switch_read,
    stop,
    refused,
    done,
};

pub const Walk = struct {
    who: Who = .{ .character_id = 0, .user_id = 0 },
    lane: rate.Lane = .background,
    step: Step = .done,
    result: Result = .gone,
    /// An action is out: its result is awaited.
    out: bool = false,
    list_due: bool = false,
    /// The latest Expires of the read's answers, Unix seconds.
    expires: i64 = 0,
    failure: store.Failure = .failed,
    listed_count: u8 = 0,
    listed: [dens.dens_max]dens.Listed = undefined,
    due_dens: store.DueDenList = .{},
    den_at: u8 = 0,
    den: dens.Den = .{},
    operations_count: u8 = 0,
    operations: [operations_max]dens.OperationListed = undefined,
    due_operations: store.DueOperationList = .{},
    operation_at: u8 = 0,
    operation: dens.Operation = .{},

    /// Starts a read of `character_id`'s dens, in `lane`.
    pub fn start(walk: *Walk, character_id: u32, user_id: u64, lane: rate.Lane) void {
        assert(character_id >= 1 and character_id <= route.id_max);
        assert(user_id >= 1);
        walk.who = .{ .character_id = character_id, .user_id = user_id };
        walk.lane = lane;
        walk.step = .begin;
        walk.out = false;
        walk.list_due = false;
        walk.expires = 0;
        walk.listed_count = 0;
        walk.due_dens.count = 0;
        walk.den_at = 0;
        walk.operations_count = 0;
        walk.due_operations.count = 0;
        walk.operation_at = 0;
        assert(walk.running());
    }

    pub fn running(walk: *const Walk) bool {
        assert(walk.den_at <= walk.due_dens.count and walk.due_dens.count <= details_max);
        assert(walk.operation_at <= walk.due_operations.count and walk.due_operations.count <= operations_max);
        assert(walk.step != .done or !walk.out);
        return walk.step != .done;
    }

    /// What to do now.
    pub fn next(walk: *Walk) Action {
        assert(walk.running());
        assert(!walk.out);
        const who = walk.who;
        const action: Action = switch (walk.step) {
            .begin => .{ .store = .{ .begin = .{ .who = who, .out = &walk.list_due } } },
            .list_ask => walk.ask(.dens, 0, null),
            .list_store => .{ .store = .{ .list = .{ .who = who, .rows = walk.listed[0..walk.listed_count] } } },
            .due_dens => .{ .store = .{ .due_dens = .{ .who = who, .out = &walk.due_dens } } },
            .den_ask => walk.ask(.den, walk.due_dens.ids[walk.den_at], null),
            .den_store => .{ .store = .{ .den = .{ .who = who, .den_id = walk.due_dens.ids[walk.den_at], .den = &walk.den } } },
            .operations_ask => walk.ask(.den_operations, 0, null),
            .operations_store => .{ .store = .{ .operations = .{ .who = who, .rows = walk.operations[0..walk.operations_count] } } },
            .due_operations => .{ .store = .{ .due_operations = .{ .who = who, .out = &walk.due_operations } } },
            .operation_ask => walk.ask(.den_operation, 0, &walk.due_operations.ids[walk.operation_at]),
            .operation_store => .{ .store = .{ .operation = .{ .who = who, .id = &walk.due_operations.ids[walk.operation_at], .operation = &walk.operation } } },
            .switch_read => .{ .store = .{ .switch_read = .{ .who = who, .expires = walk.expires } } },
            .stop => .{ .store = .{ .stop = .{ .who = who, .failure = walk.failure, .expires = walk.expires } } },
            .refused => .{ .store = .{ .refused = .{ .who = who } } },
            .done => unreachable,
        };
        walk.out = true;
        return action;
    }

    fn ask(walk: *const Walk, asked: route.Route, den: u64, operation: ?*const [uuid_size]u8) Action {
        assert((asked == .den) == (den != 0));
        assert((asked == .den_operation) == (operation != null));
        return .{ .ask = .{ .route = asked, .lane = walk.lane, .den = den, .operation = operation } };
    }

    fn asking(walk: *const Walk) bool {
        return walk.step == .list_ask or walk.step == .den_ask or walk.step == .operations_ask or walk.step == .operation_ask;
    }

    /// The ask `next` gave couldn't be queued for good: a list stops the read as failed,
    /// a detail is skipped.
    pub fn onRefusedAsk(walk: *Walk) void {
        assert(walk.out);
        assert(walk.asking());
        walk.out = false;
        walk.skipOrStop();
    }

    fn skipOrStop(walk: *Walk) void {
        assert(walk.asking());
        assert(!walk.out);
        switch (walk.step) {
            .list_ask, .operations_ask => walk.stop(.failed),
            .den_ask => walk.nextDen(),
            .operation_ask => walk.nextOperation(),
            else => unreachable,
        }
    }

    /// The store job `next` gave ended: its row count, or null when it failed.
    pub fn onStored(walk: *Walk, rows: ?u32) void {
        assert(walk.out and walk.running());
        assert(!walk.asking());
        walk.out = false;
        const count = rows orelse return walk.finish(.store_failed);
        if (count == 0) return walk.finish(.gone);
        switch (walk.step) {
            .begin => walk.step = if (walk.list_due) .list_ask else .due_dens,
            .list_store => walk.step = .due_dens,
            .due_dens => {
                walk.den_at = 0;
                walk.step = if (walk.due_dens.count > 0) .den_ask else .operations_ask;
            },
            .den_store => walk.nextDen(),
            .operations_store => walk.step = .due_operations,
            .due_operations => {
                walk.operation_at = 0;
                walk.step = if (walk.due_operations.count > 0) .operation_ask else .switch_read;
            },
            .operation_store => walk.nextOperation(),
            .switch_read => walk.finish(.switched),
            .stop => walk.finish(.stopped),
            .refused => walk.finish(.refused),
            .list_ask, .den_ask, .operations_ask, .operation_ask, .done => unreachable,
        }
    }

    fn nextDen(walk: *Walk) void {
        assert(walk.step == .den_ask or walk.step == .den_store);
        assert(walk.den_at < walk.due_dens.count);
        walk.den_at += 1;
        walk.step = if (walk.den_at < walk.due_dens.count) .den_ask else .operations_ask;
    }

    fn nextOperation(walk: *Walk) void {
        assert(walk.step == .operation_ask or walk.step == .operation_store);
        assert(walk.operation_at < walk.due_operations.count);
        walk.operation_at += 1;
        walk.step = if (walk.operation_at < walk.due_operations.count) .operation_ask else .switch_read;
    }

    fn stop(walk: *Walk, failure: store.Failure) void {
        assert(walk.step == .list_ask or walk.step == .operations_ask);
        assert(!walk.out);
        walk.failure = failure;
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
        assert(walk.asking());
        walk.out = false;
        const got = response catch return walk.skipOrStop();
        if (got.status == 403) {
            walk.step = .refused;
            return;
        }
        if (got.status != 200) return walk.skipOrStop();
        // Only the operations' list vouches for the read: the dens' answers are kept for an
        // hour, and taking their Expires would hold the operations back as long.
        if (walk.step == .operations_ask) walk.expires = cache.expiresAt(got.headers.expires, wall);
        switch (walk.step) {
            .list_ask => {
                walk.listed_count = dens.parseDens(got.body, &walk.listed) catch |err| return walk.stop(failureOf(err));
                walk.step = .list_store;
            },
            .operations_ask => {
                walk.operations_count = dens.parseOperations(got.body, &walk.operations) catch |err| return walk.stop(failureOf(err));
                walk.step = .operations_store;
            },
            .den_ask => {
                dens.parseDen(got.body, &walk.den) catch return walk.nextDen();
                // A detail of another den than the one asked for is never stored.
                if (walk.den.id != walk.due_dens.ids[walk.den_at]) return walk.nextDen();
                walk.step = .den_store;
            },
            .operation_ask => {
                dens.parseOperation(got.body, &walk.operation) catch return walk.nextOperation();
                if (!std.mem.eql(u8, &walk.operation.id, &walk.due_operations.ids[walk.operation_at])) return walk.nextOperation();
                walk.step = .operation_store;
            },
            else => unreachable,
        }
    }

    fn failureOf(err: dens.ParseError) store.Failure {
        const result: store.Failure = if (err == error.TooMany) .too_many else .failed;
        assert(result == .too_many or result == .failed);
        assert(@backingInt(result) >= 1);
        return result;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const list_body = "{\"mercenary_dens\":[{\"id\":11,\"planet_id\":40000002},{\"id\":12,\"planet_id\":40000003}]}";
const operations_body = "{\"operations\":[{\"id\":\"0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0\",\"mercenary_den_id\":11}]}";
const operation_id = "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0";

fn denBody(buffer: []u8, id: u64) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"id\":{d},\"type_id\":85230,\"state\":\"Running\",\"skyhook\":{{\"id\":5,\"corporation_id\":98000001," ++
        "\"planet_id\":40000002}},\"infomorphs\":{{\"amount\":3}},\"evolution\":{{\"anarchy\":{{\"amount\":1,\"level\":\"Level1\"}}," ++
        "\"development\":{{\"amount\":2,\"level\":\"Level2\"}}}}}}", .{id}) catch unreachable;
}

const operation_body = "{\"id\":\"0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0\",\"mercenary_den_id\":11,\"dungeon_type_id\":7,\"expires\":\"2026-12-31T00:00:00Z\",\"state\":\"Available\"}";

fn respond(walk: *Walk, status: u16, body: []const u8) void {
    var response: answer.Response = .{ .status = status, .body = body, .headers = .{} };
    walk.onAnswer(&response, 1_800_000_000);
}

fn expectAsk(walk: *Walk, expected: route.Route, den: u64) !void {
    const action = walk.next();
    try testing.expectEqual(expected, action.ask.route);
    try testing.expectEqual(den, action.ask.den);
}

fn expectStore(walk: *Walk, tag: std.meta.Tag(Job)) !Job {
    const action = walk.next();
    try testing.expectEqual(tag, std.meta.activeTag(action.store));
    return action.store;
}

test "dens walk: the list when due, each den due, the operations and each one's detail, then the switch" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    var buffer: [512]u8 = undefined;
    walk.start(7, 3, .live);
    const began = try expectStore(walk, .begin);
    began.begin.out.* = true;
    walk.onStored(1);
    try expectAsk(walk, .dens, 0);
    respond(walk, 200, list_body);
    const listed = try expectStore(walk, .list);
    try testing.expectEqual(@as(usize, 2), listed.list.rows.len);
    walk.onStored(1);
    const due = try expectStore(walk, .due_dens);
    due.due_dens.out.* = .{ .count = 2, .ids = .{ 11, 12 } ++ @as([details_max - 2]u64, @splat(0)) };
    walk.onStored(1);
    try expectAsk(walk, .den, 11);
    respond(walk, 200, denBody(&buffer, 11));
    const first = try expectStore(walk, .den);
    try testing.expectEqual(@as(u64, 11), first.den.den_id);
    try testing.expectEqual(@as(i64, 3), first.den.den.infomorphs);
    walk.onStored(1);
    // A detail of another den is skipped, never stored as this one.
    try expectAsk(walk, .den, 12);
    respond(walk, 200, denBody(&buffer, 11));
    try expectAsk(walk, .den_operations, 0);
    respond(walk, 200, operations_body);
    _ = try expectStore(walk, .operations);
    walk.onStored(1);
    const due_operations = try expectStore(walk, .due_operations);
    due_operations.due_operations.out.count = 1;
    @memcpy(&due_operations.due_operations.out.ids[0], operation_id);
    walk.onStored(1);
    const asked = walk.next();
    try testing.expectEqualStrings(operation_id, asked.ask.operation.?);
    respond(walk, 200, operation_body);
    const stored = try expectStore(walk, .operation);
    try testing.expectEqual(dens.OperationState.available, stored.operation.operation.state);
    walk.onStored(1);
    const switched = try expectStore(walk, .switch_read);
    try testing.expect(switched.switch_read.expires > 1_800_000_000);
    walk.onStored(1);
    try testing.expect(!walk.running());
    try testing.expectEqual(Result.switched, walk.result);
}

test "dens walk: a list not due goes to the details, and none due goes on to the operations" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    walk.start(7, 3, .background);
    _ = try expectStore(walk, .begin);
    walk.onStored(1);
    const due = try expectStore(walk, .due_dens);
    due.due_dens.out.count = 0;
    walk.onStored(1);
    try expectAsk(walk, .den_operations, 0);
    respond(walk, 200, "{\"operations\":[]}");
    _ = try expectStore(walk, .operations);
    walk.onStored(1);
    _ = try expectStore(walk, .due_operations);
    walk.onStored(1);
    _ = try expectStore(walk, .switch_read);
    walk.onStored(1);
    try testing.expectEqual(Result.switched, walk.result);
}

test "dens walk: too many, a failure, a refusal and a lost character each end the read" {
    const static = struct {
        var walk: Walk = .{};
        var body: [4096]u8 = undefined;
    };
    const walk = &static.walk;
    // Seventeen dens: too many, noted; nothing of the list is stored.
    var writer: std.Io.Writer = .fixed(&static.body);
    writer.writeAll("{\"mercenary_dens\":[") catch unreachable;
    for (0..dens.dens_max + 1) |index| writer.print("{s}{{\"id\":{d},\"planet_id\":1}}", .{ if (index == 0) "" else ",", index + 1 }) catch unreachable;
    writer.writeAll("]}") catch unreachable;
    walk.start(7, 3, .live);
    const began = try expectStore(walk, .begin);
    began.begin.out.* = true;
    walk.onStored(1);
    try expectAsk(walk, .dens, 0);
    respond(walk, 200, writer.buffered());
    const stopped = try expectStore(walk, .stop);
    try testing.expectEqual(store.Failure.too_many, stopped.stop.failure);
    walk.onStored(1);
    try testing.expectEqual(Result.stopped, walk.result);
    // The operations' list failing stops the read as failed.
    walk.start(7, 3, .live);
    _ = try expectStore(walk, .begin);
    walk.onStored(1);
    _ = try expectStore(walk, .due_dens);
    walk.onStored(1);
    try expectAsk(walk, .den_operations, 0);
    respond(walk, 502, "");
    try testing.expectEqual(store.Failure.failed, (try expectStore(walk, .stop)).stop.failure);
    walk.onStored(1);
    // A 403 on a detail refuses the read.
    walk.start(7, 3, .live);
    _ = try expectStore(walk, .begin);
    walk.onStored(1);
    const due = try expectStore(walk, .due_dens);
    due.due_dens.out.count = 1;
    due.due_dens.out.ids[0] = 11;
    walk.onStored(1);
    try expectAsk(walk, .den, 11);
    respond(walk, 403, "");
    _ = try expectStore(walk, .refused);
    walk.onStored(1);
    try testing.expectEqual(Result.refused, walk.result);
    // A store that writes nothing: the character went. One that fails: nothing noted.
    walk.start(7, 3, .live);
    _ = try expectStore(walk, .begin);
    walk.onStored(0);
    try testing.expectEqual(Result.gone, walk.result);
    walk.start(7, 3, .live);
    _ = try expectStore(walk, .begin);
    walk.onStored(null);
    try testing.expectEqual(Result.store_failed, walk.result);
}

test "dens walk: a detail that is gone, unreadable or refused by the queue is skipped" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    walk.start(7, 3, .live);
    _ = try expectStore(walk, .begin);
    walk.onStored(1);
    const due = try expectStore(walk, .due_dens);
    due.due_dens.out.* = .{ .count = 3, .ids = .{ 11, 12, 13 } ++ @as([details_max - 3]u64, @splat(0)) };
    walk.onStored(1);
    try expectAsk(walk, .den, 11);
    respond(walk, 404, "");
    try expectAsk(walk, .den, 12);
    respond(walk, 200, "{\"id\":12}");
    try expectAsk(walk, .den, 13);
    walk.onRefusedAsk();
    try expectAsk(walk, .den_operations, 0);
    // The list refused by the queue stops the read.
    walk.onRefusedAsk();
    _ = try expectStore(walk, .stop);
    walk.onStored(1);
    try testing.expectEqual(Result.stopped, walk.result);
}

test "dens walk: only the operations' list vouches for the read, not the dens' hour" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    var buffer: [512]u8 = undefined;
    walk.start(7, 3, .live);
    const began = try expectStore(walk, .begin);
    began.begin.out.* = true;
    walk.onStored(1);
    try expectAsk(walk, .dens, 0);
    // ESI keeps the dens' list and their details for an hour.
    var hour: answer.Response = .{ .status = 200, .body = list_body, .headers = .{ .expires = "Fri, 15 Jan 2027 09:00:00 GMT" } };
    walk.onAnswer(&hour, 1_800_000_000);
    _ = try expectStore(walk, .list);
    walk.onStored(1);
    const due = try expectStore(walk, .due_dens);
    due.due_dens.out.count = 1;
    due.due_dens.out.ids[0] = 11;
    walk.onStored(1);
    try expectAsk(walk, .den, 11);
    hour.body = denBody(&buffer, 11);
    walk.onAnswer(&hour, 1_800_000_000);
    _ = try expectStore(walk, .den);
    walk.onStored(1);
    try expectAsk(walk, .den_operations, 0);
    respond(walk, 200, "{\"operations\":[]}");
    _ = try expectStore(walk, .operations);
    walk.onStored(1);
    _ = try expectStore(walk, .due_operations);
    walk.onStored(1);
    const switched = try expectStore(walk, .switch_read);
    // The operations' answer gave no Expires: its default, a minute, not the dens' hour.
    try testing.expectEqual(@as(i64, 1_800_000_060), switched.switch_read.expires);
}
