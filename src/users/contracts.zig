//! What the contracts and projects pages show (roadmap core 90): one Postgres job per page
//! over what the alerts' reads already store (src/esi/contracts_store.zig, migration 30,
//! and src/esi/projects_store.zig, migration 31). Nothing new is read from EVE.
//!
//! Job:
//!   `WhoContracts` (or `WhoProjects`) reads one row per character of the person: name,
//!   token scopes, the person's tick, the read's esi_reads row and when its list was last
//!   read whole and why the last read was given up, so the page can say why a character
//!   shows nothing, in My characters' words.
//!
//!   For /contracts, `Rows` then reads one page of the person's own contracts, across all
//!   their characters, and then one page of the contracts of the corporations they may
//!   see (src/users/corp_sight.zig): open and in progress first, then the finished, each by
//!   when it ends, soonest first. A contract between two of the person's characters shows
//!   once, under the first of them by ID. A filter by character, by type and by open or
//!   finished narrows both; every row carries how many match in all. For /projects,
//!   `Projects` reads the projects of those corporations, active first, by end.
//!
//!   The person is the session's user, the first parameter of every statement: another
//!   person's character reads as none. Values read back are untrusted and checked with
//!   named errors; titles and names come from players and are kept as text, escaped by the
//!   page.
//!
//! Inputs:
//!   The session's user and an `Ask` the page parsed; the backend's answers.
//!
//! Outputs:
//!   `who`, then `own`/`corp` (contracts) or `projects`, once the job ends well.
//!
//! Limits (src/constants.zig):
//!   characters_per_user_max, contracts_list_rows_max, projects_list_rows_max,
//!   contracts_title_size_max, eve_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const parts = @import("../esi/character_parts.zig");
const contracts = @import("../esi/contracts.zig");
const contracts_store = @import("../esi/contracts_store.zig");
const projects = @import("../esi/projects.zig");
const projects_store = @import("../esi/projects_store.zig");
const names = @import("../esi/names.zig");
const sight = @import("corp_sight.zig");
const mine_type = @import("my_characters.zig");

pub const who_max = users.characters_per_user_max;
pub const rows_max = constants.contracts_list_rows_max;
pub const projects_max = constants.projects_list_rows_max;
pub const id_max = parts.id_max;
pub const title_size_max = contracts.title_size_max;
pub const Failure = contracts_store.Failure;
pub const EveName = mine_type.EveName;
/// The largest volume a row tells, in hundredths of a cubic metre: past every hold.
pub const volume_max: i64 = 1_000_000_000_000_000;
const cents_max: i64 = @intCast(constants.contracts_isk_max * 100);
/// The furthest a page may start.
pub const start_max: u32 = 100_000;

comptime {
    assert(users.name_size_max <= names.name_size_max);
    assert(title_size_max <= std.math.maxInt(u8) and names.name_size_max <= std.math.maxInt(u8));
    assert(rows_max >= 1 and projects_max >= 1 and who_max <= std.math.maxInt(u16));
}

pub const Error = users.Error || query.Error || error{
    /// A row with a value outside what the tables allow.
    ValueInvalid,
    /// More rows than the page holds.
    RowsTooMany,
    /// Postgres refused a statement.
    QueryRefused,
};

/// Which page the job is for.
pub const Kind = enum(u8) { contracts, projects };
/// Open (outstanding or in progress) or finished; `all` both.
pub const State = enum(u8) { all = 0, open = 1, finished = 2 };

/// What the page asked: from its query string.
pub const Ask = struct {
    kind: Kind = .contracts,
    /// A character of the person, or 0 for all.
    character: u32 = 0,
    /// A type, or null for every type.
    type: ?contracts.Type = null,
    state: State = .all,
    start: u32 = 0,
    corp_start: u32 = 0,
};

/// One character's row of the who statements.
pub const Who = struct {
    id: u32,
    name: [users.name_size_max]u8,
    name_len: u8,
    /// The token's known scopes, or null with no token.
    scopes: ?u64,
    ticked: bool,
    stored: parts.Stored,
    /// Unix seconds when the list was last read whole; null when it never was.
    shown_at: ?i64,
    /// Why the last read was given up, if it was.
    failure: ?Failure,

    pub fn nameSlice(who: *const Who) []const u8 {
        assert(who.name_len > 0 and who.name_len <= users.name_size_max);
        assert(who.id > 0);
        return who.name[0..who.name_len];
    }
};

/// Someone a contract names: 0 for nobody, a name empty until EVE gave one.
pub const Party = struct {
    id: u32 = 0,
    name: EveName = .{},
};

pub const Row = struct {
    contract_id: u32,
    /// The character, or the corporation, whose list holds it.
    owner: EveName,
    type: contracts.Type,
    title: [title_size_max]u8,
    title_len: u8,
    issuer: Party,
    assignee: Party,
    acceptor: Party,
    price_cents: i64,
    reward_cents: i64,
    collateral_cents: i64,
    /// Hundredths of a cubic metre.
    volume: i64,
    status: contracts.Status,
    /// Unix seconds.
    expires: i64,

    pub fn titleSlice(row: *const Row) []const u8 {
        assert(row.title_len <= title_size_max);
        assert(row.contract_id > 0);
        return row.title[0..row.title_len];
    }

    pub fn open(row: *const Row) bool {
        assert(row.contract_id > 0);
        return row.status == .outstanding or row.status == .in_progress;
    }
};

pub const Project = struct {
    corporation: Party,
    name: [projects.name_size_max]u8,
    name_len: u8,
    state: projects.State,
    current: i64,
    desired: i64,
    reward_cents: i64,
    remaining_cents: i64,
    /// Unix seconds, or null for a project with no end.
    ends: ?i64,

    pub fn nameSlice(project: *const Project) []const u8 {
        assert(project.name_len <= projects.name_size_max);
        assert(project.corporation.id > 0);
        return project.name[0..project.name_len];
    }
};

const who_columns = [_]query.Type{ .int8, .text, .int8, .bool, .int8, .int8, .bool, .int8, .int2 };
const row_columns = [_]query.Type{
    .int8, .text, .int2, .text, .int8, .text, .int8, .text, .int8, .text, .int8, .int8, .int8, .int8, .int2, .int8, .int8,
};
const project_columns = [_]query.Type{ .int8, .text, .text, .int2, .int8, .int8, .int8, .int8, .int8 };

fn whoSql(comptime held: []const u8, comptime feature: u8, comptime route: u8, comptime list: []const u8) []const u8 {
    comptime assert(held.len > 0 and list.len > 0);
    comptime assert(feature > 0 and route > 0);
    return std.fmt.comptimePrint("SELECT c.character_id, c.name, tok.scopes AS {[held]s}, " ++
        "EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = c.user_id AND f.feature = {[feature]d}), " ++
        "extract(epoch FROM r.read_at)::int8, extract(epoch FROM r.expires_at)::int8, coalesce(r.refused_at IS NOT NULL, false), " ++
        "extract(epoch FROM l.shown_at)::int8, l.failure FROM characters c " ++
        "LEFT JOIN esi_tokens tok ON tok.character_id = c.character_id " ++
        "LEFT JOIN esi_reads r ON r.route = {[route]d} AND r.subject = c.character_id AND r.page = 0 " ++
        "LEFT JOIN {[list]s} " ++
        "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {[limit]d}", .{
        .held = held,
        .feature = feature,
        .route = route,
        .list = list,
        .limit = who_max + 1,
    });
}

/// Person $1's characters, by name, with how their own contracts' reads went.
pub const WhoContracts = query.Statement(
    whoSql("contract_held", contracts_store.feature_id, contracts_store.character_route, "contract_lists l ON NOT l.corporation AND l.owner_id = c.character_id"),
    &.{.int8},
    &who_columns,
);

/// Person $1's characters, by name, with how their corporations' projects reads went.
pub const WhoProjects = query.Statement(
    whoSql("project_held", projects_store.feature_id, projects_store.route_number, "project_lists l ON l.corporation_id = c.corporation_id"),
    &.{.int8},
    &who_columns,
);

pub const open_sql = std.fmt.comptimePrint("status IN ({d}, {d})", .{ @backingInt(contracts.Status.outstanding), @backingInt(contracts.Status.in_progress) });

fn partySql(comptime column: []const u8) []const u8 {
    return "p." ++ column ++ ", coalesce((SELECT m.name FROM mine m WHERE m.character_id = p." ++ column ++
        "), (SELECT n.name FROM eve_names n WHERE n.id = p." ++ column ++ "))";
}

/// One page of person $1's contracts: their characters' own ($2 false) or their
/// corporations' ($2 true), of character $3 (0 all), type $4 (-1 all) and state $5, past $6.
pub const Rows = query.Statement(
    std.fmt.comptimePrint("WITH mine AS (SELECT character_id, name, corporation_id FROM characters WHERE user_id = $1 ORDER BY character_id LIMIT {[who]d}), " ++
        "lists AS (SELECT false AS corporation, m.character_id AS owner_id FROM mine m WHERE NOT $2 AND ($3 = 0 OR m.character_id = $3) " ++
        "UNION ALL SELECT true, s.corporation_id FROM ({[sight]s}) s WHERE $2 AND ($3 = 0 OR s.corporation_id = " ++
        "(SELECT corporation_id FROM mine WHERE character_id = $3))), " ++
        // The order and the page are worked out on narrow rows; only the page's rows are
        // read whole, each through its key, with their names.
        "picked AS (SELECT DISTINCT ON (ct.contract_id) ct.corporation, ct.owner_id, ct.contract_id, ct.{[open]s} AS open, " ++
        "ct.expires_at FROM lists l JOIN contracts ct ON ct.corporation = l.corporation AND ct.owner_id = l.owner_id " ++
        "WHERE ($4 < 0 OR ct.type = $4) AND ($5 = 0 OR (ct.{[open]s}) = ($5 = 1)) ORDER BY ct.contract_id, ct.owner_id), " ++
        "paged AS (SELECT k.*, count(*) OVER () AS total FROM picked k ORDER BY k.open DESC, k.expires_at, k.contract_id OFFSET $6 LIMIT {[rows]d}) " ++
        "SELECT p.contract_id, coalesce((SELECT m.name FROM mine m WHERE m.character_id = p.owner_id AND NOT p.corporation), " ++
        "(SELECT n.name FROM eve_names n WHERE n.id = p.owner_id)), p.type, p.title, " ++
        "{[issuer]s}, {[assignee]s}, {[acceptor]s}, p.price_cents, p.reward_cents, p.collateral_cents, " ++
        "LEAST(round(p.volume * 100), {[volume]d})::int8, p.status, extract(epoch FROM p.expires_at)::int8, g.total " ++
        "FROM paged g JOIN contracts p ON p.corporation = g.corporation AND p.owner_id = g.owner_id AND p.contract_id = g.contract_id " ++
        "ORDER BY g.open DESC, g.expires_at, g.contract_id", .{
        .who = who_max,
        .sight = sight.contracts_sql,
        .open = open_sql,
        .issuer = partySql("issuer_id"),
        .assignee = partySql("assignee_id"),
        .acceptor = partySql("acceptor_id"),
        .volume = volume_max,
        .rows = rows_max,
    }),
    &.{ .int8, .bool, .int8, .int2, .int2, .int8 },
    &row_columns,
);

/// The projects of the corporations person $1 may see, active first, by end, one past
/// the page's limit.
pub const Projects = query.Statement(
    std.fmt.comptimePrint("SELECT p.corporation_id, (SELECT n.name FROM eve_names n WHERE n.id = p.corporation_id), p.name, p.state, " ++
        "p.current, p.desired, p.reward_cents, p.remaining_cents, extract(epoch FROM p.ends_at)::int8 FROM ({[sight]s}) s " ++
        "JOIN projects p ON p.corporation_id = s.corporation_id ORDER BY p.state = {[active]d} DESC, p.ends_at NULLS LAST, p.number LIMIT {[limit]d}", .{
        .sight = sight.projects_sql,
        .active = projects_store.active,
        .limit = projects_max + 1,
    }),
    &.{.int8},
    &project_columns,
);

comptime {
    assert(WhoContracts.column_types.len == who_columns.len and Rows.column_types.len == row_columns.len);
    assert(Projects.column_types.len == project_columns.len and WhoProjects.parameter_types.len == 1);
}

pub const Phase = enum(u8) { who, own, corp, projects };

pub const Job = struct {
    user: users.UserId,
    ask: Ask,
    phase: Phase = .who,
    query: query.Query = undefined,
    who: [who_max]Who = undefined,
    who_count: u32 = 0,
    own: [rows_max]Row = undefined,
    own_count: u32 = 0,
    /// How many own contracts match in all; 0 when no row came back.
    own_total: u64 = 0,
    corp: [rows_max]Row = undefined,
    corp_count: u32 = 0,
    corp_total: u64 = 0,
    projects: [projects_max]Project = undefined,
    project_count: u32 = 0,
    /// More projects than `projects_max` came back: the rest were left out.
    cut: bool = false,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy.
    pub fn init(job: *Job, user: users.UserId, ask: *const Ask) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(ask.character <= id_max and ask.start <= start_max and ask.corp_start <= start_max);
        job.* = .{ .user = user, .ask = ask.* };
        assert(job.ask.kind == ask.kind and job.ask.start == ask.start);
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.who_count == 0 and job.own_count == 0);
        assert(job.failure == null);
        return .{ .context = job, .start = start, .receive = receive };
    }

    pub fn userParameters(job: *const Job) WhoContracts.Parameters {
        assert(job.user > 0);
        assert(WhoContracts.parameter_types.len == Projects.parameter_types.len);
        return .{.{ .int8 = @intCast(job.user) }};
    }

    pub fn rowsParameters(job: *const Job, corp: bool) Rows.Parameters {
        const ask = &job.ask;
        assert(job.user > 0 and ask.kind == .contracts);
        assert(ask.character <= id_max);
        const kind: i16 = if (ask.type) |value| @backingInt(value) else -1;
        return .{
            .{ .int8 = @intCast(job.user) },     .{ .bool = corp },
            .{ .int8 = ask.character },          .{ .int2 = kind },
            .{ .int2 = @backingInt(ask.state) }, .{ .int8 = if (corp) ask.corp_start else ask.start },
        };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.who_count == 0 and job.phase == .who);
        const params = job.userParameters();
        job.query = switch (job.ask.kind) {
            .contracts => query.startExtended(writer, WhoContracts, &params),
            .projects => query.startExtended(writer, WhoProjects, &params),
        } catch |err| return job.fail(err);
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
                if (job.next()) |phase| {
                    job.phase = phase;
                    job.query = job.startPhase(writer) catch |err| return job.fail(err);
                    return .pending;
                }
                job.done = true;
                return .{ .done = outcome.status };
            },
        }
    }

    /// The phase after this one, or null when the job is done.
    fn next(job: *const Job) ?Phase {
        assert(!job.done);
        const result: ?Phase = switch (job.phase) {
            .who => if (job.ask.kind == .contracts) .own else .projects,
            .own => .corp,
            .corp, .projects => null,
        };
        assert(result == null or @backingInt(result.?) > @backingInt(job.phase));
        return result;
    }

    fn startPhase(job: *Job, writer: *wire.Writer) query.Error!query.Query {
        assert(job.phase != .who);
        assert(!job.done);
        return switch (job.phase) {
            .who => unreachable,
            .own => query.startExtended(writer, Rows, &job.rowsParameters(false)),
            .corp => query.startExtended(writer, Rows, &job.rowsParameters(true)),
            .projects => query.startExtended(writer, Projects, &job.userParameters()),
        };
    }

    pub fn take(job: *Job, row: *query.Row) Error!void {
        assert(!job.done);
        assert(row.taken == 0);
        switch (job.phase) {
            .who => try job.takeWho(row),
            .own => try takeRow(&job.own, &job.own_count, &job.own_total, row),
            .corp => try takeRow(&job.corp, &job.corp_count, &job.corp_total, row),
            .projects => try job.takeProject(row),
        }
    }

    fn takeWho(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .who);
        assert(job.who_count <= who_max);
        if (job.who_count == who_max) return error.RowsTooMany;
        const who = &job.who[job.who_count];
        who.id = try idOf(try row.field());
        const name = try users.decodeName(try row.field());
        @memcpy(who.name[0..name.len], name);
        who.name_len = @intCast(name.len);
        const held = try row.field();
        who.scopes = if (held) |bytes| try users.decodeScopes(bytes) else null;
        who.ticked = try boolOf(try row.field());
        const read_at = try optionalInt(try row.field());
        const expires = try optionalInt(try row.field());
        // A read has its Expires; one never read has neither.
        if ((read_at == null) != (expires == null)) return error.ValueInvalid;
        who.stored = .{ .read_at = read_at, .expires_at = expires orelse 0, .refused = try boolOf(try row.field()) };
        who.shown_at = try optionalInt(try row.field());
        const failure = try row.field();
        who.failure = if (failure) |bytes| try enumOf(Failure, bytes, 1) else null;
        job.who_count += 1;
        assert(row.taken == who_columns.len);
    }

    fn takeProject(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .projects);
        assert(job.project_count <= projects_max);
        if (job.cut) return error.RowsTooMany;
        if (job.project_count == projects_max) {
            // The one row past the limit only tells that some were left out.
            job.cut = true;
            return;
        }
        const out = &job.projects[job.project_count];
        out.corporation.id = try idOf(try row.field());
        try decodeEveName(&out.corporation.name, try row.field());
        const name = try textOf(try row.field(), projects.name_size_max);
        @memcpy(out.name[0..name.len], name);
        out.name_len = @intCast(name.len);
        out.state = try enumOf(projects.State, try row.field(), 0);
        out.current = try rangeOf(try intOf(i64, try row.field()), 0, @intCast(projects.progress_max));
        out.desired = try rangeOf(try intOf(i64, try row.field()), 0, @intCast(projects.progress_max));
        out.reward_cents = try rangeOf(try intOf(i64, try row.field()), 0, cents_max);
        out.remaining_cents = try rangeOf(try intOf(i64, try row.field()), 0, cents_max);
        out.ends = try optionalInt(try row.field());
        job.project_count += 1;
        assert(row.taken == project_columns.len);
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        return error.ExchangeFailed;
    }
};

/// One contract row into `rows`, with the count of all that match.
fn takeRow(rows: *[rows_max]Row, count: *u32, total: *u64, row: *query.Row) Error!void {
    assert(count.* <= rows_max);
    assert(row.taken == 0);
    if (count.* == rows_max) return error.RowsTooMany;
    const out = &rows[count.*];
    out.contract_id = try idOf(try row.field());
    try decodeEveName(&out.owner, try row.field());
    out.type = try enumOf(contracts.Type, try row.field(), 0);
    const title = try textOf(try row.field(), title_size_max);
    @memcpy(out.title[0..title.len], title);
    out.title_len = @intCast(title.len);
    try decodeParty(&out.issuer, row, false);
    try decodeParty(&out.assignee, row, true);
    try decodeParty(&out.acceptor, row, true);
    out.price_cents = try rangeOf(try intOf(i64, try row.field()), 0, cents_max);
    out.reward_cents = try rangeOf(try intOf(i64, try row.field()), 0, cents_max);
    out.collateral_cents = try rangeOf(try intOf(i64, try row.field()), 0, cents_max);
    out.volume = try rangeOf(try intOf(i64, try row.field()), 0, volume_max);
    out.status = try enumOf(contracts.Status, try row.field(), 0);
    out.expires = try intOf(i64, try row.field());
    const all = try rangeOf(try intOf(i64, try row.field()), 1, std.math.maxInt(i64));
    // Every row of one statement carries the same count.
    if (count.* > 0 and all != total.*) return error.ValueInvalid;
    total.* = @intCast(all);
    count.* += 1;
    assert(row.taken == row_columns.len);
}

fn decodeParty(out: *Party, row: *query.Row, comptime nobody: bool) Error!void {
    assert(row.taken > 0);
    const value = try intOf(i64, try row.field());
    if (value < @intFromBool(!nobody) or value > id_max) return error.ValueInvalid;
    out.id = @intCast(value);
    try decodeEveName(&out.name, try row.field());
    // Nobody has no name.
    if (out.id == 0 and out.name.len > 0) return error.ValueInvalid;
    assert(out.id <= id_max);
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

/// Text a player wrote: valid UTF-8 within `max` bytes, empty allowed.
fn textOf(field: ?[]const u8, max: u32) Error![]const u8 {
    const bytes = field orelse return error.ValueInvalid;
    if (bytes.len > max) return error.ValueInvalid;
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.ValueInvalid;
    assert(bytes.len <= max);
    return bytes;
}

fn enumOf(comptime E: type, field: ?[]const u8, first: i16) Error!E {
    const number = try intOf(i16, field);
    const count: i16 = @intCast(std.enums.values(E).len);
    if (number < first or number >= first + count) return error.ValueInvalid;
    const result: E = @fromBackingInt(@intCast(number));
    assert(@backingInt(result) == number);
    assert(first == 0 or first == 1);
    return result;
}

fn rangeOf(value: i64, min: i64, max: i64) Error!i64 {
    assert(min <= max);
    if (value < min or value > max) return error.ValueInvalid;
    assert(value >= min);
    return value;
}

fn intOf(comptime T: type, field: ?[]const u8) Error!T {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeInt(T, bytes) catch return error.ValueInvalid;
}

fn optionalInt(field: ?[]const u8) Error!?i64 {
    const bytes = field orelse return null;
    return query.decodeInt(i64, bytes) catch return error.ValueInvalid;
}

fn idOf(field: ?[]const u8) Error!u32 {
    const value = try intOf(i64, field);
    if (value < 1 or value > id_max) return error.ValueInvalid;
    assert(field.?.len == 8);
    return @intCast(value);
}

fn boolOf(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.ValueInvalid;
    return query.decodeBool(bytes) catch return error.ValueInvalid;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
pub const TestRow = mine_type.TestRow;

test "contracts: every statement filters on the person and reads lists through their keys" {
    inline for (.{ WhoContracts.text, WhoProjects.text }) |text| {
        try testing.expect(std.mem.find(u8, text, "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT 257") != null);
    }
    try testing.expect(std.mem.find(u8, WhoContracts.text, "r.route = 17 ") != null);
    try testing.expect(std.mem.find(u8, WhoProjects.text, "r.route = 19 ") != null);
    try testing.expect(std.mem.find(u8, Rows.text, "FROM characters WHERE user_id = $1 ORDER BY character_id LIMIT 256)") != null);
    try testing.expect(std.mem.find(u8, Rows.text, "JOIN contracts ct ON ct.corporation = l.corporation AND ct.owner_id = l.owner_id") != null);
    try testing.expect(std.mem.find(u8, Rows.text, sight.contracts_sql) != null);
    try testing.expect(std.mem.find(u8, Rows.text, "ORDER BY k.open DESC, k.expires_at, k.contract_id OFFSET $6 LIMIT 100)") != null);
    try testing.expect(std.mem.find(u8, Rows.text, "JOIN contracts p ON p.corporation = g.corporation AND p.owner_id = g.owner_id AND p.contract_id = g.contract_id") != null);
    try testing.expect(std.mem.find(u8, Projects.text, sight.projects_sql) != null);
    try testing.expect(std.mem.find(u8, Projects.text, "JOIN projects p ON p.corporation_id = s.corporation_id") != null);
}

test "contracts: the stand-in Postgres describes the statements' columns as they are" {
    const stand_in_login = @import("../pg/stand_in_login.zig");
    inline for (.{
        .{ WhoContracts.column_types, stand_in_login.inventory_who_types },
        .{ Rows.column_types, stand_in_login.contract_row_types },
        .{ Projects.column_types, stand_in_login.project_row_types },
    }) |pair| {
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

pub fn testContractRow(out: *TestRow, id: i64, status: i16, total: i64, title: []const u8) void {
    assert(id > 0 and total > 0);
    assert(title.len < out.buffer.len / 2);
    out.* = .{};
    out.int(i64, id);
    out.text("Ada");
    out.int(i16, @backingInt(contracts.Type.courier));
    out.text(title);
    out.int(i64, 90);
    out.text("Issuer <b>");
    out.int(i64, 0);
    out.null_();
    out.int(i64, 0);
    out.null_();
    out.int(i64, 150);
    out.int(i64, 0);
    out.int(i64, 1_000_000);
    out.int(i64, 12_345);
    out.int(i16, status);
    out.int(i64, 1_800_000_000);
    out.int(i64, total);
}

test "contracts: a row is taken with its names and amounts, and bad values are refused by name" {
    var job: Job = undefined;
    job.init(7, &.{});
    job.phase = .own;
    var test_row: TestRow = .{};
    testContractRow(&test_row, 5, 0, 2, "Haul <me>");
    var row = test_row.row();
    try job.take(&row);
    try testing.expectEqual(@as(u32, 1), job.own_count);
    try testing.expectEqual(@as(u64, 2), job.own_total);
    try testing.expectEqualStrings("Haul <me>", job.own[0].titleSlice());
    try testing.expectEqual(@as(u32, 0), job.own[0].assignee.id);
    try testing.expect(job.own[0].open());
    // A second row naming another total.
    testContractRow(&test_row, 6, 0, 3, "");
    row = test_row.row();
    try testing.expectError(error.ValueInvalid, job.take(&row));
    // A status past the known ones.
    testContractRow(&test_row, 6, 10, 2, "");
    row = test_row.row();
    try testing.expectError(error.ValueInvalid, job.take(&row));
    // A title past its limit.
    const long: [title_size_max + 1]u8 = @splat('a');
    testContractRow(&test_row, 6, 0, 2, &long);
    row = test_row.row();
    try testing.expectError(error.ValueInvalid, job.take(&row));
    try testing.expectEqual(@as(u32, 1), job.own_count);
}

test "contracts: the phases follow the page, and the parameters carry its filters" {
    var job: Job = undefined;
    job.init(7, &.{ .character = 9, .type = .courier, .state = .finished, .start = 100, .corp_start = 50 });
    try testing.expectEqual(Phase.own, job.next().?);
    const own = job.rowsParameters(false);
    try testing.expectEqual(@as(i16, @backingInt(contracts.Type.courier)), own[3].?.int2);
    try testing.expectEqual(@as(i16, 2), own[4].?.int2);
    try testing.expectEqual(@as(i64, 100), own[5].?.int8);
    try testing.expectEqual(@as(i64, 50), job.rowsParameters(true)[5].?.int8);
    try testing.expect(job.rowsParameters(true)[1].?.bool);
    job.phase = .corp;
    try testing.expect(job.next() == null);
    job.init(7, &.{ .kind = .projects });
    try testing.expectEqual(Phase.projects, job.next().?);
    job.init(7, &.{});
    try testing.expectEqual(@as(i16, -1), job.rowsParameters(false)[3].?.int2);
}
