//! What the mercenary dens page shows (roadmap core 77): one Postgres job that reads a
//! person's characters with how their dens reads went, then the lines of their dens and
//! open operations.
//!
//! Job:
//!   `WhoList` reads person $1's characters, by name, each with its token's scopes, its
//!   person's tick of Mercenary dens, the operations' esi_reads row (which vouches for a
//!   read), and when the last read ended whole and how the last one that didn't failed.
//!   `Lines` reads their dens and the operations not yet ended, a den's own line first and
//!   its operations after, at most `lines_max` and one more, which only tells that some were
//!   left out. Every statement filters on the person; nothing is read for anyone else.
//!
//!   Values read back are bounded and checked by name, never asserted: a state or a level
//!   past the ones known is refused, as the tables never hold one.
//!
//! Inputs:
//!   The session's user.
//!
//! Outputs:
//!   `Job.who` and `Job.lines`.
//!
//! Limits (src/constants.zig): characters_per_user_max, dens_lines_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const parts = @import("../esi/character_parts.zig");
const dens = @import("../esi/dens.zig");
const store = @import("../esi/dens_store.zig");
const names = @import("../esi/names.zig");
const mine_type = @import("my_characters.zig");

pub const who_max = users.characters_per_user_max;
pub const lines_max = constants.dens_lines_max;
pub const id_max = parts.id_max;
pub const Failure = store.Failure;
pub const EveName = mine_type.EveName;

comptime {
    assert(lines_max <= std.math.maxInt(u16) and who_max <= std.math.maxInt(u16));
    assert(lines_max >= @as(u32, dens.dens_max) + dens.operations_max);
}

pub const Error = users.Error || query.Error || error{
    /// A row with a value outside what the tables allow.
    ValueInvalid,
    /// More rows than the page holds.
    RowsTooMany,
    /// Postgres refused a statement.
    QueryRefused,
};

/// One character's row of `WhoList`.
pub const Who = struct {
    id: u32,
    name: [users.name_size_max]u8,
    name_len: u8,
    /// The token's known scopes, or null with no token.
    scopes: ?u64,
    ticked: bool,
    stored: parts.Stored,
    /// Unix seconds when the last read ended whole; null when none did.
    shown_at: ?i64,
    /// Why the last read that didn't end whole stopped, if one did.
    failure: ?Failure,

    pub fn nameSlice(who: *const Who) []const u8 {
        assert(who.name_len > 0 and who.name_len <= users.name_size_max);
        assert(who.id > 0);
        return who.name[0..who.name_len];
    }
};

/// What a line of `Lines` is about.
pub const Kind = enum(u8) {
    den = 1,
    operation = 2,
};

/// One line of `Lines`: a den, or an operation one of the character's dens offers.
pub const Line = struct {
    kind: Kind,
    character_id: u32,
    den_id: u64,
    /// The den's planet; 0 for an operation whose den the list no longer names.
    planet_id: u32,
    /// A den's: Unix seconds when its detail was read; null until it was.
    detail_at: ?i64,
    /// A den's type, named by the static data when it can.
    type_id: u32,
    type_name: EveName,
    state: dens.State,
    infomorphs: i64,
    anarchy: i64,
    anarchy_level: dens.Level,
    development: i64,
    development_level: dens.Level,
    /// When the den's reinforcement ends, Unix seconds; null for none.
    reinforced_until: ?i64,
    /// An operation's: its dungeon, expiry (null until read) and state.
    dungeon_type_id: u32,
    expires: ?i64,
    operation_state: dens.OperationState,
};

const who_columns = [_]query.Type{ .int8, .text, .int8, .bool, .int8, .int8, .bool, .int8, .int2 };
const line_columns = [_]query.Type{
    .int2, .int8, .int8, .int8, .int8, .int8, .text, .int2, .int8, .int8, .int2, .int8, .int2, .int8, .int8, .int8, .int2,
};

/// Person $1's characters, by name, with how their dens reads went.
pub const WhoList = query.Statement(
    std.fmt.comptimePrint("SELECT c.character_id, c.name, tok.scopes AS den_held, " ++
        "EXISTS (SELECT 1 FROM user_features f WHERE f.user_id = c.user_id AND f.feature = {[feature]d}), " ++
        "extract(epoch FROM r.read_at)::int8, extract(epoch FROM r.expires_at)::int8, coalesce(r.refused_at IS NOT NULL, false), " ++
        "extract(epoch FROM d.read_at)::int8, d.failure FROM characters c " ++
        "LEFT JOIN esi_tokens tok ON tok.character_id = c.character_id " ++
        "LEFT JOIN esi_reads r ON r.route = {[route]d} AND r.subject = c.character_id AND r.page = 0 " ++
        "LEFT JOIN character_den_reads d ON d.character_id = c.character_id " ++
        "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {[limit]d}", .{
        .feature = store.feature_id,
        .route = store.route_number,
        .limit = who_max + 1,
    }),
    &.{.int8},
    &who_columns,
);

const terminal = std.fmt.comptimePrint("{d}, {d}, {d}", .{
    @backingInt(dens.OperationState.completed),
    @backingInt(dens.OperationState.expired),
    @backingInt(dens.OperationState.removed),
});

/// The dens of person $1's characters and their operations not yet ended, a den's line
/// before its operations, by character name, at most one past the page's lines. An
/// operation whose den the list no longer names comes after the dens, its planet 0.
pub const Lines = query.Statement(
    std.fmt.comptimePrint("SELECT l.kind::int2, l.character_id, l.den_id, l.planet_id, extract(epoch FROM l.detail_at)::int8, l.type_id, t.name, " ++
        "l.state, l.infomorphs, l.anarchy, l.anarchy_level, l.development, l.development_level, extract(epoch FROM l.reinforced_until)::int8, " ++
        "l.dungeon_type_id, extract(epoch FROM l.expires_at)::int8, l.operation_state FROM (SELECT character_id, name FROM characters " ++
        "WHERE user_id = $1 ORDER BY name COLLATE \"C\", character_id LIMIT {[who]d}) c CROSS JOIN LATERAL (" ++
        "SELECT 1 AS kind, x.character_id, x.den_id, x.planet_id, x.detail_at, x.type_id, x.state, x.infomorphs, x.anarchy, x.anarchy_level, " ++
        "x.development, x.development_level, x.reinforced_until, NULL::int8 AS dungeon_type_id, NULL::timestamptz AS expires_at, " ++
        "NULL::int2 AS operation_state, 0 AS orphan FROM character_dens x WHERE x.character_id = c.character_id " ++
        "UNION ALL SELECT 2, o.character_id, o.den_id, coalesce(x.planet_id, 0), NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, " ++
        "o.dungeon_type_id, o.expires_at, o.state, CASE WHEN x.den_id IS NULL THEN 1 ELSE 0 END FROM character_den_operations o " ++
        "LEFT JOIN character_dens x ON x.character_id = o.character_id AND x.den_id = o.den_id WHERE o.character_id = c.character_id " ++
        "AND (o.state IS NULL OR o.state NOT IN ({[terminal]s}))) l LEFT JOIN sde_types t ON t.id = l.type_id " ++
        "ORDER BY c.name COLLATE \"C\", c.character_id, l.orphan, l.den_id, l.kind, l.expires_at NULLS LAST, l.dungeon_type_id LIMIT {[limit]d}", .{
        .terminal = terminal,
        .who = who_max + 1,
        .limit = lines_max + 1,
    }),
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
        who.failure = if (failure) |bytes| try enumOf(Failure, bytes, 1) else null;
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
        try decodeDen(out, row);
        try decodeOperation(out, row);
        // A line belongs to one of the person's characters, read just before.
        for (job.who[0..job.who_count]) |*who| {
            if (who.id == out.character_id) break;
        } else return error.ValueInvalid;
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

/// The kind and the den's columns: all null on an operation's line.
fn decodeDen(out: *Line, row: *query.Row) Error!void {
    assert(row.taken == 0);
    out.kind = try enumOf(Kind, try row.field(), 1);
    out.character_id = try idOf(try row.field());
    out.den_id = @intCast(try countOf(try row.field(), dens.item_id_max));
    if (out.den_id == 0) return error.ValueInvalid;
    out.planet_id = @intCast(try countOf(try row.field(), id_max));
    out.detail_at = try optionalInt(try row.field());
    const type_id = try optionalInt(try row.field());
    out.type_id = if (type_id) |id| @intCast(try rangeOf(id, 1, id_max)) else 0;
    try decodeEveName(&out.type_name, try row.field());
    out.state = try optionalEnum(dens.State, try row.field(), .unknown);
    out.infomorphs = try optionalAmount(try row.field());
    out.anarchy = try optionalAmount(try row.field());
    out.anarchy_level = try optionalEnum(dens.Level, try row.field(), .unknown);
    out.development = try optionalAmount(try row.field());
    out.development_level = try optionalEnum(dens.Level, try row.field(), .unknown);
    out.reinforced_until = try optionalInt(try row.field());
    // A den is named by its list; only an operation's den may be gone from it.
    if (out.kind == .den and out.planet_id == 0) return error.ValueInvalid;
    if (out.kind == .operation and (out.detail_at != null or out.type_id != 0)) return error.ValueInvalid;
    assert(row.taken == 14);
}

/// The operation's columns: all null on a den's line.
fn decodeOperation(out: *Line, row: *query.Row) Error!void {
    assert(row.taken == 14);
    const dungeon = try optionalInt(try row.field());
    out.dungeon_type_id = if (dungeon) |id| @intCast(try rangeOf(id, 1, id_max)) else 0;
    out.expires = try optionalInt(try row.field());
    out.operation_state = try optionalEnum(dens.OperationState, try row.field(), .unknown);
    if (out.kind == .den and (dungeon != null or out.expires != null)) return error.ValueInvalid;
    assert(row.taken == line_columns.len);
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

fn enumOf(comptime E: type, field: ?[]const u8, first: i16) Error!E {
    const number = try intOf(i16, field);
    const count: i16 = @intCast(std.enums.values(E).len);
    if (number < first or number >= first + count) return error.ValueInvalid;
    const result: E = @fromBackingInt(@intCast(number));
    assert(@backingInt(result) == number);
    assert(first == 0 or first == 1);
    return result;
}

/// A state or level, or `none` for a null one.
fn optionalEnum(comptime E: type, field: ?[]const u8, comptime none: E) Error!E {
    if (field == null) return none;
    const result = try enumOf(E, field, 0);
    assert(@backingInt(result) < std.enums.values(E).len);
    return result;
}

fn optionalAmount(field: ?[]const u8) Error!i64 {
    const value = try optionalInt(field) orelse return 0;
    const result = try rangeOf(value, 0, dens.amount_max);
    assert(result >= 0);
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

test "dens: the statements filter on the person and read each den and operation through its key" {
    try testing.expect(std.mem.find(u8, WhoList.text, "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\"") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "f.feature = 8") != null);
    try testing.expect(std.mem.find(u8, WhoList.text, "r.route = 24") != null);
    try testing.expect(std.mem.find(u8, Lines.text, "FROM characters WHERE user_id = $1 ORDER BY name COLLATE \"C\", character_id LIMIT 257) c") != null);
    try testing.expect(std.mem.find(u8, Lines.text, "WHERE x.character_id = c.character_id") != null);
    try testing.expect(std.mem.find(u8, Lines.text, "WHERE o.character_id = c.character_id AND (o.state IS NULL OR o.state NOT IN (3, 4, 5))") != null);
    try testing.expect(std.mem.find(u8, Lines.text, "LIMIT 1001") != null);
}

test "dens: the stand-in Postgres describes the statements' columns as they are" {
    const stand_in_login = @import("../pg/stand_in_login.zig");
    inline for (.{ .{ WhoList.column_types, stand_in_login.inventory_who_types }, .{ Lines.column_types, stand_in_login.dens_line_types } }) |pair| {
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
    try testing.expectEqual(@as(u64, store.feature_id), stand_in_login.dens_feature_id);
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

test "dens: a line out of place, or past its kind's values, fails the job" {
    const static = struct {
        var job: Job = undefined;
        var buffer: mine_type.TestRow = undefined;
    };
    const job = &static.job;
    job.init(3);
    job.phase = .lines;
    job.who[0] = .{ .id = 7, .name = undefined, .name_len = 1, .scopes = null, .ticked = true, .stored = .{}, .shown_at = null, .failure = null };
    job.who_count = 1;
    const seven = int8(7);
    const den = int8(11);
    const planet = int8(40009081);
    const one = int2(1);
    const two = int2(2);
    const paused = int2(2);
    const level = int2(3);
    const amount = int8(5);
    const at = int8(1_800_000_000);
    var row = testRow(&static.buffer, &.{ &one, &seven, &den, &planet, &at, &seven, "Den", &paused, &amount, &amount, &level, &amount, &level, &at, null, null, null });
    try job.takeLine(&row);
    try testing.expectEqual(@as(u32, 1), job.count);
    try testing.expectEqual(dens.State.paused, job.lines[0].state);
    try testing.expectEqual(dens.Level.level2, job.lines[0].anarchy_level);
    try testing.expectEqualStrings("Den", job.lines[0].type_name.slice());
    var operation = testRow(&static.buffer, &.{ &two, &seven, &den, &planet, null, null, null, null, null, null, null, null, null, null, &seven, &at, &one });
    try job.takeLine(&operation);
    try testing.expectEqual(dens.OperationState.available, job.lines[1].operation_state);
    // A state past the known ones, a den without its planet, an operation with a den's
    // detail, and a character not the person's: each refused.
    const past = int2(5);
    var bad_state = testRow(&static.buffer, &.{ &one, &seven, &den, &planet, &at, &seven, "Den", &past, &amount, &amount, &level, &amount, &level, null, null, null, null });
    try testing.expectError(error.ValueInvalid, job.takeLine(&bad_state));
    const zero = int8(0);
    var no_planet = testRow(&static.buffer, &.{ &one, &seven, &den, &zero, null, null, null, null, null, null, null, null, null, null, null, null, null });
    try testing.expectError(error.ValueInvalid, job.takeLine(&no_planet));
    var mixed = testRow(&static.buffer, &.{ &two, &seven, &den, &planet, &at, null, null, null, null, null, null, null, null, null, &seven, &at, &one });
    try testing.expectError(error.ValueInvalid, job.takeLine(&mixed));
    const other = int8(8);
    var stranger = testRow(&static.buffer, &.{ &one, &other, &den, &planet, null, null, null, null, null, null, null, null, null, null, null, null, null });
    try testing.expectError(error.ValueInvalid, job.takeLine(&stranger));
    try testing.expectEqual(@as(u32, 2), job.count);
}
