//! What needs the pilot now (roadmap core 92): one list across all their characters, for
//! the front page, the most urgent first.
//!
//! Job:
//!   Read, for one person, one row a character: the industry overview's own columns
//!   (src/users/industry.zig: token, ticks, reads, slot skills, jobs and plan, through the
//!   same SQL and the same decoder), and beside them, each through its table's key, the
//!   skill queue's end, the earliest end of a job done, the plan's levels in the queue,
//!   the contracts ending within a day or waiting for the character, the dens reinforced,
//!   the operations open, and the oldest read behind it all. Then, only when a character
//!   has colonies shown, the planets page's own job (src/users/planets.zig) reads them.
//!   Nothing here reads EVE.
//!
//!   Judging stays with the pages (src/live/today_list.zig), so two pages never disagree;
//!   the statement takes the contracts page's open states and the dens' open operations
//!   (src/esi/dens.zig) from their own code.
//!
//! Inputs:
//!   Rows read back from Postgres (untrusted: every value is checked, with a named error).
//!
//! Outputs:
//!   `Job.rows` and the colonies of `Job.planets`.
//!
//! Limits: `who_max` rows, the planets page's lines.

const std = @import("std");
const assert = std.debug.assert;
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const parts = @import("../esi/character_parts.zig");
const dens = @import("../esi/dens.zig");
const contracts = @import("../esi/contracts.zig");
const planets_store = @import("../esi/planets_store.zig");
const dens_store = @import("../esi/dens_store.zig");
const contracts_store = @import("../esi/contracts_store.zig");
const ind = @import("industry.zig");
const pl = @import("planets.zig");
const contracts_type = @import("contracts.zig");

pub const who_max = ind.who_max;
pub const Who = ind.Who;

/// Seconds ahead in which a queue's or a contract's end counts as soon: a day.
pub const soon_s: i64 = 24 * 60 * 60;

/// The open operation states, as `dens.isOpen` says, for the statement.
const open_operations = blk: {
    var text: []const u8 = "";
    for (std.enums.values(dens.OperationState)) |state| {
        if (!dens.isOpen(state)) continue;
        text = text ++ (if (text.len == 0) "" else ", ") ++ std.fmt.comptimePrint("{d}", .{@backingInt(state)});
    }
    break :blk text;
};

/// The routes whose reads the list stands on, for the oldest of them.
const routes = std.fmt.comptimePrint("{d}, {d}, {d}, {d}, {d}, {d}", .{
    @backingInt(parts.Part.skills.routeOf()),        @backingInt(parts.Part.skillqueue.routeOf()),
    @backingInt(parts.Part.industry_jobs.routeOf()), planets_store.route_number,
    dens_store.route_number,                         contracts_store.character_route,
});

const ending_where = "ct.issuer_id = c.character_id AND ct.expires_at <= to_timestamp($2 + " ++
    std.fmt.comptimePrint("{d}", .{soon_s}) ++ ")";
const waiting_where = std.fmt.comptimePrint("ct.status = {d} AND ct.assignee_id = c.character_id AND ct.issuer_id <> c.character_id", .{
    @backingInt(contracts.Status.outstanding),
});

/// The columns read before the industry overview's.
const extra_select = "tq.ends, tq.unfinished, tq.paused, rq.q_read, rq.q_expires, rq.q_refused, rq.oldest, td.first, tpq.queued, " ++
    "tc.ending, tc.ending_first, tc.waiting, tc.waiting_first, tdn.reinforced, tdn.until, top.open, top.first, " ++
    "EXISTS (SELECT 1 FROM character_planets p WHERE p.character_id = c.character_id AND p.shown > 0), ";

const extra_types = [_]query.Type{
    .int8, .int8, .bool, .int8, .int8, .bool, .int8, .int8, .int8,
    .int8, .int8, .int8, .int8, .int8, .int8, .int8, .int8, .bool,
};

/// Each of the extra columns' relations, through its table's key; `$2` is now.
const extra_from = " CROSS JOIN LATERAL (SELECT extract(epoch FROM max(q.finishes_at) FILTER (WHERE q.finishes_at > to_timestamp($2)))::int8 AS ends, " ++
    "count(*) FILTER (WHERE q.finishes_at IS NULL OR q.finishes_at > to_timestamp($2)) AS unfinished, " ++
    "coalesce(bool_or(q.finishes_at IS NULL), false) AS paused FROM character_queue q WHERE q.character_id = c.character_id) tq" ++
    " CROSS JOIN LATERAL (SELECT " ++ ind.storedAggregates(.skillqueue, "q") ++ ", extract(epoch FROM min(x.read_at))::int8 AS oldest " ++
    "FROM esi_reads x WHERE x.route IN (" ++ routes ++ ") AND x.subject = c.character_id AND x.page = 0) rq" ++
    " CROSS JOIN LATERAL (SELECT extract(epoch FROM min(j.ends_at))::int8 AS first FROM character_industry_jobs j " ++
    "WHERE j.character_id = c.character_id AND j.status IN (" ++ ind.holding ++ ") AND " ++ ind.done_where ++ ") td" ++
    " CROSS JOIN LATERAL (SELECT count(*) AS queued FROM training_plans p LEFT JOIN character_skills cs " ++
    "ON cs.character_id = p.character_id AND cs.skill_id = p.skill_id WHERE p.character_id = c.character_id " ++
    "AND p.level > coalesce(cs.trained_level, 0) AND EXISTS (SELECT 1 FROM character_queue q WHERE q.character_id = p.character_id " ++
    "AND q.skill_id = p.skill_id AND q.level >= p.level)) tpq" ++
    " CROSS JOIN LATERAL (SELECT count(*) FILTER (WHERE " ++ ending_where ++ ") AS ending, " ++
    "extract(epoch FROM min(ct.expires_at) FILTER (WHERE " ++ ending_where ++ "))::int8 AS ending_first, " ++
    "count(*) FILTER (WHERE " ++ waiting_where ++ ") AS waiting, " ++
    "extract(epoch FROM min(ct.expires_at) FILTER (WHERE " ++ waiting_where ++ "))::int8 AS waiting_first " ++
    "FROM contracts ct WHERE NOT ct.corporation AND ct.owner_id = c.character_id AND ct." ++ contracts_type.open_sql ++ ") tc" ++
    " CROSS JOIN LATERAL (SELECT count(*) AS reinforced, extract(epoch FROM min(x.reinforced_until))::int8 AS until " ++
    "FROM character_dens x WHERE x.character_id = c.character_id AND x.reinforced_until > to_timestamp($2)) tdn" ++
    " CROSS JOIN LATERAL (SELECT count(*) AS open, extract(epoch FROM min(o.expires_at))::int8 AS first " ++
    "FROM character_den_operations o WHERE o.character_id = c.character_id AND o.state IN (" ++ open_operations ++ ") " ++
    "AND (o.expires_at IS NULL OR o.expires_at > to_timestamp($2))) top";

const needs_columns = extra_types ++ ind.who_columns;

/// Person $1's characters at Unix second $2, in the industry overview's order, with what
/// each needs.
pub const Needs = query.Statement(
    blk: {
        @setEvalBranchQuota(60_000);
        break :blk "SELECT " ++ extra_select ++ ind.who_select ++ ind.who_from ++ extra_from ++ ind.who_where;
    },
    &.{ .int8, .int8 },
    &needs_columns,
);

comptime {
    assert(Needs.column_types.len == extra_types.len + ind.who_columns.len);
    assert(open_operations.len > 0 and std.mem.count(u8, routes, ",") == 5);
}

/// One character's row of `Needs`.
pub const Row = struct {
    who: Who,
    queue_ends: ?i64,
    queue_unfinished: u16,
    queue_paused: bool,
    queue: parts.Stored,
    /// The oldest read behind the list, Unix seconds; null with none.
    oldest: ?i64,
    first_done: ?i64,
    plan_queued: u16,
    ending: u16,
    ending_first: ?i64,
    waiting: u16,
    waiting_first: ?i64,
    reinforced: u16,
    reinforced_first: ?i64,
    operations: u16,
    operations_first: ?i64,
    colonies: bool,
};

pub const Error = ind.Error || error{
    /// The planets page's job failed.
    PlanetsFailed,
};

pub const Phase = enum(u8) { needs, planets };

pub const Job = struct {
    user: users.UserId,
    /// Unix seconds: the one clock of the statement and of the judging.
    now: i64,
    phase: Phase = .needs,
    query: query.Query = undefined,
    rows: [who_max]Row = undefined,
    count: u32 = 0,
    head: ind.WhoHead = .{},
    /// The colonies, read by the planets page's own job when any character has some.
    planets: pl.Job = undefined,
    planets_exchange: driver.Exchange = undefined,
    planets_read: bool = false,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy.
    pub fn init(job: *Job, user: users.UserId, now: i64) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(now > 0);
        job.* = .{ .user = user, .now = now };
        assert(job.count == 0 and !job.planets_read);
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.count == 0);
        assert(job.failure == null and job.phase == .needs);
        return .{ .context = job, .start = start, .receive = receive };
    }

    pub fn slice(job: *const Job) []const Row {
        assert(job.done and job.failure == null);
        assert(job.count <= who_max);
        return job.rows[0..job.count];
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.count == 0 and job.phase == .needs);
        const parameters: Needs.Parameters = .{ .{ .int8 = @intCast(job.user) }, .{ .int8 = job.now } };
        job.query = query.startExtended(writer, Needs, &parameters) catch |err| return job.fail(err);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.failure == null);
        if (job.phase == .planets) return job.receivePlanets(frame, writer);
        assert(job.query.state != .done);
        const step = job.query.receive(frame) catch |err| return job.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                job.take(&fields) catch |err| return job.fail(err);
                return .pending;
            },
            .done => |outcome| {
                if (outcome.sqlstate) |sqlstate| {
                    job.done = true;
                    job.sqlstate = sqlstate;
                    job.failure = error.QueryRefused;
                    return .{ .done = outcome.status };
                }
                if (!job.anyColonies()) {
                    job.done = true;
                    return .{ .done = outcome.status };
                }
                // The colonies last, by the planets page's own statements.
                job.phase = .planets;
                job.planets.init(job.user);
                job.planets_exchange = job.planets.exchange();
                job.planets_exchange.start(job.planets_exchange.context, writer) catch return job.fail(error.PlanetsFailed);
                return .pending;
            },
        }
    }

    fn receivePlanets(job: *Job, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        assert(job.phase == .planets);
        assert(job.planets.user == job.user);
        const step = job.planets_exchange.receive(job.planets_exchange.context, frame, writer) catch
            return job.fail(error.PlanetsFailed);
        switch (step) {
            .pending => return .pending,
            .done => {
                assert(job.planets.done);
                job.done = true;
                job.sqlstate = job.planets.sqlstate;
                if (job.planets.failure != null) job.failure = error.PlanetsFailed;
                job.planets_read = job.failure == null;
                return step;
            },
        }
    }

    fn anyColonies(job: *const Job) bool {
        assert(job.count <= who_max);
        assert(job.phase == .needs);
        for (job.rows[0..job.count]) |*row| {
            if (row.colonies) return true;
        }
        return false;
    }

    /// One row of `Needs`, as `query.Row.field` gives it.
    pub fn take(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .needs and !job.done);
        assert(row.taken == 0 and row.columns == needs_columns.len);
        if (job.count == who_max) return error.RowsTooMany;
        const out = &job.rows[job.count];
        try decodeExtra(out, row);
        var head: ind.WhoHead = .{};
        try ind.decodeWho(&out.who, &head, row);
        // The statement reads the ticks and the timezone once for every row.
        if (job.count > 0 and !head.same(job.head.skills_ticked, job.head.jobs_ticked, &job.head.timezone)) return error.ValueInvalid;
        job.head = head;
        job.count += 1;
        assert(row.taken == needs_columns.len);
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        return error.ExchangeFailed;
    }
};

const count_max: u64 = std.math.maxInt(u16);

fn decodeExtra(out: *Row, row: *query.Row) Error!void {
    assert(row.taken == 0);
    assert(row.columns >= extra_types.len);
    out.queue_ends = try ind.optionalTime(try row.field());
    out.queue_unfinished = @intCast(try ind.countOf(try row.field(), count_max));
    out.queue_paused = try ind.boolOf(try row.field());
    out.queue = try ind.decodeStored(row);
    out.oldest = try ind.optionalTime(try row.field());
    out.first_done = try ind.optionalTime(try row.field());
    out.plan_queued = @intCast(try ind.countOf(try row.field(), count_max));
    out.ending = @intCast(try ind.countOf(try row.field(), count_max));
    out.ending_first = try ind.optionalTime(try row.field());
    out.waiting = @intCast(try ind.countOf(try row.field(), count_max));
    out.waiting_first = try ind.optionalTime(try row.field());
    out.reinforced = @intCast(try ind.countOf(try row.field(), count_max));
    out.reinforced_first = try ind.optionalTime(try row.field());
    out.operations = @intCast(try ind.countOf(try row.field(), count_max));
    out.operations_first = try ind.optionalTime(try row.field());
    out.colonies = try ind.boolOf(try row.field());
    // A count without its time, or a time without its count, can't be read back.
    try pairCheck(out.ending, out.ending_first);
    try pairCheck(out.waiting, out.waiting_first);
    try pairCheck(out.reinforced, out.reinforced_first);
    if (out.queue_unfinished == 0 and (out.queue_paused or out.queue_ends != null)) return error.ValueInvalid;
    assert(row.taken == extra_types.len);
}

fn pairCheck(count: u16, first: ?i64) Error!void {
    assert(count <= count_max);
    assert(first == null or first.? >= 0);
    if ((count == 0) != (first == null)) return error.ValueInvalid;
}

/// The oldest read behind the list, Unix seconds; null when nothing was read.
pub fn oldest(job: *const Job) ?i64 {
    assert(job.done and job.failure == null);
    assert(job.count <= who_max);
    var result: ?i64 = null;
    for (job.rows[0..job.count]) |*row| {
        const at = row.oldest orelse continue;
        result = if (result) |earlier| @min(earlier, at) else at;
    }
    return result;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "today: the statement reads through keys, filters on the person, and keeps the overview's columns" {
    const text = Needs.text;
    try testing.expect(std.mem.startsWith(u8, text, "SELECT tq.ends, tq.unfinished, tq.paused, "));
    try testing.expect(std.mem.find(u8, text, ind.who_select) != null);
    try testing.expect(std.mem.endsWith(u8, text, ind.who_where));
    try testing.expect(std.mem.find(u8, text, "WHERE q.character_id = c.character_id") != null);
    try testing.expect(std.mem.find(u8, text, "NOT ct.corporation AND ct.owner_id = c.character_id") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE x.character_id = c.character_id AND x.reinforced_until") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE o.character_id = c.character_id AND o.state IN (1, 2)") != null);
    try testing.expect(std.mem.find(u8, text, "x.subject = c.character_id AND x.page = 0") != null);
    try testing.expectEqual(@as(usize, 2), Needs.parameter_types.len);
}

test "today: the stand-in Postgres describes the statement's columns as they are" {
    const stand_in_login = @import("../pg/stand_in_login.zig");
    try testing.expectEqual(Needs.column_types.len, stand_in_login.today_types.len);
    for (Needs.column_types, stand_in_login.today_types) |kind, letter| {
        const expected: u8 = switch (kind) {
            .bool => 'b',
            .int2 => '2',
            .int8 => '8',
            .text => 't',
            else => unreachable,
        };
        try testing.expectEqual(expected, letter);
    }
}
