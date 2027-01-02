//! What needs the pilot now (roadmap core 92): one list across all their characters, for
//! the front page, the most urgent first.
//!
//! Job:
//!   Read, for one person, one row a character, each column after its token one subquery
//!   through its table's key with its numbers joined by commas, so the statement plans
//!   and runs in about a millisecond: the person's ticks and timezone, whether the
//!   skills, the jobs and the queue were read and not refused, the oldest read behind
//!   it all, the slot skills' levels, the jobs holding slots and the done ones per class
//!   (the industry overview's own `classWhere` and `done_where`), the training plan's
//!   levels left and queued, the queue's end, the contracts ending within a day or
//!   waiting for the character, the dens reinforced and the operations open. Then, only
//!   when a character has colonies shown, the planets page's own job
//!   (src/users/planets.zig) reads them. Nothing here reads EVE.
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
const slots = @import("../industry/slots.zig");
const by_hand = @import("../industry/by_hand.zig");
const character_store = @import("../esi/character_store.zig");
const jobs_store = @import("../esi/industry_jobs_store.zig");
const account = @import("account.zig");
const pl = @import("planets.zig");
const contracts_type = @import("contracts.zig");
const stockpiles = @import("stockpiles.zig");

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

/// An offer still outstanding, not yet past its end: an accepted courier's end is its
/// delivery's, not the offer's, so it counts in neither kind.
const offered = std.fmt.comptimePrint("ct.status = {d} AND ct.expires_at > to_timestamp($2)", .{@backingInt(contracts.Status.outstanding)});
/// One the character made that ends within a day.
const ending_where = offered ++ " AND ct.issuer_id = c.character_id AND ct.expires_at <= to_timestamp($2 + " ++
    std.fmt.comptimePrint("{d}", .{soon_s}) ++ ")";
/// One made for the character by someone else: not by another of the person's own, whose
/// copy already counts it as ending.
const waiting_where = offered ++ " AND ct.assignee_id = c.character_id AND ct.issuer_id NOT IN " ++
    "(SELECT m.character_id FROM characters m WHERE m.user_id = $1)";

/// A number as text for `concat`, empty for NULL.
fn part(comptime sql: []const u8) []const u8 {
    return "coalesce((" ++ sql ++ ")::int8::text, '')";
}

/// The slot skills' active levels, in by_hand.slot_skills' order, read through the key.
const levels_sql = blk: {
    @setEvalBranchQuota(20_000);
    var columns: []const u8 = "";
    var ids: []const u8 = "";
    for (by_hand.slot_skills, 0..) |skill, at| {
        const comma = if (at == 0) "" else ", ',', ";
        columns = columns ++ comma ++ part(std.fmt.comptimePrint("max(k.active_level) FILTER (WHERE k.skill_id = {d})", .{skill.id}));
        ids = ids ++ (if (at == 0) "" else ", ") ++ std.fmt.comptimePrint("{d}", .{skill.id});
    }
    break :blk "(SELECT concat(" ++ columns ++ ") FROM character_skills k WHERE k.character_id = c.character_id AND k.skill_id IN (" ++ ids ++ "))";
};

/// Per class of slot the jobs holding one, then of those the done ones, as the industry
/// overview counts them (its `classWhere` and `done_where`), then the first done's end.
const jobs_sql = blk: {
    @setEvalBranchQuota(20_000);
    var held: []const u8 = "";
    var done: []const u8 = "";
    for (slots.classes) |class| {
        held = held ++ "count(*) FILTER (WHERE " ++ ind.classWhere(class) ++ "), ',', ";
        done = done ++ "count(*) FILTER (WHERE " ++ ind.classWhere(class) ++ " AND " ++ ind.done_where ++ "), ',', ";
    }
    break :blk "(SELECT concat(" ++ held ++ done ++ part("extract(epoch FROM min(j.ends_at) FILTER (WHERE " ++ ind.done_where ++ "))") ++
        ") FROM character_industry_jobs j WHERE j.character_id = c.character_id AND j.status IN (" ++ ind.holding ++ "))";
};

/// Whether each part's read is there and not refused: the skills, the jobs and the queue;
/// then the oldest read behind the list.
const reads_sql = blk: {
    @setEvalBranchQuota(20_000);
    break :blk std.fmt.comptimePrint("(SELECT concat(count(*) FILTER (WHERE x.route = {[skills]d} AND x.refused_at IS NULL), ',', " ++
        "count(*) FILTER (WHERE x.route = {[jobs]d} AND x.refused_at IS NULL), ',', count(*) FILTER (WHERE x.route = {[queue]d} AND x.refused_at IS NULL), ',', ", .{
        .skills = @backingInt(parts.Part.skills.routeOf()),
        .jobs = @backingInt(parts.Part.industry_jobs.routeOf()),
        .queue = @backingInt(parts.Part.skillqueue.routeOf()),
    }) ++ part("extract(epoch FROM min(x.read_at))") ++ ") FROM esi_reads x WHERE x.route IN (" ++ routes ++ ") AND x.subject = c.character_id AND x.page = 0)";
};

/// The plan's levels above what is trained, then how many of those are in the queue.
const plan_sql = "(SELECT concat(count(*), ',', count(*) FILTER (WHERE EXISTS (SELECT 1 FROM character_queue q " ++
    "WHERE q.character_id = p.character_id AND q.skill_id = p.skill_id AND q.level >= p.level))) FROM training_plans p " ++
    "LEFT JOIN character_skills cs ON cs.character_id = p.character_id AND cs.skill_id = p.skill_id " ++
    "WHERE p.character_id = c.character_id AND p.level > coalesce(cs.trained_level, 0))";

/// The queue's last end, its entries not finished, and how many of those are paused.
const queue_sql = "(SELECT concat(" ++ part("extract(epoch FROM max(q.finishes_at))") ++ ", ',', count(*), ',', " ++
    "count(*) FILTER (WHERE q.finishes_at IS NULL)) FROM character_queue q WHERE q.character_id = c.character_id " ++
    "AND (q.finishes_at IS NULL OR q.finishes_at > to_timestamp($2)))";

/// The character's open contracts ending within a day, and those waiting for it, each with
/// the first end.
const contracts_sql = "(SELECT concat(count(*) FILTER (WHERE " ++ ending_where ++ "), ',', " ++
    part("extract(epoch FROM min(ct.expires_at) FILTER (WHERE " ++ ending_where ++ "))") ++ ", ',', count(*) FILTER (WHERE " ++
    waiting_where ++ "), ',', " ++ part("extract(epoch FROM min(ct.expires_at) FILTER (WHERE " ++ waiting_where ++ "))") ++
    ") FROM contracts ct WHERE NOT ct.corporation AND ct.owner_id = c.character_id AND ct." ++ contracts_type.open_sql ++ ")";

const dens_sql = "(SELECT concat(count(*), ',', " ++ part("extract(epoch FROM min(x.reinforced_until))") ++
    ") FROM character_dens x WHERE x.character_id = c.character_id AND x.reinforced_until > to_timestamp($2))";

const operations_sql = "(SELECT concat(count(*), ',', " ++ part("extract(epoch FROM min(o.expires_at))") ++
    ") FROM character_den_operations o WHERE o.character_id = c.character_id AND o.state IN (" ++ open_operations ++ ") " ++
    "AND (o.expires_at IS NULL OR o.expires_at > to_timestamp($2)))";

/// The person's ticks of My characters (which reads skills and the queue) and Industry
/// jobs, how many of their stockpiles are short, and their timezone: read once, for every
/// row.
const head_sql = blk: {
    @setEvalBranchQuota(20_000);
    break :blk std.fmt.comptimePrint("(SELECT concat(EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = $1 AND f.feature = {[reads]d})::int, ',', " ++
        "EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = $1 AND f.feature = {[jobs]d})::int, ',', " ++
        "{[short]s}, ',', u.timezone) FROM users u WHERE u.id = $1)", .{
        .reads = character_store.feature_id,
        .jobs = jobs_store.feature_id,
        .short = stockpiles.short_sql,
    });
};

const needs_columns = [_]query.Type{ .int8, .text, .int8, .text, .text, .text, .text, .text, .text, .text, .text, .text, .bool };

/// Person $1's characters at Unix second $2, by name byte for byte, with what each needs:
/// each column after the token one subquery through its table's key, its numbers joined
/// by commas, so the statement plans and runs in a fraction of a millisecond.
pub const Needs = query.Statement(
    blk: {
        @setEvalBranchQuota(60_000);
        break :blk "SELECT c.character_id, c.name, tok.scopes, " ++ head_sql ++ ", " ++ reads_sql ++ ", " ++ levels_sql ++ ", " ++
            jobs_sql ++ ", " ++ plan_sql ++ ", " ++ queue_sql ++ ", " ++ contracts_sql ++ ", " ++ dens_sql ++ ", " ++ operations_sql ++
            ", EXISTS (SELECT 1 FROM character_planets p WHERE p.character_id = c.character_id AND p.shown > 0) " ++
            "FROM characters c LEFT JOIN esi_tokens tok ON tok.character_id = c.character_id WHERE c.user_id = $1 " ++
            std.fmt.comptimePrint("ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {d}", .{who_max + 1});
    },
    &.{ .int8, .int8 },
    &needs_columns,
);

comptime {
    assert(Needs.column_types.len == needs_columns.len);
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

/// What every row repeats: the person's ticks of My characters (which reads skills and
/// the queue) and Industry jobs, how many of their stockpiles are short, and their
/// timezone.
pub const Head = struct {
    skills_ticked: bool = false,
    jobs_ticked: bool = false,
    piles_short: u16 = 0,
    timezone: account.Timezone = .{},

    /// Whether `other` is the one read before.
    pub fn same(head: *const Head, other: *const Head) bool {
        assert(head.timezone.len <= head.timezone.bytes.len);
        assert(other.timezone.len <= other.timezone.bytes.len);
        return head.skills_ticked == other.skills_ticked and head.jobs_ticked == other.jobs_ticked and
            head.piles_short == other.piles_short and std.mem.eql(u8, head.timezone.slice(), other.timezone.slice());
    }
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
    head: Head = .{},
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
        var head: Head = .{};
        try decodeHead(out, &head, row);
        // The statement reads the ticks and the timezone once for every row.
        if (job.count > 0 and !head.same(&job.head)) return error.ValueInvalid;
        job.head = head;
        try decodeNeeds(out, job.now, row);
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

/// The character, its name and token, and the person's ticks and timezone.
fn decodeHead(out: *Row, head: *Head, row: *query.Row) Error!void {
    assert(row.taken == 0);
    assert(row.columns == needs_columns.len);
    const who = &out.who;
    who.id = try ind.idOf(try row.field());
    const name = try users.decodeName(try row.field());
    @memcpy(who.name[0..name.len], name);
    who.name_len = @intCast(name.len);
    who.label = .{};
    const held = try row.field();
    who.scopes = if (held) |bytes| try users.decodeScopes(bytes) else null;
    const text = (try row.field()) orelse return error.ValueInvalid;
    // "<reads tick>,<jobs tick>,<stockpiles short>,<timezone>": each tick 0 or 1.
    if (text.len < 6 or text[1] != ',' or text[3] != ',') return error.ValueInvalid;
    head.skills_ticked = try flagOf(text[0]);
    head.jobs_ticked = try flagOf(text[2]);
    const comma = std.mem.findScalarPos(u8, text, 4, ',') orelse return error.ValueInvalid;
    const short = std.fmt.parseUnsigned(u16, text[4..comma], 10) catch return error.ValueInvalid;
    if (comma == 4 or text[4] == '+' or short > stockpiles.stockpiles_max) return error.ValueInvalid;
    head.piles_short = short;
    const zone = text[comma + 1 ..];
    head.timezone = try account.decodeTimezone(if (zone.len == 0) null else zone);
    assert(row.taken == 4);
}

fn flagOf(byte: u8) Error!bool {
    if (byte != '0' and byte != '1') return error.ValueInvalid;
    assert(byte == '0' or byte == '1');
    return byte == '1';
}

/// The rest of the row: each column's numbers, checked, into `out`. A part's read is
/// known only as there and not refused: it stands at `now` for the pages' statuses.
fn decodeNeeds(out: *Row, now: i64, row: *query.Row) Error!void {
    assert(row.taken == 4);
    assert(now > 0);
    const who = &out.who;
    var reads: [4]?i64 = undefined;
    try numbers(try row.field(), &reads);
    const present: parts.Stored = .{ .read_at = now, .expires_at = now, .refused = false };
    who.skills = if (try countIn(reads[0], 1) == 1) present else .{};
    who.jobs = if (try countIn(reads[1], 1) == 1) present else .{};
    out.queue = if (try countIn(reads[2], 1) == 1) present else .{};
    out.oldest = try timeIn(reads[3]);
    var levels: [by_hand.slot_skills.len]?i64 = undefined;
    try numbers(try row.field(), &levels);
    for (&who.levels, levels) |*level, value| level.* = @intCast(if (value) |known| try countIn(known, slots.level_max) else 0);
    try decodeJobs(out, row);
    var plan: [2]?i64 = undefined;
    try numbers(try row.field(), &plan);
    who.plan_left = @intCast(try countIn(plan[0], training_levels_max));
    out.plan_queued = @intCast(try countIn(plan[1], who.plan_left));
    var queue: [3]?i64 = undefined;
    try numbers(try row.field(), &queue);
    out.queue_ends = try timeIn(queue[0]);
    out.queue_unfinished = @intCast(try countIn(queue[1], count_max));
    out.queue_paused = try countIn(queue[2], out.queue_unfinished) > 0;
    if (out.queue_unfinished == 0 and out.queue_ends != null) return error.ValueInvalid;
    try decodeRest(out, row);
    assert(row.taken == needs_columns.len);
}

/// The jobs' counts per class, as the industry overview's row holds them.
fn decodeJobs(out: *Row, row: *query.Row) Error!void {
    assert(row.taken == 6);
    const who = &out.who;
    var jobs: [2 * slots.classes.len + 1]?i64 = undefined;
    try numbers(try row.field(), &jobs);
    var total: u32 = 0;
    for (&who.held, &who.done, jobs[0..slots.classes.len], jobs[slots.classes.len .. 2 * slots.classes.len]) |*held, *done, h, d| {
        held.* = @intCast(try countIn(h, jobs_store.jobs_max));
        done.* = @intCast(try countIn(d, held.*));
        total += held.*;
    }
    // No more jobs than one read keeps.
    if (total > jobs_store.jobs_max) return error.ValueInvalid;
    out.first_done = try timeIn(jobs[2 * slots.classes.len]);
    var any_done = false;
    for (who.done) |done| any_done = any_done or done > 0;
    if (any_done != (out.first_done != null)) return error.ValueInvalid;
    assert(row.taken == 7);
}

/// The contracts, the dens and operations, and the colonies.
fn decodeRest(out: *Row, row: *query.Row) Error!void {
    assert(row.taken == 9);
    var contract: [4]?i64 = undefined;
    try numbers(try row.field(), &contract);
    out.ending = @intCast(try countIn(contract[0], count_max));
    out.ending_first = try timeIn(contract[1]);
    out.waiting = @intCast(try countIn(contract[2], count_max));
    out.waiting_first = try timeIn(contract[3]);
    var den: [2]?i64 = undefined;
    try numbers(try row.field(), &den);
    out.reinforced = @intCast(try countIn(den[0], count_max));
    out.reinforced_first = try timeIn(den[1]);
    var operation: [2]?i64 = undefined;
    try numbers(try row.field(), &operation);
    out.operations = @intCast(try countIn(operation[0], count_max));
    out.operations_first = try timeIn(operation[1]);
    out.colonies = try ind.boolOf(try row.field());
    // A count without its time, or a time without its count, can't be read back.
    try pairCheck(out.ending, out.ending_first);
    try pairCheck(out.waiting, out.waiting_first);
    try pairCheck(out.reinforced, out.reinforced_first);
    if (out.operations == 0 and out.operations_first != null) return error.ValueInvalid;
    assert(row.taken == needs_columns.len);
}

const training_levels_max: u64 = @import("training.zig").levels_max;

/// Splits `field` at its commas into exactly `out.len` numbers, each empty for NULL.
fn numbers(field: ?[]const u8, out: []?i64) Error!void {
    assert(out.len > 0 and out.len <= 16);
    const text = field orelse return error.ValueInvalid;
    if (text.len > 24 * out.len) return error.ValueInvalid;
    var pieces = std.mem.splitScalar(u8, text, ',');
    for (out) |*slot| {
        const piece = pieces.next() orelse return error.ValueInvalid;
        slot.* = if (piece.len == 0) null else std.fmt.parseInt(i64, piece, 10) catch return error.ValueInvalid;
    }
    if (pieces.next() != null) return error.ValueInvalid;
    assert(pieces.index == null);
}

/// A count from 0 to `max`; a missing one is refused.
fn countIn(value: ?i64, max: u64) Error!u64 {
    assert(max <= std.math.maxInt(i64));
    const known = value orelse return error.ValueInvalid;
    if (known < 0 or known > max) return error.ValueInvalid;
    return @intCast(known);
}

/// The last second of the year 9999: past any time the tables hold.
const time_max: i64 = 253_402_300_799;

fn timeIn(value: ?i64) Error!?i64 {
    comptime assert(time_max > 0);
    const known = value orelse return null;
    if (known < 0 or known > time_max) return error.ValueInvalid;
    return known;
}

fn pairCheck(count: u16, first: ?i64) Error!void {
    assert(first == null or first.? >= 0);
    assert(first == null or first.? <= time_max);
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
    try testing.expect(std.mem.startsWith(u8, text, "SELECT c.character_id, c.name, tok.scopes, (SELECT concat(EXISTS"));
    try testing.expect(std.mem.find(u8, text, " WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT 257") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE q.character_id = c.character_id") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE k.character_id = c.character_id AND k.skill_id IN (") != null);
    try testing.expect(std.mem.find(u8, text, "WHERE j.character_id = c.character_id AND j.status IN (") != null);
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

const TestRow = @import("my_characters.zig").TestRow;

/// A row of `Needs` with the given columns after the character, name and token.
fn testRow(out: *TestRow, columns: []const []const u8, colonies: bool) void {
    assert(columns.len == needs_columns.len - 4);
    out.* = .{};
    out.int(i64, 90000001);
    out.text("Ann Bee");
    out.int(i64, 63);
    for (columns) |column| out.text(column);
    out.boolean(colonies);
}

const good = [_][]const u8{
    "1,0,2,UTC",      "1,0,1,1800000000",          "5,4,3,2,1,0,", "3,1,0,0,2,0,0,0,1799999000", "4,1",
    "1800050000,6,0", "2,1800001000,1,1800090000", "1,1800003600", "2,",
};

test "today: a row decodes into the character's needs, the same for the pages' judging" {
    var job: Job = undefined;
    job.init(7, 1_800_000_000);
    var row: TestRow = .{};
    testRow(&row, &good, false);
    var fields = row.row();
    try job.take(&fields);
    const out = &job.rows[0];
    try testing.expectEqual(@as(u32, 90000001), out.who.id);
    try testing.expectEqualStrings("Ann Bee", out.who.nameSlice());
    try testing.expect(job.head.skills_ticked and !job.head.jobs_ticked);
    try testing.expectEqualStrings("UTC", job.head.timezone.slice());
    try testing.expect(out.who.skills.read_at != null and out.who.jobs.read_at == null and out.queue.read_at != null);
    try testing.expectEqual(@as(?i64, 1_800_000_000), out.oldest);
    try testing.expectEqual(@as(u8, 5), out.who.levels[0]);
    try testing.expectEqual(@as(u8, 0), out.who.levels[6]);
    try testing.expectEqual(@as(u16, 3), out.who.held[0]);
    try testing.expectEqual(@as(u16, 2), out.who.done[0]);
    try testing.expectEqual(@as(?i64, 1_799_999_000), out.first_done);
    try testing.expectEqual(@as(u16, 4), out.who.plan_left);
    try testing.expectEqual(@as(u16, 1), out.plan_queued);
    try testing.expectEqual(@as(?i64, 1_800_050_000), out.queue_ends);
    try testing.expectEqual(@as(u16, 6), out.queue_unfinished);
    try testing.expect(!out.queue_paused);
    try testing.expectEqual(@as(u16, 2), out.ending);
    try testing.expectEqual(@as(?i64, 1_800_090_000), out.waiting_first);
    try testing.expectEqual(@as(u16, 1), out.reinforced);
    try testing.expectEqual(@as(u16, 2), out.operations);
    try testing.expectEqual(@as(?i64, null), out.operations_first);
    try testing.expectEqual(@as(u32, 1), job.count);
    try testing.expectEqual(@as(u16, 2), job.head.piles_short);
}

test "today: values the tables can't hold are refused by name" {
    const cases = [_]struct { at: usize, text: []const u8 }{
        .{ .at = 0, .text = "2,0,0,UTC" }, // A tick past 1.
        .{ .at = 0, .text = "1,0,UTC" }, // No count of stockpiles short.
        .{ .at = 0, .text = "1,0,,UTC" }, // An empty count.
        .{ .at = 0, .text = "1,0,31,UTC" }, // More short than a person keeps.
        .{ .at = 0, .text = "1,0,+1,UTC" }, // A sign.
        .{ .at = 1, .text = "1,0,1" }, // A number missing.
        .{ .at = 1, .text = "1,0,1,1,9" }, // One too many.
        .{ .at = 1, .text = "2,0,1,1" }, // A read counted twice.
        .{ .at = 2, .text = "6,,,,,," }, // A level past 5.
        .{ .at = 3, .text = "1,0,0,0,2,0,0,0,1" }, // More done than held.
        .{ .at = 3, .text = "0,0,0,0,0,0,0,0,1" }, // A first done with none done.
        .{ .at = 3, .text = "30,30,5,0,0,0,0,0," }, // More jobs than one read keeps, each class within it.
        .{ .at = 4, .text = "1,2" }, // More queued than left.
        .{ .at = 5, .text = "1800000000,0,0" }, // An end with nothing in the queue.
        .{ .at = 5, .text = ",1,x" }, // Not a number.
        .{ .at = 6, .text = "1,,0," }, // A count without its time.
        .{ .at = 7, .text = "0,1800000000" }, // A time without its count.
        .{ .at = 8, .text = "-1," }, // A negative count.
        .{ .at = 8, .text = "0,1800000000" }, // An operation's time with none open.
    };
    for (cases) |case| {
        var columns = good;
        columns[case.at] = case.text;
        var job: Job = undefined;
        job.init(7, 1_800_000_000);
        var row: TestRow = .{};
        testRow(&row, &columns, false);
        var fields = row.row();
        try testing.expectError(error.ValueInvalid, job.take(&fields));
    }
    // A timezone with a byte no name has.
    var job: Job = undefined;
    job.init(7, 1_800_000_000);
    var row: TestRow = .{};
    var zoned = good;
    zoned[0] = "1,0,0,UT C";
    testRow(&row, &zoned, false);
    var fields = row.row();
    try testing.expectError(error.TimezoneInvalid, job.take(&fields));
    // The ticks, the count and the timezone are the person's: a row that differs is refused.
    job.init(7, 1_800_000_000);
    testRow(&row, &good, false);
    fields = row.row();
    try job.take(&fields);
    var columns = good;
    columns[0] = "1,0,3,UTC";
    testRow(&row, &columns, false);
    fields = row.row();
    try testing.expectError(error.ValueInvalid, job.take(&fields));
}

test "today: rows of random bytes are decoded or refused by name, never trusted" {
    var prng = std.Random.DefaultPrng.init(0x70da7);
    const random = prng.random();
    var job: Job = undefined;
    var refused: u32 = 0;
    var round: u32 = 0;
    while (round < 2_000) : (round += 1) {
        var columns = good;
        var bytes: [24]u8 = undefined;
        const at = random.uintLessThan(usize, columns.len);
        const len = random.uintAtMost(usize, bytes.len);
        for (bytes[0..len]) |*byte| byte.* = "0123456789,-x"[random.uintLessThan(usize, 13)];
        columns[at] = bytes[0..len];
        job.init(7, 1_800_000_000);
        var row: TestRow = .{};
        testRow(&row, &columns, random.boolean());
        var fields = row.row();
        if (job.take(&fields)) |_| {
            try testing.expectEqual(@as(u32, 1), job.count);
        } else |_| refused += 1;
    }
    try testing.expect(refused > 0 and refused < round);
}
