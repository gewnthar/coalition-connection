//! A commander's fleet (roadmap core 93): the bounded parsers for
//! GET /characters/{character_id}/fleet and GET /fleets/{fleet_id}/members.
//!
//! Job:
//!   Read the character's fleet: its ID and its boss's character ID, so the caller can
//!   tell whether the character asking is the boss. Read the members' list into at most
//!   `members_max` character IDs, each once. Every other field is skipped.
//!
//! Inputs:
//!   ESI's answers (untrusted): bounded parsing, a named error for anything out of range,
//!   repeated, missing or too long.
//!
//! Outputs:
//!   A `Fleet`, or the members' character IDs in the caller's buffer.
//!
//! Limits (src/constants.zig): fleet_members_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const route = @import("route.zig");

pub const members_max = constants.fleet_members_max;
pub const id_max = route.id_max;
/// The largest fleet ID: ESI's fleet IDs are 64-bit signed.
pub const fleet_id_max = route.item_id_max;

/// Members one object may have, known or not. Reason: ESI's objects here have at most ten.
const object_members_max: u32 = 32;

pub const ParseError = error{
    /// Not JSON of the expected shape, or not UTF-8.
    AnswerSyntax,
    /// A required field missing or given twice.
    FieldInvalid,
    /// An object with more members than any of ESI's here has.
    MembersTooMany,
    /// A character's or fleet's ID out of range.
    IdInvalid,
    /// More members than `members_max`.
    TooMany,
    /// A member given twice.
    Repeated,
};

/// The fleet a character is in.
pub const Fleet = struct {
    fleet_id: u64 = 0,
    boss_id: u32 = 0,
};

/// The fields the parsers require, for tools/esi_spec_check.zig.
pub const fleet_spec_fields = [_][]const u8{ "fleet_id", "fleet_boss_id" };
pub const members_spec_fields = [_][]const u8{"character_id"};

/// Reads the character's fleet.
pub fn parseFleet(body: []const u8) ParseError!Fleet {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    var reader: json.Reader = .init(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    var fleet: Fleet = .{};
    var seen: u2 = 0;
    var members: u32 = 0;
    while (try nextField(&reader, members, &.{ "fleet_id", "fleet_boss_id" })) |field| : (members += 1) {
        if (field == unknown) continue;
        const flag = @as(u2, 1) << @intCast(field);
        if ((seen & flag) != 0) return error.FieldInvalid;
        seen |= flag;
        const value = reader.integer() catch return error.AnswerSyntax;
        if (field == 0) {
            if (value < 1 or value > fleet_id_max) return error.IdInvalid;
            fleet.fleet_id = @intCast(value);
        } else {
            if (value < 1 or value > id_max) return error.IdInvalid;
            fleet.boss_id = @intCast(value);
        }
    }
    reader.end() catch return error.AnswerSyntax;
    if (seen != 3) return error.FieldInvalid;
    // Both fields were read, each once, among at most an object's members.
    assert(members >= 2);
    assert(members <= object_members_max);
    return fleet;
}

/// Reads the members' list, an array of members, into `out`; returns how many. Each
/// member once.
pub fn parseMembers(body: []const u8, out: *[members_max]u32) ParseError!u32 {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    var reader: json.Reader = .init(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u32 = 0;
    while (count <= members_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == members_max) return error.TooMany;
        out[count] = try parseMember(&reader);
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    try checkUnique(out[0..count]);
    assert(count <= members_max);
    assert(count == 0 or out[count - 1] >= 1);
    return count;
}

fn parseMember(reader: *json.Reader) ParseError!u32 {
    reader.objectBegin() catch return error.AnswerSyntax;
    var id: u32 = 0;
    var members: u32 = 0;
    while (try nextField(reader, members, &.{"character_id"})) |field| : (members += 1) {
        if (field == unknown) continue;
        if (id != 0) return error.FieldInvalid;
        const value = reader.integer() catch return error.AnswerSyntax;
        if (value < 1 or value > id_max) return error.IdInvalid;
        id = @intCast(value);
    }
    if (id == 0) return error.FieldInvalid;
    assert(members >= 1);
    assert(members <= object_members_max);
    return id;
}

/// Refuses a list that names a member twice: sorted copies compared side by side, so the
/// check is n log n at the longest list, never n squared.
fn checkUnique(ids: []const u32) ParseError!void {
    assert(ids.len <= members_max);
    var sorted: [members_max]u32 = undefined;
    @memcpy(sorted[0..ids.len], ids);
    std.mem.sort(u32, sorted[0..ids.len], {}, std.sort.asc(u32));
    if (ids.len < 2) return;
    for (sorted[1..ids.len], sorted[0 .. ids.len - 1]) |id, before| {
        if (id == before) return error.Repeated;
    }
    assert(sorted[0] <= sorted[ids.len - 1]);
}

const unknown: u8 = 0xff;

/// The index in `names` of the next member's name, `unknown` (its value skipped) for
/// another, or null at the object's end.
fn nextField(reader: *json.Reader, members: u32, comptime names: []const []const u8) ParseError!?u8 {
    assert(members <= object_members_max);
    assert(names.len < unknown);
    var text: [32]u8 = undefined;
    const len = (reader.member(members == 0, &text) catch return error.AnswerSyntax) orelse return null;
    if (members == object_members_max) return error.MembersTooMany;
    if (len <= text.len) {
        inline for (names, 0..) |name, index| {
            if (std.mem.eql(u8, name, text[0..len])) return index;
        }
    }
    reader.skip() catch return error.AnswerSyntax;
    return unknown;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "fleet: the fleet and its boss are read, other fields skipped" {
    const body = "{\"fleet_boss_id\":2112625428,\"fleet_id\":1234567890123,\"role\":\"fleet_commander\",\"squad_id\":-1,\"wing_id\":-1}";
    const fleet = try parseFleet(body);
    try testing.expectEqual(@as(u64, 1234567890123), fleet.fleet_id);
    try testing.expectEqual(@as(u32, 2112625428), fleet.boss_id);
}

test "fleet: a missing, repeated or out of range field is refused by name" {
    try testing.expectError(error.FieldInvalid, parseFleet("{\"fleet_id\":5}"));
    try testing.expectError(error.FieldInvalid, parseFleet("{\"fleet_id\":5,\"fleet_boss_id\":7,\"fleet_id\":6}"));
    try testing.expectError(error.IdInvalid, parseFleet("{\"fleet_id\":0,\"fleet_boss_id\":7}"));
    try testing.expectError(error.IdInvalid, parseFleet("{\"fleet_id\":5,\"fleet_boss_id\":2147483648}"));
    try testing.expectError(error.IdInvalid, parseFleet("{\"fleet_id\":-5,\"fleet_boss_id\":7}"));
    try testing.expectError(error.AnswerSyntax, parseFleet("[]"));
    try testing.expectError(error.AnswerSyntax, parseFleet("{\"fleet_id\":5,\"fleet_boss_id\":7"));
}

test "fleet: members are read once each, and a repeat or too many are refused" {
    var out: [members_max]u32 = undefined;
    const body = "[{\"character_id\":7,\"join_time\":\"2026-12-31T20:00:00Z\",\"role\":\"squad_member\",\"role_name\":\"Squad Member\"," ++
        "\"ship_type_id\":587,\"solar_system_id\":30000142,\"squad_id\":1,\"takes_fleet_warp\":true,\"wing_id\":2},{\"character_id\":9}]";
    try testing.expectEqual(@as(u32, 2), try parseMembers(body, &out));
    try testing.expectEqualSlices(u32, &.{ 7, 9 }, out[0..2]);
    try testing.expectEqual(@as(u32, 0), try parseMembers("[]", &out));
    try testing.expectError(error.Repeated, parseMembers("[{\"character_id\":9},{\"character_id\":7},{\"character_id\":9}]", &out));
    try testing.expectError(error.FieldInvalid, parseMembers("[{\"ship_type_id\":587}]", &out));
    try testing.expectError(error.FieldInvalid, parseMembers("[{\"character_id\":7,\"character_id\":8}]", &out));
    try testing.expectError(error.IdInvalid, parseMembers("[{\"character_id\":0}]", &out));
}

test "fleet: the longest list is read, one more is refused" {
    const Static = struct {
        var body: [(members_max + 1) * 24 + 2]u8 = undefined;
        var out: [members_max]u32 = undefined;
    };
    var writer: std.Io.Writer = .fixed(&Static.body);
    writer.writeByte('[') catch unreachable;
    for (0..members_max + 1) |index| {
        if (index > 0) writer.writeByte(',') catch unreachable;
        writer.print("{{\"character_id\":{d}}}", .{index + 1}) catch unreachable;
    }
    writer.writeByte(']') catch unreachable;
    const full = writer.buffered();
    try testing.expectError(error.TooMany, parseMembers(full, &Static.out));
    // The same list less its last member is read whole.
    const cut = std.mem.findScalarLast(u8, full, ',').?;
    Static.body[cut] = ']';
    try testing.expectEqual(members_max, try parseMembers(Static.body[0 .. cut + 1], &Static.out));
    try testing.expectEqual(members_max, Static.out[members_max - 1]);
}
