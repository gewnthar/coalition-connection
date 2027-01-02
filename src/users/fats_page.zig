//! The fleets page's jobs (roadmap core 93): its read, and each of its forms' one
//! statement (src/users/fats.zig).
//!
//! Job:
//!   A job runs one statement for the session's user, never a field of the request: the
//!   page's read (`Page`), a Record or its confirmation (`fats.Ask`), a join link
//!   (`fats.MakeLink`), taking a person off a record (`fats.RemovePerson`), removing one
//!   (`fats.RemoveRecord`) or a pilot's join (`fats.Join`). Every permission is checked by
//!   the statement as it acts, with the first admins' character IDs the caller passes.
//!
//!   The read answers, in one statement: whether the person is a commander and an admin;
//!   each of their characters, whether its token holds the fleet scope, and its last ask;
//!   and the newest records they may change, with how many people and unknown characters
//!   each counted.
//!
//! Inputs:
//!   The action and its checked fields; the backend's answers. Rows read back are
//!   untrusted: each column is checked with a named error.
//!
//! Outputs:
//!   The rows, or the action's answer, once the job ends well; `failure` otherwise.
//!
//! Limits (src/constants.zig): characters_per_user_max, fleet_records_shown_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const users = @import("root.zig");
const fats = @import("fats.zig");
const wire = @import("../pg/wire.zig");
const query = @import("../pg/query.zig");
const driver = @import("../pg/driver.zig");
const route = @import("../esi/route.zig");
const scopes = @import("../sso/scopes.zig");

pub const characters_max = users.characters_per_user_max;
pub const records_max = constants.fleet_records_shown_max;
/// Bytes of the first admins' character IDs joined by commas, at most.
pub const admins_size_max: u32 = constants.fleet_admins_size_max;
pub const Outcome = fats.Outcome;

comptime {
    assert(records_max >= 1 and records_max <= 100);
    assert(characters_max <= std.math.maxInt(u16));
}

pub const Error = users.Error || query.Error || error{
    /// A row with a value outside what the tables allow.
    ValueInvalid,
    /// More rows than the page holds.
    RowsTooMany,
    /// Postgres refused a statement.
    QueryRefused,
};

const Kind = enum(u8) { me = 0, character = 1, record = 2 };

/// The page's read: person $1 (first admins $2) at Unix second $3. Rows of kind, four
/// numbers and a text: the permission (commander, admin); each character (ID, its token's
/// scopes or -1 for none, its last ask's outcome or -1 while it waits or 0 for none, the ask's time) by
/// name; the newest records made within `fats.kept_months` the person may change (ID,
/// time, people, unknown characters), all of them for an admin.
pub const Page = query.Statement(std.fmt.comptimePrint(
    "WITH me AS (SELECT EXISTS (SELECT 1 FROM fleet_commanders fc WHERE fc.user_id = $1) AS row_given, " ++
        "EXISTS (SELECT 1 FROM characters ac WHERE ac.user_id = $1 AND ac.character_id = ANY (string_to_array($2, ',')::int8[])) AS admin) " ++
        "SELECT kind, a, b, c, d, t FROM (" ++
        "SELECT 0::int8 AS kind, (me.row_given OR me.admin)::int4::int8 AS a, me.admin::int4::int8 AS b, 0::int8 AS c, 0::int8 AS d, " ++
        "''::text AS t, 0::int8 AS ord FROM me " ++
        "UNION ALL (SELECT 1::int8, c.character_id, coalesce(t.scopes, -1), " ++
        "CASE WHEN a.character_id IS NULL THEN 0 WHEN a.outcome IS NULL THEN -1 ELSE a.outcome END::int8, " ++
        "coalesce(extract(epoch FROM a.asked_at)::int8, 0), c.name, row_number() OVER (ORDER BY c.name COLLATE \"C\", c.character_id) FROM characters c " ++
        "LEFT JOIN esi_tokens t ON t.character_id = c.character_id " ++
        "LEFT JOIN fleet_asks a ON a.character_id = c.character_id AND a.user_id = c.user_id " ++
        "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT {[characters]d}) " ++
        // A commander's own records through (recorded_by, recorded_at); an admin's, everyone's.
        "UNION ALL (SELECT 2::int8, r.id, extract(epoch FROM r.recorded_at)::int8, " ++
        "(SELECT count(*) FROM fleet_members m WHERE m.record_id = r.id), r.unknown::int8, r.name, " ++
        "row_number() OVER (ORDER BY r.recorded_at DESC, r.id DESC) FROM fleet_records r, me " ++
        "WHERE r.recorded_by = $1 AND NOT me.admin AND r.recorded_at > to_timestamp($3) - interval '{[months]d} months' " ++
        "ORDER BY r.recorded_at DESC, r.id DESC LIMIT {[records]d}) " ++
        "UNION ALL (SELECT 2::int8, r.id, extract(epoch FROM r.recorded_at)::int8, " ++
        "(SELECT count(*) FROM fleet_members m WHERE m.record_id = r.id), r.unknown::int8, r.name, " ++
        "row_number() OVER (ORDER BY r.recorded_at DESC, r.id DESC) FROM fleet_records r, me " ++
        "WHERE me.admin AND r.recorded_at > to_timestamp($3) - interval '{[months]d} months' " ++
        "ORDER BY r.recorded_at DESC, r.id DESC LIMIT {[records]d})" ++
        // Rows come in the order the job reads them: the permission, characters, records.
        ") u ORDER BY kind, ord",
    .{ .characters = characters_max, .months = fats.kept_months, .records = records_max },
), &.{ .int8, .text, .int8 }, &.{ .int8, .int8, .int8, .int8, .int8, .text });

pub const Character = struct {
    id: u32,
    /// The known scopes its token holds; null for no token.
    scopes: ?u64,
    /// Its token holds the fleet scope.
    granted: bool,
    /// The last ask's outcome; null for none.
    outcome: ?Outcome,
    /// An ask is waiting for ESI (no outcome yet).
    waiting: bool,
    asked_at: i64,
    name_len: u8,
    name: [users.name_size_max]u8,

    pub fn nameSlice(character: *const Character) []const u8 {
        assert(character.name_len >= 1 and character.name_len <= users.name_size_max);
        return character.name[0..character.name_len];
    }
};

pub const Record = struct {
    id: u64,
    recorded_at: i64,
    people: u32,
    unknown: u32,
    name_len: u8,
    name: [fats.name_size_max]u8,

    pub fn nameSlice(record: *const Record) []const u8 {
        assert(record.name_len >= 1 and record.name_len <= fats.name_size_max);
        return record.name[0..record.name_len];
    }
};

/// What a job does, with its checked fields.
pub const Action = union(enum) {
    page,
    /// Record (or, confirmed, record again within `fats.repeat_s`) with character `character_id`.
    record: struct { character_id: u32, confirm: bool, name: []const u8 },
    link: struct { name: []const u8, key_hash: [fats.key_hash_size]u8 },
    remove_person: struct { record_id: u64, character_name: []const u8 },
    remove_record: struct { record_id: u64 },
    join: struct { key_hash: [fats.key_hash_size]u8 },
    /// Give (`give`) or take the fleet commander permission of person `user`: a first
    /// admin's alone.
    commander: struct { user: users.UserId, give: bool },
};

/// `fats.Ask`'s answer: each check in order, and whether the ask was put.
pub const Asked = struct { commander: bool, own: bool, granted: bool, put: bool };

pub const Job = struct {
    user: users.UserId,
    admins_len: u16,
    admins: [admins_size_max]u8,
    /// Unix seconds of the request.
    now: i64,
    action: Action,
    /// The texts the action binds, copied so the request's buffer may go.
    text_len: u8 = 0,
    text: [fats.name_size_max]u8 = undefined,
    query: query.Query = undefined,
    commander: bool = false,
    admin: bool = false,
    characters: [characters_max]Character = undefined,
    characters_count: u32 = 0,
    records: [records_max]Record = undefined,
    records_count: u32 = 0,
    asked: ?Asked = null,
    /// MakeLink's record, or a count taken off or removed, or Join's count (1 or 0).
    number: ?i64 = null,
    /// Join's record name, in `text`; whether the join counted the pilot.
    joined: bool = false,
    rows: u32 = 0,
    done: bool = false,
    sqlstate: ?[5]u8 = null,
    failure: ?Error = null,

    /// Sets up the job in place: it is too large to copy. `action`'s texts are copied.
    pub fn init(job: *Job, user: users.UserId, admins: []const u8, now: i64, action: Action) void {
        assert(user > 0 and user <= std.math.maxInt(i64));
        assert(admins.len <= admins_size_max and now > 0);
        job.* = .{ .user = user, .admins_len = @intCast(admins.len), .admins = undefined, .now = now, .action = action };
        @memcpy(job.admins[0..admins.len], admins);
        const text: []const u8 = switch (action) {
            .record => |r| r.name,
            .link => |l| l.name,
            .remove_person => |r| r.character_name,
            .page, .remove_record, .join, .commander => "",
        };
        assert(text.len <= job.text.len);
        @memcpy(job.text[0..text.len], text);
        job.text_len = @intCast(text.len);
    }

    /// The job to submit. `job` must stay put until the driver ends it.
    pub fn exchange(job: *Job) driver.Exchange {
        assert(!job.done and job.rows == 0);
        assert(job.failure == null);
        return .{ .context = job, .start = start, .receive = receive };
    }

    fn start(context: *anyopaque, writer: *wire.Writer) error{ExchangeFailed}!void {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.rows == 0);
        job.query = job.startQuery(writer) catch |err| return job.fail(err);
        assert(writer.written().len > 0);
    }

    fn startQuery(job: *Job, writer: *wire.Writer) Error!query.Query {
        assert(job.user > 0);
        const user: query.Value = .{ .int8 = @intCast(job.user) };
        const admins: query.Value = .{ .text = job.admins[0..job.admins_len] };
        const text: query.Value = .{ .text = job.text[0..job.text_len] };
        assert(job.admins_len <= admins_size_max);
        return switch (job.action) {
            .page => query.startExtended(writer, Page, &.{ user, admins, .{ .int8 = job.now } }),
            .record => |r| query.startExtended(writer, fats.Ask, &.{ user, admins, .{ .int8 = r.character_id }, text, .{ .bool = r.confirm }, .{ .int8 = job.now } }),
            .link => |*l| query.startExtended(writer, fats.MakeLink, &.{ user, admins, text, .{ .bytea = &l.key_hash }, .{ .int8 = job.now } }),
            .remove_person => |r| query.startExtended(writer, fats.RemovePerson, &.{ user, admins, .{ .int8 = @intCast(r.record_id) }, text }),
            .remove_record => |r| query.startExtended(writer, fats.RemoveRecord, &.{ user, admins, .{ .int8 = @intCast(r.record_id) } }),
            .join => |*j| query.startExtended(writer, fats.Join, &.{ user, .{ .bytea = &j.key_hash }, .{ .int8 = job.now } }),
            .commander => |c| query.startExtended(writer, fats.SetCommander, &.{ user, admins, .{ .int8 = @intCast(c.user) }, .{ .bool = c.give } }),
        };
    }

    fn receive(context: *anyopaque, frame: wire.Frame, writer: *wire.Writer) error{ExchangeFailed}!driver.Exchange.Step {
        const job: *Job = @ptrCast(@alignCast(context));
        assert(!job.done and job.failure == null);
        _ = writer;
        const step = job.query.receive(frame) catch |err| return job.fail(err);
        switch (step) {
            .pending => return .pending,
            .row => |row| {
                var fields = row;
                job.takeRow(&fields) catch |err| return job.fail(err);
                job.rows += 1;
                return .pending;
            },
            .done => |outcome| {
                job.done = true;
                if (outcome.sqlstate) |sqlstate| {
                    job.sqlstate = sqlstate;
                    job.failure = error.QueryRefused;
                }
                assert(job.rows <= 1 + characters_max + records_max);
                return .{ .done = outcome.status };
            },
        }
    }

    pub fn takeRow(job: *Job, row: *query.Row) Error!void {
        assert(job.rows <= 1 + characters_max + records_max);
        assert(!job.done);
        switch (job.action) {
            .page => return job.takePage(row),
            .record => {
                if (job.rows > 0) return error.RowsTooMany;
                job.asked = .{
                    .commander = try boolOf(try row.field()),
                    .own = try boolOf(try row.field()),
                    .granted = try boolOf(try row.field()),
                    .put = try boolOf(try row.field()),
                };
            },
            .link, .remove_person, .remove_record => {
                if (job.rows > 0) return error.RowsTooMany;
                job.number = try intOf(try row.field(), 0, std.math.maxInt(i64));
            },
            .commander => {
                if (job.rows > 0) return error.RowsTooMany;
                // -1: not a first admin; else the rows changed, at most one.
                job.number = try intOf(try row.field(), -1, 1);
            },
            .join => {
                if (job.rows > 0) return error.RowsTooMany;
                const name = try nameOf(try row.field());
                @memcpy(job.text[0..name.len], name);
                job.text_len = @intCast(name.len);
                job.joined = try boolOf(try row.field());
                job.number = 1;
            },
        }
    }

    fn takePage(job: *Job, row: *query.Row) Error!void {
        assert(job.action == .page);
        const kind = try intOf(try row.field(), 0, 2);
        const a = try intOf(try row.field(), -1, std.math.maxInt(i64));
        const b = try intOf(try row.field(), -1, std.math.maxInt(i64));
        const c = try intOf(try row.field(), -1, std.math.maxInt(i64));
        const d = try intOf(try row.field(), 0, std.math.maxInt(i64));
        const text = try row.field();
        assert(row.taken == Page.column_types.len);
        switch (@as(Kind, @fromBackingInt(@intCast(kind)))) {
            .me => {
                if (job.rows != 0) return error.ValueInvalid;
                job.commander = try flagOf(a);
                job.admin = try flagOf(b);
            },
            .character => try job.takeCharacter(a, b, c, d, text),
            .record => try job.takeRecord(a, b, c, d, text),
        }
    }

    fn takeCharacter(job: *Job, id: i64, held: i64, outcome: i64, asked_at: i64, text: ?[]const u8) Error!void {
        assert(job.characters_count <= characters_max);
        if (job.rows == 0 or job.records_count > 0) return error.ValueInvalid;
        if (job.characters_count == characters_max) return error.RowsTooMany;
        if (id < 1 or id > route.id_max) return error.ValueInvalid;
        const name = try users.decodeName(text);
        const character = &job.characters[job.characters_count];
        const known: ?u64 = if (held == -1) null else @as(u64, @intCast(held)) & scopes.known;
        character.* = .{
            .id = @intCast(id),
            .scopes = known,
            .granted = if (known) |mask| mask & fats.scope_bit != 0 else false,
            .outcome = if (outcome <= 0) null else std.enums.fromInt(Outcome, outcome) orelse return error.ValueInvalid,
            .waiting = outcome == -1,
            .asked_at = asked_at,
            .name_len = @intCast(name.len),
            .name = undefined,
        };
        @memcpy(character.name[0..name.len], name);
        job.characters_count += 1;
        assert(job.characters_count <= characters_max);
    }

    fn takeRecord(job: *Job, id: i64, recorded_at: i64, people: i64, unknown: i64, text: ?[]const u8) Error!void {
        assert(job.records_count <= records_max);
        if (job.rows == 0) return error.ValueInvalid;
        if (job.records_count == records_max) return error.RowsTooMany;
        if (id < 1 or recorded_at < 0 or people < 0 or people > fats.members_max or unknown > fats.members_max) return error.ValueInvalid;
        const name = try nameOf(text);
        const record = &job.records[job.records_count];
        record.* = .{
            .id = @intCast(id),
            .recorded_at = recorded_at,
            .people = @intCast(people),
            .unknown = @intCast(unknown),
            .name_len = @intCast(name.len),
            .name = undefined,
        };
        @memcpy(record.name[0..name.len], name);
        job.records_count += 1;
        assert(job.records_count <= records_max);
    }

    fn fail(job: *Job, err: Error) error{ExchangeFailed} {
        assert(job.failure == null);
        assert(!job.done);
        job.failure = err;
        job.done = true;
        return error.ExchangeFailed;
    }

    pub fn charactersSlice(job: *const Job) []const Character {
        assert(job.characters_count <= characters_max);
        return job.characters[0..job.characters_count];
    }

    pub fn recordsSlice(job: *const Job) []const Record {
        assert(job.records_count <= records_max);
        return job.records[0..job.records_count];
    }
};

/// The first admins' character IDs joined by commas, as the statements take them.
pub fn adminsText(ids: []const u64, out: *[admins_size_max]u8) []const u8 {
    assert(ids.len <= constants.admin_first_admins_max);
    var len: u32 = 0;
    for (ids, 0..) |id, index| {
        assert(id >= 1 and id <= std.math.maxInt(i64));
        if (index > 0) {
            out[len] = ',';
            len += 1;
        }
        // Each ID with its comma fits its share of the buffer.
        comptime assert(constants.admin_first_admins_max * (std.fmt.count("{d}", .{std.math.maxInt(i64)}) + 1) <= admins_size_max);
        const printed = std.fmt.bufPrint(out[len..], "{d}", .{id}) catch unreachable;
        len += @intCast(printed.len);
    }
    assert(len <= admins_size_max);
    return out[0..len];
}

fn intOf(field: ?[]const u8, min: i64, max: i64) Error!i64 {
    assert(min <= max);
    const bytes = field orelse return error.ValueInvalid;
    const value = query.decodeInt(i64, bytes) catch return error.ValueInvalid;
    if (value < min or value > max) return error.ValueInvalid;
    return value;
}

fn flagOf(value: i64) Error!bool {
    if (value != 0 and value != 1) return error.ValueInvalid;
    return value == 1;
}

fn boolOf(field: ?[]const u8) Error!bool {
    const bytes = field orelse return error.ValueInvalid;
    assert(bytes.len <= std.math.maxInt(u32));
    return query.decodeBool(bytes) catch return error.ValueInvalid;
}

/// A record's name read back: within its limit, with no control bytes, as its CHECK says.
fn nameOf(field: ?[]const u8) Error![]const u8 {
    const name = field orelse return error.ValueInvalid;
    if (name.len == 0 or name.len > fats.name_size_max) return error.ValueInvalid;
    for (name) |byte| if (byte < 0x20 or byte == 0x7f) return error.ValueInvalid;
    if (!std.unicode.utf8ValidateSlice(name)) return error.ValueInvalid;
    // The whole field, not a copy: the caller copies it before the next row.
    assert(name.ptr == field.?.ptr);
    assert(name.len == field.?.len);
    return name;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// A field of a test row: an int8, a bool or text.
const Field = union(enum) { int: i64, flag: bool, text: []const u8 };

/// Hands `job` one row of `fields`, as the backend would send it.
fn feed(job: *Job, fields: []const Field) Error!void {
    assert(fields.len >= 1 and fields.len <= Page.column_types.len);
    assert(!job.done);
    var bytes: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writer.writeInt(i16, @intCast(fields.len), .big) catch unreachable;
    for (fields) |field| switch (field) {
        .int => |value| {
            writer.writeInt(i32, 8, .big) catch unreachable;
            writer.writeInt(i64, value, .big) catch unreachable;
        },
        .flag => |value| {
            writer.writeInt(i32, 1, .big) catch unreachable;
            writer.writeByte(@intFromBool(value)) catch unreachable;
        },
        .text => |value| {
            writer.writeInt(i32, @intCast(value.len), .big) catch unreachable;
            writer.writeAll(value) catch unreachable;
        },
    };
    var row: query.Row = .{ .reader = .init(writer.buffered()), .columns = @intCast(fields.len) };
    _ = try row.reader.int16();
    try job.takeRow(&row);
    job.rows += 1;
}

fn pageRow(job: *Job, kind: i64, a: i64, b: i64, c: i64, d: i64, text: []const u8) Error!void {
    return feed(job, &.{ .{ .int = kind }, .{ .int = a }, .{ .int = b }, .{ .int = c }, .{ .int = d }, .{ .text = text } });
}

test "fats page: the read checks the permission in SQL and filters on the person" {
    try testing.expect(std.mem.find(u8, Page.text, "FROM fleet_commanders fc WHERE fc.user_id = $1") != null);
    try testing.expect(std.mem.find(u8, Page.text, "WHERE c.user_id = $1 ORDER BY c.name COLLATE \"C\", c.character_id LIMIT 256") != null);
    // A commander's own records go through their index; an admin's are everyone's.
    try testing.expect(std.mem.find(u8, Page.text, "WHERE r.recorded_by = $1 AND NOT me.admin AND r.recorded_at >") != null);
    try testing.expect(std.mem.find(u8, Page.text, "WHERE me.admin AND r.recorded_at >") != null);
    try testing.expect(std.mem.find(u8, Page.text, "ORDER BY r.recorded_at DESC, r.id DESC LIMIT 20") != null);
    // An ask of a character's last owner isn't its new owner's; rows come in the job's order.
    try testing.expect(std.mem.find(u8, Page.text, "a.character_id = c.character_id AND a.user_id = c.user_id") != null);
    try testing.expect(std.mem.endsWith(u8, Page.text, ") u ORDER BY kind, ord"));
}

test "fats page: the read's rows land in order, and each bad one is refused by name" {
    var job: Job = undefined;
    job.init(5, "91000002", 1_800_000_000, .page);
    try pageRow(&job, 0, 1, 0, 0, 0, "");
    try pageRow(&job, 1, 91000001, 65536 | 1, -1, 1_799_999_990, "Lead One");
    try pageRow(&job, 1, 91000003, 1, 3, 1_799_000_000, "Lead Three");
    try pageRow(&job, 1, 91000004, -1, 0, 0, "Lead Four");
    try pageRow(&job, 2, 17, 1_799_999_000, 240, 12, "Sunday defense");
    try testing.expect(job.commander and !job.admin);
    const characters = job.charactersSlice();
    try testing.expectEqual(@as(usize, 3), characters.len);
    try testing.expect(characters[0].waiting and characters[0].outcome == null and characters[0].granted);
    try testing.expectEqual(Outcome.not_in_fleet, characters[1].outcome.?);
    try testing.expect(!characters[2].waiting and characters[2].outcome == null);
    try testing.expectEqual(@as(?u64, 65537), characters[0].scopes);
    try testing.expect(!characters[1].granted and characters[1].scopes.? == 1);
    try testing.expect(!characters[2].granted and characters[2].scopes == null);
    try testing.expectEqualStrings("Sunday defense", job.recordsSlice()[0].nameSlice());
    try testing.expectEqual(@as(u32, 240), job.recordsSlice()[0].people);
    // A character after a record, a second permission row, an outcome past the last, a
    // flag of 2, a name with a control byte.
    try testing.expectError(error.ValueInvalid, pageRow(&job, 1, 91000005, 1, 0, 0, "Late"));
    try testing.expectError(error.ValueInvalid, pageRow(&job, 0, 1, 0, 0, 0, ""));
    var other: Job = undefined;
    other.init(5, "", 1_800_000_000, .page);
    try pageRow(&other, 0, 0, 0, 0, 0, "");
    try testing.expectError(error.ValueInvalid, pageRow(&other, 1, 91000001, 1, 7, 0, "Lead One"));
    try testing.expectError(error.ValueInvalid, pageRow(&other, 1, 91000001, -2, 0, 0, "Lead One"));
    try testing.expectError(error.ValueInvalid, pageRow(&other, 2, 1, 5, 1, 0, "bad\x07"));
    try testing.expectError(error.ValueInvalid, pageRow(&other, 3, 1, 5, 1, 0, "x"));
}

test "fats page: the first admins go as one text of IDs" {
    var out: [admins_size_max]u8 = undefined;
    try testing.expectEqualStrings("", adminsText(&.{}, &out));
    try testing.expectEqualStrings("2112625428,95465499", adminsText(&.{ 2112625428, 95465499 }, &out));
}

test "fats page: an action copies its text and reads its one answer" {
    var job: Job = undefined;
    var name: [8]u8 = "Stain op".*;
    job.init(5, "", 1_800_000_000, .{ .record = .{ .character_id = 7, .confirm = false, .name = &name } });
    name[0] = 'X';
    try testing.expectEqualStrings("Stain op", job.text[0..job.text_len]);
    try feed(&job, &.{ .{ .flag = true }, .{ .flag = true }, .{ .flag = false }, .{ .flag = false } });
    try testing.expectEqual(Asked{ .commander = true, .own = true, .granted = false, .put = false }, job.asked.?);
    try testing.expectError(error.RowsTooMany, feed(&job, &.{ .{ .flag = true }, .{ .flag = true }, .{ .flag = true }, .{ .flag = true } }));
    var join: Job = undefined;
    join.init(5, "", 1_800_000_000, .{ .join = .{ .key_hash = @splat(1) } });
    try feed(&join, &.{ .{ .text = "Sunday defense" }, .{ .flag = false } });
    try testing.expectEqualStrings("Sunday defense", join.text[0..join.text_len]);
    try testing.expect(!join.joined and join.number.? == 1);
}

test "fats page: giving the permission reads -1, 0 or 1, and nothing else" {
    var job: Job = undefined;
    job.init(5, "91000002", 1_800_000_000, .{ .commander = .{ .user = 9, .give = true } });
    try testing.expectEqual(@as(u8, 0), job.text_len);
    try feed(&job, &.{.{ .int = -1 }});
    try testing.expectEqual(@as(?i64, -1), job.number);
    try testing.expectError(error.RowsTooMany, feed(&job, &.{.{ .int = 1 }}));
    for ([_]i64{ -2, 2 }) |bad| {
        var other: Job = undefined;
        other.init(5, "", 1_800_000_000, .{ .commander = .{ .user = 9, .give = false } });
        try testing.expectError(error.ValueInvalid, feed(&other, &.{.{ .int = bad }}));
    }
}
