//! Corporation projects (roadmap core 74, second part): bounded parsers for one page of
//! ESI's projects of a corporation, and for one project's details.
//!
//! Job:
//!   Read one page of GET /corporations/{id}/projects into at most `page_rows_max`
//!   projects and the cursor to read after next, and one GET
//!   /corporations/{id}/projects/{project_id} into one project with its end. Keep only
//!   what the project alerts need: the project's ID, name, state, progress, reward, last
//!   change and, from the details, when it ends. Everything else is skipped.
//!
//!   A name is someone else's text: it goes through the contracts' own reader
//!   (src/esi/contracts.zig `readText`), cut at a character's edge and cleaned of control
//!   characters. ISK is kept in cents. A UUID is kept in lowercase. More rows than a page
//!   holds, a value outside its range, a project given twice, or a cursor too long, are
//!   refused by name, never cut: ESI is outside data, so nothing here asserts on it.
//!
//! Inputs:
//!   ESI's answer bodies (untrusted).
//!
//! Outputs:
//!   Parsed projects and cursors, or one of `ParseError`.
//!
//! Limits (src/constants.zig):
//!   projects_page_rows_max, projects_name_size_max, projects_cursor_size_max,
//!   projects_progress_max, contracts_isk_max.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const route = @import("route.zig");
const contracts = @import("contracts.zig");

pub const page_rows_max = constants.projects_page_rows_max;
pub const name_size_max = constants.projects_name_size_max;
pub const cursor_size_max = constants.projects_cursor_size_max;
pub const progress_max = constants.projects_progress_max;
pub const uuid_size = route.uuid_size;

const members_max: u32 = 32;

comptime {
    assert(page_rows_max >= 10 and page_rows_max <= 100);
    // A name goes through the contracts' reader, into a buffer of a title's size.
    assert(name_size_max == contracts.title_size_max);
    assert(cursor_size_max == route.cursor_size_max and cursor_size_max <= std.math.maxInt(u8));
    assert(progress_max <= std.math.maxInt(i64) / 4);
}

pub const ParseError = error{
    /// Not UTF-8, not JSON of the expected shape, or a value of the wrong type.
    AnswerSyntax,
    /// A required member missing, or a member given twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
    /// A project ID that isn't a UUID.
    IdInvalid,
    /// A progress or ISK amount outside its range.
    NumberInvalid,
    /// A state ESI's spec doesn't name.
    NameInvalid,
    /// A date that isn't "YYYY-MM-DDTHH:MM:SSZ".
    DateInvalid,
    /// More than `page_rows_max` projects on a page.
    RowsTooMany,
    /// A project given twice on a page.
    Repeated,
    /// A cursor empty, longer than `cursor_size_max`, or holding a byte outside visible
    /// ASCII.
    CursorInvalid,
};

/// ESI's project states, numbered as stored.
pub const State = enum(u8) {
    unspecified,
    active,
    closed,
    completed,
    expired,
    deleted,

    /// The name ESI gives the state.
    pub fn label(state: State) []const u8 {
        const result = switch (state) {
            .unspecified => "Unspecified",
            .active => "Active",
            .closed => "Closed",
            .completed => "Completed",
            .expired => "Expired",
            .deleted => "Deleted",
        };
        assert(std.ascii.isUpper(result[0]));
        assert(result.len >= 6);
        return result;
    }
};

pub const Project = struct {
    /// The UUID, in lowercase.
    id: [uuid_size]u8 = @splat('0'),
    state: State = .unspecified,
    current: u64 = 0,
    desired: u64 = 0,
    reward_initial_cents: u64 = 0,
    reward_remaining_cents: u64 = 0,
    /// Unix seconds.
    last_modified: i64 = 0,
    /// When it ends, from the details alone (Unix seconds); null when none is known.
    expires: ?i64 = null,
    name_len: u8 = 0,
    name: [name_size_max]u8 = undefined,

    pub fn nameSlice(project: *const Project) []const u8 {
        assert(project.name_len <= name_size_max);
        assert(std.unicode.utf8ValidateSlice(project.name[0..project.name_len]));
        return project.name[0..project.name_len];
    }
};

/// The cursor a page gives to read after next.
pub const Cursor = struct {
    len: u8 = 0,
    bytes: [cursor_size_max]u8 = undefined,

    pub fn slice(cursor: *const Cursor) ?[]const u8 {
        assert(cursor.len <= cursor_size_max);
        if (cursor.len == 0) return null;
        assert(route.cursorValid(cursor.bytes[0..cursor.len]));
        return cursor.bytes[0..cursor.len];
    }
};

/// The fields the parsers require, for tools/esi_spec_check.zig.
pub const listing_spec_fields = [_][]const u8{
    "projects.id",               "projects.name",          "projects.state",          "projects.progress.current",
    "projects.progress.desired", "projects.last_modified", "projects.reward.initial", "projects.reward.remaining",
    "cursor.after",
};
pub const detail_spec_fields = [_][]const u8{
    "id",             "name",             "state",           "progress.current", "progress.desired", "last_modified",
    "reward.initial", "reward.remaining", "details.expires",
};

const Field = enum(u8) { id, name, state, progress, reward, last_modified, details, unknown };
/// The fields every project has.
const required_mask: u32 = (1 << @backingInt(Field.id)) | (1 << @backingInt(Field.name)) | (1 << @backingInt(Field.state)) |
    (1 << @backingInt(Field.progress)) | (1 << @backingInt(Field.last_modified));

/// Reads one page into `out` and its cursor into `cursor` (none when the page gives
/// none); returns how many projects.
pub fn parsePage(body: []const u8, out: *[page_rows_max]Project, cursor: *Cursor) ParseError!u16 {
    var reader = try begin(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    cursor.len = 0;
    var count: u16 = 0;
    var seen: u8 = 0;
    var members: u32 = 0;
    while (members <= members_max) : (members += 1) {
        const name = try nextName(&reader, members, &.{ "projects", "cursor" }) orelse break;
        if (name == 2) continue;
        if ((seen & (@as(u8, 1) << @intCast(name))) != 0) return error.FieldInvalid;
        seen |= @as(u8, 1) << @intCast(name);
        if (name == 0) count = try parseList(&reader, out) else try parseCursor(&reader, cursor);
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    if ((seen & 1) == 0) return error.FieldInvalid;
    assert(count <= page_rows_max);
    assert(members <= members_max);
    return count;
}

/// Reads one project's details into `out`.
pub fn parseDetail(body: []const u8, out: *Project) ParseError!void {
    var reader = try begin(body);
    try parseProject(&reader, out, true);
    reader.end() catch return error.AnswerSyntax;
    assert(out.id[8] == '-');
    assert(out.name_len <= name_size_max);
}

fn begin(body: []const u8) ParseError!json.Reader {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    const reader: json.Reader = .init(body);
    assert(reader.at == 0);
    assert(reader.text.len == body.len);
    return reader;
}

/// The index in `names` of the next member's name, `names.len` (its value skipped) for
/// another, or null at the object's end.
fn nextName(reader: *json.Reader, members: u32, comptime names: []const []const u8) ParseError!?u8 {
    assert(members <= members_max);
    assert(names.len < 32);
    var text: [32]u8 = undefined;
    const len = (reader.member(members == 0, &text) catch return error.AnswerSyntax) orelse return null;
    if (members == members_max) return error.MembersTooMany;
    if (len <= text.len) {
        inline for (names, 0..) |name, index| {
            if (std.mem.eql(u8, name, text[0..len])) return index;
        }
    }
    reader.skip() catch return error.AnswerSyntax;
    return names.len;
}

fn parseList(reader: *json.Reader, out: *[page_rows_max]Project) ParseError!u16 {
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u16 = 0;
    while (count <= page_rows_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == page_rows_max) return error.RowsTooMany;
        try parseProject(reader, &out[count], false);
        for (out[0..count]) |*earlier| {
            if (std.mem.eql(u8, &earlier.id, &out[count].id)) return error.Repeated;
        }
    } else unreachable;
    assert(count <= page_rows_max);
    assert(count == 0 or out[count - 1].id[8] == '-');
    return count;
}

/// The cursor object: its `after`, a string or a number, kept; anything else skipped.
fn parseCursor(reader: *json.Reader, cursor: *Cursor) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    var members: u32 = 0;
    var seen = false;
    while (try nextName(reader, members, &.{"after"})) |name| : (members += 1) {
        if (name == 1) continue;
        if (seen) return error.FieldInvalid;
        seen = true;
        if (reader.atString()) {
            var text: [cursor_size_max + 1]u8 = undefined;
            const len = reader.string(&text) catch return error.AnswerSyntax;
            if (len > cursor_size_max or !route.cursorValid(text[0..len])) return error.CursorInvalid;
            @memcpy(cursor.bytes[0..len], text[0..len]);
            cursor.len = @intCast(len);
        } else {
            const value = reader.integer() catch return error.AnswerSyntax;
            if (value < 0) return error.CursorInvalid;
            const written = fits.print(&cursor.bytes, "{d}", .{value});
            cursor.len = @intCast(written.len);
        }
    }
    assert(members <= members_max);
    assert(!seen or cursor.len >= 1);
}

fn parseProject(reader: *json.Reader, project: *Project, details: bool) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    project.* = .{};
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextName(reader, members, &.{ "id", "name", "state", "progress", "reward", "last_modified", "details" })) |index| : (members += 1) {
        const field: Field = @fromBackingInt(index);
        if (field == .unknown) continue;
        const flag = @as(u32, 1) << @intCast(index);
        if ((seen & flag) != 0) return error.FieldInvalid;
        seen |= flag;
        switch (field) {
            .id => try readUuid(reader, &project.id),
            .name => project.name_len = try contracts.readText(reader, &project.name),
            .state => project.state = try readState(reader),
            .progress => try readProgress(reader, project),
            .reward => try readReward(reader, project),
            .last_modified => project.last_modified = try readDate(reader),
            .details => if (details) try readDetails(reader, project) else reader.skip() catch return error.AnswerSyntax,
            .unknown => unreachable,
        }
    }
    if ((seen & required_mask) != required_mask) return error.FieldInvalid;
    assert(project.id[8] == '-');
    assert(project.current <= progress_max and project.desired <= progress_max);
}

fn readUuid(reader: *json.Reader, out: *[uuid_size]u8) ParseError!void {
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [uuid_size + 1]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len != uuid_size or !route.uuidValid(text[0..uuid_size])) return error.IdInvalid;
    for (text[0..uuid_size], out) |byte, *kept| kept.* = std.ascii.toLower(byte);
    assert(route.uuidValid(out));
    assert(!std.ascii.isUpper(out[0]));
}

fn readState(reader: *json.Reader) ParseError!State {
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [16]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len > text.len) return error.NameInvalid;
    for (std.enums.values(State)) |state| {
        if (std.mem.eql(u8, state.label(), text[0..len])) {
            assert(len >= 6);
            assert(len == state.label().len);
            return state;
        }
    }
    return error.NameInvalid;
}

fn readDate(reader: *json.Reader) ParseError!i64 {
    const result = contracts.readDate(reader) catch |err| return switch (err) {
        error.DateInvalid => error.DateInvalid,
        else => error.AnswerSyntax,
    };
    assert(result >= 0);
    assert(reader.at > 0);
    return result;
}

fn readAmount(reader: *json.Reader) ParseError!u64 {
    const value = reader.integer() catch return error.AnswerSyntax;
    if (value < 0 or value > progress_max) return error.NumberInvalid;
    const result: u64 = @intCast(value);
    assert(result <= progress_max);
    assert(reader.at > 0);
    return result;
}

fn readProgress(reader: *json.Reader, project: *Project) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    var seen: u8 = 0;
    var members: u32 = 0;
    while (try nextName(reader, members, &.{ "current", "desired" })) |index| : (members += 1) {
        if (index == 2) continue;
        if ((seen & (@as(u8, 1) << @intCast(index))) != 0) return error.FieldInvalid;
        seen |= @as(u8, 1) << @intCast(index);
        if (index == 0) project.current = try readAmount(reader) else project.desired = try readAmount(reader);
    }
    if (seen != 0b11) return error.FieldInvalid;
    assert(members >= 2);
    assert(members <= members_max);
}

fn readReward(reader: *json.Reader, project: *Project) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    var seen: u8 = 0;
    var members: u32 = 0;
    while (try nextName(reader, members, &.{ "initial", "remaining" })) |index| : (members += 1) {
        if (index == 2) continue;
        if ((seen & (@as(u8, 1) << @intCast(index))) != 0) return error.FieldInvalid;
        seen |= @as(u8, 1) << @intCast(index);
        const cents = contracts.readIsk(reader) catch |err| return switch (err) {
            error.NumberInvalid => error.NumberInvalid,
            else => error.AnswerSyntax,
        };
        if (index == 0) project.reward_initial_cents = cents else project.reward_remaining_cents = cents;
    }
    if (seen != 0b11) return error.FieldInvalid;
    assert(members >= 2);
    assert(members <= members_max);
}

/// The details object: its `expires`, when it has one; anything else skipped.
fn readDetails(reader: *json.Reader, project: *Project) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    var members: u32 = 0;
    while (try nextName(reader, members, &.{"expires"})) |index| : (members += 1) {
        if (index == 1) continue;
        if (project.expires != null) return error.FieldInvalid;
        project.expires = try readDate(reader);
    }
    assert(members <= members_max);
    assert(project.expires == null or project.expires.? >= 0);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const one =
    \\{"id":"0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0","name":"Mine\u0000ore\n","state":"Active",
    \\"progress":{"current":12500,"desired":50000},"reward":{"initial":12500000.5,"remaining":100},
    \\"last_modified":"2026-12-26T10:00:00Z","configuration":{"manual":{}}}
;

test "projects: a page keeps each project's fields and the cursor to read after" {
    const static = struct {
        var rows: [page_rows_max]Project = undefined;
    };
    var cursor: Cursor = .{};
    const body = "{\"projects\":[" ++ one ++ ",{\"id\":\"00000000-0000-0000-0000-000000000001\",\"name\":\"\",\"state\":\"Completed\"," ++
        "\"progress\":{\"current\":5,\"desired\":5},\"last_modified\":\"2026-12-26T11:00:00Z\"}],\"cursor\":{\"after\":\"MjAyNi0x+/=\",\"before\":\"x\"}}";
    const count = try parsePage(body, &static.rows, &cursor);
    try testing.expectEqual(@as(u16, 2), count);
    const first = &static.rows[0];
    try testing.expectEqualStrings("0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0", &first.id);
    try testing.expectEqualStrings("Mine ore ", first.nameSlice());
    try testing.expectEqual(State.active, first.state);
    try testing.expectEqual(@as(u64, 12_500), first.current);
    try testing.expectEqual(@as(u64, 50_000), first.desired);
    try testing.expectEqual(@as(u64, 1_250_000_050), first.reward_initial_cents);
    try testing.expectEqual(@as(u64, 10_000), first.reward_remaining_cents);
    try testing.expectEqual(@as(?i64, null), first.expires);
    try testing.expectEqual(State.completed, static.rows[1].state);
    try testing.expectEqual(@as(u64, 0), static.rows[1].reward_initial_cents);
    try testing.expectEqualStrings("MjAyNi0x+/=", cursor.slice().?);
    // An empty page, without a cursor or with a number for one.
    try testing.expectEqual(@as(u16, 0), try parsePage("{\"projects\":[]}", &static.rows, &cursor));
    try testing.expectEqual(@as(?[]const u8, null), cursor.slice());
    _ = try parsePage("{\"projects\":[],\"cursor\":{\"after\":42}}", &static.rows, &cursor);
    try testing.expectEqualStrings("42", cursor.slice().?);
}

test "projects: the details give the end, which a page leaves out" {
    var project: Project = .{};
    const detail = one[0 .. one.len - 1] ++ ",\"details\":{\"career\":\"Explorer\",\"created\":\"2026-12-20T10:00:00Z\"," ++
        "\"description\":\"d\",\"expires\":\"2026-12-30T10:00:00Z\"},\"creator\":{\"id\":1,\"name\":\"n\"}}";
    try parseDetail(detail, &project);
    try testing.expectEqual(@as(?i64, 1_798_624_800), project.expires);
    try parseDetail(one, &project);
    try testing.expectEqual(@as(?i64, null), project.expires);
    // A page's project with details keeps no end.
    const static = struct {
        var rows: [page_rows_max]Project = undefined;
    };
    var cursor: Cursor = .{};
    _ = try parsePage("{\"projects\":[" ++ detail ++ "]}", &static.rows, &cursor);
    try testing.expectEqual(@as(?i64, null), static.rows[0].expires);
}

test "projects: what ESI must not send is refused by name" {
    const static = struct {
        var rows: [page_rows_max]Project = undefined;
    };
    var cursor: Cursor = .{};
    const cases = [_]struct { body: []const u8, err: ParseError }{
        .{ .body = "[]", .err = error.AnswerSyntax },
        .{ .body = "{}", .err = error.FieldInvalid },
        .{ .body = "{\"projects\":[],\"projects\":[]}", .err = error.FieldInvalid },
        .{ .body = "{\"projects\":[" ++ one ++ "," ++ one ++ "]}", .err = error.Repeated },
        .{ .body = "{\"projects\":[{\"id\":\"x\"}]}", .err = error.IdInvalid },
        .{ .body = "{\"projects\":[],\"cursor\":{\"after\":\"\"}}", .err = error.CursorInvalid },
        .{ .body = "{\"projects\":[],\"cursor\":{\"after\":\"a b\"}}", .err = error.CursorInvalid },
        .{ .body = "{\"projects\":[],\"cursor\":{\"after\":-1}}", .err = error.CursorInvalid },
        .{ .body = "{\"projects\":[],\"cursor\":{\"after\":\"" ++ too_long_cursor ++ "\"}}", .err = error.CursorInvalid },
        .{ .body = "{\"projects\":[" ++ comptime replace(one, "Active", "Paused") ++ "]}", .err = error.NameInvalid },
        .{ .body = "{\"projects\":[" ++ comptime replace(one, "12500,", "-1,") ++ "]}", .err = error.NumberInvalid },
        .{ .body = "{\"projects\":[" ++ comptime replace(one, "50000", "1000000000000000001") ++ "]}", .err = error.NumberInvalid },
        .{ .body = "{\"projects\":[" ++ comptime replace(one, "\"desired\":50000", "\"current\":1") ++ "]}", .err = error.FieldInvalid },
        .{ .body = "{\"projects\":[" ++ comptime replace(one, "100}", "-1}") ++ "]}", .err = error.NumberInvalid },
        .{ .body = "{\"projects\":[" ++ comptime replace(one, "2026-12-26T10:00:00Z", "yesterday") ++ "]}", .err = error.DateInvalid },
        .{ .body = "{\"projects\":[" ++ comptime replace(one, "\"state\":\"Active\",", "") ++ "]}", .err = error.FieldInvalid },
    };
    for (cases) |case| try testing.expectError(case.err, parsePage(case.body, &static.rows, &cursor));
    // One past the page's rows.
    const full = comptime blk: {
        @setEvalBranchQuota(1_000_000);
        var body: []const u8 = "{\"projects\":[";
        for (0..page_rows_max + 1) |index| {
            body = body ++ (if (index > 0) "," else "") ++ std.fmt.comptimePrint("{{\"id\":\"00000000-0000-0000-0000-{d:0>12}\",\"name\":\"n\"," ++
                "\"state\":\"Active\",\"progress\":{{\"current\":0,\"desired\":1}},\"last_modified\":\"2026-12-26T10:00:00Z\"}}", .{index});
        }
        break :blk body ++ "]}";
    };
    try testing.expectError(error.RowsTooMany, parsePage(full, &static.rows, &cursor));
    var project: Project = .{};
    try testing.expectError(error.FieldInvalid, parseDetail(one[0 .. one.len - 1] ++ ",\"details\":{\"expires\":\"2026-12-30T10:00:00Z\",\"expires\":\"2026-12-30T10:00:00Z\"}}", &project));
}

fn replace(comptime text: []const u8, comptime from: []const u8, comptime to: []const u8) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        const at = std.mem.find(u8, text, from).?;
        return text[0..at] ++ to ++ text[at + from.len ..];
    }
}

const too_long_cursor: [cursor_size_max + 1]u8 = @splat('x');
