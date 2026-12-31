//! What the industry overview shows (roadmap core 86): one Postgres job that reads, for each
//! of a person's characters, what its slots need, then its jobs, then the planets job's
//! colonies (src/users/planets.zig), which the page shares with /planets.
//!
//! Job:
//!   `WhoList` reads one row per character of the person, grouped by label as My
//!   characters orders them: name, label, token scopes, the person's timezone and ticks of
//!   My characters and Industry jobs, the skills' and the jobs' esi_reads rows, the active
//!   levels of the seven slot skills (src/industry/by_hand.zig), and per class of slot
//!   (src/industry/slots.zig) how many jobs hold one and how many of those are done but
//!   not delivered. A job holds its slot while it is active, paused or ready; it is done
//!   once ready or past its end. Skills and jobs are read through their keys.
//!
//!   `Jobs` then reads at most `jobs_max` of the person's jobs that hold a slot, the
//!   soonest end first, and one more to tell that some were left out: activity, status,
//!   what it makes (its product, or its blueprint when it has none) with the static data's
//!   name, runs and end. Last, the planets job runs its two statements as it does for
//!   /planets. The person is the session's user, a parameter of every statement: another
//!   person's character reads as no row at all.
//!
//!   Rows read back are untrusted: each value is checked against what the tables allow,
//!   with a named error; a row past the limit fails the job.
//!
//! Inputs:
//!   The session's user; the backend's answers.
//!
//! Outputs:
//!   `who[0..who_count]`, `lines[0..count]` and whether lines were left out, and `planets`,
//!   once the job ends well; otherwise `failure` (and `sqlstate` for a refused statement).
//!
//! Limits (src/constants.zig):
//!   characters_per_user_max, industry_overview_jobs_max, eve_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const label = @import("label.zig");
const account = @import("account.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const parts = @import("../esi/character_parts.zig");
const names = @import("../esi/names.zig");
const character_store = @import("../esi/character_store.zig");
const jobs_store = @import("../esi/industry_jobs_store.zig");
const industry_jobs = @import("../esi/industry_jobs.zig");
const slots = @import("../industry/slots.zig");
const by_hand = @import("../industry/by_hand.zig");
const training = @import("training.zig");
const pl = @import("planets.zig");
const mine_type = @import("my_characters.zig");

pub const who_max = users.characters_per_user_max;
pub const jobs_max = constants.industry_overview_jobs_max;
pub const id_max = parts.id_max;
pub const EveName = mine_type.EveName;
const classes_count = slots.classes.len;

comptime {
    assert(jobs_max <= std.math.maxInt(u16) and who_max <= std.math.maxInt(u16));
    // A character's jobs all fit a class's count.
    assert(jobs_store.jobs_max <= std.math.maxInt(u16));
}

pub const Error = pl.Error || account.Error || error{LabelInvalid};

/// One character's row of `WhoList`.
pub const Who = struct {
    id: u32,
    name: [users.name_size_max]u8,
    name_len: u8,
    label: label.Label,
    /// The token's known scopes, or null with no token.
    scopes: ?u64,
    skills: parts.Stored,
    jobs: parts.Stored,
    /// Active levels of by_hand.slot_skills; 0 for a skill not trained or not read.
    levels: slots.Levels,
    /// Per class of slot: jobs holding one, and of those, done but not delivered.
    held: [classes_count]u16,
    done: [classes_count]u16,
    /// Levels of its training plan not trained yet (src/users/training.zig).
    plan_left: u16 = 0,

    pub fn nameSlice(who: *const Who) []const u8 {
        assert(who.name_len > 0 and who.name_len <= users.name_size_max);
        assert(who.id > 0);
        return who.name[0..who.name_len];
    }
};

/// One job of `Jobs`.
pub const Line = struct {
    character_id: u32,
    activity: u16,
    status: industry_jobs.Status,
    /// What the job makes: its product, or its blueprint when it has none.
    item: u32,
    /// The item's name; empty until the static data gives it.
    item_name: EveName,
    runs: u32,
    /// Unix seconds when the job ends.
    ends: i64,
};

/// The statuses in which a job holds its slot: active, paused and ready.
pub const holding = std.fmt.comptimePrint("{d}, {d}, {d}", .{
    @backingInt(industry_jobs.Status.active), @backingInt(industry_jobs.Status.paused), @backingInt(industry_jobs.Status.ready),
});
/// A job holding its slot is done once ready, or active and past its end at $2: a paused
/// job's end moves while it waits.
pub const done_where = std.fmt.comptimePrint("(j.status = {d} OR (j.status = {d} AND j.ends_at <= to_timestamp($2)))", .{
    @backingInt(industry_jobs.Status.ready), @backingInt(industry_jobs.Status.active),
});

/// Whether a job holding its slot is done at `now`, as `done_where` judges it.
pub fn isDone(line: *const Line, now: i64) bool {
    assert(line.status == .active or line.status == .paused or line.status == .ready);
    const result = line.status == .ready or (line.status == .active and line.ends <= now);
    assert(!result or line.status != .paused);
    return result;
}

fn numberList(comptime numbers: []const u16) []const u8 {
    var text: []const u8 = "";
    for (numbers, 0..) |number, at| text = text ++ (if (at == 0) "" else ", ") ++ std.fmt.comptimePrint("{d}", .{number});
    assert(text.len > 0);
    return text;
}

/// The activities of a class, as a condition on j.activity.
pub fn classWhere(comptime class: slots.Class) []const u8 {
    comptime assert(slots.classes.len == 4);
    comptime assert(slots.manufacturing_activities.len + slots.science_activities.len + slots.reaction_activities.len == 8);
    const known = numberList(&slots.manufacturing_activities) ++ ", " ++ numberList(&slots.science_activities) ++
        ", " ++ numberList(&slots.reaction_activities);
    return switch (class) {
        .manufacturing => "j.activity IN (" ++ numberList(&slots.manufacturing_activities) ++ ")",
        .science => "j.activity IN (" ++ numberList(&slots.science_activities) ++ ")",
        .reactions => "j.activity IN (" ++ numberList(&slots.reaction_activities) ++ ")",
        .unknown => "j.activity NOT IN (" ++ known ++ ")",
    };
}

/// The seven slot skills' active levels, read through character_skills' key.
fn levelsLateral() []const u8 {
    var columns: []const u8 = "";
    var ids: []const u8 = "";
    for (by_hand.slot_skills, 0..) |skill, at| {
        const comma = if (at == 0) "" else ", ";
        columns = columns ++ comma ++ std.fmt.comptimePrint("max(k.active_level) FILTER (WHERE k.skill_id = {d})::int2 AS l{d}", .{ skill.id, at });
        ids = ids ++ comma ++ std.fmt.comptimePrint("{d}", .{skill.id});
    }
    comptime assert(std.mem.count(u8, columns, " FILTER ") == by_hand.slot_skills.len);
    comptime assert(std.mem.count(u8, ids, ",") == by_hand.slot_skills.len - 1);
    return " LEFT JOIN LATERAL (SELECT " ++ columns ++ " FROM character_skills k WHERE k.character_id = c.character_id " ++
        "AND k.skill_id IN (" ++ ids ++ ")) sk ON true";
}

/// Per class, the jobs holding a slot and the done ones, read through the jobs' key.
/// A character's training plan levels above what it has trained, read through the plan's
/// key.
const plan_lateral = " CROSS JOIN LATERAL (SELECT count(*) AS left FROM training_plans p LEFT JOIN character_skills cs " ++
    "ON cs.character_id = p.character_id AND cs.skill_id = p.skill_id WHERE p.character_id = c.character_id " ++
    "AND p.level > coalesce(cs.trained_level, 0)) tp";

fn countsLateral() []const u8 {
    var columns: []const u8 = "";
    for (slots.classes, 0..) |class, at| {
        const comma = if (at == 0) "" else ", ";
        columns = columns ++ comma ++ std.fmt.comptimePrint("count(*) FILTER (WHERE {s}) AS h{d}, " ++
            "count(*) FILTER (WHERE {s} AND {s}) AS d{d}", .{ classWhere(class), at, classWhere(class), done_where, at });
    }
    comptime assert(std.mem.count(u8, columns, " FILTER ") == 2 * slots.classes.len);
    comptime assert(std.mem.count(u8, holding, ",") == 2);
    return " LEFT JOIN LATERAL (SELECT " ++ columns ++ " FROM character_industry_jobs j WHERE j.character_id = c.character_id " ++
        "AND j.status IN (" ++ holding ++ ")) ij ON true";
}

/// One part's esi_reads row as three aggregates of the one lateral read: each route has at
/// most one row for page 0, so `max` is that row's value.
pub fn storedAggregates(comptime part: parts.Part, comptime prefix: []const u8) []const u8 {
    const when = std.fmt.comptimePrint(" FILTER (WHERE x.route = {d})", .{@backingInt(part.routeOf())});
    return "extract(epoch FROM max(x.read_at)" ++ when ++ ")::int8 AS " ++ prefix ++ "_read, " ++
        "extract(epoch FROM max(x.expires_at)" ++ when ++ ")::int8 AS " ++ prefix ++ "_expires, " ++
        "coalesce(bool_or(x.refused_at IS NOT NULL)" ++ when ++ ", false) AS " ++ prefix ++ "_refused";
}

/// The skills' and the jobs' esi_reads rows, read in one lateral subquery through the key.
const reads_lateral = std.fmt.comptimePrint(" LEFT JOIN LATERAL (SELECT {s}, {s} FROM esi_reads x WHERE x.route IN ({d}, {d}) " ++
    "AND x.subject = c.character_id AND x.page = 0) rr ON true", .{
    storedAggregates(.skills, "s"),           storedAggregates(.industry_jobs, "j"),
    @backingInt(parts.Part.skills.routeOf()), @backingInt(parts.Part.industry_jobs.routeOf()),
});

pub const who_head = 7;
pub const who_columns = blk: {
    var types: [who_head + 6 + by_hand.slot_skills.len + 2 * classes_count + 1]query.Type = undefined;
    types[0..who_head].* = .{ .int8, .text, .text, .int8, .text, .bool, .bool };
    types[who_head..][0..6].* = .{ .int8, .int8, .bool, .int8, .int8, .bool };
    for (types[who_head + 6 ..][0..by_hand.slot_skills.len]) |*kind| kind.* = .int2;
    for (types[who_head + 6 + by_hand.slot_skills.len ..]) |*kind| kind.* = .int8;
    break :blk types;
};

/// `WhoList`'s columns, after its SELECT: the today list (src/users/today.zig) reads
/// the same ones, so both judge a character from one read.
pub const who_select = blk: {
    @setEvalBranchQuota(40_000);
    var columns: []const u8 = "c.character_id, c.name, c.label, tok.scopes, u.timezone, uf.reads, uf.jobs, " ++
        "rr.s_read, rr.s_expires, rr.s_refused, rr.j_read, rr.j_expires, rr.j_refused";
    for (0..by_hand.slot_skills.len) |at| columns = columns ++ std.fmt.comptimePrint(", sk.l{d}", .{at});
    for (0..classes_count) |at| columns = columns ++ std.fmt.comptimePrint(", coalesce(ij.h{d}, 0)", .{at});
    for (0..classes_count) |at| columns = columns ++ std.fmt.comptimePrint(", coalesce(ij.d{d}, 0)", .{at});
    break :blk columns ++ ", tp.left";
};

/// `WhoList`'s relations: the person's characters, their ticks, tokens, reads, slot
/// skills, jobs and plans, each through its key.
pub const who_from = blk: {
    @setEvalBranchQuota(40_000);
    break :blk " FROM characters c JOIN users u ON u.id = c.user_id " ++
        std.fmt.comptimePrint("CROSS JOIN LATERAL (SELECT bool_or(f.feature = {[reads]d}) IS TRUE AS reads, " ++
            "bool_or(f.feature = {[jobs]d}) IS TRUE AS jobs FROM user_features f WHERE f.user_id = u.id " ++
            "AND f.feature IN ({[reads]d}, {[jobs]d})) uf ", .{ .reads = character_store.feature_id, .jobs = jobs_store.feature_id }) ++
        "LEFT JOIN esi_tokens tok ON tok.character_id = c.character_id" ++ reads_lateral ++ levelsLateral() ++ countsLateral() ++ plan_lateral;
};

/// `WhoList`'s filter and order: person $1's characters, by label (none last) and name.
pub const who_where = std.fmt.comptimePrint(" WHERE c.user_id = $1 " ++
    "ORDER BY c.label COLLATE \"C\" NULLS LAST, c.name COLLATE \"C\", c.character_id LIMIT {d}", .{who_max + 1});

/// Person $1's characters, by label (none last) and name, with what their slots need.
pub const WhoList = query.Statement("SELECT " ++ who_select ++ who_from ++ who_where, &.{ .int8, .int8 }, &who_columns);

const line_columns = [_]query.Type{ .int8, .int2, .int2, .int8, .text, .int8, .int8 };

/// Person $1's jobs that hold a slot, the soonest end first, at most one past the page's.
pub const Jobs = query.Statement(
    std.fmt.comptimePrint("SELECT j.character_id, j.activity, j.status, coalesce(j.product_type_id, j.blueprint_type_id), " ++
        "(SELECT n.name FROM sde_types n WHERE n.id = coalesce(j.product_type_id, j.blueprint_type_id)), j.runs::int8, " ++
        "extract(epoch FROM j.ends_at)::int8 FROM characters c JOIN character_industry_jobs j ON j.character_id = c.character_id " ++
        "WHERE c.user_id = $1 AND j.status IN (" ++ holding ++ ") AND $2 > 0 ORDER BY j.ends_at, j.character_id, j.job_id LIMIT {d}", .{jobs_max + 1}),
    &.{ .int8, .int8 },
    &line_columns,
);

comptime {
    assert(WhoList.column_types.len == who_columns.len and Jobs.column_types.len == line_columns.len);
    assert(WhoList.parameter_types.len == 2 and Jobs.parameter_types.len == 2);
}

pub const Phase = enum(u8) { who, jobs, planets };

pub const Job = struct {
    user: users.UserId,
    /// Unix seconds against which jobs are done: the counts' and the page's one clock.
    now: i64,
    phase: Phase = .who,
    query: query.Query = undefined,
    who: [who_max]Who = undefined,
    who_count: u32 = 0,
    /// The person's ticks of My characters (which reads skills) and Industry jobs.
    skills_ticked: bool = false,
    jobs_ticked: bool = false,
    timezone: account.Timezone = .{},
    lines: [jobs_max]Line = undefined,
    count: u32 = 0,
    /// More jobs than `jobs_max` came back: the rest were left out.
    cut: bool = false,
    /// The colonies, read last by the planets page's own job.
    planets: pl.Job = undefined,
    planets_exchange: driver.Exchange = undefined,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy.
    pub fn init(job: *Job, user: users.UserId, now: i64) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(now > 0 and now <= time_max);
        job.* = .{ .user = user, .now = now };
        assert(job.count == 0 and job.who_count == 0);
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.count == 0 and job.who_count == 0);
        assert(job.failure == null and job.phase == .who);
        return .{ .context = job, .start = start, .receive = receive };
    }

    fn userParameters(job: *const Job) WhoList.Parameters {
        assert(job.user > 0 and job.now > 0);
        assert(WhoList.parameter_types.len == Jobs.parameter_types.len);
        return .{ .{ .int8 = @intCast(job.user) }, .{ .int8 = job.now } };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.who_count == 0 and job.phase == .who);
        job.query = query.startExtended(writer, WhoList, &job.userParameters()) catch |err| return job.fail(err);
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
                const taken = if (job.phase == .who) job.takeWho(&fields) else job.takeLine(&fields);
                taken catch |err| return job.fail(err);
                return .pending;
            },
            .done => |outcome| {
                if (outcome.sqlstate) |sqlstate| {
                    job.done = true;
                    job.sqlstate = sqlstate;
                    job.failure = error.QueryRefused;
                    return .{ .done = outcome.status };
                }
                if (job.phase == .who) {
                    job.phase = .jobs;
                    job.query = query.startExtended(writer, Jobs, &job.userParameters()) catch |err| return job.fail(err);
                    return .pending;
                }
                // The colonies last, by the planets page's own statements.
                job.phase = .planets;
                job.planets.init(job.user);
                job.planets_exchange = job.planets.exchange();
                job.planets_exchange.start(job.planets_exchange.context, writer) catch return job.planetsFailed();
                return .pending;
            },
        }
    }

    fn receivePlanets(job: *Job, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        assert(job.phase == .planets);
        assert(job.planets.user == job.user);
        const step = job.planets_exchange.receive(job.planets_exchange.context, frame, writer) catch return job.planetsFailed();
        switch (step) {
            .pending => return .pending,
            .done => {
                assert(job.planets.done);
                job.done = true;
                job.sqlstate = job.planets.sqlstate;
                job.failure = job.planets.failure;
                return step;
            },
        }
    }

    /// The planets job failed: its error is the job's.
    fn planetsFailed(job: *Job) error{ExchangeFailed} {
        assert(job.phase == .planets);
        return job.fail(job.planets.failure orelse error.ValueInvalid);
    }

    pub fn takeWho(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .who);
        assert(job.who_count <= who_max);
        if (job.who_count == who_max) return error.RowsTooMany;
        var head: WhoHead = .{};
        try decodeWho(&job.who[job.who_count], &head, row);
        // The statement reads the ticks and the timezone once for every row.
        if (job.who_count > 0 and !head.same(job.skills_ticked, job.jobs_ticked, &job.timezone)) return error.ValueInvalid;
        job.skills_ticked = head.skills_ticked;
        job.jobs_ticked = head.jobs_ticked;
        job.timezone = head.timezone;
        job.who_count += 1;
        assert(row.taken == who_columns.len);
    }

    pub fn takeLine(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .jobs);
        assert(job.count <= jobs_max);
        if (job.cut) return error.RowsTooMany;
        if (job.count == jobs_max) {
            // The one line past the limit only tells that some were left out.
            job.cut = true;
            return;
        }
        const out = &job.lines[job.count];
        out.character_id = try idOf(try row.field());
        out.activity = @intCast(try countOf(try row.field(), industry_jobs.activity_max));
        const status = try countOf(try row.field(), std.enums.values(industry_jobs.Status).len - 1);
        out.status = @fromBackingInt(@intCast(status));
        if (out.status != .active and out.status != .paused and out.status != .ready) return error.ValueInvalid;
        out.item = try idOf(try row.field());
        try decodeEveName(&out.item_name, try row.field());
        out.runs = @intCast(try countOf(try row.field(), industry_jobs.runs_max));
        if (out.runs == 0) return error.ValueInvalid;
        out.ends = (try optionalTime(try row.field())) orelse return error.ValueInvalid;
        // A job belongs to one of the person's characters, and comes in order of its end.
        for (job.who[0..job.who_count]) |*who| {
            if (who.id == out.character_id) break;
        } else return error.ValueInvalid;
        if (job.count > 0 and job.lines[job.count - 1].ends > out.ends) return error.ValueInvalid;
        job.count += 1;
        assert(row.taken == line_columns.len);
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        return error.ExchangeFailed;
    }
};

/// The levels and the counts, each checked against what a character can hold.
/// What every row of `WhoList` repeats: the person's two ticks and timezone.
pub const WhoHead = struct {
    skills_ticked: bool = false,
    jobs_ticked: bool = false,
    timezone: account.Timezone = .{},

    /// Whether this row's are the ones read before.
    pub fn same(head: *const WhoHead, skills_ticked: bool, jobs_ticked: bool, timezone: *const account.Timezone) bool {
        assert(head.timezone.len <= head.timezone.bytes.len);
        assert(timezone.len <= timezone.bytes.len);
        return head.skills_ticked == skills_ticked and head.jobs_ticked == jobs_ticked and
            std.mem.eql(u8, head.timezone.slice(), timezone.slice());
    }
};

/// Decodes `WhoList`'s columns, from the row's next field on, into `who` and `head`.
pub fn decodeWho(who: *Who, head: *WhoHead, row: *query.Row) Error!void {
    const first = row.taken;
    assert(first + who_columns.len <= row.columns);
    who.id = try idOf(try row.field());
    const name = try users.decodeName(try row.field());
    @memcpy(who.name[0..name.len], name);
    who.name_len = @intCast(name.len);
    who.label = (try label.decodeStored(try row.field())) orelse .{};
    const held = try row.field();
    who.scopes = if (held) |bytes| try users.decodeScopes(bytes) else null;
    head.timezone = try account.decodeTimezone(try row.field());
    head.skills_ticked = try boolOf(try row.field());
    head.jobs_ticked = try boolOf(try row.field());
    who.skills = try decodeStored(row);
    who.jobs = try decodeStored(row);
    try decodeCounts(who, row);
    assert(row.taken == first + who_columns.len);
}

fn decodeCounts(who: *Who, row: *query.Row) Error!void {
    assert(row.taken >= who_head + 6);
    for (&who.levels) |*level| {
        const field = try row.field();
        level.* = if (field) |bytes| @intCast(try countOf(bytes, slots.level_max)) else 0;
    }
    for (&who.held) |*held| held.* = @intCast(try countOf(try row.field(), jobs_store.jobs_max));
    var total: u32 = 0;
    for (&who.done, who.held) |*done, held| {
        done.* = @intCast(try countOf(try row.field(), jobs_store.jobs_max));
        if (done.* > held) return error.ValueInvalid;
        total += held;
    }
    // No more jobs than one read keeps.
    if (total > jobs_store.jobs_max) return error.ValueInvalid;
    who.plan_left = @intCast(try countOf(try row.field(), training.levels_max));
    assert(row.taken >= who_columns.len);
}

pub fn decodeStored(row: *query.Row) Error!parts.Stored {
    assert(row.taken >= 3);
    assert(row.taken + 3 <= row.columns);
    const read_at = try optionalTime(try row.field());
    const expires = try optionalTime(try row.field());
    const refused = try boolOf(try row.field());
    // A part read has its Expires; one never read has neither.
    if ((read_at == null) != (expires == null)) return error.ValueInvalid;
    return .{ .read_at = read_at, .expires_at = expires orelse 0, .refused = refused };
}

fn decodeEveName(name: *EveName, field: ?[]const u8) Error!void {
    name.len = 0;
    const bytes = field orelse return;
    if (bytes.len == 0 or bytes.len > names.name_size_max) return error.ValueInvalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.ValueInvalid;
    @memcpy(name.bytes[0..bytes.len], bytes);
    name.len = @intCast(bytes.len);
    assert(name.len == bytes.len);
    assert(name.len <= names.name_size_max);
}

fn intOf(comptime T: type, field: ?[]const u8) Error!T {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeInt(T, bytes) catch return error.ValueInvalid;
}

/// The last second of the year 9999: past any time the tables hold.
const time_max: i64 = 253_402_300_799;

/// A time in Unix seconds from 1970 to `time_max`, or null.
pub fn optionalTime(field: ?[]const u8) Error!?i64 {
    const value = (try optionalInt(field)) orelse return null;
    if (value < 0 or value > time_max) return error.ValueInvalid;
    assert(value <= time_max);
    return value;
}

pub fn optionalInt(field: ?[]const u8) Error!?i64 {
    const bytes = field orelse return null;
    return query.decodeInt(i64, bytes) catch return error.ValueInvalid;
}

/// A count from 0 to `max`, as int2 or int8.
pub fn countOf(field: ?[]const u8, max: u64) Error!u64 {
    const bytes = field orelse return error.ValueInvalid;
    const value: i64 = if (bytes.len == 2) try intOf(i16, bytes) else try intOf(i64, bytes);
    if (value < 0 or value > max) return error.ValueInvalid;
    assert(max <= std.math.maxInt(i64));
    return @intCast(value);
}

pub fn idOf(field: ?[]const u8) Error!u32 {
    const value = try intOf(i64, field);
    if (value < 1 or value > id_max) return error.ValueInvalid;
    assert(field.?.len == 8);
    return @intCast(value);
}

pub fn boolOf(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeBool(bytes) catch return error.ValueInvalid;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "industry: the statements filter on the person and read skills and jobs through their keys" {
    try testing.expect(std.mem.find(u8, WhoList.text, "WHERE c.user_id = $1 ORDER BY c.label COLLATE \"C\" NULLS LAST") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "k.character_id = c.character_id AND k.skill_id IN (3387, 24625, 3406, 24624, 45748, 45749, 2495)") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "j.character_id = c.character_id AND j.status IN (0, 3, 4)") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "count(*) FILTER (WHERE j.activity IN (3, 4, 5, 7, 8)) AS h1") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "j.activity NOT IN (1, 3, 4, 5, 7, 8, 9, 11)") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "x.route IN (1, 21)") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "f.feature IN (1, 7)") != null);
    try testing.expect(std.mem.find(u8, Jobs.text, "WHERE c.user_id = $1 AND j.status IN (0, 3, 4) AND $2 > 0 ORDER BY j.ends_at") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "(j.status = 4 OR (j.status = 0 AND j.ends_at <= to_timestamp($2)))") != null);
    try testing.expect(std.mem.find(u8, Jobs.text, "LIMIT 1001") != null);
}

test "industry: the stand-in Postgres describes the statements' columns as they are" {
    const stand_in_login = @import("../pg/stand_in_login.zig");
    inline for (.{ .{ WhoList.column_types, stand_in_login.industry_who_types }, .{ Jobs.column_types, stand_in_login.industry_job_types } }) |pair| {
        try testing.expectEqual(pair[0].len, pair[1].len);
        for (pair[0], pair[1]) |kind, letter| {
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
}

fn int8(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

fn int2(value: i16) [2]u8 {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &bytes, value, .big);
    return bytes;
}

fn testRow(out: *mine_type.TestRow, fields: []const ?[]const u8) query.Row {
    out.* = .{};
    for (fields) |field| {
        if (field) |bytes| out.text(bytes) else out.null_();
    }
    return out.row();
}

test "industry: a character's row takes levels and counts, and refuses ones past what it holds" {
    const static = struct {
        var job: Job = undefined;
        var out: mine_type.TestRow = .{};
    };
    const job = &static.job;
    job.init(3, 1_800_000_000);
    const seven = int8(7);
    const zero = int8(0);
    const one = int8(1);
    const two = int8(2);
    const four = int2(4);
    const six = int2(6);
    var fields = [_]?[]const u8{
        &seven, "Pilot", "Main", null, null, "\x01", "\x00", &one, &two,  "\x00", null,  null, "\x00",
        &four,  null,    null,   null, null, null,   null,   &two, &zero, &zero,  &zero, &one, &zero,
        &zero,  &zero,   &two,
    };
    comptime assert(fields.len == who_columns.len);
    var row = testRow(&static.out, &fields);
    try job.takeWho(&row);
    const who = &job.who[0];
    try testing.expectEqualStrings("Pilot", who.nameSlice());
    try testing.expectEqualStrings("Main", who.label.slice());
    try testing.expectEqual(@as(u8, 4), who.levels[0]);
    try testing.expectEqual(@as(u8, 0), who.levels[1]);
    try testing.expectEqual(@as(u16, 2), who.held[0]);
    try testing.expectEqual(@as(u16, 2), who.plan_left);
    try testing.expectEqual(@as(u16, 1), who.done[0]);
    try testing.expect(job.skills_ticked and !job.jobs_ticked);
    try testing.expectEqual(@as(?i64, 1), who.skills.read_at);
    // A level past 5, more done than held, and ticks that change from row to row.
    fields[13] = &six;
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeWho(&row));
    fields[13] = &four;
    fields[24] = &two;
    fields[20] = &one;
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeWho(&row));
    fields[20] = &two;
    fields[6] = "\x01";
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeWho(&row));
    try testing.expectEqual(@as(u32, 1), job.who_count);
}

test "industry: a job takes its line only for one of the person's characters, in order of its end" {
    const static = struct {
        var job: Job = undefined;
        var out: mine_type.TestRow = .{};
    };
    const job = &static.job;
    job.init(3, 1_800_000_000);
    job.phase = .jobs;
    job.who_count = 1;
    job.who[0].id = 7;
    const seven = int8(7);
    const eight = int8(8);
    const item = int8(587);
    const runs = int8(10);
    const late = int8(2_000);
    const early = int8(1_000);
    const manufacturing = int2(1);
    const active = int2(0);
    const delivered = int2(2);
    var fields = [_]?[]const u8{ &seven, &manufacturing, &active, &item, "Rifter", &runs, &late };
    var row = testRow(&static.out, &fields);
    try job.takeLine(&row);
    try testing.expectEqualStrings("Rifter", job.lines[0].item_name.slice());
    try testing.expectEqual(@as(u32, 10), job.lines[0].runs);
    // An earlier end after a later one, another person's character, a delivered job.
    fields[6] = &early;
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeLine(&row));
    fields[6] = &late;
    fields[0] = &eight;
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeLine(&row));
    fields[0] = &seven;
    fields[2] = &delivered;
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeLine(&row));
    fields[2] = &active;
    fields[4] = null;
    row = testRow(&static.out, &fields);
    try job.takeLine(&row);
    try testing.expectEqual(@as(u8, 0), job.lines[1].item_name.len);
    try testing.expectEqual(@as(u32, 2), job.count);
}
