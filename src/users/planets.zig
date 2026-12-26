//! What the planets page shows (roadmap core 75): one Postgres job that reads a person's
//! characters with how their planets reads went, then the lines of every colony their
//! shown reads keep (src/esi/planets_store.zig, migration 29).
//!
//! Job:
//!   `Who` reads one row per character of the person: name, token scopes, whether the
//!   person ticked Planets, the planets read's esi_reads row, when the shown read was made
//!   and why the last one was given up. `Lines` then reads at most `lines_max` lines, and
//!   one more to tell that some were left out: for each colony, its own line, then its
//!   extractors, its storage and launchpads (with the m³ their contents take of the type's
//!   capacity, by the static data) each followed by what it holds, and its factories, one
//!   line a schematic with how many are idle. Colonies come with the one whose extractor
//!   stops first on top. The person is the session's user, a parameter of both
//!   statements: another person's character reads as no row at all.
//!
//!   A factory is idle when it has no last cycle start, or (once the static data knows its
//!   schematic) one older than two of its
//!   schematic's cycles before the colony's last update.
//!
//!   Rows read back are untrusted: each value is checked against what the tables allow,
//!   with a named error; a row past the limit fails the job.
//!
//! Inputs:
//!   The session's user; the backend's answers.
//!
//! Outputs:
//!   `who[0..who_count]` and `lines[0..count]`, and whether lines were left out, once the
//!   job ends well; otherwise `failure` (and `sqlstate` for a refused statement).
//!
//! Limits (src/constants.zig):
//!   characters_per_user_max, planets_lines_max, eve_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const parts = @import("../esi/character_parts.zig");
const planets = @import("../esi/planets.zig");
const store = @import("../esi/planets_store.zig");
const names = @import("../esi/names.zig");
const mine_type = @import("my_characters.zig");

pub const who_max = users.characters_per_user_max;
pub const lines_max = constants.planets_lines_max;
pub const id_max = parts.id_max;
pub const Failure = store.Failure;
pub const PlanetType = planets.PlanetType;
pub const EveName = mine_type.EveName;

comptime {
    assert(lines_max <= std.math.maxInt(u16) and who_max <= std.math.maxInt(u16));
    assert(lines_max >= planets.colonies_max * 16);
}

pub const Error = users.Error || query.Error || error{
    /// A row with a value outside what the tables allow.
    ValueInvalid,
    /// More rows than the page holds.
    RowsTooMany,
    /// Postgres refused a statement.
    QueryRefused,
};

/// One character's row of `Who`.
pub const Who = struct {
    id: u32,
    name: [users.name_size_max]u8,
    name_len: u8,
    /// The token's known scopes, or null with no token.
    scopes: ?u64,
    ticked: bool,
    stored: parts.Stored,
    /// Unix seconds when the shown read was made; null when none is shown.
    shown_at: ?i64,
    /// Why the last read was given up, if it was.
    failure: ?Failure,

    pub fn nameSlice(who: *const Who) []const u8 {
        assert(who.name_len > 0 and who.name_len <= users.name_size_max);
        assert(who.id > 0);
        return who.name[0..who.name_len];
    }
};

/// What a line of `Lines` is about.
pub const Kind = enum(u8) {
    /// The colony itself.
    colony = 1,
    /// An extractor: its product, amount a cycle, cycle and end.
    extractor = 2,
    /// A storage facility, launchpad or command center: its type, m³ used and capacity.
    storage = 3,
    /// What the storage line above holds: a type and an amount.
    content = 4,
    /// Factories of one schematic: how many, how many idle, the latest cycle start.
    factories = 5,
};

/// One line of `Lines`. Every line names its colony; the rest is by `kind`.
pub const Line = struct {
    kind: Kind,
    character_id: u32,
    planet_id: u32,
    planet_type: PlanetType,
    system_id: u32,
    level: u8,
    /// Unix seconds when EVE last worked the colony out.
    last_update: i64,
    /// The colony's first extractor end, Unix seconds; null with none.
    first_end: ?i64,
    pin_id: u64,
    /// The extractor's product, the storage's type, the content's type or the schematic;
    /// 0 on the colony's own line.
    item: u32,
    /// The item's name, or on the colony's own line its system's; empty until the static
    /// data gives it.
    item_name: EveName,
    /// An amount a cycle, an amount held, or how many factories.
    amount: u64,
    cycle_s: u32,
    /// An extractor's end or a factories line's latest cycle start; null for none.
    at: ?i64,
    /// A storage line's m³ used, rounded up, and its type's capacity.
    used_m3: u64,
    capacity_m3: u64,
    /// A factories line's idle factories.
    idle: u32,
};

const who_columns = [_]query.Type{ .int8, .text, .int8, .bool, .int8, .int8, .bool, .int8, .int2 };
const line_columns = [_]query.Type{
    .int2, .int8, .int8, .int2, .int8, .int2, .int8, .int8, .int8, .int8, .text, .int8, .int8, .int8, .int8, .int8, .int8,
};

/// Person $1's characters, by name, with how their planets reads went.
pub const WhoList = query.Statement(
    std.fmt.comptimePrint("SELECT c.character_id, c.name, tok.scopes AS held, " ++
        "EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = c.user_id AND f.feature = {[feature]d}), " ++
        "extract(epoch FROM r.read_at)::int8, extract(epoch FROM r.expires_at)::int8, coalesce(r.refused_at IS NOT NULL, false), " ++
        "extract(epoch FROM p.shown_at)::int8, p.failure FROM characters c " ++
        "LEFT JOIN esi_tokens tok ON tok.character_id = c.character_id " ++
        "LEFT JOIN esi_reads r ON r.route = {[route]d} AND r.subject = c.character_id AND r.page = 0 " ++
        "LEFT JOIN character_planets p ON p.character_id = c.character_id " ++
        "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {[limit]d}", .{
        .feature = store.feature_id,
        .route = store.route_number,
        .limit = who_max + 1,
    }),
    &.{.int8},
    &who_columns,
);

/// The colonies of person $1's shown reads, each with its first extractor end, in the
/// page's order, at most one past the page's lines.
const colonies_sql = std.fmt.comptimePrint("(SELECT pc.character_id, pc.read, pc.planet_id, pc.planet_type, pc.system_id, s.name AS system_name, pc.level, " ++
    "pc.last_update, (SELECT min(x.expiry_at) FROM planet_pins x WHERE x.character_id = pc.character_id AND x.read = pc.read " ++
    "AND x.planet_id = pc.planet_id AND x.product_type_id IS NOT NULL) AS first_end FROM characters c JOIN character_planets p ON p.character_id = c.character_id " ++
    "AND p.shown > 0 JOIN planet_colonies pc ON pc.character_id = c.character_id AND pc.read = p.shown " ++
    "LEFT JOIN sde_systems s ON s.id = pc.system_id WHERE c.user_id = $1 ORDER BY first_end NULLS LAST, pc.planet_id, pc.character_id " ++
    "LIMIT {d}) col ", .{lines_max + 1});

/// The colony's pins, found through their key.
const colony_pin = "x.character_id = col.character_id AND x.read = col.read AND x.planet_id = col.planet_id";

/// Storage: a pin that is neither extractor nor factory, with contents or room for some.
const storage_where = "x.product_type_id IS NULL AND x.schematic_id IS NULL AND (coalesce(t.capacity, 0) > 0 OR EXISTS (SELECT 1 FROM planet_contents ct " ++
    "WHERE ct.character_id = x.character_id AND ct.read = x.read AND ct.planet_id = x.planet_id AND ct.pin_id = x.pin_id))";

/// One colony's lines (`Kind`), in the page's order, at most one past the page's: a
/// storage line is followed by what it holds (`ord` keeps them together).
const colony_lines = std.fmt.comptimePrint("CROSS JOIN LATERAL (SELECT * FROM (" ++
    "SELECT 1 AS kind, 1 AS ord, 0::int8 AS pin_id, 0::int8 AS item, col.system_name AS item_name, 0::int8 AS amount, 0::int8 AS cycle_s, " ++
    "NULL::timestamptz AS at, 0::int8 AS used, 0::int8 AS capacity, 0::int8 AS idle " ++
    "UNION ALL SELECT 2, 2, x.pin_id, x.product_type_id, t.name, x.qty_per_cycle, x.cycle_s, x.expiry_at, 0, 0, 0 FROM planet_pins x " ++
    "LEFT JOIN sde_types t ON t.id = x.product_type_id WHERE " ++ colony_pin ++ " AND x.product_type_id IS NOT NULL " ++
    "UNION ALL SELECT 3, 3, x.pin_id, x.type_id, t.name, 0, 0, NULL, ceil(coalesce((SELECT sum(ct.amount * coalesce(it.volume, 0)) " ++
    "FROM planet_contents ct LEFT JOIN sde_types it ON it.id = ct.type_id WHERE ct.character_id = x.character_id AND ct.read = x.read " ++
    "AND ct.planet_id = x.planet_id AND ct.pin_id = x.pin_id), 0))::int8, ceil(coalesce(t.capacity, 0))::int8, 0 FROM planet_pins x " ++
    "LEFT JOIN sde_types t ON t.id = x.type_id WHERE " ++ colony_pin ++ " AND " ++ storage_where ++ " " ++
    "UNION ALL SELECT 4, 3, x.pin_id, ct.type_id, it.name, ct.amount, 0, NULL, 0, 0, 0 FROM planet_pins x LEFT JOIN sde_types t ON t.id = x.type_id " ++
    "JOIN planet_contents ct ON ct.character_id = x.character_id AND ct.read = x.read AND ct.planet_id = x.planet_id AND ct.pin_id = x.pin_id " ++
    "LEFT JOIN sde_types it ON it.id = ct.type_id WHERE " ++ colony_pin ++ " AND " ++ storage_where ++ " " ++
    "UNION ALL SELECT 5, 5, min(x.pin_id), x.schematic_id, min(sc.name), count(*), min(coalesce(sc.cycle_time, 0)), max(x.last_cycle_start), 0, 0, " ++
    "count(*) FILTER (WHERE x.last_cycle_start IS NULL OR x.last_cycle_start < col.last_update - 2 * sc.cycle_time * interval '1 second') " ++
    "FROM planet_pins x LEFT JOIN sde_schematics sc ON sc.id = x.schematic_id WHERE " ++ colony_pin ++ " AND x.schematic_id IS NOT NULL " ++
    "GROUP BY x.schematic_id) u ORDER BY ord, pin_id, kind, item_name COLLATE \"C\", item LIMIT {d}) l ", .{lines_max + 1});

/// The lines of person $1's colonies, first-stopping colony first, at most `lines_max`
/// and one more. Colonies come first and each colony's lines after, in order, so Postgres
/// stops at the limit without working out every line of every colony.
pub const Lines = query.Statement(
    std.fmt.comptimePrint("SELECT l.kind::int2, col.character_id, col.planet_id, col.planet_type, col.system_id, col.level, " ++
        "extract(epoch FROM col.last_update)::int8, extract(epoch FROM col.first_end)::int8, l.pin_id, l.item, l.item_name, l.amount, " ++
        "l.cycle_s, extract(epoch FROM l.at)::int8, l.used, l.capacity, l.idle FROM " ++ colonies_sql ++ colony_lines ++
        "ORDER BY col.first_end NULLS LAST, col.planet_id, col.character_id, l.ord, l.pin_id, l.kind, l.item_name COLLATE \"C\", l.item LIMIT {d}", .{lines_max + 1}),
    &.{.int8},
    &line_columns,
);

comptime {
    assert(WhoList.column_types.len == who_columns.len and Lines.column_types.len == line_columns.len);
    assert(Lines.parameter_types.len == 1);
}

pub const Phase = enum(u8) { who, lines };

pub const Job = struct {
    user: users.UserId,
    phase: Phase = .who,
    query: query.Query = undefined,
    who: [who_max]Who = undefined,
    who_count: u32 = 0,
    lines: [lines_max]Line = undefined,
    count: u32 = 0,
    /// More lines than `lines_max` came back: the rest were left out.
    cut: bool = false,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy.
    pub fn init(job: *Job, user: users.UserId) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        job.* = .{ .user = user };
        assert(job.count == 0 and !job.cut);
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.count == 0 and job.who_count == 0);
        assert(job.failure == null);
        return .{ .context = job, .start = start, .receive = receive };
    }

    fn userParameters(job: *const Job) WhoList.Parameters {
        assert(job.user > 0);
        assert(WhoList.parameter_types.len == Lines.parameter_types.len);
        return .{.{ .int8 = @intCast(job.user) }};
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
                    job.phase = .lines;
                    job.query = query.startExtended(writer, Lines, &job.userParameters()) catch |err| return job.fail(err);
                    return .pending;
                }
                job.done = true;
                return .{ .done = outcome.status };
            },
        }
    }

    pub fn takeWho(job: *Job, row: *query.Row) Error!void {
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
        // A part read has its Expires; one never read has neither.
        if ((read_at == null) != (expires == null)) return error.ValueInvalid;
        who.stored = .{ .read_at = read_at, .expires_at = expires orelse 0, .refused = try boolOf(try row.field()) };
        who.shown_at = try optionalInt(try row.field());
        const failure = try row.field();
        who.failure = if (failure) |bytes| try failureOf(bytes) else null;
        job.who_count += 1;
        assert(row.taken == who_columns.len);
    }

    pub fn takeLine(job: *Job, row: *query.Row) Error!void {
        assert(job.phase == .lines);
        assert(job.count <= lines_max);
        if (job.cut) return error.RowsTooMany;
        if (job.count == lines_max) {
            // The one line past the limit only tells that some were left out.
            job.cut = true;
            return;
        }
        const out = &job.lines[job.count];
        try decodeColony(out, row);
        try decodeDetail(out, row);
        // A line belongs to one of the person's characters, read just before.
        for (job.who[0..job.who_count]) |*who| {
            if (who.id == out.character_id) break;
        } else return error.ValueInvalid;
        // A colony's own line comes before its other lines.
        if (out.kind != .colony) {
            if (job.count == 0) return error.ValueInvalid;
            const before = &job.lines[job.count - 1];
            if (before.planet_id != out.planet_id or before.character_id != out.character_id) return error.ValueInvalid;
        }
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

/// The kind and the colony's columns.
fn decodeColony(out: *Line, row: *query.Row) Error!void {
    assert(row.taken == 0);
    const kind = try intOf(i16, try row.field());
    if (kind < 1 or kind > std.enums.values(Kind).len) return error.ValueInvalid;
    out.kind = @fromBackingInt(@intCast(kind));
    out.character_id = try idOf(try row.field());
    out.planet_id = try idOf(try row.field());
    const planet_type = try intOf(i16, try row.field());
    if (planet_type < 0 or planet_type >= std.enums.values(PlanetType).len) return error.ValueInvalid;
    out.planet_type = @fromBackingInt(@intCast(planet_type));
    out.system_id = try idOf(try row.field());
    const level = try intOf(i16, try row.field());
    if (level < 0 or level > planets.level_max) return error.ValueInvalid;
    out.level = @intCast(level);
    out.last_update = try intOf(i64, try row.field());
    out.first_end = try optionalInt(try row.field());
    assert(row.taken == 8);
}

/// The pin's columns, each checked against its kind.
fn decodeDetail(out: *Line, row: *query.Row) Error!void {
    assert(row.taken == 8);
    out.pin_id = try countOf(try row.field(), std.math.maxInt(i64));
    out.item = @intCast(try countOf(try row.field(), id_max));
    try decodeEveName(&out.item_name, try row.field());
    out.amount = try countOf(try row.field(), std.math.maxInt(i64));
    out.cycle_s = @intCast(try countOf(try row.field(), std.math.maxInt(i32)));
    out.at = try optionalInt(try row.field());
    out.used_m3 = try countOf(try row.field(), std.math.maxInt(i64));
    out.capacity_m3 = try countOf(try row.field(), std.math.maxInt(i64));
    out.idle = @intCast(try countOf(try row.field(), planets.pins_max));
    // Only the colony's own line names no pin; only factories have idle ones, never more
    // than there are.
    if ((out.pin_id == 0) != (out.kind == .colony)) return error.ValueInvalid;
    if (out.kind != .colony and out.item == 0) return error.ValueInvalid;
    if (out.kind == .factories and (out.amount == 0 or out.idle > out.amount)) return error.ValueInvalid;
    if (out.kind != .factories and out.idle != 0) return error.ValueInvalid;
    assert(row.taken == line_columns.len);
}

fn failureOf(bytes: []const u8) Error!Failure {
    const number = try intOf(i16, bytes);
    if (number < 1 or number > std.enums.values(Failure).len) return error.ValueInvalid;
    const result: Failure = @fromBackingInt(@intCast(number));
    assert(@backingInt(result) == number);
    return result;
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

fn optionalInt(field: ?[]const u8) Error!?i64 {
    const bytes = field orelse return null;
    return query.decodeInt(i64, bytes) catch return error.ValueInvalid;
}

/// A count from 0 to `max`.
fn countOf(field: ?[]const u8, max: u64) Error!u64 {
    const value = try intOf(i64, field);
    if (value < 0 or value > max) return error.ValueInvalid;
    assert(max <= std.math.maxInt(i64));
    return @intCast(value);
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

test "planets: the statements filter on the person and read each colony's pins through their key" {
    try testing.expect(std.mem.find(u8, WhoList.text, "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\"") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "f.feature = 4") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "r.route = 15") != null);
    try testing.expect(std.mem.find(u8, Lines.text, "WHERE c.user_id = $1") != null);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, Lines.text, colony_pin));
    try testing.expectEqual(@as(usize, 3), std.mem.count(u8, Lines.text, "LIMIT 1001"));
    try testing.expect(std.mem.find(u8, Lines.text, "ORDER BY col.first_end NULLS LAST, col.planet_id, col.character_id, l.ord") != null);
}

test "planets: the stand-in Postgres describes the statements' columns as they are" {
    const stand_in_login = @import("../pg/stand_in_login.zig");
    inline for (.{ .{ WhoList.column_types, stand_in_login.inventory_who_types }, .{ Lines.column_types, stand_in_login.planets_line_types } }) |pair| {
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
    try testing.expectEqual(@as(u64, store.feature_id), stand_in_login.planets_feature_id);
}

test "planets: a line out of place, or past its kind's values, fails the job" {
    const static = struct {
        var job: Job = undefined;
        var out: mine_type.TestRow = .{};
    };
    const job = &static.job;
    job.init(3);
    job.phase = .lines;
    job.who_count = 1;
    job.who[0].id = 7;
    const zero = int8(0);
    const one = int8(1);
    const seven = int8(7);
    const eight = int8(8);
    const nine = int8(9);
    const planet = int8(40000002);
    const system = int8(30000142);
    const product = int8(2268);
    const cycle = int8(1800);
    // A pin before its colony's own line.
    var fields = [_]?[]const u8{ "\x00\x02", &seven, &planet, "\x00\x05", &system, "\x00\x04", &one, null, &nine, &product, "Base Metals", &seven, &cycle, null, &zero, &zero, &zero };
    var row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeLine(&row));
    // A colony's line naming a pin.
    fields[0] = "\x00\x01";
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeLine(&row));
    // The colony's own line, then its extractor.
    fields[8] = &zero;
    fields[9] = &zero;
    row = testRow(&static.out, &fields);
    try job.takeLine(&row);
    fields[0] = "\x00\x02";
    fields[8] = &nine;
    fields[9] = &product;
    row = testRow(&static.out, &fields);
    try job.takeLine(&row);
    try testing.expectEqual(@as(u32, 2), job.count);
    try testing.expectEqual(Kind.extractor, job.lines[1].kind);
    try testing.expectEqualStrings("Base Metals", job.lines[1].item_name.slice());
    try testing.expectEqual(@as(u64, 7), job.lines[1].amount);
    // A line of the same planet but another of the person's characters: two characters
    // may each have a colony on one planet, and a line never joins the other's colony.
    job.who_count = 2;
    job.who[1].id = 8;
    fields[1] = &eight;
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeLine(&row));
    job.who_count = 1;
    // Another person's character, and idle factories on an extractor's line.
    fields[1] = &eight;
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeLine(&row));
    fields[1] = &seven;
    fields[16] = &one;
    row = testRow(&static.out, &fields);
    try testing.expectError(error.ValueInvalid, job.takeLine(&row));
}

fn int8(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

fn testRow(out: *mine_type.TestRow, fields: []const ?[]const u8) query.Row {
    out.* = .{};
    for (fields) |field| {
        if (field) |bytes| out.text(bytes) else out.null_();
    }
    return out.row();
}
