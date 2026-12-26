//! One read of a contracts list, step by step (roadmap core 74): a state machine a
//! character's read job (src/esi/character_reads.zig) drives with its own token, as the
//! planets' walk.
//!
//! Job:
//!   In order: take a new read number for the list, which also names it (the character,
//!   or its corporation now); read every page through src/esi/pages.zig, one at a time,
//!   storing each page's contracts in batches of `batch_rows_max` as it comes; then mark
//!   the read whole. Pages go without stored ETags: a read is judged only when whole, so a
//!   304 for one page would have nothing to stand for.
//!
//!   More than `contracts_pages_max` pages stop the read with a noted `too_many`, which
//!   the notifications page tells; a failed page, a reply that can't be read, or pages
//!   that changed under the read, stop it with `failed`. Either way nothing is asked again
//!   before ESI's Expires and the part's gap. A 403 marks the read refused until a new
//!   grant; a 401 counts as a failed page, since one access token may run out mid-read. A
//!   store that fails ends the read with nothing noted; one that writes nothing means the
//!   character, its token, its tick or its corporation went.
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
//!   contracts_pages_max, contracts_page_rows_max, contracts_batch_rows_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const route = @import("route.zig");
const answer = @import("answer.zig");
const queue = @import("queue.zig");
const rate = @import("limits.zig");
const pages = @import("pages.zig");
const contracts = @import("contracts.zig");
const store = @import("contracts_store.zig");

pub const pages_max = constants.contracts_pages_max;
pub const batch_rows_max = store.batch_rows_max;

comptime {
    assert(pages_max >= 1 and pages_max <= pages.pages_max);
    assert(contracts.page_rows_max % batch_rows_max == 0);
}

/// What `Begin` gave back: the read number and the list's owner.
pub const Begun = struct { read: u64 = 0, owner_id: u32 = 0 };

/// What the store is asked to do. Every result is a row count: 0 means nothing was found
/// or written.
pub const Job = union(enum) {
    /// A new read number and the owner, decoded into `out`.
    begin: struct { character_id: u32, user_id: u64, corporation: bool, out: *Begun },
    batch: struct { head: store.Head, rows: []const contracts.Contract },
    switch_read: struct { head: store.Head, expires: i64 },
    stop: struct { head: store.Head, failure: store.Failure, expires: i64 },
    /// A 403: the read is refused until a new grant.
    refused: struct { character_id: u32, user_id: u64, corporation: bool },
};

/// How a read ended.
pub const Result = enum(u8) { switched, stopped, refused, store_failed, gone };

pub const Ask = struct {
    route: route.Route,
    lane: rate.Lane,
    /// The character, or the corporation, the path names.
    subject: u32,
    page: u16,
};

pub const Action = union(enum) {
    store: Job,
    ask: Ask,
    /// Nothing may go now: ask again at the next tick.
    wait,
};

const Step = enum(u8) { begin, pages, batch, switch_read, stop, refused, done };

pub const Walk = struct {
    character_id: u32 = 0,
    user_id: u64 = 0,
    corporation: bool = false,
    lane: rate.Lane = .background,
    step: Step = .done,
    result: Result = .gone,
    /// An action is out: its result is awaited.
    out: bool = false,
    begun: Begun = .{},
    /// The latest Expires of the read's pages, Unix seconds.
    expires: i64 = 0,
    failure: store.Failure = .failed,
    reader: pages.Read = undefined,
    asked: pages.Ask = undefined,
    /// The page in hand: its contracts, the first not yet stored, and whether it is the
    /// read's last page.
    rows_count: u16 = 0,
    batch_at: u16 = 0,
    last: bool = false,
    rows: [contracts.page_rows_max]contracts.Contract = undefined,

    /// Starts a read of `character_id`'s own list, or by `corporation` its corporation's,
    /// in `lane`.
    pub fn start(walk: *Walk, character_id: u32, user_id: u64, corporation: bool, lane: rate.Lane) void {
        assert(character_id >= 1 and character_id <= route.id_max);
        assert(user_id >= 1);
        walk.character_id = character_id;
        walk.user_id = user_id;
        walk.corporation = corporation;
        walk.lane = lane;
        walk.step = .begin;
        walk.out = false;
        walk.begun = .{};
        walk.expires = 0;
        walk.rows_count = 0;
        walk.batch_at = 0;
        walk.last = false;
        assert(walk.running());
    }

    pub fn running(walk: *const Walk) bool {
        assert(walk.batch_at <= walk.rows_count and walk.rows_count <= contracts.page_rows_max);
        assert(walk.step != .done or !walk.out);
        return walk.step != .done;
    }

    fn head(walk: *const Walk) store.Head {
        assert(walk.step != .begin and walk.step != .refused);
        assert(walk.begun.read >= 1 and walk.begun.read <= std.math.maxInt(i64));
        return .{ .character_id = walk.character_id, .user_id = walk.user_id, .corporation = walk.corporation, .owner_id = walk.begun.owner_id, .read = @intCast(walk.begun.read) };
    }

    /// What to do now, at `wall` (Unix seconds).
    pub fn next(walk: *Walk, wall: i64) Action {
        assert(walk.running());
        assert(!walk.out);
        const action: Action = switch (walk.step) {
            .begin => .{ .store = .{ .begin = .{ .character_id = walk.character_id, .user_id = walk.user_id, .corporation = walk.corporation, .out = &walk.begun } } },
            .pages => return walk.nextPage(wall),
            .batch => .{ .store = .{ .batch = .{ .head = walk.head(), .rows = walk.rows[walk.batch_at..][0..@min(batch_rows_max, walk.rows_count - walk.batch_at)] } } },
            .switch_read => .{ .store = .{ .switch_read = .{ .head = walk.head(), .expires = walk.expires } } },
            .stop => .{ .store = .{ .stop = .{ .head = walk.head(), .failure = walk.failure, .expires = walk.expires } } },
            .refused => .{ .store = .{ .refused = .{ .character_id = walk.character_id, .user_id = walk.user_id, .corporation = walk.corporation } } },
            .done => unreachable,
        };
        walk.out = true;
        return action;
    }

    fn nextPage(walk: *Walk, wall: i64) Action {
        assert(walk.step == .pages);
        assert(walk.begun.owner_id >= 1);
        const asked = walk.reader.next(wall) orelse return .wait;
        assert(asked.page >= 1 and asked.page <= pages.pages_max);
        walk.asked = asked;
        walk.out = true;
        return .{ .ask = .{
            .route = if (walk.corporation) .corporation_contracts else .character_contracts,
            .lane = asked.lane,
            .subject = walk.begun.owner_id,
            .page = asked.page,
        } };
    }

    /// The ask `next` gave couldn't be queued for good: the read stops as failed.
    pub fn onRefusedAsk(walk: *Walk) void {
        assert(walk.out);
        assert(walk.step == .pages);
        walk.out = false;
        _ = walk.reader.onError(walk.asked);
        walk.stop(.failed);
    }

    /// The store job `next` gave ended: its row count, or null when it failed.
    pub fn onStored(walk: *Walk, rows: ?u32) void {
        assert(walk.out and walk.running());
        assert(walk.step != .pages);
        walk.out = false;
        const count = rows orelse return walk.finish(.store_failed);
        // Every store finds its list, or the character, its token or its tick went.
        if (count == 0) return walk.finish(.gone);
        switch (walk.step) {
            .begin => {
                assert(walk.begun.read >= 1 and walk.begun.owner_id >= 1);
                walk.step = .pages;
                walk.reader = .init(walk.lane, .{});
            },
            .batch => {
                walk.batch_at += @min(batch_rows_max, walk.rows_count - walk.batch_at);
                walk.afterBatch();
            },
            .switch_read => walk.finish(.switched),
            .stop => walk.finish(.stopped),
            .refused => walk.finish(.refused),
            .pages, .done => unreachable,
        }
    }

    /// On to the page's next batch, the next page, or the switch after the last.
    fn afterBatch(walk: *Walk) void {
        assert(walk.batch_at <= walk.rows_count);
        assert(walk.begun.read >= 1);
        if (walk.batch_at < walk.rows_count) {
            walk.step = .batch;
        } else if (walk.last) {
            assert(walk.reader.state == .done);
            walk.expires = @max(walk.expires, walk.reader.expires_latest);
            walk.step = .switch_read;
        } else walk.step = .pages;
    }

    fn stop(walk: *Walk, failure: store.Failure) void {
        assert(walk.step == .pages);
        assert(walk.begun.read >= 1 and !walk.out);
        walk.failure = failure;
        walk.expires = @max(walk.expires, walk.reader.expires_latest);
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
        assert(walk.step == .pages);
        walk.out = false;
        const got = response catch {
            _ = walk.reader.onError(walk.asked);
            return walk.stop(.failed);
        };
        switch (walk.reader.onAnswer(walk.asked, got, wall)) {
            .hand_over => |hand| walk.onPage(got, hand.last),
            .stale => {},
            .restart => walk.stop(.failed),
            .failed => |err| switch (err) {
                error.PagesChanged => walk.stop(.failed),
                error.PageFailed => if (got.status == 403) {
                    walk.step = .refused;
                } else walk.stop(.failed),
                error.PagesInvalid => walk.stop(if (tooManyPages(got)) .too_many else .failed),
            },
        }
    }

    fn onPage(walk: *Walk, got: *const answer.Response, last: bool) void {
        assert(walk.step == .pages);
        assert(walk.reader.pages >= 1);
        if (walk.reader.pages > pages_max) return walk.stop(.too_many);
        walk.rows_count = 0;
        walk.batch_at = 0;
        walk.rows_count = contracts.parsePage(got.body, &walk.rows) catch return walk.stop(.failed);
        walk.last = last;
        walk.afterBatch();
    }

    /// Whether a page's X-Pages is a plain number past every route's bound.
    fn tooManyPages(got: *const answer.Response) bool {
        const text = got.headers.pages orelse return false;
        const count = std.fmt.parseInt(u32, text, 10) catch return false;
        const result = count > pages_max;
        assert(!result or count > 0);
        return result;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn page(comptime first: u32, comptime count: u32) []const u8 {
    comptime assert(first >= 1);
    comptime assert(count <= contracts.page_rows_max);
    return comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var body: []const u8 = "[";
        for (0..count) |index| {
            body = body ++ (if (index > 0) "," else "") ++ std.fmt.comptimePrint("{{\"contract_id\":{d},\"issuer_id\":1,\"issuer_corporation_id\":2," ++
                "\"for_corporation\":false,\"assignee_id\":0,\"acceptor_id\":0,\"type\":\"loan\",\"status\":\"outstanding\"," ++
                "\"availability\":\"public\",\"date_issued\":\"2026-12-26T10:00:00Z\",\"date_expired\":\"2026-12-27T10:00:00Z\"}}", .{first + index});
        }
        break :blk body ++ "]";
    };
}

fn respond(walk: *Walk, status: u16, body: []const u8, pages_header: ?[]const u8) void {
    var response: answer.Response = .{ .status = status, .body = body, .headers = .{ .pages = pages_header, .last_modified = "Sat, 26 Dec 2026 10:00:00 GMT" } };
    walk.onAnswer(&response, 1_800_000_000);
}

fn expectStore(walk: *Walk, tag: std.meta.Tag(Job)) !Job {
    const action = walk.next(1_800_000_000);
    try testing.expectEqual(tag, std.meta.activeTag(action.store));
    return action.store;
}

fn begin(walk: *Walk, corporation: bool) !void {
    walk.start(7, 3, corporation, .background);
    const began = try expectStore(walk, .begin);
    try testing.expectEqual(corporation, began.begin.corporation);
    began.begin.out.* = .{ .read = 4, .owner_id = if (corporation) 98_000_001 else 7 };
    walk.onStored(1);
}

test "contracts walk: each page stored in batches, then the switch" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    try begin(walk, true);
    const first = walk.next(1_800_000_000).ask;
    try testing.expectEqual(route.Route.corporation_contracts, first.route);
    try testing.expectEqual(@as(u32, 98_000_001), first.subject);
    try testing.expectEqual(@as(u16, 1), first.page);
    respond(walk, 200, page(1, 150), "2");
    const batch = try expectStore(walk, .batch);
    try testing.expectEqual(@as(usize, batch_rows_max), batch.batch.rows.len);
    try testing.expectEqual(@as(u32, 98_000_001), batch.batch.head.owner_id);
    try testing.expectEqual(@as(i64, 4), batch.batch.head.read);
    walk.onStored(1);
    try testing.expectEqual(@as(usize, 50), (try expectStore(walk, .batch)).batch.rows.len);
    walk.onStored(1);
    const second = walk.next(1_800_000_000).ask;
    try testing.expectEqual(@as(u16, 2), second.page);
    try testing.expectEqual(rate.Lane.background, second.lane);
    respond(walk, 200, page(151, 1), "2");
    try testing.expectEqual(@as(u32, 151), (try expectStore(walk, .batch)).batch.rows[0].contract_id);
    walk.onStored(1);
    _ = try expectStore(walk, .switch_read);
    walk.onStored(1);
    try testing.expect(!walk.running());
    try testing.expectEqual(Result.switched, walk.result);
}

test "contracts walk: an empty list switches at once; a character's own list names the character" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    try begin(walk, false);
    const ask = walk.next(1_800_000_000).ask;
    try testing.expectEqual(route.Route.character_contracts, ask.route);
    try testing.expectEqual(@as(u32, 7), ask.subject);
    respond(walk, 200, "[]", "1");
    _ = try expectStore(walk, .switch_read);
    walk.onStored(0);
    try testing.expectEqual(Result.gone, walk.result);
}

test "contracts walk: too many pages, a bad page, a 403 and a failed store each end the read by name" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    const cases = [_]struct { status: u16, body: []const u8, pages: []const u8, then: std.meta.Tag(Job) }{
        .{ .status = 200, .body = "[]", .pages = "6", .then = .stop },
        .{ .status = 200, .body = "[{}]", .pages = "1", .then = .stop },
        .{ .status = 500, .body = "", .pages = "1", .then = .stop },
        .{ .status = 401, .body = "", .pages = "1", .then = .stop },
        .{ .status = 403, .body = "", .pages = "1", .then = .refused },
        .{ .status = 200, .body = "[]", .pages = "0", .then = .stop },
    };
    for (cases, 0..) |case, index| {
        try begin(walk, false);
        _ = walk.next(1_800_000_000).ask;
        respond(walk, case.status, case.body, case.pages);
        const job = try expectStore(walk, case.then);
        if (case.then == .stop) {
            const failure: store.Failure = if (index == 0) .too_many else .failed;
            try testing.expectEqual(failure, job.stop.failure);
        }
        walk.onStored(null);
        try testing.expectEqual(Result.store_failed, walk.result);
    }
    // A page past the bound counts as too many, though page 1 alone was asked.
    try begin(walk, true);
    _ = walk.next(1_800_000_000).ask;
    respond(walk, 200, page(1, 1), "9999");
    try testing.expectEqual(store.Failure.too_many, (try expectStore(walk, .stop)).stop.failure);
    walk.onStored(1);
    try testing.expectEqual(Result.stopped, walk.result);
    // An ask the queue refuses for good stops the read as failed.
    try begin(walk, true);
    _ = walk.next(1_800_000_000).ask;
    walk.onRefusedAsk();
    try testing.expectEqual(store.Failure.failed, (try expectStore(walk, .stop)).stop.failure);
}
