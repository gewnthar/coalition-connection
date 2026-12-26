//! Character affiliations (roadmap core 26): each linked character's corporation, alliance
//! and faction, as ESI's POST /characters/affiliation answers them, and the rows that keep
//! them (migration 12).
//!
//! ESI takes 1 to `esi_affiliation_ids_max` different character IDs and answers a JSON
//! array with one object per character: `character_id` and `corporation_id`, and
//! `alliance_id` and `faction_id` only when the character has one. An answer naming a
//! character that wasn't asked about, or one twice, is refused whole: nothing in it can be
//! believed. Every ID is checked as ESI's IDs are, 1 to 2^31 - 1.
//!
//! The statements store an answer in one go. The driver has no array parameters, so each
//! column goes as one text of comma-separated numbers this file writes itself (an empty
//! field for none), and Postgres reads it back with string_to_array.
//!
//! Limits (src/constants.zig):
//!   esi_affiliation_ids_max, affiliation_due_s, affiliation_retry_s.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const route = @import("route.zig");
const json = @import("../sso/json.zig");
const query = @import("../pg/query.zig");
const names = @import("names.zig");

pub const ids_max = route.ids_max;
pub const id_max = route.id_max;
/// Seconds after an answer a character is due again, at the soonest.
pub const due_s = constants.affiliation_due_s;
/// Seconds a character ESI refused, or left out of its answer, waits to be asked again.
pub const retry_s = constants.affiliation_retry_s;

/// Digits in the largest ID, and its comma.
const id_text_max: u32 = 11;
/// The longest list text: every ID with a comma after it but the last.
pub const ids_text_size_max: u32 = ids_max * id_text_max;
/// Most members one answer object may hold, known or not.
const members_max: u32 = 16;

comptime {
    assert(std.fmt.count("{d}", .{id_max}) + 1 == id_text_max);
    assert(due_s > 0 and due_s < retry_s);
    assert(retry_s <= constants.esi_expires_ahead_max_s);
}

pub const Affiliation = struct {
    character_id: u32,
    corporation_id: u32,
    /// 0 when the character is in no alliance.
    alliance_id: u32 = 0,
    /// 0 when the character is in no faction.
    faction_id: u32 = 0,
};

pub const ParseError = error{
    /// Not UTF-8, not a JSON array of objects, or a value of the wrong type.
    AnswerSyntax,
    /// An ID outside 1 to 2^31 - 1.
    IdInvalid,
    /// A character that wasn't asked about.
    IdNotAsked,
    /// A character answered twice.
    IdRepeated,
    /// An object without `character_id` or `corporation_id`, or with one member twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
};

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const spec_fields = [_][]const u8{ "character_id", "corporation_id" };

/// Reads ESI's answer for `asked`, in ascending order with no repeats, into `out`, in the
/// answer's order, and returns how many there are. `seen` is the caller's scratch, one
/// flag per asked ID. A character asked about may be missing; nothing else is let through.
pub fn parse(body: []const u8, asked: []const u32, seen: []bool, out: []Affiliation) ParseError!u32 {
    assert(asked.len >= 1 and asked.len <= ids_max);
    assert(seen.len == asked.len and out.len >= asked.len);
    for (asked[1..], asked[0 .. asked.len - 1]) |id, before| assert(id > before);
    @memset(seen, false);
    if (!std.unicode.utf8ValidateSlice(body) or body.len >= std.math.maxInt(u32)) return error.AnswerSyntax;
    var reader: json.Reader = .init(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u32 = 0;
    // Each element ends a different asked ID, so at most `asked.len` pass the checks.
    while (count <= asked.len) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        const affiliation = try parseObject(&reader);
        const at = std.sort.binarySearch(u32, asked, affiliation.character_id, orderId) orelse return error.IdNotAsked;
        if (seen[at]) return error.IdRepeated;
        seen[at] = true;
        out[count] = affiliation;
        count += 1;
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    assert(count <= asked.len);
    return count;
}

fn orderId(key: u32, item: u32) std.math.Order {
    assert(item >= 1 and item <= id_max);
    return std.math.order(key, item);
}

const Field = enum(u8) { character_id, corporation_id, alliance_id, faction_id };

fn parseObject(reader: *json.Reader) ParseError!Affiliation {
    // `element` took the array's opening bracket at least.
    assert(reader.at > 0);
    reader.objectBegin() catch return error.AnswerSyntax;
    var values: [4]u32 = @splat(0);
    var name: [24]u8 = undefined;
    var members: u32 = 0;
    while (true) : (members += 1) {
        const name_len = (reader.member(members == 0, &name) catch return error.AnswerSyntax) orelse break;
        if (members == members_max) return error.MembersTooMany;
        const field: ?Field = if (name_len <= name.len) std.meta.stringToEnum(Field, name[0..name_len]) else null;
        const known = field orelse {
            reader.skip() catch return error.AnswerSyntax;
            continue;
        };
        const slot = &values[@backingInt(known)];
        if (slot.* != 0) return error.FieldInvalid;
        slot.* = try readId(reader);
    }
    assert(members <= members_max);
    if (values[0] == 0 or values[1] == 0) return error.FieldInvalid;
    return .{ .character_id = values[0], .corporation_id = values[1], .alliance_id = values[2], .faction_id = values[3] };
}

fn readId(reader: *json.Reader) ParseError!u32 {
    const start = reader.at;
    const value = reader.integer() catch return error.AnswerSyntax;
    // A number was taken: the reader moved past it.
    assert(reader.at > start);
    if (value < 1 or value > id_max) return error.IdInvalid;
    return @intCast(value);
}

/// Writes `values` as comma-separated decimals into `out`, a 0 as an empty field, and
/// returns the text's length.
pub fn writeList(out: *[ids_text_size_max]u8, values: []const u32) u32 {
    assert(values.len >= 1 and values.len <= ids_max);
    var at: u32 = 0;
    for (values, 0..) |value, index| at = appendId(out, at, index, value);
    assert(at >= values.len - 1);
    return at;
}

/// Writes one field of each of `items` as `writeList` does.
pub fn writeColumn(out: *[ids_text_size_max]u8, items: []const Affiliation, comptime field: []const u8) u32 {
    assert(items.len >= 1 and items.len <= ids_max);
    var at: u32 = 0;
    for (items, 0..) |item, index| at = appendId(out, at, index, @field(item, field));
    assert(at >= items.len - 1);
    return at;
}

fn appendId(out: *[ids_text_size_max]u8, at_start: u32, index: usize, value: u32) u32 {
    assert(value <= id_max);
    assert(at_start + id_text_max <= out.len + 1);
    var at = at_start;
    if (index > 0) {
        out[at] = ',';
        at += 1;
    }
    if (value != 0) at += @intCast(std.fmt.printInt(out[at..], value, 10, .lower, .{}));
    assert(at <= out.len);
    return at;
}

/// Migration 12: the three IDs on each character (null until known, or when there is
/// none), when one of them last changed, and when the character is next due to be asked
/// about: at once when it is linked, through the column's default.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE characters
    \\    ADD COLUMN corporation_id int8 CHECK (corporation_id BETWEEN 1 AND {d}),
    \\    ADD COLUMN alliance_id int8 CHECK (alliance_id BETWEEN 1 AND {d}),
    \\    ADD COLUMN faction_id int8 CHECK (faction_id BETWEEN 1 AND {d}),
    \\    ADD COLUMN affiliation_changed_at timestamptz,
    \\    ADD COLUMN affiliation_due_at timestamptz NOT NULL DEFAULT now();
    \\CREATE INDEX characters_affiliation_due ON characters (affiliation_due_at)
, .{ id_max, id_max, id_max });

/// Up to `ids_max` characters that are due, longest waiting first. A character ID ESI
/// can't take is never read.
pub const DueBatch = query.Statement(
    std.fmt.comptimePrint(
        "SELECT character_id FROM characters WHERE affiliation_due_at <= now() AND character_id <= {d} " ++
            "ORDER BY affiliation_due_at, character_id LIMIT {d}",
        .{ id_max, ids_max },
    ),
    &.{},
    &.{.int8},
);

/// One answer, stored: $1 to $4 are the lists of character, corporation, alliance and
/// faction IDs, in the same order; $5 is the answer's Expires in Unix seconds, or null.
/// Only rows that still exist change. `affiliation_changed_at` moves only when one of the
/// IDs differs. Each is due again `due_s` on, or at Expires when that is later, but never
/// more than `retry_s` on. Each corporation and alliance a row now names goes into
/// eve_names, due at once, when it isn't there.
pub const Store = query.Statement(
    std.fmt.comptimePrint(
        "WITH a AS (SELECT * FROM unnest(string_to_array($1, ',')::int8[], string_to_array($2, ',')::int8[], " ++
            "string_to_array($3, ',', '')::int8[], string_to_array($4, ',', '')::int8[]) " ++
            "AS a(character_id, corporation_id, alliance_id, faction_id)), named AS (" ++
            names.addDue("SELECT unnest(ARRAY[a.corporation_id, a.alliance_id]) FROM a JOIN characters AS k ON k.character_id = a.character_id") ++
            ") UPDATE characters AS c SET corporation_id = a.corporation_id, alliance_id = a.alliance_id, " ++
            "faction_id = a.faction_id, affiliation_changed_at = CASE WHEN " ++
            "(c.corporation_id, c.alliance_id, c.faction_id) IS DISTINCT FROM (a.corporation_id, a.alliance_id, a.faction_id) " ++
            "THEN now() ELSE c.affiliation_changed_at END, affiliation_due_at = " ++
            "LEAST(GREATEST(now() + interval '{d} seconds', to_timestamp($5::float8)), now() + interval '{d} seconds') " ++
            "FROM a WHERE c.character_id = a.character_id",
        .{ due_s, retry_s },
    ),
    &.{ .text, .text, .text, .text, .int8 },
    &.{},
);

/// Characters ESI refused, or left out of a good answer: they keep what is stored, and
/// are due again in `retry_s`. $1 is their list.
pub const Defer = query.Statement(
    std.fmt.comptimePrint(
        "UPDATE characters SET affiliation_due_at = now() + interval '{d} seconds' " ++
            "WHERE character_id = ANY (string_to_array($1, ',')::int8[])",
        .{retry_s},
    ),
    &.{.text},
    &.{},
);

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn parseFor(body: []const u8, asked: []const u32, out: []Affiliation) ParseError!u32 {
    var seen: [8]bool = undefined;
    return parse(body, asked, seen[0..asked.len], out);
}

test "affiliation: an answer reads each character, with the optional IDs only when there" {
    var out: [3]Affiliation = undefined;
    const body =
        \\[{"alliance_id": 99000001, "character_id": 95465499, "corporation_id": 98000001},
        \\ {"character_id": 2112000001, "corporation_id": 1000001, "faction_id": 500001, "extra": [1, {"a": null}]}]
    ;
    try testing.expectEqual(@as(u32, 2), try parseFor(body, &.{ 95465499, 2112000001, 2112000002 }, &out));
    try testing.expectEqual(Affiliation{ .character_id = 95465499, .corporation_id = 98000001, .alliance_id = 99000001 }, out[0]);
    try testing.expectEqual(Affiliation{ .character_id = 2112000001, .corporation_id = 1000001, .faction_id = 500001 }, out[1]);
    try testing.expectEqual(@as(u32, 0), try parseFor("[]", &.{1}, &out));
}

test "affiliation: an ID not asked about, or twice, refuses the whole answer" {
    var out: [3]Affiliation = undefined;
    const one = "{\"character_id\": 5, \"corporation_id\": 9}";
    try testing.expectError(error.IdNotAsked, parseFor("[" ++ one ++ "]", &.{ 4, 6 }, &out));
    try testing.expectError(error.IdRepeated, parseFor("[" ++ one ++ "," ++ one ++ "]", &.{ 5, 6 }, &out));
    // Repeated even when the copies differ, and even with every asked ID answered.
    try testing.expectError(error.IdRepeated, parseFor("[" ++ one ++ ",{\"character_id\": 5, \"corporation_id\": 8}]", &.{5}, &out));
}

test "affiliation: bad IDs, missing or repeated fields and bad syntax are named" {
    var out: [2]Affiliation = undefined;
    const asked = [_]u32{ 1, 2 };
    try testing.expectError(error.IdInvalid, parseFor("[{\"character_id\": 0, \"corporation_id\": 9}]", &asked, &out));
    try testing.expectError(error.IdInvalid, parseFor("[{\"character_id\": 1, \"corporation_id\": 2147483648}]", &asked, &out));
    try testing.expectError(error.IdInvalid, parseFor("[{\"character_id\": 1, \"corporation_id\": -3}]", &asked, &out));
    try testing.expectError(error.FieldInvalid, parseFor("[{\"character_id\": 1}]", &asked, &out));
    try testing.expectError(error.FieldInvalid, parseFor("[{\"corporation_id\": 1}]", &asked, &out));
    try testing.expectError(error.FieldInvalid, parseFor("[{\"character_id\": 1, \"corporation_id\": 3, \"character_id\": 2}]", &asked, &out));
    try testing.expectError(error.AnswerSyntax, parseFor("[{\"character_id\": \"1\", \"corporation_id\": 3}]", &asked, &out));
    try testing.expectError(error.AnswerSyntax, parseFor("{\"character_id\": 1, \"corporation_id\": 3}", &asked, &out));
    try testing.expectError(error.AnswerSyntax, parseFor("[{\"character_id\": 1, \"corporation_id\": 3}] x", &asked, &out));
    try testing.expectError(error.AnswerSyntax, parseFor("[{\"character_id\": 1.5, \"corporation_id\": 3}]", &asked, &out));
    try testing.expectError(error.AnswerSyntax, parseFor("[\xff]", &asked, &out));
    const many = "[{\"a\":1,\"b\":1,\"c\":1,\"d\":1,\"e\":1,\"f\":1,\"g\":1,\"h\":1,\"i\":1,\"j\":1,\"k\":1,\"l\":1,\"m\":1,\"n\":1,\"character_id\":1,\"corporation_id\":3,\"o\":1}]";
    try testing.expectError(error.MembersTooMany, parseFor(many, &asked, &out));
}

test "affiliation: an ID check comes before the asked check on the same object" {
    var out: [1]Affiliation = undefined;
    // 0 is neither valid nor asked: the ID's own check names it.
    try testing.expectError(error.IdInvalid, parseFor("[{\"character_id\": 0, \"corporation_id\": 1}]", &.{7}, &out));
}

test "affiliation: lists are comma-separated, with an empty field for none" {
    var text: [ids_text_size_max]u8 = undefined;
    try testing.expectEqualStrings("7", text[0..writeList(&text, &.{7})]);
    try testing.expectEqualStrings("1,,2147483647,", text[0..writeList(&text, &.{ 1, 0, id_max, 0 })]);
    var all: [ids_max]u32 = @splat(id_max);
    try testing.expectEqual(ids_text_size_max - 1, writeList(&text, &all));
    const items = [_]Affiliation{ .{ .character_id = 5, .corporation_id = 6, .faction_id = 9 }, .{ .character_id = 7, .corporation_id = 8, .alliance_id = 3 } };
    try testing.expectEqualStrings("5,7", text[0..writeColumn(&text, &items, "character_id")]);
    try testing.expectEqualStrings(",3", text[0..writeColumn(&text, &items, "alliance_id")]);
    try testing.expectEqualStrings("9,", text[0..writeColumn(&text, &items, "faction_id")]);
}

test "affiliation: the statements and the migration name what they keep" {
    try testing.expect(std.mem.find(u8, DueBatch.text, "LIMIT 1000") != null);
    try testing.expect(std.mem.find(u8, DueBatch.text, "ORDER BY affiliation_due_at, character_id") != null);
    try testing.expect(std.mem.find(u8, Store.text, "interval '3600 seconds'") != null);
    try testing.expect(std.mem.find(u8, Store.text, "INSERT INTO eve_names (id, due_at)") != null);
    try testing.expect(std.mem.find(u8, Store.text, "ARRAY[a.corporation_id, a.alliance_id]") != null);
    try testing.expect(std.mem.find(u8, Store.text, ") UPDATE characters AS c") != null);
    try testing.expect(std.mem.find(u8, Defer.text, "interval '86400 seconds'") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "affiliation_due_at timestamptz NOT NULL DEFAULT now()") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "CREATE INDEX characters_affiliation_due") != null);
}
