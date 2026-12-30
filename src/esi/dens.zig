//! Mercenary dens (roadmap core 77): bounded parsers for ESI's answers about a character's
//! dens and the tactical operations they offer.
//!
//! Job:
//!   Read the dens' list (`{"mercenary_dens":[{id, planet_id}]}`), one den's detail (its
//!   type, state, skyhook, infomorphs, both evolution amounts and levels, and the end of a
//!   reinforcement when there is one), the operations' list (`{"operations":[{id,
//!   mercenary_den_id}]}`) and one operation's detail (its dungeon, expiry and state), as
//!   ESI's spec for compatibility date 2026-11-19 writes them, into fixed structs with
//!   named errors: ESI is outside data, so nothing here asserts on it.
//!
//!   A word ESI's spec doesn't name (a state or a level) is read as `unknown`, never
//!   refused: a new word must never stop a page or a read. Members the parser doesn't use
//!   are skipped; a required one missing, or any given twice, is refused.
//!
//! Inputs:
//!   ESI's answer bodies (untrusted).
//!
//! Outputs:
//!   Parsed dens and operations, or one of `ParseError`.
//!
//! Limits (src/constants.zig): dens_max, den_operations_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const route = @import("route.zig");
const contracts = @import("contracts.zig");

pub const dens_max = constants.dens_max;
pub const operations_max = constants.den_operations_max;
pub const uuid_size = route.uuid_size;
pub const id_max = route.id_max;
pub const item_id_max = route.item_id_max;
/// The largest amount kept: infomorphs, anarchy or development. Reason: far past what a
/// den holds, and sums of them still fit an int8.
pub const amount_max: i64 = 1_000_000_000_000;

/// Members one object may have, known or not. Reason: ESI's objects here have at most seven.
const members_max: u32 = 32;

comptime {
    assert(dens_max >= 1 and operations_max >= dens_max);
    assert(amount_max < @divTrunc(std.math.maxInt(i64), @as(i64, operations_max) + 1));
}

pub const ParseError = error{
    /// Not UTF-8, not JSON of the expected shape, or a value of the wrong type.
    AnswerSyntax,
    /// A required member missing, or a member given twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
    /// An ID outside its range, or an operation's ID that isn't a UUID.
    IdInvalid,
    /// An amount outside 0 to `amount_max`.
    NumberInvalid,
    /// A date that isn't "YYYY-MM-DDTHH:MM:SSZ".
    DateInvalid,
    /// More than `dens_max` dens or `operations_max` operations.
    TooMany,
    /// A den or operation listed twice.
    Repeated,
};

/// A den's state, numbered as stored: ESI's words in its spec's order, then any other.
pub const State = enum(u8) { unspecified, running, paused, disabled, unknown };
const state_words = [_][]const u8{ "Unspecified", "Running", "Paused", "Disabled" };

/// An evolution level, numbered as stored: ESI's words in its spec's order, then any other.
pub const Level = enum(u8) { unspecified, level0, level1, level2, level3, level4, unknown };
const level_words = [_][]const u8{ "Unspecified", "Level0", "Level1", "Level2", "Level3", "Level4" };

/// An operation's state, numbered as stored: ESI's words in its spec's order, then any other.
pub const OperationState = enum(u8) { unspecified, available, started, completed, expired, removed, unknown };
const operation_words = [_][]const u8{ "Unspecified", "Available", "Started", "Completed", "Expired", "Removed" };

comptime {
    assert(state_words.len + 1 == std.enums.values(State).len);
    assert(level_words.len + 1 == std.enums.values(Level).len);
    assert(operation_words.len + 1 == std.enums.values(OperationState).len);
}

/// A den as the list names it.
pub const Listed = struct {
    id: u64 = 0,
    planet_id: u32 = 0,
};

/// A den's detail.
pub const Den = struct {
    id: u64 = 0,
    type_id: u32 = 0,
    state: State = .unknown,
    skyhook_id: u64 = 0,
    skyhook_corporation_id: u32 = 0,
    skyhook_planet_id: u32 = 0,
    infomorphs: i64 = 0,
    anarchy: i64 = 0,
    anarchy_level: Level = .unknown,
    development: i64 = 0,
    development_level: Level = .unknown,
    /// When a reinforcement ends, Unix seconds; null when the den isn't reinforced.
    reinforced_until: ?i64 = null,
};

/// An operation as the list names it.
pub const OperationListed = struct {
    id: [uuid_size]u8 = @splat('0'),
    den_id: u64 = 0,
};

/// An operation's detail.
pub const Operation = struct {
    id: [uuid_size]u8 = @splat('0'),
    dungeon_type_id: u32 = 0,
    expires: i64 = 0,
    state: OperationState = .unknown,
};

/// The fields the parsers read, for tools/esi_spec_check.zig: a dot goes into an object's
/// field, and an array is looked into for its elements.
pub const list_spec_fields = [_][]const u8{ "mercenary_dens.id", "mercenary_dens.planet_id" };
pub const detail_spec_fields = [_][]const u8{
    "id",
    "type_id",
    "state",
    "skyhook.id",
    "skyhook.corporation_id",
    "skyhook.planet_id",
    "infomorphs.amount",
    "evolution.anarchy.amount",
    "evolution.anarchy.level",
    "evolution.development.amount",
    "evolution.development.level",
    "reinforcement_timer.end",
};
pub const operations_spec_fields = [_][]const u8{ "operations.id", "operations.mercenary_den_id" };
pub const operation_spec_fields = [_][]const u8{ "dungeon_type_id", "expires", "state", "id" };

fn begin(body: []const u8) ParseError!json.Reader {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    var reader: json.Reader = .init(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    assert(reader.at > 0);
    assert(reader.text.len == body.len);
    return reader;
}

fn finish(reader: *json.Reader, seen: u32, required: u32) ParseError!void {
    assert(required != 0);
    assert(reader.at > 0);
    if ((seen & required) != required) return error.FieldInvalid;
    reader.end() catch return error.AnswerSyntax;
}

/// The index in `names` of the next member's name, `names.len` (its value skipped) for
/// another, or null at the object's end.
fn nextMember(reader: *json.Reader, comptime names: []const []const u8, members: u32) ParseError!?u8 {
    comptime assert(names.len > 0 and names.len < 16);
    assert(members <= members_max);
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

/// Notes member `index` as seen; a second time is refused.
fn mark(seen: *u32, index: u8) ParseError!void {
    assert(index < 16);
    const flag = @as(u32, 1) << @intCast(index);
    if ((seen.* & flag) != 0) return error.FieldInvalid;
    seen.* |= flag;
    assert(@popCount(seen.*) <= 16);
}

fn readInt(reader: *json.Reader, min: i64, max: i64, invalid: ParseError) ParseError!i64 {
    assert(min <= max);
    const value = reader.integer() catch return error.AnswerSyntax;
    if (value < min or value > max) return invalid;
    assert(reader.at > 0);
    return value;
}

fn readId(reader: *json.Reader) ParseError!u32 {
    const value = try readInt(reader, 1, id_max, error.IdInvalid);
    assert(value >= 1);
    return @intCast(value);
}

fn readItemId(reader: *json.Reader) ParseError!u64 {
    const value = try readInt(reader, 1, item_id_max, error.IdInvalid);
    assert(value >= 1);
    return @intCast(value);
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

/// A word of `words` as its index, or `words.len` for any other: never refused.
fn readWord(reader: *json.Reader, comptime words: []const []const u8) ParseError!u8 {
    comptime assert(words.len > 0 and words.len < 255);
    if (!reader.atString()) return error.AnswerSyntax;
    var text: [24]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    assert(reader.at > 0);
    if (len > text.len) return words.len;
    for (words, 0..) |word, index| {
        if (std.mem.eql(u8, word, text[0..len])) return @intCast(index);
    }
    return words.len;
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

/// Reads the dens' list into `out`; returns how many. Each den once.
pub fn parseDens(body: []const u8, out: *[dens_max]Listed) ParseError!u8 {
    var reader = try begin(body);
    var seen: u32 = 0;
    var count: u8 = 0;
    var members: u32 = 0;
    while (try nextMember(&reader, &.{"mercenary_dens"}, members)) |index| : (members += 1) {
        if (index == 1) continue;
        try mark(&seen, index);
        if (!reader.atArray()) return error.AnswerSyntax;
        reader.arrayBegin() catch return error.AnswerSyntax;
        while (count <= dens_max) : (count += 1) {
            const more = reader.element(count == 0) catch return error.AnswerSyntax;
            if (!more) break;
            if (count == dens_max) return error.TooMany;
            out[count] = try parseListed(&reader);
            for (out[0..count]) |*earlier| if (earlier.id == out[count].id) return error.Repeated;
        } else unreachable;
    }
    try finish(&reader, seen, 1);
    assert(seen == 1);
    assert(count <= dens_max);
    return count;
}

fn parseListed(reader: *json.Reader) ParseError!Listed {
    reader.objectBegin() catch return error.AnswerSyntax;
    var result: Listed = .{};
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(reader, &.{ "id", "planet_id" }, members)) |index| : (members += 1) {
        if (index == 2) continue;
        try mark(&seen, index);
        if (index == 0) result.id = try readItemId(reader) else result.planet_id = try readId(reader);
    }
    if (seen != 0b11) return error.FieldInvalid;
    assert(result.id >= 1);
    assert(result.planet_id >= 1);
    return result;
}

const detail_names = [_][]const u8{ "type_id", "state", "skyhook", "infomorphs", "evolution", "reinforcement_timer", "id" };
/// Every member of a den's detail but the reinforcement, which only a reinforced den has.
const detail_required: u32 = 0b101_1111;

/// Reads one den's detail into `out`.
pub fn parseDen(body: []const u8, out: *Den) ParseError!void {
    var reader = try begin(body);
    out.* = .{};
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(&reader, &detail_names, members)) |index| : (members += 1) {
        if (index == detail_names.len) continue;
        try mark(&seen, index);
        switch (index) {
            0 => out.type_id = try readId(&reader),
            1 => out.state = @fromBackingInt(try readWord(&reader, &state_words)),
            2 => try parseSkyhook(&reader, out),
            3 => out.infomorphs = try parseAmount(&reader, null),
            4 => try parseEvolution(&reader, out),
            5 => out.reinforced_until = try parseTimer(&reader),
            6 => out.id = try readItemId(&reader),
            else => unreachable,
        }
    }
    try finish(&reader, seen, detail_required);
    assert(out.type_id >= 1 and out.skyhook_id >= 1);
    assert(out.infomorphs >= 0 and out.infomorphs <= amount_max);
}

fn parseSkyhook(reader: *json.Reader, out: *Den) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(reader, &.{ "id", "corporation_id", "planet_id" }, members)) |index| : (members += 1) {
        if (index == 3) continue;
        try mark(&seen, index);
        switch (index) {
            0 => out.skyhook_id = try readItemId(reader),
            1 => out.skyhook_corporation_id = try readId(reader),
            2 => out.skyhook_planet_id = try readId(reader),
            else => unreachable,
        }
    }
    if (seen != 0b111) return error.FieldInvalid;
    assert(out.skyhook_id >= 1);
    assert(out.skyhook_planet_id >= 1);
}

/// An object of an amount and, when `level` is given, a level; returns the amount.
fn parseAmount(reader: *json.Reader, level: ?*Level) ParseError!i64 {
    reader.objectBegin() catch return error.AnswerSyntax;
    var amount: i64 = 0;
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(reader, &.{ "amount", "level" }, members)) |index| : (members += 1) {
        if (index == 2) continue;
        if (index == 1 and level == null) {
            // A level where none is read is skipped, as any member the parser doesn't use.
            reader.skip() catch return error.AnswerSyntax;
            continue;
        }
        try mark(&seen, index);
        if (index == 0) {
            amount = try readInt(reader, 0, amount_max, error.NumberInvalid);
        } else {
            level.?.* = @fromBackingInt(try readWord(reader, &level_words));
        }
    }
    if (seen != @as(u32, if (level == null) 0b1 else 0b11)) return error.FieldInvalid;
    assert(amount >= 0);
    assert(amount <= amount_max);
    return amount;
}

fn parseEvolution(reader: *json.Reader, out: *Den) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(reader, &.{ "anarchy", "development" }, members)) |index| : (members += 1) {
        if (index == 2) continue;
        try mark(&seen, index);
        if (index == 0) {
            out.anarchy = try parseAmount(reader, &out.anarchy_level);
        } else {
            out.development = try parseAmount(reader, &out.development_level);
        }
    }
    if (seen != 0b11) return error.FieldInvalid;
    assert(out.anarchy >= 0);
    assert(out.development >= 0);
}

fn parseTimer(reader: *json.Reader) ParseError!i64 {
    reader.objectBegin() catch return error.AnswerSyntax;
    var end: ?i64 = null;
    var members: u32 = 0;
    while (try nextMember(reader, &.{"end"}, members)) |index| : (members += 1) {
        if (index == 1) continue;
        if (end != null) return error.FieldInvalid;
        end = try readDate(reader);
    }
    const result = end orelse return error.FieldInvalid;
    assert(result >= 0);
    assert(members >= 1);
    return result;
}

/// Reads the operations' list into `out`; returns how many. Each operation once.
pub fn parseOperations(body: []const u8, out: *[operations_max]OperationListed) ParseError!u8 {
    var reader = try begin(body);
    var seen: u32 = 0;
    var count: u8 = 0;
    var members: u32 = 0;
    while (try nextMember(&reader, &.{"operations"}, members)) |index| : (members += 1) {
        if (index == 1) continue;
        try mark(&seen, index);
        if (!reader.atArray()) return error.AnswerSyntax;
        reader.arrayBegin() catch return error.AnswerSyntax;
        while (count <= operations_max) : (count += 1) {
            const more = reader.element(count == 0) catch return error.AnswerSyntax;
            if (!more) break;
            if (count == operations_max) return error.TooMany;
            try parseOperationListed(&reader, &out[count]);
            for (out[0..count]) |*earlier| {
                if (std.mem.eql(u8, &earlier.id, &out[count].id)) return error.Repeated;
            }
        } else unreachable;
    }
    try finish(&reader, seen, 1);
    assert(seen == 1);
    assert(count <= operations_max);
    return count;
}

fn parseOperationListed(reader: *json.Reader, out: *OperationListed) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    out.* = .{};
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(reader, &.{ "id", "mercenary_den_id" }, members)) |index| : (members += 1) {
        if (index == 2) continue;
        try mark(&seen, index);
        if (index == 0) try readUuid(reader, &out.id) else out.den_id = try readItemId(reader);
    }
    if (seen != 0b11) return error.FieldInvalid;
    assert(out.den_id >= 1);
    assert(route.uuidValid(&out.id));
}

/// Reads one operation's detail into `out`.
pub fn parseOperation(body: []const u8, out: *Operation) ParseError!void {
    var reader = try begin(body);
    out.* = .{};
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(&reader, &operation_spec_fields, members)) |index| : (members += 1) {
        if (index == operation_spec_fields.len) continue;
        try mark(&seen, index);
        switch (index) {
            0 => out.dungeon_type_id = try readId(&reader),
            1 => out.expires = try readDate(&reader),
            2 => out.state = @fromBackingInt(try readWord(&reader, &operation_words)),
            3 => try readUuid(&reader, &out.id),
            else => unreachable,
        }
    }
    try finish(&reader, seen, 0b1111);
    assert(out.dungeon_type_id >= 1);
    assert(out.expires >= 0);
}

/// A den state's words for a page.
pub fn stateLabel(state: State) []const u8 {
    const result: []const u8 = switch (state) {
        .unspecified, .unknown => "unknown",
        .running => "running",
        .paused => "paused",
        .disabled => "disabled",
    };
    assert(result.len > 0);
    assert(std.ascii.isLower(result[0]));
    return result;
}

/// A level's words for a page.
pub fn levelLabel(level: Level) []const u8 {
    const result: []const u8 = switch (level) {
        .unspecified, .unknown => "unknown",
        .level0 => "0",
        .level1 => "1",
        .level2 => "2",
        .level3 => "3",
        .level4 => "4",
    };
    assert(result.len > 0);
    assert(result.len <= "unknown".len);
    return result;
}

/// Whether an operation in `state` is open: one a pilot may still start or finish.
pub fn isOpen(state: OperationState) bool {
    const result = state == .available or state == .started;
    assert(!result or state != .unknown);
    assert(!result or @backingInt(state) >= 1);
    return result;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const list_sample = "{\"mercenary_dens\":[{\"id\":1046336290101,\"planet_id\":40009081},{\"planet_id\":40009082,\"id\":1046336290102,\"x\":[1]}]}";
const den_sample =
    \\{"id":1046336290101,"type_id":85230,"state":"Paused","skyhook":{"id":1046336290000,"corporation_id":98000001,
    \\"planet_id":40009081},"infomorphs":{"amount":100},"evolution":{"anarchy":{"amount":0,"level":"Level0"},
    \\"development":{"amount":50,"level":"Level2"}},"reinforcement_timer":{"end":"2026-12-31T18:00:00Z"}}
;
const operations_sample =
    \\{"operations":[{"id":"0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0","mercenary_den_id":1046336290101},
    \\{"id":"0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f1","mercenary_den_id":1046336290102}]}
;
const operation_sample =
    \\{"id":"0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0","mercenary_den_id":1046336290101,"dungeon_type_id":12345,
    \\"expires":"2026-02-23T12:00:00Z","state":"Available"}
;

test "dens: the list keeps each den's ID and planet" {
    var out: [dens_max]Listed = undefined;
    try testing.expectEqual(@as(u8, 2), try parseDens(list_sample, &out));
    try testing.expectEqual(@as(u64, 1046336290101), out[0].id);
    try testing.expectEqual(@as(u32, 40009082), out[1].planet_id);
    try testing.expectEqual(@as(u8, 0), try parseDens("{\"mercenary_dens\":[]}", &out));
    try testing.expectError(error.FieldInvalid, parseDens("{}", &out));
    try testing.expectError(error.AnswerSyntax, parseDens("[]", &out));
    try testing.expectError(error.Repeated, parseDens("{\"mercenary_dens\":[{\"id\":1,\"planet_id\":2},{\"id\":1,\"planet_id\":3}]}", &out));
    try testing.expectError(error.FieldInvalid, parseDens("{\"mercenary_dens\":[{\"id\":1}]}", &out));
    try testing.expectError(error.IdInvalid, parseDens("{\"mercenary_dens\":[{\"id\":0,\"planet_id\":2}]}", &out));
    try testing.expectError(error.IdInvalid, parseDens("{\"mercenary_dens\":[{\"id\":1,\"planet_id\":2147483648}]}", &out));
    try testing.expectError(error.FieldInvalid, parseDens("{\"mercenary_dens\":[],\"mercenary_dens\":[]}", &out));
}

test "dens: one past the limit of dens or operations is refused, never cut; the limit is read" {
    const static = struct {
        var body: [4096]u8 = undefined;
    };
    var dens: [dens_max]Listed = undefined;
    var operations: [operations_max]OperationListed = undefined;
    try testing.expectEqual(dens_max, try parseDens(writeDens(&static.body, dens_max), &dens));
    try testing.expectError(error.TooMany, parseDens(writeDens(&static.body, dens_max + 1), &dens));
    try testing.expectEqual(operations_max, try parseOperations(writeOperations(&static.body, operations_max), &operations));
    try testing.expectError(error.TooMany, parseOperations(writeOperations(&static.body, operations_max + 1), &operations));
}

fn writeDens(buffer: []u8, count: u32) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll("{\"mercenary_dens\":[") catch unreachable;
    for (0..count) |index| {
        if (index > 0) writer.writeByte(',') catch unreachable;
        writer.print("{{\"id\":{d},\"planet_id\":40000001}}", .{index + 1}) catch unreachable;
    }
    writer.writeAll("]}") catch unreachable;
    return writer.buffered();
}

fn writeOperations(buffer: []u8, count: u32) []const u8 {
    var writer: std.Io.Writer = .fixed(buffer);
    writer.writeAll("{\"operations\":[") catch unreachable;
    for (0..count) |index| {
        if (index > 0) writer.writeByte(',') catch unreachable;
        writer.print("{{\"id\":\"00000000-0000-0000-0000-{d:0>12}\",\"mercenary_den_id\":7}}", .{index}) catch unreachable;
    }
    writer.writeAll("]}") catch unreachable;
    return writer.buffered();
}

test "dens: a den's detail keeps its state, skyhook, amounts, levels and reinforcement" {
    var den: Den = undefined;
    try parseDen(den_sample, &den);
    try testing.expectEqual(@as(u64, 1046336290101), den.id);
    try testing.expectEqual(@as(u32, 85230), den.type_id);
    try testing.expectEqual(State.paused, den.state);
    try testing.expectEqual(@as(u64, 1046336290000), den.skyhook_id);
    try testing.expectEqual(@as(u32, 98000001), den.skyhook_corporation_id);
    try testing.expectEqual(@as(u32, 40009081), den.skyhook_planet_id);
    try testing.expectEqual(@as(i64, 100), den.infomorphs);
    try testing.expectEqual(@as(i64, 0), den.anarchy);
    try testing.expectEqual(Level.level0, den.anarchy_level);
    try testing.expectEqual(@as(i64, 50), den.development);
    try testing.expectEqual(Level.level2, den.development_level);
    try testing.expectEqual(@as(?i64, 1_798_740_000), den.reinforced_until);
    // Without a reinforcement, and with words the spec doesn't name: read, never refused.
    const plain = "{\"id\":9,\"type_id\":1,\"state\":\"Sleeping\",\"skyhook\":{\"id\":2,\"corporation_id\":3,\"planet_id\":4}," ++
        "\"infomorphs\":{\"amount\":0},\"evolution\":{\"anarchy\":{\"amount\":1,\"level\":\"Level9\"},\"development\":{\"amount\":2,\"level\":\"Unspecified\"}}}";
    try parseDen(plain, &den);
    try testing.expectEqual(State.unknown, den.state);
    try testing.expectEqual(Level.unknown, den.anarchy_level);
    try testing.expectEqual(Level.unspecified, den.development_level);
    try testing.expectEqual(@as(?i64, null), den.reinforced_until);
    try testing.expectEqualStrings("unknown", stateLabel(den.state));
    try testing.expectEqualStrings("unknown", levelLabel(den.anarchy_level));
    try testing.expectEqualStrings("2", levelLabel(.level2));
}

test "dens: a bad detail is refused by name" {
    var den: Den = undefined;
    const head = "{\"id\":9,\"type_id\":1,\"state\":\"Running\",\"skyhook\":{\"id\":2,\"corporation_id\":3,\"planet_id\":4},\"infomorphs\":{\"amount\":";
    const tail = "},\"evolution\":{\"anarchy\":{\"amount\":1,\"level\":\"Level1\"},\"development\":{\"amount\":2,\"level\":\"Level1\"}}}";
    try parseDen(head ++ "5" ++ tail, &den);
    try parseDen(head ++ "5,\"level\":\"Level1\"" ++ tail, &den);
    try testing.expectEqual(@as(i64, 5), den.infomorphs);
    try testing.expectError(error.NumberInvalid, parseDen(head ++ "-1" ++ tail, &den));
    try testing.expectError(error.NumberInvalid, parseDen(head ++ "1000000000001" ++ tail, &den));
    try testing.expectError(error.AnswerSyntax, parseDen(head ++ "1.5" ++ tail, &den));
    try testing.expectError(error.FieldInvalid, parseDen(head ++ "5,\"amount\":6" ++ tail, &den));
    try testing.expectError(error.FieldInvalid, parseDen("{\"type_id\":1}", &den));
    try testing.expectError(error.FieldInvalid, parseDen(head ++ "5" ++ tail[0 .. tail.len - 1] ++ ",\"reinforcement_timer\":{}}", &den));
    try testing.expectError(error.DateInvalid, parseDen(head ++ "5" ++ tail[0 .. tail.len - 1] ++ ",\"reinforcement_timer\":{\"end\":\"soon\"}}", &den));
    try testing.expectError(error.FieldInvalid, parseDen(head ++ "5" ++ tail[0 .. tail.len - 1] ++ ",\"state\":\"Paused\"}", &den));
    try testing.expectError(error.AnswerSyntax, parseDen(head ++ "5" ++ tail[0 .. tail.len - 1], &den));
    try testing.expectError(error.AnswerSyntax, parseDen("{\"state\":7}", &den));
    try testing.expectError(error.AnswerSyntax, parseDen("\xff", &den));
}

test "dens: the operations' list and an operation's detail" {
    var listed: [operations_max]OperationListed = undefined;
    try testing.expectEqual(@as(u8, 2), try parseOperations(operations_sample, &listed));
    // A UUID is kept in lowercase, so the same operation always matches itself.
    try testing.expectEqualStrings("0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0", &listed[0].id);
    try testing.expectEqual(@as(u64, 1046336290102), listed[1].den_id);
    try testing.expectError(error.Repeated, parseOperations("{\"operations\":[{\"id\":\"0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0\",\"mercenary_den_id\":1}," ++
        "{\"id\":\"0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0\",\"mercenary_den_id\":2}]}", &listed));
    try testing.expectError(error.IdInvalid, parseOperations("{\"operations\":[{\"id\":\"not-a-uuid\",\"mercenary_den_id\":1}]}", &listed));
    try testing.expectError(error.FieldInvalid, parseOperations("{\"operations\":[{\"id\":\"0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0\"}]}", &listed));
    try testing.expectError(error.FieldInvalid, parseOperations("{}", &listed));
    var operation: Operation = undefined;
    try parseOperation(operation_sample, &operation);
    try testing.expectEqual(@as(u32, 12345), operation.dungeon_type_id);
    try testing.expectEqual(@as(i64, 1_771_848_000), operation.expires);
    try testing.expectEqual(OperationState.available, operation.state);
    try testing.expectEqualStrings("0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0", &operation.id);
    try testing.expect(isOpen(operation.state) and isOpen(.started) and !isOpen(.completed) and !isOpen(.unknown));
    try parseOperation("{\"id\":\"0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0\",\"dungeon_type_id\":1,\"expires\":\"2026-02-23T12:00:00Z\",\"state\":\"Postponed\"}", &operation);
    try testing.expectEqual(OperationState.unknown, operation.state);
    try testing.expectError(error.FieldInvalid, parseOperation("{\"dungeon_type_id\":1,\"state\":\"Available\"}", &operation));
    try testing.expectError(error.IdInvalid, parseOperation("{\"dungeon_type_id\":0,\"expires\":\"2026-02-23T12:00:00Z\",\"state\":\"Available\"}", &operation));
}
