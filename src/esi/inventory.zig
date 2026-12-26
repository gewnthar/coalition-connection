//! Inventory (roadmap core 71): what ESI says a character owns, page by page, and the
//! names its pilot gave ships and containers, read into fixed arrays.
//!
//! Job:
//!   Read one page of GET /characters/{id}/assets or /blueprints, an array of at most
//!   `page_rows_max` objects, and the answer of POST /characters/{id}/assets/names, an
//!   array of `{item_id, name}`. ESI is outside data, so every value is checked with a
//!   named error and nothing here asserts on it.
//!
//!   An asset or blueprint must have every field this file keeps: a bad one refuses the
//!   page, and with it the read. A name is the pilot's own text: one that isn't UTF-8, holds
//!   a control byte, is empty or is longer than `name_size_max` bytes is left out, so its
//!   item goes unnamed without holding up the rest. A names answer naming an item that
//!   wasn't asked about, or one twice, is refused whole.
//!
//!   A blueprint with runs -1 is an original; any other is a copy with that many runs left.
//!
//!   And the answer of GET /universe/structures/{id}, of which only the name and the
//!   solar system are kept: both must be there, the system an ID in the solar systems'
//!   range and the name one `nameKept` keeps, or the answer is refused.
//!
//! Inputs:
//!   ESI's answer bodies (untrusted); the item IDs a names request asked about.
//!
//! Outputs:
//!   Parsed rows, or one of `ParseError`.
//!
//! Limits (src/constants.zig):
//!   inventory_page_rows_max, inventory_flag_size_max, inventory_name_size_max,
//!   inventory_names_ids_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const json = @import("../sso/json.zig");
const route = @import("route.zig");

pub const page_rows_max = constants.inventory_page_rows_max;
pub const flag_size_max = constants.inventory_flag_size_max;
pub const name_size_max = constants.inventory_name_size_max;
pub const names_ids_max = constants.inventory_names_ids_max;
pub const id_max = route.id_max;
pub const item_id_max = route.item_id_max;
/// Highest efficiency kept. Reason: EVE's are 0 to 10 and 0 to 20; room for a change.
pub const efficiency_max: u8 = 100;
/// Runs of an original blueprint.
pub const runs_original: i32 = -1;

/// Members one object may have, known or not. Reason: ESI's objects here have at most eight.
const members_max: u32 = 32;

comptime {
    assert(flag_size_max <= std.math.maxInt(u8));
    assert(name_size_max <= std.math.maxInt(u8));
    assert(names_ids_max <= route.items_max);
}

pub const ParseError = error{
    /// Not UTF-8, not JSON of the expected shape, or a value of the wrong type.
    AnswerSyntax,
    /// A required member missing, or a member given twice.
    FieldInvalid,
    /// An object with more than `members_max` members.
    MembersTooMany,
    /// An item, type or location ID outside its range.
    IdInvalid,
    /// A quantity, runs or efficiency outside its range.
    NumberInvalid,
    /// A location flag empty, longer than `flag_size_max`, or not letters, digits and _.
    FlagInvalid,
    /// More rows than `page_rows_max`, or more names than were asked about.
    TooMany,
    /// A names answer naming an item twice, or one that wasn't asked about.
    Repeated,
    /// A structure's name that `nameKept` wouldn't keep.
    NameInvalid,
};

/// Solar systems' IDs: known space, wormholes and the rest, as src/esi/inventory_store.zig
/// tells a system by them.
pub const system_id_min: u32 = 30_000_000;
pub const system_id_max: u32 = 32_999_999;

/// A location flag such as Hangar or Cargo, as ESI writes it.
pub const Flag = struct {
    len: u8 = 0,
    bytes: [flag_size_max]u8 = undefined,

    pub fn slice(flag: *const Flag) []const u8 {
        assert(flag.len >= 1);
        assert(flag.len <= flag_size_max);
        return flag.bytes[0..flag.len];
    }
};

pub const Item = struct {
    item_id: u64,
    location_id: u64,
    type_id: u32,
    quantity: i32,
    /// A single unpacked item: only these can hold others or carry a name.
    singleton: bool,
    flag: Flag,
};

pub const Blueprint = struct {
    item_id: u64,
    location_id: u64,
    type_id: u32,
    /// -1 for an original; a copy's runs left otherwise.
    runs: i32,
    material_efficiency: u8,
    time_efficiency: u8,
    flag: Flag,
};

pub const Name = struct {
    item_id: u64,
    len: u8,
    bytes: [name_size_max]u8,

    pub fn slice(name: *const Name) []const u8 {
        assert(name.len >= 1);
        assert(name.len <= name_size_max);
        return name.bytes[0..name.len];
    }
};

fn begin(body: []const u8) ParseError!json.Reader {
    if (body.len >= std.math.maxInt(u32) or !std.unicode.utf8ValidateSlice(body)) return error.AnswerSyntax;
    const reader: json.Reader = .init(body);
    assert(reader.at == 0);
    assert(reader.text.len == body.len);
    return reader;
}

/// The next member's field, `.unknown` (its value skipped) for one `Field` doesn't name,
/// or null at the object's end.
fn nextMember(comptime Field: type, reader: *json.Reader, members: u32) ParseError!?Field {
    assert(members <= members_max);
    assert(reader.at > 0);
    var name: [32]u8 = undefined;
    const len = (reader.member(members == 0, &name) catch return error.AnswerSyntax) orelse return null;
    if (members == members_max) return error.MembersTooMany;
    const field: ?Field = if (len <= name.len) std.meta.stringToEnum(Field, name[0..len]) else null;
    if (field) |known| if (known != .unknown) return known;
    reader.skip() catch return error.AnswerSyntax;
    return .unknown;
}

fn mark(seen: *u32, bit: u5) ParseError!void {
    assert(seen.* < @as(u32, 1) << 8);
    assert(bit < 8);
    const flag = @as(u32, 1) << bit;
    if (seen.* & flag != 0) return error.FieldInvalid;
    seen.* |= flag;
}

fn readInt(reader: *json.Reader, min: i64, max: i64, invalid: ParseError) ParseError!i64 {
    assert(min <= max);
    const start = reader.at;
    const value = reader.integer() catch return error.AnswerSyntax;
    assert(reader.at > start);
    if (value < min or value > max) return invalid;
    return value;
}

fn readItemId(reader: *json.Reader) ParseError!u64 {
    const value = try readInt(reader, 1, item_id_max, error.IdInvalid);
    assert(value >= 1);
    assert(value <= item_id_max);
    return @intCast(value);
}

fn readTypeId(reader: *json.Reader) ParseError!u32 {
    const value = try readInt(reader, 1, id_max, error.IdInvalid);
    assert(value >= 1);
    assert(value <= id_max);
    return @intCast(value);
}

fn readFlag(reader: *json.Reader, out: *Flag) ParseError!void {
    assert(out.bytes.len == flag_size_max);
    if (!reader.atString()) return error.AnswerSyntax;
    const len = reader.string(&out.bytes) catch return error.AnswerSyntax;
    if (len == 0 or len > flag_size_max) return error.FlagInvalid;
    for (out.bytes[0..len]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return error.FlagInvalid;
    }
    out.len = @intCast(len);
    assert(out.len >= 1);
}

/// Reads the array of a page into `out`, each row by `parseRow`; returns how many.
fn parsePage(comptime Row: type, comptime parseRow: fn (*json.Reader, *Row) ParseError!void, body: []const u8, out: *[page_rows_max]Row) ParseError!u32 {
    var reader = try begin(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var count: u32 = 0;
    while (count <= page_rows_max) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == page_rows_max) return error.TooMany;
        try parseRow(&reader, &out[count]);
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    assert(count <= page_rows_max);
    assert(count == 0 or out[count - 1].item_id >= 1);
    return count;
}

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const assets_spec_fields = [_][]const u8{ "item_id", "location_id", "type_id", "quantity", "is_singleton", "location_flag" };

/// Reads one page of a character's assets into `out`; returns how many rows.
pub fn parseAssets(body: []const u8, out: *[page_rows_max]Item) ParseError!u32 {
    return parsePage(Item, parseItem, body, out);
}

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const blueprints_spec_fields = [_][]const u8{ "item_id", "location_id", "type_id", "runs", "material_efficiency", "time_efficiency", "location_flag" };

/// Reads one page of a character's blueprints into `out`; returns how many rows.
pub fn parseBlueprints(body: []const u8, out: *[page_rows_max]Blueprint) ParseError!u32 {
    return parsePage(Blueprint, parseBlueprint, body, out);
}

fn parseItem(reader: *json.Reader, out: *Item) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { item_id, location_id, type_id, quantity, is_singleton, location_flag, unknown };
    out.* = .{ .item_id = 0, .location_id = 0, .type_id = 0, .quantity = 0, .singleton = false, .flag = .{} };
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .item_id => {
                try mark(&seen, 0);
                out.item_id = try readItemId(reader);
            },
            .location_id => {
                try mark(&seen, 1);
                out.location_id = try readItemId(reader);
            },
            .type_id => {
                try mark(&seen, 2);
                out.type_id = try readTypeId(reader);
            },
            .quantity => {
                try mark(&seen, 3);
                out.quantity = @intCast(try readInt(reader, std.math.minInt(i32), std.math.maxInt(i32), error.NumberInvalid));
            },
            .is_singleton => {
                try mark(&seen, 4);
                out.singleton = reader.boolean() catch return error.AnswerSyntax;
            },
            .location_flag => {
                try mark(&seen, 5);
                try readFlag(reader, &out.flag);
            },
            .unknown => {},
        }
    }
    if (seen != 0b11_1111) return error.FieldInvalid;
    assert(out.item_id >= 1 and out.type_id >= 1);
    assert(out.flag.len >= 1 and out.flag.len <= flag_size_max);
}

fn parseBlueprint(reader: *json.Reader, out: *Blueprint) ParseError!void {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { item_id, location_id, type_id, runs, material_efficiency, time_efficiency, location_flag, unknown };
    out.* = .{ .item_id = 0, .location_id = 0, .type_id = 0, .runs = 0, .material_efficiency = 0, .time_efficiency = 0, .flag = .{} };
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .item_id => {
                try mark(&seen, 0);
                out.item_id = try readItemId(reader);
            },
            .location_id => {
                try mark(&seen, 1);
                out.location_id = try readItemId(reader);
            },
            .type_id => {
                try mark(&seen, 2);
                out.type_id = try readTypeId(reader);
            },
            .runs => {
                try mark(&seen, 3);
                out.runs = @intCast(try readInt(reader, runs_original, std.math.maxInt(i32), error.NumberInvalid));
            },
            .material_efficiency => {
                try mark(&seen, 4);
                out.material_efficiency = @intCast(try readInt(reader, 0, efficiency_max, error.NumberInvalid));
            },
            .time_efficiency => {
                try mark(&seen, 5);
                out.time_efficiency = @intCast(try readInt(reader, 0, efficiency_max, error.NumberInvalid));
            },
            .location_flag => {
                try mark(&seen, 6);
                try readFlag(reader, &out.flag);
            },
            .unknown => {},
        }
    }
    if (seen != 0b111_1111) return error.FieldInvalid;
    assert(out.item_id >= 1 and out.type_id >= 1);
    assert(out.flag.len >= 1 and out.flag.len <= flag_size_max);
}

/// Whether a pilot's name is kept: UTF-8 of 1 to `name_size_max` bytes with no control
/// byte, so it can't break the names' text (src/esi/names.zig's separator is one).
pub fn nameKept(text: []const u8) bool {
    if (text.len == 0 or text.len > name_size_max) return false;
    if (!std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7f) return false;
    }
    assert(text.len <= name_size_max);
    assert(std.mem.findScalar(u8, text, @import("names.zig").separator) == null);
    return true;
}

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const names_spec_fields = [_][]const u8{ "item_id", "name" };

/// Reads a names answer for `asked` (ascending, each once) into `out`; returns how many
/// names are kept.
pub fn parseNames(body: []const u8, asked: []const u64, out: *[names_ids_max]Name) ParseError!u32 {
    assert(asked.len >= 1 and asked.len <= names_ids_max);
    assert(std.sort.isSorted(u64, asked, {}, std.sort.asc(u64)));
    var reader = try begin(body);
    reader.arrayBegin() catch return error.AnswerSyntax;
    var named: std.StaticBitSet(names_ids_max) = .empty;
    var kept: u32 = 0;
    var count: u32 = 0;
    while (count <= asked.len) : (count += 1) {
        const more = reader.element(count == 0) catch return error.AnswerSyntax;
        if (!more) break;
        if (count == asked.len) return error.TooMany;
        const name = &out[kept];
        const keep = try parseName(&reader, name);
        const at = std.sort.binarySearch(u64, asked, name.item_id, orderU64) orelse return error.Repeated;
        if (named.isSet(at)) return error.Repeated;
        named.set(at);
        kept += @intFromBool(keep);
    } else unreachable;
    reader.end() catch return error.AnswerSyntax;
    assert(kept <= count and count <= asked.len);
    return kept;
}

fn orderU64(key: u64, item: u64) std.math.Order {
    return std.math.order(key, item);
}

/// Reads one `{item_id, name}`; false when the name isn't kept.
fn parseName(reader: *json.Reader, out: *Name) ParseError!bool {
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { item_id, name, unknown };
    out.item_id = 0;
    out.len = 0;
    var keep = false;
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, reader, members)) |field| : (members += 1) {
        switch (field) {
            .item_id => {
                try mark(&seen, 0);
                out.item_id = try readItemId(reader);
            },
            .name => {
                try mark(&seen, 1);
                if (!reader.atString()) return error.AnswerSyntax;
                const len = reader.string(&out.bytes) catch return error.AnswerSyntax;
                keep = len <= name_size_max and nameKept(out.bytes[0..len]);
                if (keep) out.len = @intCast(len);
            },
            .unknown => {},
        }
    }
    if (seen != 0b11) return error.FieldInvalid;
    assert(out.item_id >= 1);
    assert(!keep or out.len >= 1);
    return keep;
}

/// A player structure's name and solar system, as ESI gives them to a character that may
/// dock there.
pub const Structure = struct {
    system_id: u32 = 0,
    len: u8 = 0,
    bytes: [name_size_max]u8 = undefined,

    pub fn slice(structure: *const Structure) []const u8 {
        assert(structure.len >= 1);
        assert(structure.len <= name_size_max);
        return structure.bytes[0..structure.len];
    }
};

/// The fields this parser requires, for tools/esi_spec_check.zig: a dot goes into an
/// object's field, and an array is looked into for its elements.
pub const structure_spec_fields = [_][]const u8{ "name", "solar_system_id" };

/// Reads the answer of GET /universe/structures/{id} into `out`.
pub fn parseStructure(body: []const u8, out: *Structure) ParseError!void {
    var reader = try begin(body);
    reader.objectBegin() catch return error.AnswerSyntax;
    const Field = enum { name, solar_system_id, unknown };
    out.system_id = 0;
    out.len = 0;
    var seen: u32 = 0;
    var members: u32 = 0;
    while (try nextMember(Field, &reader, members)) |field| : (members += 1) {
        switch (field) {
            .name => {
                try mark(&seen, 0);
                if (!reader.atString()) return error.AnswerSyntax;
                // The full length comes back even past the buffer: too long is refused below.
                const len = reader.string(&out.bytes) catch return error.AnswerSyntax;
                if (len > name_size_max or !nameKept(out.bytes[0..len])) return error.NameInvalid;
                out.len = @intCast(len);
            },
            .solar_system_id => {
                try mark(&seen, 1);
                out.system_id = @intCast(try readInt(&reader, system_id_min, system_id_max, error.IdInvalid));
            },
            .unknown => {},
        }
    }
    reader.end() catch return error.AnswerSyntax;
    if (seen != 0b11) return error.FieldInvalid;
    assert(out.len >= 1 and out.len <= name_size_max);
    assert(out.system_id >= system_id_min and out.system_id <= system_id_max);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "inventory: a page of assets keeps every field, unknown members skipped" {
    var out: [page_rows_max]Item = undefined;
    const body =
        \\[{"is_singleton":true,"item_id":1000000016835,"location_flag":"Hangar","location_id":60003760,
        \\"location_type":"station","quantity":1,"type_id":587},
        \\{"is_blueprint_copy":true,"is_singleton":false,"item_id":9223372036854775807,"location_flag":"Cargo",
        \\"location_id":1000000016835,"location_type":"item","quantity":-2,"type_id":2147483647}]
    ;
    try testing.expectEqual(@as(u32, 2), try parseAssets(body, &out));
    try testing.expectEqual(@as(u64, 1000000016835), out[0].item_id);
    try testing.expectEqual(@as(u64, 60003760), out[0].location_id);
    try testing.expectEqual(@as(u32, 587), out[0].type_id);
    try testing.expect(out[0].singleton and !out[1].singleton);
    try testing.expectEqualStrings("Hangar", out[0].flag.slice());
    try testing.expectEqualStrings("Cargo", out[1].flag.slice());
    try testing.expectEqual(item_id_max, out[1].item_id);
    try testing.expectEqual(@as(i32, -2), out[1].quantity);
    try testing.expectEqual(@as(u32, 0), try parseAssets("[]", &out));
}

test "inventory: a bad asset refuses the page, each by its own error" {
    var out: [page_rows_max]Item = undefined;
    const row = "\"is_singleton\":true,\"location_id\":1,\"quantity\":1,\"type_id\":1";
    try testing.expectError(error.FieldInvalid, parseAssets("[{\"item_id\":1," ++ row ++ "}]", &out));
    try testing.expectError(error.FieldInvalid, parseAssets("[{\"item_id\":1,\"item_id\":1,\"location_flag\":\"A\"," ++ row ++ "}]", &out));
    try testing.expectError(error.IdInvalid, parseAssets("[{\"item_id\":0,\"location_flag\":\"A\"," ++ row ++ "}]", &out));
    try testing.expectError(error.FlagInvalid, parseAssets("[{\"item_id\":1,\"location_flag\":\"\"," ++ row ++ "}]", &out));
    try testing.expectError(error.FlagInvalid, parseAssets("[{\"item_id\":1,\"location_flag\":\"A B\"," ++ row ++ "}]", &out));
    try testing.expectError(error.FlagInvalid, parseAssets("[{\"item_id\":1,\"location_flag\":\"" ++ &@as([flag_size_max + 1]u8, @splat('A')) ++ "\"," ++ row ++ "}]", &out));
    try testing.expectError(error.NumberInvalid, parseAssets("[{\"item_id\":1,\"location_flag\":\"A\",\"is_singleton\":true,\"location_id\":1,\"quantity\":2147483648,\"type_id\":1}]", &out));
    try testing.expectError(error.IdInvalid, parseAssets("[{\"item_id\":1,\"location_flag\":\"A\",\"is_singleton\":true,\"location_id\":1,\"quantity\":1,\"type_id\":2147483648}]", &out));
    try testing.expectError(error.AnswerSyntax, parseAssets("[{\"item_id\":1,\"location_flag\":\"A\",\"is_singleton\":1,\"location_id\":1,\"quantity\":1,\"type_id\":1}]", &out));
    try testing.expectError(error.AnswerSyntax, parseAssets("{}", &out));
    try testing.expectError(error.AnswerSyntax, parseAssets("[\xff]", &out));
}

test "inventory: a page past its rows is refused, a full one is not" {
    const static = struct {
        var out: [page_rows_max]Item = undefined;
        var body: [(page_rows_max + 1) * 120]u8 = undefined;
    };
    const row = "{\"item_id\":1,\"location_flag\":\"Hangar\",\"is_singleton\":true,\"location_id\":1,\"quantity\":1,\"type_id\":1}";
    var writer: std.Io.Writer = .fixed(&static.body);
    try writer.writeByte('[');
    for (0..page_rows_max) |index| try writer.print("{s}{s}", .{ if (index == 0) "" else ",", row });
    try writer.writeByte(']');
    try testing.expectEqual(page_rows_max, try parseAssets(writer.buffered(), &static.out));
    writer.end -= 1;
    try writer.print(",{s}]", .{row});
    try testing.expectError(error.TooMany, parseAssets(writer.buffered(), &static.out));
}

test "inventory: blueprints tell an original from a copy" {
    var out: [page_rows_max]Blueprint = undefined;
    const body =
        \\[{"item_id":1,"location_flag":"Hangar","location_id":60003760,"material_efficiency":10,
        \\"quantity":-1,"runs":-1,"time_efficiency":20,"type_id":691},
        \\{"item_id":2,"location_flag":"Hangar","location_id":60003760,"material_efficiency":0,
        \\"quantity":-2,"runs":300,"time_efficiency":0,"type_id":691}]
    ;
    try testing.expectEqual(@as(u32, 2), try parseBlueprints(body, &out));
    try testing.expectEqual(runs_original, out[0].runs);
    try testing.expectEqual(@as(i32, 300), out[1].runs);
    try testing.expectEqual(@as(u8, 10), out[0].material_efficiency);
    try testing.expectEqual(@as(u8, 20), out[0].time_efficiency);
    const row = "\"item_id\":1,\"location_flag\":\"Hangar\",\"location_id\":1,\"type_id\":1";
    try testing.expectError(error.NumberInvalid, parseBlueprints("[{" ++ row ++ ",\"runs\":-2,\"material_efficiency\":0,\"time_efficiency\":0}]", &out));
    try testing.expectError(error.NumberInvalid, parseBlueprints("[{" ++ row ++ ",\"runs\":1,\"material_efficiency\":101,\"time_efficiency\":0}]", &out));
    try testing.expectError(error.NumberInvalid, parseBlueprints("[{" ++ row ++ ",\"runs\":1,\"material_efficiency\":0,\"time_efficiency\":-1}]", &out));
    try testing.expectError(error.FieldInvalid, parseBlueprints("[{" ++ row ++ ",\"runs\":1,\"material_efficiency\":0}]", &out));
}

test "inventory: names keep the pilot's own text, and leave out what can't be kept" {
    var out: [names_ids_max]Name = undefined;
    const asked = [_]u64{ 5, 7, 1_000_000_000_001, 1_000_000_000_002 };
    const body = "[{\"item_id\":7,\"name\":\"Кораб ✓\"},{\"item_id\":5,\"name\":\"\"},{\"item_id\":1000000000001,\"name\":\"a\\u0001b\"}," ++
        "{\"item_id\":1000000000002,\"name\":\"" ++ &@as([name_size_max + 1]u8, @splat('x')) ++ "\"}]";
    try testing.expectEqual(@as(u32, 1), try parseNames(body, &asked, &out));
    try testing.expectEqual(@as(u64, 7), out[0].item_id);
    try testing.expectEqualStrings("Кораб ✓", out[0].slice());
    try testing.expectEqual(@as(u32, 1), try parseNames("[{\"name\":\"" ++ &@as([name_size_max]u8, @splat('x')) ++ "\",\"item_id\":5}]", &asked, &out));
    try testing.expectEqual(@as(u8, name_size_max), out[0].len);
    try testing.expectEqual(@as(u32, 0), try parseNames("[]", &asked, &out));
}

test "inventory: a names answer naming an item not asked about, or twice, is refused" {
    var out: [names_ids_max]Name = undefined;
    const asked = [_]u64{ 5, 7 };
    try testing.expectError(error.Repeated, parseNames("[{\"item_id\":6,\"name\":\"a\"}]", &asked, &out));
    try testing.expectError(error.Repeated, parseNames("[{\"item_id\":5,\"name\":\"a\"},{\"item_id\":5,\"name\":\"b\"}]", &asked, &out));
    // A repeat is refused even when the first wasn't kept.
    try testing.expectError(error.Repeated, parseNames("[{\"item_id\":5,\"name\":\"\"},{\"item_id\":5,\"name\":\"b\"}]", &asked, &out));
    try testing.expectError(error.TooMany, parseNames("[{\"item_id\":5,\"name\":\"a\"},{\"item_id\":7,\"name\":\"b\"},{\"item_id\":7,\"name\":\"c\"}]", &asked, &out));
    try testing.expectError(error.FieldInvalid, parseNames("[{\"item_id\":5}]", &asked, &out));
    try testing.expectError(error.AnswerSyntax, parseNames("[{\"item_id\":5,\"name\":5}]", &asked, &out));
}

test "inventory: a kept name holds no control byte and is UTF-8" {
    try testing.expect(nameKept("Hold 1"));
    try testing.expect(!nameKept(""));
    try testing.expect(!nameKept("a\x1fb"));
    try testing.expect(!nameKept("a\x7f"));
    try testing.expect(!nameKept("\xc3"));
    try testing.expect(nameKept(&@as([name_size_max]u8, @splat('x'))));
    try testing.expect(!nameKept(&@as([name_size_max + 1]u8, @splat('x'))));
}

test "inventory: a structure keeps its name and system, unknown members skipped" {
    var out: Structure = .{};
    try parseStructure("{\"name\":\"J-GAMP - Fort ✓\",\"owner_id\":98000001,\"position\":{\"x\":1.5,\"y\":-2,\"z\":3e10}," ++
        "\"solar_system_id\":30004759,\"type_id\":35834}", &out);
    try testing.expectEqualStrings("J-GAMP - Fort ✓", out.slice());
    try testing.expectEqual(@as(u32, 30004759), out.system_id);
    try parseStructure("{\"solar_system_id\":32999999,\"name\":\"" ++ &@as([name_size_max]u8, @splat('x')) ++ "\"}", &out);
    try testing.expectEqual(@as(u8, name_size_max), out.len);
    try testing.expectEqual(system_id_max, out.system_id);
}

test "inventory: a bad structure answer is refused by name" {
    var out: Structure = .{};
    try testing.expectError(error.FieldInvalid, parseStructure("{\"name\":\"a\"}", &out));
    try testing.expectError(error.FieldInvalid, parseStructure("{\"solar_system_id\":30000142}", &out));
    try testing.expectError(error.FieldInvalid, parseStructure("{\"name\":\"a\",\"name\":\"b\",\"solar_system_id\":30000142}", &out));
    try testing.expectError(error.IdInvalid, parseStructure("{\"name\":\"a\",\"solar_system_id\":29999999}", &out));
    try testing.expectError(error.IdInvalid, parseStructure("{\"name\":\"a\",\"solar_system_id\":33000000}", &out));
    try testing.expectError(error.NameInvalid, parseStructure("{\"name\":\"\",\"solar_system_id\":30000142}", &out));
    try testing.expectError(error.NameInvalid, parseStructure("{\"name\":\"a\\u0001\",\"solar_system_id\":30000142}", &out));
    try testing.expectError(error.NameInvalid, parseStructure("{\"name\":\"" ++ &@as([name_size_max + 1]u8, @splat('x')) ++ "\",\"solar_system_id\":30000142}", &out));
    try testing.expectError(error.AnswerSyntax, parseStructure("{\"name\":5,\"solar_system_id\":30000142}", &out));
    try testing.expectError(error.AnswerSyntax, parseStructure("[]", &out));
    try testing.expectError(error.AnswerSyntax, parseStructure("{\"name\":\"a\",\"solar_system_id\":30000142} x", &out));
    // The name's error comes before the missing system's.
    try testing.expectError(error.NameInvalid, parseStructure("{\"name\":\"\"}", &out));
}
