//! One read of a corporation's projects, step by step (roadmap core 74, second part): a
//! state machine a character's read job (src/esi/character_reads.zig) drives with its own
//! token, as the contracts' walk.
//!
//! Job:
//!   In order: take a new read number for the corporation's list, which also gives the
//!   cursor kept from the last read; read the list from that cursor, a page at a time,
//!   storing each page's projects with the cursor it gives in one statement, until a page
//!   comes back empty; ask which projects' details are due, and read and store each; then
//!   mark the read whole.
//!
//!   More than `projects_pages_max` pages stop the read with a noted `too_many`, which
//!   the notifications page tells; the cursor stays where the last page left it, so the
//!   next read goes on from there. When ESI refuses a kept cursor (a 400, 404 or 422 for
//!   the read's first page), the list is set back to its start once, as a quiet read. A
//!   failed page, or one that can't be read, stops the read with `failed`; a failed or
//!   unreadable detail is skipped, so its project's end is not told on old words. A 403
//!   marks the read refused until a new grant. A store that fails ends the read with
//!   nothing noted; one that writes nothing means the character, its token, its tick or
//!   its corporation went.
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
//!   projects_pages_max, projects_page_rows_max, projects_details_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const route = @import("route.zig");
const answer = @import("answer.zig");
const queue = @import("queue.zig");
const rate = @import("limits.zig");
const cache = @import("cache.zig");
const projects = @import("projects.zig");
const store = @import("projects_store.zig");

pub const pages_max = constants.projects_pages_max;
pub const details_max = store.details_max;

comptime {
    assert(pages_max >= 1 and pages_max <= 100);
    assert(details_max >= 1 and details_max <= std.math.maxInt(u8));
}

/// What `DueDetails` gave back: the projects whose details to read.
pub const DueList = struct {
    count: u8 = 0,
    rows: [details_max]store.Due = undefined,
};

/// What the store is asked to do. Every result is a row count: 0 means nothing was found
/// or written.
pub const Job = union(enum) {
    /// A new read number, the corporation and the cursor kept, decoded into `out`.
    begin: struct { character_id: u32, user_id: u64, out: *store.Begun },
    /// A page's projects and the cursor to read after next (null keeps the one there).
    page: struct { head: store.Head, rows: []const projects.Project, after: ?[]const u8 },
    restart: struct { head: store.Head },
    /// The projects whose details are due, decoded into `out`.
    due: struct { head: store.Head, out: *DueList },
    detail: struct { head: store.Head, number: u64, project: *const projects.Project },
    switch_read: struct { head: store.Head, expires: i64 },
    stop: struct { head: store.Head, failure: store.Failure, expires: i64 },
    /// A 403: the read is refused until a new grant.
    refused: struct { character_id: u32, user_id: u64 },
};

/// How a read ended.
pub const Result = enum(u8) { switched, stopped, refused, store_failed, gone };

pub const Ask = struct {
    route: route.Route,
    lane: rate.Lane,
    /// The corporation the path names.
    subject: u32,
    /// The cursor a page reads after; null for a detail.
    cursor: ?[]const u8,
    /// The project a detail names; null for a page.
    project: ?*const [projects.uuid_size]u8,
};

pub const Action = union(enum) {
    store: Job,
    ask: Ask,
};

const Step = enum(u8) { begin, page_ask, page_store, restart, due, detail_ask, detail_store, switch_read, stop, refused, done };

pub const Walk = struct {
    character_id: u32 = 0,
    user_id: u64 = 0,
    lane: rate.Lane = .background,
    step: Step = .done,
    result: Result = .gone,
    /// An action is out: its result is awaited.
    out: bool = false,
    /// The read number, the corporation, and the cursor the next page reads after.
    begun: store.Begun = .{},
    /// The list was set back to its start in this read.
    restarted: bool = false,
    /// Pages stored in this read, since its start or its restart.
    pages: u16 = 0,
    /// The latest Expires of the read's answers, Unix seconds.
    expires: i64 = 0,
    failure: store.Failure = .failed,
    /// The page in hand and the cursor it gave.
    rows_count: u16 = 0,
    rows: [projects.page_rows_max]projects.Project = undefined,
    after: projects.Cursor = .{},
    /// The details due, the one in hand, and its answer.
    due: DueList = .{},
    due_at: u8 = 0,
    detail: projects.Project = .{},

    /// Starts a read of `character_id`'s corporation's projects, in `lane`.
    pub fn start(walk: *Walk, character_id: u32, user_id: u64, lane: rate.Lane) void {
        assert(character_id >= 1 and character_id <= route.id_max);
        assert(user_id >= 1);
        walk.character_id = character_id;
        walk.user_id = user_id;
        walk.lane = lane;
        walk.step = .begin;
        walk.out = false;
        walk.begun = .{};
        walk.restarted = false;
        walk.pages = 0;
        walk.expires = 0;
        walk.rows_count = 0;
        walk.after = .{};
        walk.due.count = 0;
        walk.due_at = 0;
        assert(walk.running());
    }

    pub fn running(walk: *const Walk) bool {
        assert(walk.rows_count <= projects.page_rows_max);
        assert(walk.due_at <= walk.due.count and walk.due.count <= details_max);
        assert(walk.step != .done or !walk.out);
        return walk.step != .done;
    }

    fn head(walk: *const Walk) store.Head {
        assert(walk.step != .begin and walk.step != .refused);
        assert(walk.begun.read >= 1 and walk.begun.read <= std.math.maxInt(i64));
        return .{ .character_id = walk.character_id, .user_id = walk.user_id, .corporation_id = walk.begun.corporation_id, .read = @intCast(walk.begun.read) };
    }

    /// What to do now.
    pub fn next(walk: *Walk) Action {
        assert(walk.running());
        assert(!walk.out);
        const action: Action = switch (walk.step) {
            .begin => .{ .store = .{ .begin = .{ .character_id = walk.character_id, .user_id = walk.user_id, .out = &walk.begun } } },
            .page_ask => .{ .ask = .{ .route = .corporation_projects, .lane = walk.lane, .subject = walk.begun.corporation_id, .cursor = walk.begun.after.slice().?, .project = null } },
            .page_store => .{ .store = .{ .page = .{ .head = walk.head(), .rows = walk.rows[0..walk.rows_count], .after = walk.after.slice() } } },
            .restart => .{ .store = .{ .restart = .{ .head = walk.head() } } },
            .due => .{ .store = .{ .due = .{ .head = walk.head(), .out = &walk.due } } },
            .detail_ask => .{ .ask = .{ .route = .corporation_project, .lane = walk.lane, .subject = walk.begun.corporation_id, .cursor = null, .project = &walk.due.rows[walk.due_at].id } },
            .detail_store => .{ .store = .{ .detail = .{ .head = walk.head(), .number = walk.due.rows[walk.due_at].number, .project = &walk.detail } } },
            .switch_read => .{ .store = .{ .switch_read = .{ .head = walk.head(), .expires = walk.expires } } },
            .stop => .{ .store = .{ .stop = .{ .head = walk.head(), .failure = walk.failure, .expires = walk.expires } } },
            .refused => .{ .store = .{ .refused = .{ .character_id = walk.character_id, .user_id = walk.user_id } } },
            .done => unreachable,
        };
        walk.out = true;
        return action;
    }

    /// The ask `next` gave couldn't be queued for good: a page stops the read as failed,
    /// a detail is skipped.
    pub fn onRefusedAsk(walk: *Walk) void {
        assert(walk.out);
        assert(walk.step == .page_ask or walk.step == .detail_ask);
        walk.out = false;
        if (walk.step == .page_ask) return walk.stop(.failed);
        walk.nextDetail();
    }

    /// The store job `next` gave ended: its row count, or null when it failed.
    pub fn onStored(walk: *Walk, rows: ?u32) void {
        assert(walk.out and walk.running());
        assert(walk.step != .page_ask and walk.step != .detail_ask);
        walk.out = false;
        const count = rows orelse return walk.finish(.store_failed);
        // Every store finds its list, or the character, its token or its tick went.
        if (count == 0) return walk.finish(.gone);
        switch (walk.step) {
            .begin => {
                assert(walk.begun.read >= 1 and walk.begun.corporation_id >= 1);
                walk.step = .page_ask;
            },
            .page_store => walk.afterPage(),
            .restart => {
                walk.begun.after.bytes[0] = '0';
                walk.begun.after.len = 1;
                walk.restarted = true;
                walk.pages = 0;
                walk.step = .page_ask;
            },
            .due => {
                walk.due_at = 0;
                walk.step = if (walk.due.count > 0) .detail_ask else .switch_read;
            },
            .detail_store => walk.nextDetail(),
            .switch_read => walk.finish(.switched),
            .stop => walk.finish(.stopped),
            .refused => walk.finish(.refused),
            .page_ask, .detail_ask, .done => unreachable,
        }
    }

    /// A page is stored: on to the next one from its cursor, or to the details when it
    /// gave none, or a stop past the bound.
    fn afterPage(walk: *Walk) void {
        assert(walk.step == .page_store);
        assert(walk.rows_count >= 1);
        walk.pages += 1;
        const after = walk.after.slice() orelse {
            walk.step = .due;
            return;
        };
        @memcpy(walk.begun.after.bytes[0..after.len], after);
        walk.begun.after.len = @intCast(after.len);
        walk.step = .page_ask;
    }

    fn nextDetail(walk: *Walk) void {
        assert(walk.step == .detail_ask or walk.step == .detail_store);
        assert(walk.due_at < walk.due.count);
        walk.due_at += 1;
        walk.step = if (walk.due_at < walk.due.count) .detail_ask else .switch_read;
    }

    fn stop(walk: *Walk, failure: store.Failure) void {
        assert(walk.step == .page_ask or walk.step == .page_store);
        assert(walk.begun.read >= 1 and !walk.out);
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
        assert(walk.step == .page_ask or walk.step == .detail_ask);
        walk.out = false;
        const got = response catch {
            if (walk.step == .page_ask) return walk.stop(.failed);
            return walk.nextDetail();
        };
        if (got.status == 403) {
            walk.step = .refused;
            return;
        }
        if (got.status == 200) walk.expires = @max(walk.expires, cache.expiresAt(got.headers.expires, wall));
        if (walk.step == .page_ask) walk.onPage(got) else walk.onDetail(got);
    }

    fn onPage(walk: *Walk, got: *const answer.Response) void {
        assert(walk.step == .page_ask);
        assert(got.status != 403);
        if (got.status != 200) {
            const cursor_refused = got.status == 400 or got.status == 404 or got.status == 422;
            const kept = !std.mem.eql(u8, walk.begun.after.slice().?, "0");
            if (cursor_refused and kept and walk.pages == 0 and !walk.restarted) {
                walk.step = .restart;
                return;
            }
            return walk.stop(.failed);
        }
        walk.rows_count = 0;
        walk.rows_count = projects.parsePage(got.body, &walk.rows, &walk.after) catch |err| {
            return walk.stop(if (err == error.RowsTooMany) .too_many else .failed);
        };
        // An empty page ends the list: on to the details. A page past the bound is never
        // stored: the next read goes on from the last one stored.
        if (walk.rows_count > 0 and walk.pages >= pages_max) return walk.stop(.too_many);
        walk.step = if (walk.rows_count == 0) .due else .page_store;
    }

    fn onDetail(walk: *Walk, got: *const answer.Response) void {
        assert(walk.step == .detail_ask);
        assert(walk.due_at < walk.due.count);
        if (got.status != 200) return walk.nextDetail();
        projects.parseDetail(got.body, &walk.detail) catch return walk.nextDetail();
        // A detail of another project than the one asked for is never stored.
        if (!std.ascii.eqlIgnoreCase(&walk.detail.id, &walk.due.rows[walk.due_at].id)) return walk.nextDetail();
        walk.step = .detail_store;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const uuid_a = "00000000-0000-0000-0000-00000000000a";

inline fn project(comptime id: []const u8, comptime state: []const u8) []const u8 {
    return "{\"id\":\"" ++ id ++ "\",\"name\":\"n\",\"state\":\"" ++ state ++ "\",\"progress\":{\"current\":1,\"desired\":2}," ++
        "\"last_modified\":\"2026-12-26T10:00:00Z\"}";
}

fn respond(walk: *Walk, status: u16, body: []const u8) void {
    var response: answer.Response = .{ .status = status, .body = body, .headers = .{ .expires = "Sat, 26 Dec 2026 10:05:00 GMT" } };
    walk.onAnswer(&response, 1_798_279_200);
}

fn expectStore(walk: *Walk, tag: std.meta.Tag(Job)) !Job {
    const action = walk.next();
    try testing.expectEqual(tag, std.meta.activeTag(action.store));
    return action.store;
}

fn begin(walk: *Walk, after: []const u8) !void {
    assert(after.len >= 1 and after.len <= projects.cursor_size_max);
    walk.start(7, 3, .background);
    assert(walk.step == .begin);
    const began = try expectStore(walk, .begin);
    began.begin.out.* = .{ .read = 4, .corporation_id = 98_000_001 };
    @memcpy(began.begin.out.after.bytes[0..after.len], after);
    began.begin.out.after.len = @intCast(after.len);
    walk.onStored(1);
}

test "projects walk: pages go on from each cursor, then the details due, then the switch" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    try begin(walk, "0");
    const first = walk.next().ask;
    try testing.expectEqual(route.Route.corporation_projects, first.route);
    try testing.expectEqual(@as(u32, 98_000_001), first.subject);
    try testing.expectEqualStrings("0", first.cursor.?);
    respond(walk, 200, "{\"projects\":[" ++ project(uuid_a, "Active") ++ "],\"cursor\":{\"after\":\"c1\"}}");
    const page = try expectStore(walk, .page);
    try testing.expectEqual(@as(usize, 1), page.page.rows.len);
    try testing.expectEqualStrings("c1", page.page.after.?);
    walk.onStored(1);
    try testing.expectEqualStrings("c1", walk.next().ask.cursor.?);
    respond(walk, 200, "{\"projects\":[],\"cursor\":{\"after\":\"c1\"}}");
    const due = try expectStore(walk, .due);
    due.due.out.count = 1;
    due.due.out.rows[0] = .{ .number = 9, .id = uuid_a.* };
    walk.onStored(2);
    const detail = walk.next().ask;
    try testing.expectEqual(route.Route.corporation_project, detail.route);
    try testing.expectEqualStrings(uuid_a, detail.project.?);
    respond(walk, 200, comptime project(uuid_a, "Active")[0 .. project(uuid_a, "Active").len - 1] ++ ",\"details\":{\"expires\":\"2026-12-30T10:00:00Z\"}}");
    const stored = try expectStore(walk, .detail);
    try testing.expectEqual(@as(u64, 9), stored.detail.number);
    try testing.expectEqual(@as(?i64, 1_798_624_800), stored.detail.project.expires);
    walk.onStored(1);
    const switched = try expectStore(walk, .switch_read);
    try testing.expect(switched.switch_read.expires > 1_798_279_200);
    walk.onStored(1);
    try testing.expect(!walk.running());
    try testing.expectEqual(Result.switched, walk.result);
}

test "projects walk: a refused kept cursor starts again once; too many pages stop with the cursor moved" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    try begin(walk, "kept");
    _ = walk.next().ask;
    respond(walk, 400, "");
    _ = try expectStore(walk, .restart);
    walk.onStored(1);
    try testing.expectEqualStrings("0", walk.next().ask.cursor.?);
    // From the start, a refusal is a failure.
    respond(walk, 400, "");
    try testing.expectEqual(store.Failure.failed, (try expectStore(walk, .stop)).stop.failure);
    walk.onStored(1);
    try testing.expectEqual(Result.stopped, walk.result);
    // A page past the bound stops the read; each page's cursor was kept as it came.
    try begin(walk, "0");
    var page: u16 = 0;
    while (page < pages_max) : (page += 1) {
        _ = walk.next().ask;
        respond(walk, 200, "{\"projects\":[" ++ project(uuid_a, "Active") ++ "],\"cursor\":{\"after\":\"c\"}}");
        _ = try expectStore(walk, .page);
        walk.onStored(1);
    }
    // The page after the bound, empty, ends the list; one with a project stops the read.
    _ = walk.next().ask;
    respond(walk, 200, "{\"projects\":[]}");
    _ = try expectStore(walk, .due);
    try begin(walk, "0");
    page = 0;
    while (page < pages_max) : (page += 1) {
        _ = walk.next().ask;
        respond(walk, 200, "{\"projects\":[" ++ project(uuid_a, "Active") ++ "],\"cursor\":{\"after\":\"c\"}}");
        _ = try expectStore(walk, .page);
        walk.onStored(1);
    }
    _ = walk.next().ask;
    respond(walk, 200, "{\"projects\":[" ++ project(uuid_a, "Active") ++ "],\"cursor\":{\"after\":\"c\"}}");
    try testing.expectEqual(store.Failure.too_many, (try expectStore(walk, .stop)).stop.failure);
}

test "projects walk: a 403, a bad page, a failed or foreign detail, and a lost list each end by name" {
    const static = struct {
        var walk: Walk = .{};
    };
    const walk = &static.walk;
    try begin(walk, "0");
    _ = walk.next().ask;
    respond(walk, 403, "");
    _ = try expectStore(walk, .refused);
    walk.onStored(null);
    try testing.expectEqual(Result.store_failed, walk.result);
    try begin(walk, "0");
    _ = walk.next().ask;
    respond(walk, 200, "{\"projects\":[{}]}");
    try testing.expectEqual(store.Failure.failed, (try expectStore(walk, .stop)).stop.failure);
    walk.onStored(0);
    try testing.expectEqual(Result.gone, walk.result);
    // Details: a 500, then another project's, then an ask the queue refuses: all skipped.
    try begin(walk, "c");
    _ = walk.next().ask;
    respond(walk, 200, "{\"projects\":[]}");
    const due = try expectStore(walk, .due);
    due.due.out.count = 3;
    for (&due.due.out.rows, 0..) |*row, index| row.* = .{ .number = index + 1, .id = uuid_a.* };
    walk.onStored(4);
    _ = walk.next().ask;
    respond(walk, 500, "");
    _ = walk.next().ask;
    respond(walk, 200, project("00000000-0000-0000-0000-00000000000b", "Active"));
    _ = walk.next().ask;
    walk.onRefusedAsk();
    _ = try expectStore(walk, .switch_read);
}
