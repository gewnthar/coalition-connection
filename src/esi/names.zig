//! EVE's names for the IDs a pilot's characters' rows use (roadmap core 59): skills, ship
//! types, systems, stations, corporations and alliances, as ESI's POST /universe/names
//! answers them, and the table that keeps them (migration 17).
//!
//! ESI takes 1 to `names_ids_max` different IDs and answers a JSON array with one object
//! per ID: its `id`, `category` and `name`. One bad ID makes the whole answer a 404, which
//! the sweep (src/esi/id_sweep.zig) handles by halving. An answer naming an ID that wasn't
//! asked about, or one twice, is refused whole: nothing in it can be believed. An object
//! whose category this file doesn't know, or whose name is empty, longer than
//! `eve_name_size_max` bytes or holds a control character, is left out, so its ID waits as
//! a missing one does, without holding up the rest.
//!
//! The statements store an answer in one go. The driver has no array parameters, so the
//! IDs and categories go as comma-separated texts and the names as one text with the unit
//! separator (0x1f) between them, which no kept name holds; Postgres reads each back with
//! string_to_array.
//!
//! Limits (src/constants.zig):
//!   names_ids_max, names_due_s, names_retry_s, eve_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const route = @import("route.zig");
const json = @import("../sso/json.zig");
const query = @import("../pg/query.zig");

pub const ids_max = constants.names_ids_max;
pub const id_max = route.id_max;
pub const name_size_max = constants.eve_name_size_max;
/// Seconds after a name is read before it is read again.
pub const due_s = constants.names_due_s;
/// Seconds an ID ESI refused, or left out of its answer, waits to be asked again.
pub const retry_s = constants.names_retry_s;

/// The byte between names in the names' text.
pub const separator: u8 = 0x1f;

/// Digits in the largest ID, and its comma.
const id_text_max: u32 = 11;
/// The longest ID list text: every ID with a comma after it but the last.
pub const ids_text_size_max: u32 = ids_max * id_text_max;
/// The longest category list text.
pub const categories_text_size_max: u32 = ids_max * (category_text_max + 1);
/// The longest names text: every name at its longest, with a separator after each but the
/// last.
pub const names_text_size_max: u32 = ids_max * (name_size_max + 1);
/// Most members one answer object may hold, known or not.
const members_max: u32 = 16;

pub const Category = enum(u8) {
    alliance,
    character,
    constellation,
    corporation,
    inventory_type,
    region,
    solar_system,
    station,
    faction,
};

const category_text_max: u32 = len: {
    var longest: u32 = 0;
    for (std.enums.values(Category)) |category| longest = @max(longest, @tagName(category).len);
    break :len longest;
};

comptime {
    // Migration 17's SQL may never change once applied: these are what it spells.
    assert(id_max == 2_147_483_647 and name_size_max == 200);
    assert(std.mem.eql(u8, category_list, "'alliance', 'character', 'constellation', 'corporation', " ++
        "'inventory_type', 'region', 'solar_system', 'station', 'faction'"));
    assert(std.fmt.count("{d}", .{id_max}) + 1 == id_text_max);
    assert(retry_s < due_s);
    assert(ids_max <= route.ids_max);
    assert(name_size_max <= std.math.maxInt(u8));
}

pub const Name = struct {
    id: u32,
    category: Category,
    len: u8,
    bytes: [name_size_max]u8,

    pub fn slice(name: *const Name) []const u8 {
        assert(name.len >= 1 and name.len <= name_size_max);
        assert(name.id >= 1 and name.id <= id_max);
        return name.bytes[0..name.len];
    }
};

pub const ParseError = error{
    /// Not UTF-8, not a JSON array of objects, or a value of the wrong type.
    AnswerSyntax,
    /// An ID outside 1 to 2^31 - 1.
    IdInvalid,
    /// An ID that wasn't asked about.
    IdNotAsked,
    /// An ID answered twice.
    IdRepeated,
    /// An object without `id`, `category` or `name`, or with one member twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
};

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const spec_fields = [_][]const u8{ "id", "category", "name" };

/// Reads ESI's answer for `asked`, in ascending order with no repeats, into `out`, in the
/// answer's order, and returns how many are kept. `seen` is the caller's scratch, one flag
/// per asked ID, set for each ID kept. An ID asked about may be missing or left out;
/// nothing else is let through.
pub fn parse(body: []const u8, asked: []const u32, seen: []bool, out: []Name) ParseError!u32 {
    assert(asked.len >= 1 and asked.len <= ids_max);
    assert(seen.len == asked.len and out.len >= asked.len);
    for (asked[1..], asked[0 .. asked.len - 1]) |id, before| assert(id > before);
    @memset(seen, false);
    if (!std.unicode.utf8ValidateSlice(body) or body.len >= std.math.maxInt(u32)) return error.AnswerSyntax;
    var reader: json.Reader = .init(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    // Answered IDs, kept or left out, so a repeat of a left-out one is still caught; the
    // left-out ones' places in `asked`, to unmark at the end.
    var answered: u32 = 0;
    var left_out: [ids_max]u16 = undefined;
    var left_out_len: u32 = 0;
    var count: u32 = 0;
    // Each element names a different asked ID, so at most `asked.len` pass the checks.
    while (answered <= asked.len) : (answered += 1) {
        const more = reader.element(answered == 0) catch return error.AnswerSyntax;
        if (!more) break;
        // Read aside: an answer longer than `asked` is refused only once its ID is checked.
        var name: Name = undefined;
        const kept = try parseObject(&reader, &name);
        const at = std.sort.binarySearch(u32, asked, name.id, orderId) orelse return error.IdNotAsked;
        if (seen[at]) return error.IdRepeated;
        seen[at] = true;
        if (kept) {
            out[count] = name;
            count += 1;
        } else {
            left_out[left_out_len] = @intCast(at);
            left_out_len += 1;
        }
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    // Left-out IDs were marked to catch repeats; only kept ones stay marked.
    for (left_out[0..left_out_len]) |at| seen[at] = false;
    assert(count + left_out_len == answered and answered <= asked.len);
    return count;
}

fn orderId(key: u32, item: u32) std.math.Order {
    assert(item >= 1 and item <= id_max);
    return std.math.order(key, item);
}

const Field = enum(u8) { id, category, name };

/// Reads one object into `name`; false when it is to be left out (an unknown category, or
/// a name that can't be kept), with its ID still read.
fn parseObject(reader: *json.Reader, name: *Name) ParseError!bool {
    // `element` took the array's opening bracket at least.
    assert(reader.at > 0);
    reader.objectBegin() catch return error.AnswerSyntax;
    var have: [3]bool = @splat(false);
    var category: ?Category = null;
    var name_len: u32 = 0;
    var member_name: [16]u8 = undefined;
    var members: u32 = 0;
    while (true) : (members += 1) {
        const len = (reader.member(members == 0, &member_name) catch return error.AnswerSyntax) orelse break;
        if (members == members_max) return error.MembersTooMany;
        const field: ?Field = if (len <= member_name.len) std.meta.stringToEnum(Field, member_name[0..len]) else null;
        const known = field orelse {
            reader.skip() catch return error.AnswerSyntax;
            continue;
        };
        if (have[@backingInt(known)]) return error.FieldInvalid;
        have[@backingInt(known)] = true;
        switch (known) {
            .id => name.id = try readId(reader),
            .category => category = try readCategory(reader),
            .name => name_len = reader.string(&name.bytes) catch return error.AnswerSyntax,
        }
    }
    assert(members <= members_max);
    if (!have[0] or !have[1] or !have[2]) return error.FieldInvalid;
    if (category == null or name_len == 0 or name_len > name_size_max) return false;
    for (name.bytes[0..name_len]) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    name.category = category.?;
    name.len = @intCast(name_len);
    return true;
}

fn readId(reader: *json.Reader) ParseError!u32 {
    const start = reader.at;
    const value = reader.integer() catch return error.AnswerSyntax;
    // A number was taken: the reader moved past it.
    assert(reader.at > start);
    if (value < 1 or value > id_max) return error.IdInvalid;
    return @intCast(value);
}

/// A category this file knows, or null for one it doesn't.
fn readCategory(reader: *json.Reader) ParseError!?Category {
    var text: [category_text_max]u8 = undefined;
    const len = reader.string(&text) catch return error.AnswerSyntax;
    if (len > text.len) return null;
    assert(len <= category_text_max);
    return std.meta.stringToEnum(Category, text[0..len]);
}

/// Writes `values` as comma-separated decimals into `out` and returns the text's length.
pub fn writeIds(out: *[ids_text_size_max]u8, values: []const u32) u32 {
    assert(values.len >= 1 and values.len <= ids_max);
    var at: u32 = 0;
    for (values, 0..) |value, index| {
        assert(value >= 1 and value <= id_max);
        if (index > 0) {
            out[at] = ',';
            at += 1;
        }
        at += @intCast(std.fmt.printInt(out[at..], value, 10, .lower, .{}));
    }
    assert(at >= 2 * values.len - 1);
    return at;
}

/// Writes the answer's three columns: IDs and categories comma-separated, names with
/// `separator` between them. Returns the three lengths.
pub fn writeColumns(
    ids: *[ids_text_size_max]u8,
    categories: *[categories_text_size_max]u8,
    names: *[names_text_size_max]u8,
    items: []const Name,
) [3]u32 {
    assert(items.len >= 1 and items.len <= ids_max);
    var lengths: [3]u32 = @splat(0);
    for (items, 0..) |*item, index| {
        if (index > 0) {
            ids[lengths[0]] = ',';
            categories[lengths[1]] = ',';
            names[lengths[2]] = separator;
            for (&lengths) |*length| length.* += 1;
        }
        lengths[0] += @intCast(std.fmt.printInt(ids[lengths[0]..], item.id, 10, .lower, .{}));
        const category = @tagName(item.category);
        @memcpy(categories[lengths[1]..][0..category.len], category);
        lengths[1] += @intCast(category.len);
        const text = item.slice();
        assert(std.mem.findScalar(u8, text, separator) == null);
        @memcpy(names[lengths[2]..][0..text.len], text);
        lengths[2] += @intCast(text.len);
    }
    assert(lengths[2] >= 2 * items.len - 1);
    return lengths;
}

const category_list = list: {
    var text: []const u8 = "";
    for (std.enums.values(Category), 0..) |category, index| {
        text = text ++ (if (index == 0) "" else ", ") ++ "'" ++ @tagName(category) ++ "'";
    }
    break :list text;
};

/// Migration 17: one row per ID asked about. A name, its category and when it was read
/// come together; an ID ESI refused or left out has none until it is read, and keeps an
/// older one when it had it. `due_at` is when it is next asked about.
pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE eve_names (
    \\    id int8 PRIMARY KEY CHECK (id BETWEEN 1 AND {[id]d}),
    \\    category text CHECK (category IN ({[categories]s})),
    \\    name text CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    read_at timestamptz,
    \\    due_at timestamptz NOT NULL,
    \\    CHECK ((category IS NULL) = (name IS NULL) AND (name IS NULL) = (read_at IS NULL))
    \\);
    \\CREATE INDEX eve_names_due ON eve_names (due_at)
, .{ .id = id_max, .categories = category_list, .name = name_size_max });

/// The IDs the stored rows use: skills (known and queued), ship types, systems and
/// stations, and each character's corporation and alliance. A structure has no public name.
const used_ids = "SELECT skill_id AS id FROM character_skills UNION SELECT skill_id FROM character_queue " ++
    "UNION SELECT ship_type_id FROM character_state UNION SELECT system_id FROM character_state " ++
    "UNION SELECT station_id FROM character_state UNION SELECT corporation_id FROM characters " ++
    "UNION SELECT alliance_id FROM characters";

/// Inserts each ID `source` selects (one column, `id`) into eve_names, due at once, when
/// it isn't there. IDs go in ascending order, so two statements at once take the same
/// rows' locks in the same order and can't deadlock; nulls and IDs ESI can't name are left
/// out, and a row already there keeps its name and due time.
pub fn addDue(comptime source: []const u8) []const u8 {
    comptime assert(source.len > 0);
    comptime assert(std.mem.find(u8, source, "SELECT") != null);
    return std.fmt.comptimePrint(
        "INSERT INTO eve_names (id, due_at) SELECT DISTINCT d.id, now() FROM ({s}) AS d(id) " ++
            "WHERE d.id BETWEEN 1 AND {d} ORDER BY d.id ON CONFLICT (id) DO NOTHING",
        .{ source, id_max },
    );
}

/// Migration 18: the sweep reads only eve_names, through an index that matches its order,
/// and every ID a stored row uses that eve_names lacks is added, due at once. From here on
/// the statements that store an ID add it themselves.
pub const due_index_sql = "DROP INDEX eve_names_due;\n" ++
    "CREATE INDEX eve_names_due ON eve_names (due_at, id);\n" ++ addDue(used_ids);

/// Up to `ids_max` IDs that are due, longest due first: an index range, never a scan of
/// the rows that use IDs.
pub const DueBatch = query.Statement(
    std.fmt.comptimePrint(
        "SELECT id FROM eve_names WHERE due_at <= now() ORDER BY due_at, id LIMIT {d}",
        .{ids_max},
    ),
    &.{},
    &.{.int8},
);

/// One answer, stored: $1 the IDs, $2 their categories, $3 their names, in the same order.
/// Each is read again `due_s` on.
pub const Store = query.Statement(
    std.fmt.comptimePrint(
        "INSERT INTO eve_names (id, category, name, read_at, due_at) " ++
            "SELECT a.id, a.category, a.name, now(), now() + interval '{d} seconds' " ++
            "FROM unnest(string_to_array($1, ',')::int8[], string_to_array($2, ','), string_to_array($3, chr({d}))) " ++
            "AS a(id, category, name) ON CONFLICT (id) DO UPDATE SET category = EXCLUDED.category, " ++
            "name = EXCLUDED.name, read_at = EXCLUDED.read_at, due_at = EXCLUDED.due_at",
        .{ due_s, separator },
    ),
    &.{ .text, .text, .text },
    &.{},
);

/// IDs ESI refused, or left out of a good answer: they keep any name stored, and are
/// asked about again in `retry_s`. $1 is their list.
pub const Defer = query.Statement(
    std.fmt.comptimePrint(
        "INSERT INTO eve_names (id, due_at) SELECT unnest(string_to_array($1, ',')::int8[]), " ++
            "now() + interval '{d} seconds' ON CONFLICT (id) DO UPDATE SET due_at = EXCLUDED.due_at",
        .{retry_s},
    ),
    &.{.text},
    &.{},
);

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn repeated(comptime unit: []const u8, comptime count: u32) []const u8 {
    comptime var text: []const u8 = "";
    inline for (0..count) |_| text = text ++ unit;
    return text;
}

fn parseFor(body: []const u8, asked: []const u32, out: []Name) ParseError!u32 {
    var seen: [8]bool = undefined;
    return parse(body, asked, seen[0..asked.len], out);
}

test "names: an answer reads each ID's category and name" {
    var out: [3]Name = undefined;
    const body =
        \\[{"category": "solar_system", "id": 30000142, "name": "Jita"},
        \\ {"id": 3300, "name": "Gunnery", "category": "inventory_type", "extra": [1, {"a": null}]}]
    ;
    var seen: [3]bool = undefined;
    try testing.expectEqual(@as(u32, 2), try parse(body, &.{ 3300, 30000142, 30000143 }, &seen, &out));
    try testing.expectEqualStrings("Jita", out[0].slice());
    try testing.expectEqual(Category.solar_system, out[0].category);
    try testing.expectEqualStrings("Gunnery", out[1].slice());
    try testing.expectEqual(Category.inventory_type, out[1].category);
    try testing.expectEqualSlices(bool, &.{ true, true, false }, &seen);
    try testing.expectEqual(@as(u32, 0), try parseFor("[]", &.{1}, &out));
}

test "names: an unknown category or a name that can't be kept leaves only that ID out" {
    var out: [4]Name = undefined;
    var seen: [4]bool = undefined;
    const body =
        \\[{"category": "planet", "id": 1, "name": "x"}, {"category": "region", "id": 2, "name": ""},
        \\ {"category": "region", "id": 3, "name": "a\u001fb"}, {"category": "region", "id": 4, "name": "The Forge"}]
    ;
    try testing.expectEqual(@as(u32, 1), try parse(body, &.{ 1, 2, 3, 4 }, &seen, &out));
    try testing.expectEqualStrings("The Forge", out[0].slice());
    try testing.expectEqualSlices(bool, &.{ false, false, false, true }, &seen);
    const long = "[{\"category\": \"region\", \"id\": 5, \"name\": \"" ++ comptime repeated("n", name_size_max + 1) ++ "\"}]";
    try testing.expectEqual(@as(u32, 0), try parseFor(long, &.{5}, &out));
    const longest = "[{\"category\": \"region\", \"id\": 5, \"name\": \"" ++ comptime repeated("n", name_size_max) ++ "\"}]";
    try testing.expectEqual(@as(u32, 1), try parseFor(longest, &.{5}, &out));
}

test "names: an ID not asked about, or twice, refuses the whole answer" {
    var out: [2]Name = undefined;
    const one = "{\"category\": \"station\", \"id\": 5, \"name\": \"a\"}";
    const left_out = "{\"category\": \"planet\", \"id\": 5, \"name\": \"a\"}";
    try testing.expectError(error.IdNotAsked, parseFor("[" ++ one ++ "]", &.{ 4, 6 }, &out));
    try testing.expectError(error.IdRepeated, parseFor("[" ++ one ++ "," ++ one ++ "]", &.{ 5, 6 }, &out));
    // Every asked ID kept, then one more: refused, with `out` exactly as long as `asked`.
    try testing.expectError(error.IdRepeated, parseFor("[" ++ one ++ "," ++ one ++ "]", &.{5}, out[0..1]));
    // A repeat is caught when the first copy was left out, too.
    try testing.expectError(error.IdRepeated, parseFor("[" ++ left_out ++ "," ++ one ++ "]", &.{ 5, 6 }, &out));
    try testing.expectError(error.IdRepeated, parseFor("[" ++ one ++ "," ++ left_out ++ "]", &.{ 5, 6 }, &out));
}

test "names: bad shapes and IDs are named" {
    var out: [2]Name = undefined;
    try testing.expectError(error.AnswerSyntax, parseFor("{}", &.{1}, &out));
    try testing.expectError(error.AnswerSyntax, parseFor("[{\"id\": \"1\"}]", &.{1}, &out));
    try testing.expectError(error.AnswerSyntax, parseFor("[\xff]", &.{1}, &out));
    try testing.expectError(error.IdInvalid, parseFor("[{\"id\": 0, \"category\": \"region\", \"name\": \"a\"}]", &.{1}, &out));
    try testing.expectError(error.IdInvalid, parseFor("[{\"id\": 2147483648, \"category\": \"region\", \"name\": \"a\"}]", &.{1}, &out));
    try testing.expectError(error.FieldInvalid, parseFor("[{\"id\": 1, \"category\": \"region\"}]", &.{1}, &out));
    try testing.expectError(error.FieldInvalid, parseFor("[{\"id\": 1, \"id\": 1, \"category\": \"region\", \"name\": \"a\"}]", &.{1}, &out));
    const many = "[{" ++ comptime repeated("\"x\": 0, ", members_max) ++ "\"id\": 1}]";
    try testing.expectError(error.MembersTooMany, parseFor(many, &.{1}, &out));
}

test "names: the columns are written in the answer's order" {
    var items: [2]Name = undefined;
    items[0] = .{ .id = 30000142, .category = .solar_system, .len = 4, .bytes = undefined };
    @memcpy(items[0].bytes[0..4], "Jita");
    items[1] = .{ .id = 98000001, .category = .corporation, .len = 6, .bytes = undefined };
    @memcpy(items[1].bytes[0..6], "A, \"B\"");
    const static = struct {
        var ids: [ids_text_size_max]u8 = undefined;
        var categories: [categories_text_size_max]u8 = undefined;
        var names: [names_text_size_max]u8 = undefined;
    };
    const lengths = writeColumns(&static.ids, &static.categories, &static.names, &items);
    try testing.expectEqualStrings("30000142,98000001", static.ids[0..lengths[0]]);
    try testing.expectEqualStrings("solar_system,corporation", static.categories[0..lengths[1]]);
    try testing.expectEqualStrings("Jita\x1fA, \"B\"", static.names[0..lengths[2]]);
    try testing.expectEqual(@as(u32, 5), writeIds(&static.ids, &.{ 7, 123 }));
    try testing.expectEqualStrings("7,123", static.ids[0..5]);
}

test "names: the sweep reads only due eve_names rows and keeps a name a refusal finds" {
    try testing.expect(std.mem.find(u8, DueBatch.text, "FROM eve_names WHERE due_at <= now() ORDER BY due_at, id LIMIT 1000") != null);
    try testing.expect(std.mem.find(u8, DueBatch.text, "character") == null);
    try testing.expect(std.mem.find(u8, due_index_sql, "structure") == null);
    try testing.expect(std.mem.find(u8, due_index_sql, "eve_names (due_at, id)") != null);
    try testing.expect(std.mem.find(u8, Defer.text, "SET name") == null);
    try testing.expect(std.mem.find(u8, Store.text, "chr(31)") != null);
}

test "names: an ID stored goes into eve_names in ID order, due at once, and keeps a name there" {
    const text = comptime addDue("SELECT $4::int8");
    try testing.expect(std.mem.find(u8, text, "SELECT DISTINCT d.id, now() FROM (SELECT $4::int8) AS d(id)") != null);
    try testing.expect(std.mem.find(u8, text, "BETWEEN 1 AND 2147483647 ORDER BY d.id ON CONFLICT (id) DO NOTHING") != null);
    try testing.expect(std.mem.find(u8, text, "DO UPDATE") == null);
    try testing.expect(std.mem.find(u8, due_index_sql, addDue(used_ids)) != null);
}
