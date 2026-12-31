//! What the My characters pages show (roadmap core 59, second part): one Postgres job
//! that reads a person's characters as their read jobs stored them, with EVE's names, and
//! for one character its skills and queue.
//!
//! Job:
//!   `List` reads one row per character of the person, or only the character the detail
//!   page names when it is theirs: name, label, corporation and alliance, skill points, the
//!   skill in training and when it ends, when the queue ends, place, ship and wallet, each
//!   with its name when there is one (skills, ship types and systems from the static
//!   data, src/sde/; corporations, alliances and stations from eve_names); the token's
//!   scopes, whether the person ticked the feature, their timezone; and each part's
//!   esi_reads row. The detail page
//!   then runs `Detail`: the character's skills and queue, with names. The person is the
//!   session's user, a parameter of every statement: another person's character reads as
//!   no row at all, as one that doesn't exist.
//!
//!   Rows read back are untrusted: each value is checked against what the tables allow,
//!   with a named error; a row past a limit fails the job.
//!
//! Inputs:
//!   The session's user, and the character the detail page names; the backend's answers.
//!
//! Outputs:
//!   `rows[0..count]`, and for the detail page `skills` and `queue`, once the job ends
//!   well; otherwise `failure` (and `sqlstate` for a refused statement).
//!
//! Limits (src/constants.zig):
//!   characters_per_user_max, character_skills_max, character_queue_max,
//!   character_ship_name_size_max, eve_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const users = @import("root.zig");
const label = @import("label.zig");
const account = @import("account.zig");
const training = @import("training.zig");
const scopes = @import("../sso/scopes.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const parts = @import("../esi/character_parts.zig");
const store = @import("../esi/character_store.zig");
const structures_store = @import("../esi/structures_store.zig");
const names = @import("../esi/names.zig");
const industry_store = @import("../esi/industry_jobs_store.zig");
const inventory = @import("inventory.zig");
const inventory_value = @import("inventory_value.zig");

pub const rows_max = users.characters_per_user_max;
pub const skills_max = parts.skills_max;
pub const queue_max = parts.queue_max;
pub const id_max = parts.id_max;
const Part = parts.Part;

comptime {
    assert(rows_max <= std.math.maxInt(u16));
    assert(skills_max <= std.math.maxInt(u16) and queue_max <= std.math.maxInt(u16));
}

pub const Error = users.Error || account.Error || query.Error || error{
    /// More rows than a person may have characters, skills or queue entries.
    RowsTooMany,
    /// An ID outside 1 to 2^31 - 1, a level outside 0 to 5, a negative number, or a value
    /// of the wrong type.
    ValueInvalid,
    /// A name or ship name that is empty, too long or not UTF-8.
    TextInvalid,
    /// A detail row of a kind the statement doesn't write.
    KindInvalid,
    /// Postgres refused the statement (its SQLSTATE in `sqlstate`).
    QueryRefused,
};

/// A name from eve_names or the static data; empty while it hasn't been read.
pub const EveName = struct {
    len: u8 = 0,
    bytes: [names.name_size_max]u8 = undefined,

    pub fn slice(name: *const EveName) []const u8 {
        assert(name.len <= names.name_size_max);
        return name.bytes[0..name.len];
    }
};

/// One character's row of `List`.
pub const Mine = struct {
    id: u32,
    name: [users.name_size_max]u8,
    name_len: u8,
    label: label.Label,
    corporation_id: u32,
    corporation: EveName,
    alliance_id: u32,
    alliance: EveName,
    total_sp: ?i64,
    /// Skill points earned and not yet put into a skill.
    unallocated_sp: ?i64,
    /// The first queue entry not yet finished, or a paused queue's first; 0 for none.
    training_id: u32,
    training: EveName,
    training_level: u8,
    training_ends: ?i64,
    queue_ends: ?i64,
    system_id: u32,
    system: EveName,
    station_id: u32,
    /// The station's name; or, docked in a structure, the structure's name that one of the
    /// person's own characters was given (src/esi/structures_store.zig), if any.
    station: EveName,
    in_structure: bool,
    ship_type_id: u32,
    ship_type: EveName,
    ship_name_len: u16,
    ship_name: [parts.ship_name_size_max]u8,
    wallet_cents: ?i64,
    /// The token's known scopes, or null with no token.
    scopes: ?u64,
    stored: [parts.mine.len]parts.Stored,
    industry: Industry,
    /// What the shown inventory read is worth in cents at EVE's average prices, copies and
    /// unpriced rows left out; null with no read shown (src/users/inventory_value.zig).
    inventory_cents: ?u128,

    pub fn nameSlice(mine: *const Mine) []const u8 {
        assert(mine.name_len > 0 and mine.name_len <= users.name_size_max);
        assert(mine.id > 0);
        return mine.name[0..mine.name_len];
    }

    pub fn shipNameSlice(mine: *const Mine) []const u8 {
        assert(mine.ship_name_len <= parts.ship_name_size_max);
        return mine.ship_name[0..mine.ship_name_len];
    }
};

/// A character's industry jobs as My characters shows them, from what the last read kept.
pub const Industry = struct {
    /// The person ticked Industry jobs.
    ticked: bool = false,
    stored: parts.Stored = .{},
    /// Jobs running: active, their end not yet passed.
    running: u16 = 0,
    /// Jobs done and waiting to be delivered.
    done: u16 = 0,
    /// The next end of a running job (Unix seconds), if any.
    next: ?i64 = null,
};

/// Columns of a list row after the parts': the jobs running and done, the next end, the
/// tick of Industry jobs and the jobs' esi_reads row.
const industry_columns: u16 = 7;
/// And after those: the inventory's worth.
const worth_columns: u16 = 1;

pub const Skill = struct { id: u32, name: EveName, trained: u8, active: u8, points: i64 };
pub const Queued = struct { id: u32, name: EveName, level: u8, position: u16, starts: ?i64, finishes: ?i64 };

const head_columns: u16 = 26;
const part_columns: u16 = 3;

fn partColumns(comptime part: Part) []const u8 {
    const r = std.fmt.comptimePrint("rr.r{d}", .{@backingInt(part)});
    return ", extract(epoch FROM " ++ r ++ "_read)::int8, extract(epoch FROM " ++ r ++ "_expires)::int8, " ++
        "coalesce(" ++ r ++ "_refused, false)";
}

/// One part's esi_reads row as three aggregates of the one lateral read: each route has at
/// most one row for page 0 (the key is route, subject, page), so `max` is that row's value.
fn partAggregates(comptime part: Part) []const u8 {
    const r = std.fmt.comptimePrint("r{d}", .{@backingInt(part)});
    const when = std.fmt.comptimePrint(" FILTER (WHERE x.route = {d})", .{@backingInt(part.routeOf())});
    return "max(x.read_at)" ++ when ++ " AS " ++ r ++ "_read, max(x.expires_at)" ++ when ++ " AS " ++ r ++ "_expires, " ++
        "bool_or(x.refused_at IS NOT NULL)" ++ when ++ " AS " ++ r ++ "_refused";
}

/// A name looked up by its key in a scalar subquery: a join for each of the six names made
/// the planner weigh every join order, and planning took most of the page's time.
fn nameOf(comptime table: []const u8, comptime key: []const u8) []const u8 {
    comptime assert(table.len > 0 and key.len > 0);
    comptime assert(std.mem.findScalar(u8, table ++ key, ';') == null);
    return "(SELECT n.name FROM " ++ table ++ " n WHERE n.id = " ++ key ++ ")";
}

/// Every part's esi_reads row, read in one lateral subquery through the table's key.
fn readsLateral() []const u8 {
    var aggregates: []const u8 = "";
    var routes: []const u8 = "";
    for (parts.mine ++ [_]Part{.industry_jobs}, 0..) |part, index| {
        const comma = if (index == 0) "" else ", ";
        aggregates = aggregates ++ comma ++ partAggregates(part);
        routes = routes ++ comma ++ std.fmt.comptimePrint("{d}", .{@backingInt(part.routeOf())});
    }
    assert(std.mem.count(u8, aggregates, " FILTER ") == 3 * (parts.mine.len + 1));
    assert(std.mem.count(u8, routes, ",") == parts.mine.len);
    return " LEFT JOIN LATERAL (SELECT " ++ aggregates ++ " FROM esi_reads x WHERE x.route IN (" ++ routes ++
        ") AND x.subject = c.character_id AND x.page = 0) rr ON true";
}

/// Person $1's characters, or only character $2 when it is not 0, ordered by label (none
/// last) and name. The planner sees nine relations; names are scalar lookups.
pub const List = query.Statement(
    blk: {
        @setEvalBranchQuota(20_000);
        var columns: []const u8 = "SELECT c.character_id, c.name, c.label, c.corporation_id, " ++ nameOf("eve_names", "c.corporation_id") ++
            ", c.alliance_id, " ++ nameOf("eve_names", "c.alliance_id") ++ ", " ++
            "s.total_sp, s.unallocated_sp, t.skill_id, " ++ nameOf("sde_types", "t.skill_id") ++ ", t.level, extract(epoch FROM t.finishes_at)::int8, " ++
            "(SELECT extract(epoch FROM max(q.finishes_at))::int8 FROM character_queue q " ++
            "WHERE q.character_id = c.character_id AND q.finishes_at > now()), " ++
            "s.system_id, " ++ nameOf("sde_systems", "s.system_id") ++ ", s.station_id, coalesce(" ++ nameOf("eve_names", "s.station_id") ++
            ", nsk.name), coalesce(s.structure_id IS NOT NULL, false), " ++
            "s.ship_type_id, " ++ nameOf("sde_types", "s.ship_type_id") ++ ", s.ship_name, s.wallet_cents, tok.scopes, " ++
            "uf.reads, u.timezone";
        const joins: []const u8 = " FROM characters c JOIN users u ON u.id = c.user_id " ++
            // The person's two ticks, read once for the person rather than twice a row.
            std.fmt.comptimePrint("CROSS JOIN LATERAL (SELECT bool_or(f.feature = {[reads]d}) IS TRUE AS reads, " ++
                "bool_or(f.feature = {[jobs]d}) IS TRUE AS jobs FROM user_features f WHERE f.user_id = u.id " ++
                "AND f.feature IN ({[reads]d}, {[jobs]d})) uf ", .{ .reads = store.feature_id, .jobs = industry_store.feature_id }) ++
            "LEFT JOIN character_state s ON s.character_id = c.character_id " ++
            "LEFT JOIN LATERAL (SELECT q.skill_id, q.level, q.finishes_at FROM character_queue q " ++
            "WHERE q.character_id = c.character_id AND (q.finishes_at IS NULL OR q.finishes_at > now()) " ++
            "ORDER BY q.position LIMIT 1) t ON true " ++
            "LEFT JOIN esi_tokens tok ON tok.character_id = c.character_id " ++
            "LEFT JOIN " ++ structures_store.personName("c.user_id", "s.structure_id", "s.structure_id IS NOT NULL") ++ " nsk ON true" ++
            readsLateral() ++ industry_store.card_lateral;
        for (parts.mine) |part| columns = columns ++ partColumns(part);
        columns = columns ++ ", " ++ industry_store.card_columns ++ ", uf.jobs" ++ partColumns(.industry_jobs) ++ ", " ++ worth_column;
        break :blk columns ++ joins ++ std.fmt.comptimePrint(" WHERE c.user_id = $1 AND ($2 = 0 OR c.character_id = $2) " ++
            "ORDER BY c.label NULLS LAST, c.name, c.character_id LIMIT {d}", .{rows_max + 1});
    },
    &.{ .int8, .int8 },
    &listTypes(),
);

fn listTypes() [head_columns + part_columns * parts.mine.len + industry_columns + worth_columns]query.Type {
    var types: [head_columns + part_columns * parts.mine.len + industry_columns + worth_columns]query.Type = undefined;
    types[0..head_columns].* = .{
        .int8, .text, .text, .int8, .text, .int8, .text, .int8, .int8, .int8, .text, .int2, .int8, .int8,
        .int8, .text, .int8, .text, .bool, .int8, .text, .text, .int8, .int8, .bool, .text,
    };
    for (0..parts.mine.len) |index| types[head_columns + index * part_columns ..][0..part_columns].* = .{ .int8, .int8, .bool };
    types[head_columns + part_columns * parts.mine.len ..].* = .{ .int8, .int8, .int8, .bool, .int8, .int8, .bool, .text };
    return types;
}

/// What a character's shown inventory read is worth, as the inventory's totals count it
/// (src/users/inventory_value.zig): no group, so NULL, without a read shown. Its rows are
/// read through their key.
const worth_column = "(SELECT coalesce(sum(r.quantity::numeric * " ++ inventory.cents_text ++ "), 0)::text " ++
    "FROM character_inventory i LEFT JOIN character_item_rows r ON r.character_id = i.character_id AND r.read = i.shown " ++
    "LEFT JOIN eve_prices pr ON pr.answer_id = (SELECT answer_id FROM industry_reads WHERE name = 'prices') AND pr.type_id = r.type_id " ++
    "WHERE i.character_id = c.character_id AND i.shown > 0 GROUP BY i.character_id)";

/// Character $2's skills (kind 1) and queue (kind 2) when it is person $1's, with names.
/// A skill's two levels are trained and active; a queue entry's are its level and its
/// position.
pub const Detail = query.Statement(
    std.fmt.comptimePrint(
        "SELECT 1::int2, k.skill_id, n.name, k.trained_level, k.active_level, k.skill_points, NULL::int8, NULL::int8 " ++
            "FROM character_skills k JOIN characters c ON c.character_id = k.character_id " ++
            "LEFT JOIN sde_types n ON n.id = k.skill_id WHERE c.user_id = $1 AND c.character_id = $2 " ++
            "UNION ALL SELECT 2::int2, q.skill_id, n.name, q.level, q.position, NULL::int8, " ++
            "extract(epoch FROM q.starts_at)::int8, extract(epoch FROM q.finishes_at)::int8 " ++
            "FROM character_queue q JOIN characters c ON c.character_id = q.character_id " ++
            "LEFT JOIN sde_types n ON n.id = q.skill_id WHERE c.user_id = $1 AND c.character_id = $2 " ++
            "ORDER BY 1, 5 LIMIT {d}",
        .{skills_max + queue_max + 1},
    ),
    &.{ .int8, .int8 },
    &.{ .int2, .int8, .text, .int2, .int2, .int8, .int8, .int8 },
);

comptime {
    assert(List.column_types.len == head_columns + part_columns * parts.mine.len + industry_columns + worth_columns);
}

pub const Phase = enum(u8) { listing, detailing, planning };

pub const Job = struct {
    user: users.UserId,
    /// The detail page's character, or 0 for the list.
    character: u32,
    phase: Phase = .listing,
    query: query.Query = undefined,
    rows: [rows_max]Mine = undefined,
    count: u32 = 0,
    skills: [skills_max]Skill = undefined,
    skills_len: u32 = 0,
    queue: [queue_max]Queued = undefined,
    queue_len: u32 = 0,
    /// The detail page's training plan (training.zig), as read: unordered.
    plan: [training.levels_max]training.Item = undefined,
    plan_len: u32 = 0,
    /// The character's attributes, when the plan has a level and they were read.
    attributes: ?parts.Attributes = null,
    ticked: bool = false,
    timezone: account.Timezone = .{},
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy.
    pub fn init(job: *Job, user: users.UserId, character: u32) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(character <= id_max);
        job.* = .{ .user = user, .character = character };
        assert(job.phase == .listing and job.failure == null);
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.count == 0);
        assert(job.failure == null);
        return .{ .context = job, .start = start, .receive = receive };
    }

    pub fn listed(job: *const Job) []const Mine {
        assert(job.done and job.failure == null);
        assert(job.count <= rows_max);
        return job.rows[0..job.count];
    }

    fn parameters(job: *const Job) List.Parameters {
        assert(job.user > 0);
        assert(job.character <= id_max);
        return .{ .{ .int8 = @intCast(job.user) }, .{ .int8 = job.character } };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.count == 0 and job.phase == .listing);
        job.query = query.startExtended(writer, List, &job.parameters()) catch |err| return job.fail(err);
        assert(writer.written().len > 0);
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.failure == null);
        assert(job.query.state != .done);
        const step = job.query.receive(frame) catch |err| return job.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                const taken = switch (job.phase) {
                    .listing => job.takeRow(&fields),
                    .detailing => job.takeDetail(&fields),
                    .planning => job.takePlan(&fields),
                };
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
                // The detail page's character is the person's: its skills and queue next.
                if (job.phase == .listing and job.character != 0 and job.count == 1) {
                    job.phase = .detailing;
                    job.query = query.startExtended(writer, Detail, &job.parameters()) catch |err| return job.fail(err);
                    return .pending;
                }
                // Then its training plan.
                if (job.phase == .detailing) {
                    job.phase = .planning;
                    job.query = query.startExtended(writer, training.Plan, &job.parameters()) catch |err| return job.fail(err);
                    return .pending;
                }
                job.done = true;
                return .{ .done = outcome.status };
            },
        }
    }

    pub fn takeRow(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .listing);
        assert(job.count <= rows_max);
        if (job.count == rows_max) return error.RowsTooMany;
        const mine = &job.rows[job.count];
        try decodeHead(mine, row);
        const ticked = try boolOf(try row.field());
        const timezone = try account.decodeTimezone(try row.field());
        for (&mine.stored) |*stored| stored.* = try decodeStored(row);
        try decodeIndustry(&mine.industry, row);
        const worth = try row.field();
        mine.inventory_cents = if (worth == null) null else try inventory_value.characterCentsOf(worth);
        // The statement reads the tick and the timezone once for every row.
        if (job.count > 0 and (ticked != job.ticked or !std.mem.eql(u8, timezone.slice(), job.timezone.slice())))
            return error.ValueInvalid;
        job.ticked = ticked;
        job.timezone = timezone;
        if (job.character != 0 and mine.id != job.character) return error.ValueInvalid;
        job.count += 1;
        assert(job.count <= rows_max);
    }

    pub fn takeDetail(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .detailing);
        assert(job.skills_len <= skills_max and job.queue_len <= queue_max);
        const kind = try intOf(i16, try row.field());
        const id = try idOf(try row.field());
        var name: EveName = .{};
        try decodeEveName(&name, try row.field());
        const first = try levelOf(try row.field());
        const second = try intOf(i16, try row.field());
        const points = try optionalInt(try row.field());
        const starts = try optionalInt(try row.field());
        const finishes = try optionalInt(try row.field());
        switch (kind) {
            1 => {
                if (job.skills_len == skills_max) return error.RowsTooMany;
                if (second < 0 or second > parts.level_max) return error.ValueInvalid;
                const sp = points orelse return error.ValueInvalid;
                if (sp < 0) return error.ValueInvalid;
                job.skills[job.skills_len] = .{ .id = id, .name = name, .trained = first, .active = @intCast(second), .points = sp };
                job.skills_len += 1;
            },
            2 => {
                if (job.queue_len == queue_max) return error.RowsTooMany;
                if (second < 0 or second >= queue_max) return error.ValueInvalid;
                job.queue[job.queue_len] = .{ .id = id, .name = name, .level = first, .position = @intCast(second), .starts = starts, .finishes = finishes };
                job.queue_len += 1;
            },
            else => return error.KindInvalid,
        }
    }

    pub fn takePlan(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .planning);
        assert(job.plan_len <= training.levels_max);
        if (job.plan_len == training.levels_max) return error.RowsTooMany;
        var attributes: ?parts.Attributes = null;
        try training.decodeItem(&job.plan[job.plan_len], &attributes, row);
        // The statement reads the attributes once for every row.
        if (job.plan_len > 0 and !std.meta.eql(attributes, job.attributes)) return error.ValueInvalid;
        job.attributes = attributes;
        job.plan_len += 1;
        assert(job.plan_len <= training.levels_max);
    }

    /// The plan as read, unordered.
    pub fn planSlice(job: *const Job) []const training.Item {
        assert(job.done and job.failure == null);
        assert(job.plan_len <= training.levels_max);
        return job.plan[0..job.plan_len];
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        return error.ExchangeFailed;
    }
};

/// The row's first columns, up to the tick.
fn decodeHead(mine: *Mine, row: *query.Row) Error!void {
    assert(row.taken == 0);
    mine.id = try idOf(try row.field());
    const name = try users.decodeName(try row.field());
    @memcpy(mine.name[0..name.len], name);
    mine.name_len = @intCast(name.len);
    mine.label = (try label.decodeStored(try row.field())) orelse .{};
    mine.corporation_id = try optionalId(try row.field());
    try decodeEveName(&mine.corporation, try row.field());
    mine.alliance_id = try optionalId(try row.field());
    try decodeEveName(&mine.alliance, try row.field());
    mine.total_sp = try optionalCount(try row.field());
    mine.unallocated_sp = try optionalCount(try row.field());
    mine.training_id = try optionalId(try row.field());
    try decodeEveName(&mine.training, try row.field());
    const level = try row.field();
    mine.training_level = if (level) |bytes| try levelOf(bytes) else 0;
    mine.training_ends = try optionalInt(try row.field());
    mine.queue_ends = try optionalInt(try row.field());
    mine.system_id = try optionalId(try row.field());
    try decodeEveName(&mine.system, try row.field());
    mine.station_id = try optionalId(try row.field());
    try decodeEveName(&mine.station, try row.field());
    mine.in_structure = try boolOf(try row.field());
    mine.ship_type_id = try optionalId(try row.field());
    try decodeEveName(&mine.ship_type, try row.field());
    const ship_name = (try row.field()) orelse "";
    if (ship_name.len > parts.ship_name_size_max or !std.unicode.utf8ValidateSlice(ship_name)) return error.TextInvalid;
    @memcpy(mine.ship_name[0..ship_name.len], ship_name);
    mine.ship_name_len = @intCast(ship_name.len);
    mine.wallet_cents = try optionalInt(try row.field());
    const held = try row.field();
    mine.scopes = if (held) |bytes| try users.decodeScopes(bytes) else null;
    assert(row.taken == head_columns - 2);
}

fn decodeIndustry(industry: *Industry, row: *query.Row) Error!void {
    assert(row.taken == head_columns + part_columns * parts.mine.len);
    assert(row.columns == row.taken + industry_columns + worth_columns);
    industry.running = try countOf(try row.field());
    industry.done = try countOf(try row.field());
    industry.next = try optionalInt(try row.field());
    industry.ticked = try boolOf(try row.field());
    industry.stored = try decodeStored(row);
    // No more jobs than one read keeps.
    if (@as(u32, industry.running) + industry.done > industry_store.jobs_max) return error.ValueInvalid;
    if ((industry.next == null) != (industry.running == 0)) return error.ValueInvalid;
}

/// A count of jobs, at most what one read keeps.
fn countOf(field: ?[]const u8) Error!u16 {
    const value = try intOf(i64, field);
    if (value < 0 or value > industry_store.jobs_max) return error.ValueInvalid;
    return @intCast(value);
}

fn decodeStored(row: *query.Row) Error!parts.Stored {
    assert(row.taken >= head_columns);
    assert(row.taken + part_columns <= row.columns);
    const read_at = try optionalInt(try row.field());
    const expires = try optionalInt(try row.field());
    const refused = try boolOf(try row.field());
    // A part read has its Expires; one never read has neither.
    if ((read_at == null) != (expires == null)) return error.ValueInvalid;
    return .{ .read_at = read_at, .expires_at = expires orelse 0, .refused = refused };
}

fn decodeEveName(name: *EveName, field: ?[]const u8) Error!void {
    const bytes = field orelse {
        name.len = 0;
        return;
    };
    if (bytes.len == 0 or bytes.len > names.name_size_max) return error.TextInvalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.TextInvalid;
    @memcpy(name.bytes[0..bytes.len], bytes);
    name.len = @intCast(bytes.len);
    assert(name.slice().ptr == &name.bytes);
}

fn intOf(comptime T: type, field: ?[]const u8) Error!T {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeInt(T, bytes) catch return error.ValueInvalid;
}

fn optionalInt(field: ?[]const u8) Error!?i64 {
    const bytes = field orelse return null;
    return query.decodeInt(i64, bytes) catch return error.ValueInvalid;
}

fn optionalCount(field: ?[]const u8) Error!?i64 {
    const value = (try optionalInt(field)) orelse return null;
    if (value < 0) return error.ValueInvalid;
    return value;
}

fn idOf(field: ?[]const u8) Error!u32 {
    const value = try intOf(i64, field);
    if (value < 1 or value > id_max) return error.ValueInvalid;
    assert(field.?.len == 8);
    return @intCast(value);
}

/// An ID, or 0 for null.
fn optionalId(field: ?[]const u8) Error!u32 {
    if (field == null) return 0;
    return idOf(field);
}

fn levelOf(field: ?[]const u8) Error!u8 {
    const value = try intOf(i16, field);
    if (value < 0 or value > parts.level_max) return error.ValueInvalid;
    return @intCast(value);
}

fn boolOf(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeBool(bytes) catch return error.ValueInvalid;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// Writes a DataRow's body field by field, as `query.Row` reads it.
pub const TestRow = struct {
    buffer: [4096]u8 = undefined,
    at: u32 = 2,
    columns: u16 = 0,

    pub fn int(self: *TestRow, comptime T: type, value: T) void {
        self.lengthOf(@sizeOf(T));
        std.mem.writeInt(T, self.buffer[self.at..][0..@sizeOf(T)], value, .big);
        self.at += @sizeOf(T);
    }

    pub fn boolean(self: *TestRow, value: bool) void {
        self.lengthOf(1);
        self.buffer[self.at] = @intFromBool(value);
        self.at += 1;
    }

    pub fn text(self: *TestRow, value: []const u8) void {
        self.lengthOf(@intCast(value.len));
        @memcpy(self.buffer[self.at..][0..value.len], value);
        self.at += @intCast(value.len);
    }

    pub fn null_(self: *TestRow) void {
        self.lengthOf(-1);
    }

    fn lengthOf(self: *TestRow, length: i32) void {
        std.mem.writeInt(i32, self.buffer[self.at..][0..4], length, .big);
        self.at += 4;
        self.columns += 1;
    }

    pub fn row(self: *TestRow) query.Row {
        std.mem.writeInt(i16, self.buffer[0..2], @intCast(self.columns), .big);
        return .{ .reader = .{ .body = self.buffer[0..self.at], .position = 2 }, .columns = self.columns };
    }
};

pub fn testListRow(out: *TestRow, id: i64, name: []const u8, wallet: ?i64, read_at: ?i64) void {
    out.* = .{};
    out.int(i64, id);
    out.text(name);
    out.null_(); // label
    out.int(i64, 98000001);
    out.text("A Corp");
    out.null_();
    out.null_();
    out.int(i64, 5_000_000);
    out.int(i64, 250_000);
    out.int(i64, 3300);
    out.null_(); // no name yet
    out.int(i16, 4);
    out.int(i64, 1_800_000_000);
    out.int(i64, 1_800_086_400);
    out.int(i64, 30000142);
    out.text("Jita");
    out.null_();
    out.null_();
    out.boolean(true);
    out.null_();
    out.null_();
    out.null_();
    if (wallet) |cents| out.int(i64, cents) else out.null_();
    out.int(i64, 0b111);
    out.boolean(true);
    out.text("Europe/Berlin");
    for (parts.mine) |_| {
        if (read_at) |at| {
            out.int(i64, at);
            out.int(i64, at + 120);
        } else {
            out.null_();
            out.null_();
        }
        out.boolean(false);
    }
    // Industry jobs: two running, one done, the next end; ticked, read with the parts.
    out.int(i64, 2);
    out.int(i64, 1);
    out.int(i64, 1_800_003_600);
    out.boolean(true);
    if (read_at) |at| {
        out.int(i64, at);
        out.int(i64, at + 300);
    } else {
        out.null_();
        out.null_();
    }
    out.boolean(false);
    out.text("1234");
}

test "my characters: a row's industry jobs decode, and counts past one read's are refused" {
    var job: Job = undefined;
    job.init(7, 0);
    var built: TestRow = .{};
    testListRow(&built, 90000001, "Ann Bee", 12345, 1_700_000_000);
    var row = built.row();
    try job.takeRow(&row);
    const industry = job.rows[0].industry;
    try testing.expect(industry.ticked);
    try testing.expectEqual(@as(u16, 2), industry.running);
    try testing.expectEqual(@as(u16, 1), industry.done);
    try testing.expectEqual(@as(?i64, 1_800_003_600), industry.next);
    try testing.expectEqual(@as(?i64, 1_700_000_000), industry.stored.read_at);
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, 65, .big);
    try testing.expectError(error.ValueInvalid, countOf(&bytes));
    std.mem.writeInt(i64, &bytes, -1, .big);
    try testing.expectError(error.ValueInvalid, countOf(&bytes));
    std.mem.writeInt(i64, &bytes, 64, .big);
    try testing.expectEqual(@as(u16, 64), try countOf(&bytes));
}

test "my characters: a list row decodes every column it carries" {
    var job: Job = undefined;
    job.init(7, 0);
    var built: TestRow = .{};
    testListRow(&built, 90000001, "Ann Bee", 12345, 1_700_000_000);
    var row = built.row();
    try job.takeRow(&row);
    const mine = &job.rows[0];
    try testing.expectEqualStrings("Ann Bee", mine.nameSlice());
    try testing.expectEqualStrings("A Corp", mine.corporation.slice());
    try testing.expectEqual(@as(u32, 0), mine.alliance_id);
    try testing.expectEqual(@as(?i64, 5_000_000), mine.total_sp);
    try testing.expectEqual(@as(?i64, 250_000), mine.unallocated_sp);
    try testing.expectEqual(@as(u32, 3300), mine.training_id);
    try testing.expectEqual(@as(u8, 0), mine.training.len);
    try testing.expectEqual(@as(u8, 4), mine.training_level);
    try testing.expectEqualStrings("Jita", mine.system.slice());
    try testing.expect(mine.in_structure);
    try testing.expectEqual(@as(?i64, 12345), mine.wallet_cents);
    try testing.expectEqual(@as(?u128, 1234), mine.inventory_cents);
    try testing.expectEqual(@as(?u64, 0b111), mine.scopes);
    try testing.expectEqual(@as(?i64, 1_700_000_000), mine.stored[4].read_at);
    try testing.expect(job.ticked);
    try testing.expectEqualStrings("Europe/Berlin", job.timezone.slice());
    try testing.expectEqual(@as(u32, 1), job.count);
}

test "my characters: bad values are named, and the detail page takes only its character" {
    var job: Job = undefined;
    job.init(7, 0);
    var built: TestRow = .{};
    testListRow(&built, 0, "Ann Bee", null, null);
    var row = built.row();
    try testing.expectError(error.ValueInvalid, job.takeRow(&row));
    testListRow(&built, 90000001, "Ann Bee", null, null);
    job.init(7, 90000002);
    var row3 = built.row();
    try testing.expectError(error.ValueInvalid, job.takeRow(&row3));
    job.init(7, 90000001);
    var row4 = built.row();
    try job.takeRow(&row4);
    try testing.expectEqual(@as(u32, 1), job.count);
}

test "my characters: detail rows fill skills and queue, and an unknown kind is refused" {
    var job: Job = undefined;
    job.init(7, 90000001);
    job.phase = .detailing;
    var built: TestRow = .{};
    built.int(i16, 1);
    built.int(i64, 3300);
    built.text("Gunnery");
    built.int(i16, 5);
    built.int(i16, 4);
    built.int(i64, 256_000);
    built.null_();
    built.null_();
    var row = built.row();
    try job.takeDetail(&row);
    try testing.expectEqualStrings("Gunnery", job.skills[0].name.slice());
    try testing.expectEqual(@as(u8, 4), job.skills[0].active);
    built = .{};
    built.int(i16, 2);
    built.int(i64, 3301);
    built.null_();
    built.int(i16, 3);
    built.int(i16, 0);
    built.null_();
    built.null_();
    built.null_();
    var queued = built.row();
    try job.takeDetail(&queued);
    try testing.expectEqual(@as(u32, 1), job.queue_len);
    try testing.expectEqual(@as(?i64, null), job.queue[0].finishes);
    for ([_]i16{ 3, 1 }) |kind| {
        built = .{};
        built.int(i16, kind);
        built.int(i64, 3300);
        built.null_();
        built.int(i16, 5);
        built.int(i16, 9); // a skill's active level of 9
        built.int(i64, 1);
        built.null_();
        built.null_();
        var bad = built.row();
        const expected: Error = if (kind == 3) error.KindInvalid else error.ValueInvalid;
        try testing.expectError(expected, job.takeDetail(&bad));
    }
}

test "my characters: the stand-in Postgres describes the statements' columns as they are" {
    const stand_in_login = @import("../pg/stand_in_login.zig");
    inline for (.{ .{ List.column_types, stand_in_login.my_list_types }, .{ Detail.column_types, stand_in_login.my_detail_types } }) |pair| {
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
    try testing.expectEqual(@as(u64, store.feature_id), stand_in_login.my_feature_id);
}

test "my characters: the statements filter on the person and name each ID" {
    try testing.expect(std.mem.find(u8, List.text, "WHERE c.user_id = $1 AND ($2 = 0 OR c.character_id = $2)") != null);
    try testing.expect(std.mem.find(u8, Detail.text, "c.user_id = $1 AND c.character_id = $2") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, Detail.text, "c.user_id = $1"));
    try testing.expect(std.mem.find(u8, List.text, "(SELECT n.name FROM sde_types n WHERE n.id = s.ship_type_id)") != null);
    try testing.expect(std.mem.find(u8, List.text, "(SELECT n.name FROM sde_systems n WHERE n.id = s.system_id)") != null);
    // One lateral read of esi_reads, no join for each part, and no join for a name.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, List.text, "esi_reads"));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, List.text, "JOIN eve_names"));
    try testing.expectEqual(@as(usize, 0), std.mem.count(u8, List.text, "JOIN sde_"));
    try testing.expect(std.mem.find(u8, Detail.text, "sde_types n ON n.id = k.skill_id") != null);
}
