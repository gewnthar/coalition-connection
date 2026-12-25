//! The reader of one static data record: one line of a table's JSON Lines file (roadmap
//! core 70).
//!
//! Job:
//!   Read the line as one JSON object, take its key and the fields the table names
//!   (src/sde/tables.zig), skip every other member, and fill one `Row`. A name may be a
//!   string or an object of languages, of which English is kept. A schematic's types may
//!   be an object keyed by type ID or an array of objects that carry their key.
//!
//! Inputs:
//!   A line from CCP's export: untrusted. It must be UTF-8, at most
//!   `constants.sde_line_size_max` bytes (the line reader's bound).
//!
//! Outputs:
//!   The row, and which fields were seen, so a load can log a field it never found.
//!   Anything else is a named error, and the load that read it ends.

const std = @import("std");
const assert = std.debug.assert;
const json = @import("../sso/json.zig");
const tables = @import("tables.zig");

const Table = tables.Table;
const Field = tables.Field;
pub const name_size_max = tables.name_size_max;
pub const schematic_types_max = tables.schematic_types_max;

/// The largest ID kept: Postgres's int4.
pub const id_max: u32 = std.math.maxInt(i32);

pub const Error = error{
    /// Not one JSON object, or not UTF-8.
    Syntax,
    /// The record has no key, two, or one that isn't a whole number up to `id_max`.
    KeyInvalid,
    /// A field named in the tables list holds the wrong type or a value out of range.
    FieldInvalid,
    /// A name is longer than `name_size_max` or holds a control character.
    NameInvalid,
    /// A schematic names more than `schematic_types_max` types.
    TypesTooMany,
};

pub const SchematicType = struct {
    type_id: u32,
    quantity: u32,
    input: bool,
};

/// One record, of any table: a table fills its own fields and leaves the rest zero.
pub const Row = struct {
    /// Zero is CCP's placeholder ("#System", a type, a group and a category), which
    /// nothing in the game is: whoever keeps rows drops it.
    id: u32 = 0,
    /// The record named its key.
    keyed: bool = false,
    name: [name_size_max]u8 = undefined,
    name_len: u32 = 0,
    group: u32 = 0,
    category: u32 = 0,
    published: bool = false,
    volume: f64 = 0,
    capacity: f64 = 0,
    cycle_time: u32 = 0,
    security: f64 = 0,
    types: [schematic_types_max]SchematicType = undefined,
    types_len: u32 = 0,

    pub fn nameSlice(row: *const Row) []const u8 {
        assert(row.name_len <= name_size_max);
        assert(row.types_len <= schematic_types_max);
        return row.name[0..row.name_len];
    }
};

/// Which of a table's fields a load has seen, by `Field`'s value.
pub const Seen = std.EnumSet(Field);

/// Reads `line`, a record of `table`, into `row`; adds the fields it held to `seen`.
pub fn parse(table: Table, line: []const u8, row: *Row, seen: *Seen) Error!void {
    assert(line.len <= std.math.maxInt(u32) - 1);
    if (!std.unicode.utf8ValidateSlice(line)) return error.Syntax;
    row.* = .{};
    var reader: json.Reader = .init(line);
    reader.objectBegin() catch return error.Syntax;
    var name: [tables.member_name_size_max]u8 = undefined;
    // Every member takes at least four bytes ("":0 and a comma or brace).
    const members_max = line.len / 4 + 1;
    var first = true;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        if (len > name.len) {
            reader.skip() catch return error.Syntax;
            continue;
        }
        try member(table, &reader, name[0..len], row, seen);
    } else return error.Syntax;
    reader.end() catch return error.Syntax;
    if (!row.keyed) return error.KeyInvalid;
    assert(row.id <= id_max);
    assert(row.name_len <= name_size_max);
}

/// Reads one member's value into the row, or skips it.
fn member(table: Table, reader: *json.Reader, text: []const u8, row: *Row, seen: *Seen) Error!void {
    assert(text.len <= tables.member_name_size_max);
    assert(reader.at > 0);
    if (tables.among(table.key(), text)) {
        if (row.keyed) return error.KeyInvalid;
        row.id = readIdOrZero(reader) catch return error.KeyInvalid;
        row.keyed = true;
        return;
    }
    for (table.fields()) |field| {
        if (!tables.among(field.names(), text)) continue;
        try readField(field, reader, row);
        seen.insert(field);
        return;
    }
    reader.skip() catch return error.Syntax;
}

fn readField(field: Field, reader: *json.Reader, row: *Row) Error!void {
    assert(row.name_len <= name_size_max);
    assert(reader.at > 0);
    switch (field) {
        .name => row.name_len = try readName(reader, &row.name),
        // Zero is the placeholder's: a few types sit in group 0, so in no group.
        .group => row.group = readIdOrZero(reader) catch return error.FieldInvalid,
        .category => row.category = readIdOrZero(reader) catch return error.FieldInvalid,
        .published => row.published = reader.boolean() catch return error.FieldInvalid,
        .volume => row.volume = try readMeasure(reader),
        .capacity => row.capacity = try readMeasure(reader),
        .cycle_time => row.cycle_time = readId(reader) catch return error.FieldInvalid,
        .security => {
            const value = reader.float() catch return error.FieldInvalid;
            if (value < -1.5 or value > 1.5) return error.FieldInvalid;
            row.security = value;
        },
        .schematic_types => row.types_len = try readTypes(reader, &row.types),
    }
}

/// A whole number from 1 to `id_max`.
fn readId(reader: *json.Reader) json.Error!u32 {
    assert(reader.at > 0);
    const value = try reader.integer();
    if (value < 1 or value > id_max) return error.Syntax;
    assert(value <= std.math.maxInt(u32));
    return @intCast(value);
}

/// A whole number from 0 to `id_max`.
fn readIdOrZero(reader: *json.Reader) json.Error!u32 {
    assert(reader.at > 0);
    const value = try reader.integer();
    if (value < 0 or value > id_max) return error.Syntax;
    assert(value <= std.math.maxInt(u32));
    return @intCast(value);
}

/// A volume or a capacity: finite, from zero up.
fn readMeasure(reader: *json.Reader) Error!f64 {
    assert(reader.at > 0);
    const value = reader.float() catch return error.FieldInvalid;
    if (value < 0) return error.FieldInvalid;
    assert(std.math.isFinite(value));
    return value;
}

/// A name: a string, or an object of languages from which English is kept (none: empty).
fn readName(reader: *json.Reader, out: *[name_size_max]u8) Error!u32 {
    assert(reader.at > 0);
    if (reader.atString()) return checkName(reader, out);
    if (!reader.atObject()) return error.FieldInvalid;
    reader.objectBegin() catch return error.Syntax;
    var name: [tables.member_name_size_max]u8 = undefined;
    var len: u32 = 0;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const member_len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        if (member_len == tables.language.len and std.mem.eql(u8, name[0..member_len], tables.language)) {
            if (!reader.atString()) return error.FieldInvalid;
            len = try checkName(reader, out);
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    assert(len <= name_size_max);
    return len;
}

fn checkName(reader: *json.Reader, out: *[name_size_max]u8) Error!u32 {
    assert(reader.at > 0);
    const len = reader.string(out) catch return error.Syntax;
    if (len > name_size_max) return error.NameInvalid;
    for (out[0..len]) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.NameInvalid;
    }
    assert(len <= out.len);
    return len;
}

/// A schematic's types: an object keyed by type ID, or an array of objects with a key.
fn readTypes(reader: *json.Reader, out: *[schematic_types_max]SchematicType) Error!u32 {
    assert(reader.at > 0);
    const keyed = reader.atObject();
    if (keyed) {
        reader.objectBegin() catch return error.Syntax;
    } else {
        reader.arrayBegin() catch return error.FieldInvalid;
    }
    var name: [tables.member_name_size_max]u8 = undefined;
    var count: u32 = 0;
    var first = true;
    const items_max = reader.text.len / 2 + 1;
    var items: u32 = 0;
    while (items < items_max) : (items += 1) {
        var key: ?u32 = null;
        if (keyed) {
            const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
            if (len > name.len) return error.FieldInvalid;
            key = parseId(name[0..len]) orelse return error.FieldInvalid;
        } else {
            if (!(reader.element(first) catch return error.Syntax)) break;
        }
        first = false;
        if (count == schematic_types_max) return error.TypesTooMany;
        out[count] = try readType(reader, key);
        count += 1;
    } else return error.Syntax;
    assert(count <= schematic_types_max);
    return count;
}

/// One schematic type's object; its key comes from the object around it or from inside.
fn readType(reader: *json.Reader, outer_key: ?u32) Error!SchematicType {
    assert(reader.at > 0);
    if (!reader.atObject()) return error.FieldInvalid;
    reader.objectBegin() catch return error.Syntax;
    var item: SchematicType = .{ .type_id = outer_key orelse 0, .quantity = 0, .input = false };
    var name: [tables.member_name_size_max]u8 = undefined;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const text = name[0..@min(len, name.len)];
        if (len <= name.len and outer_key == null and tables.among(tables.schematic_type_key, text)) {
            item.type_id = readId(reader) catch return error.FieldInvalid;
        } else if (len <= name.len and tables.among(tables.schematic_type_input, text)) {
            item.input = reader.boolean() catch return error.FieldInvalid;
        } else if (len <= name.len and tables.among(tables.schematic_type_quantity, text)) {
            item.quantity = readId(reader) catch return error.FieldInvalid;
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    if (item.type_id == 0 or item.quantity == 0) return error.FieldInvalid;
    assert(item.type_id <= id_max);
    return item;
}

/// Decimal digits naming an ID from 1 to `id_max`, or null.
fn parseId(text: []const u8) ?u32 {
    assert(text.len <= tables.member_name_size_max);
    if (text.len == 0 or text.len > 10 or text[0] == '0') return null;
    const value = std.fmt.parseInt(u32, text, 10) catch return null;
    if (value > id_max) return null;
    assert(value >= 1);
    return value;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn expectRow(table: Table, line: []const u8) !Row {
    var row: Row = .{};
    var seen: Seen = .empty;
    try parse(table, line, &row, &seen);
    return row;
}

fn expectRefused(table: Table, line: []const u8, expected: Error) !void {
    var row: Row = .{};
    var seen: Seen = .empty;
    try testing.expectError(expected, parse(table, line, &row, &seen));
}

test "records: a type takes its key, fields and English name, and skips the rest" {
    const line =
        \\{"_key":587,"groupID":25,"mass":1067000,"name":{"de":"Rifter","en":"Rifter"},
        \\"published":true,"volume":27289,"capacity":140.5,"traits":{"a":[1,{"b":2}]}}
    ;
    var row: Row = .{};
    var seen: Seen = .empty;
    try parse(.types, line, &row, &seen);
    try testing.expectEqual(@as(u32, 587), row.id);
    try testing.expectEqual(@as(u32, 25), row.group);
    try testing.expectEqualStrings("Rifter", row.nameSlice());
    try testing.expect(row.published);
    try testing.expectEqual(@as(f64, 27289), row.volume);
    try testing.expectEqual(@as(f64, 140.5), row.capacity);
    try testing.expect(seen.contains(.capacity) and seen.contains(.name));
    try testing.expect(!seen.contains(.security));
}

test "records: CCP's own records give every field the app reads" {
    // As its export of 2026-12-17 holds them, the type's without its description.
    const cases = [_]struct { table: Table, id: u32, name: []const u8, line: []const u8 }{
        .{ .table = .types, .id = 587, .name = "Rifter", .line =
        \\{"typeID":587,"basePrice":400000,"capacity":140,"factionID":500002,"graphicID":46,"groupID":25,"isRepackable":true,
        \\"mass":1067000,"marketGroupID":64,"metaGroupID":1,"metaLevel":0,"name":{"de":"Rifter","en":"Rifter","es":"Rifter",
        \\"fr":"Rifter","ja":"リフター","ko":"리프터","ru":"Rifter","zh":"裂谷级"},"packagedVolume":2500,"portionSize":1,
        \\"published":true,"raceID":2,"radius":31,"shipTreeGroupID":8,"soundID":20078,"techLevel":1,"volume":27289}
        },
        .{ .table = .groups, .id = 25, .name = "Frigate", .line =
        \\{"groupID":25,"anchorable":false,"anchored":false,"categoryID":6,"fittableNonSingleton":false,"name":{"de":"Fregatte",
        \\"en":"Frigate","es":"Fragata","fr":"Frégate","ja":"フリゲート","ko":"프리깃","ru":"Фрегат","zh":"护卫舰"},
        \\"published":true,"useBasePrice":false}
        },
        .{ .table = .categories, .id = 6, .name = "Ship", .line =
        \\{"categoryID":6,"name":{"de":"Schiff","en":"Ship","es":"Nave","fr":"Vaisseau","ja":"艦船","ko":"함선","ru":"Корабль",
        \\"zh":"舰船"},"published":true}
        },
        .{ .table = .solar_systems, .id = 30000142, .name = "Jita", .line =
        \\{"solarSystemID":30000142,"border":true,"constellationID":20000020,"disallowedAnchorCategories":[22,65],
        \\"factionID":500006,"hub":true,"luminosity":1.692,"name":{"de":"Jita","en":"Jita","es":"Jita","fr":"Jita","ja":"ジタ",
        \\"ko":"지타","ru":"Jita","zh":"吉他"},"planetIDs":[40009077,40009078,40009080,40009082,40009098,40009116,40009119,40009123],
        \\"position":{"x":-1.29064861735e+17,"y":6.075530691e+16,"z":1.1746922706e+17},
        \\"position2D":{"x":-4.314377210785387e+16,"y":1.7873848444682317e+17},"radius":3591948992512,"regionID":10000002,
        \\"regional":true,"securityClass":"B","securityStatus":0.945913,"starID":40009076,
        \\"stargateIDs":[50001248,50001249,50001250,50013876,50013913,50013921,50013928]}
        },
        .{ .table = .planet_schematics, .id = 65, .name = "Superconductors", .line =
        \\{"schematicID":65,"cycleTime":3600,"name":{"de":"Superconductors","en":"Superconductors","es":"Superconductores",
        \\"fr":"Superconducteurs","ja":"超電導体","ko":"초전도체","ru":"Superconductors","zh":"超导体"},
        \\"pins":[2470,2472,2474,2480,2484,2485,2491,2494],"types":[{"typeID":2389,"isInput":true,"quantity":40},
        \\{"typeID":3645,"isInput":true,"quantity":40},{"typeID":9838,"isInput":false,"quantity":5}]}
        },
    };
    comptime assert(cases.len == tables.count);
    var row: Row = .{};
    for (cases) |case| {
        var seen: Seen = .empty;
        try parse(case.table, case.line, &row, &seen);
        try testing.expectEqual(case.id, row.id);
        try testing.expectEqualStrings(case.name, row.nameSlice());
        for (case.table.fields()) |field| try testing.expect(seen.contains(field));
        switch (case.table) {
            .types => try testing.expect(row.group == 25 and row.volume == 27289 and row.capacity == 140 and row.published),
            .groups => try testing.expectEqual(@as(u32, 6), row.category),
            .categories => {},
            .solar_systems => try testing.expectEqual(@as(f64, 0.945913), row.security),
            .planet_schematics => {
                try testing.expectEqual(@as(u32, 3_600), row.cycle_time);
                try testing.expectEqual(@as(u32, 3), row.types_len);
                try testing.expectEqual(SchematicType{ .type_id = 3645, .quantity = 40, .input = true }, row.types[1]);
                try testing.expectEqual(SchematicType{ .type_id = 9838, .quantity = 5, .input = false }, row.types[2]);
            },
        }
    }
}

test "records: CCP's placeholder reads as zero, and a type may be in no group" {
    // The export of 2026-12-17 has a type, a group and a category numbered 0, all
    // "#System", and types 48464, 48465 and 49782 in group 0.
    const placeholder = try expectRow(.types, "{\"typeID\":0,\"groupID\":0,\"name\":{\"en\":\"#System\"},\"published\":false}");
    try testing.expect(placeholder.keyed and placeholder.id == 0 and placeholder.group == 0);
    try testing.expectEqualStrings("#System", placeholder.nameSlice());
    const group = try expectRow(.groups, "{\"groupID\":0,\"categoryID\":0,\"name\":{\"en\":\"#System\"}}");
    try testing.expect(group.keyed and group.id == 0 and group.category == 0);
    const loose = try expectRow(.types, "{\"typeID\":48464,\"groupID\":0,\"published\":false}");
    try testing.expect(loose.id == 48464 and loose.group == 0);
}

test "records: the older key name and a plain string name are read too" {
    const row = try expectRow(.groups, "{\"groupID\":25,\"categoryID\":6,\"name\":\"Frigate\"}");
    try testing.expectEqual(@as(u32, 25), row.id);
    try testing.expectEqual(@as(u32, 6), row.category);
    try testing.expectEqualStrings("Frigate", row.nameSlice());
    const system = try expectRow(.solar_systems, "{\"solarSystemID\":30000142,\"solarSystemName\":\"Jita\",\"security\":0.9459}");
    try testing.expectEqualStrings("Jita", system.nameSlice());
    try testing.expectEqual(@as(f64, 0.9459), system.security);
}

test "records: a schematic's types, keyed or in an array" {
    const keyed = try expectRow(.planet_schematics,
        \\{"_key":65,"cycleTime":1800,"nameID":{"en":"Superconductors"},
        \\"types":{"9828":{"isInput":true,"quantity":10},"2312":{"isInput":false,"quantity":5}}}
    );
    try testing.expectEqual(@as(u32, 1800), keyed.cycle_time);
    try testing.expectEqual(@as(u32, 2), keyed.types_len);
    try testing.expectEqual(SchematicType{ .type_id = 9828, .quantity = 10, .input = true }, keyed.types[0]);
    try testing.expectEqual(SchematicType{ .type_id = 2312, .quantity = 5, .input = false }, keyed.types[1]);
    const listed = try expectRow(.planet_schematics,
        \\{"_key":66,"types":[{"_key":9828,"quantity":3,"isInput":true}]}
    );
    try testing.expectEqual(SchematicType{ .type_id = 9828, .quantity = 3, .input = true }, listed.types[0]);
}

test "records: each bad record gives its named error" {
    try expectRefused(.types, "{\"groupID\":1}", error.KeyInvalid);
    try expectRefused(.types, "{\"_key\":0,\"typeID\":0}", error.KeyInvalid);
    try expectRefused(.types, "{\"_key\":-1}", error.KeyInvalid);
    try expectRefused(.types, "{\"_key\":1,\"groupID\":-1}", error.FieldInvalid);
    try expectRefused(.types, "{\"_key\":2147483648}", error.KeyInvalid);
    try expectRefused(.types, "{\"_key\":1,\"typeID\":2}", error.KeyInvalid);
    try expectRefused(.types, "{\"_key\":1.5}", error.KeyInvalid);
    try expectRefused(.types, "{\"_key\":1,\"volume\":-1}", error.FieldInvalid);
    try expectRefused(.types, "{\"_key\":1,\"published\":1}", error.FieldInvalid);
    try expectRefused(.types, "{\"_key\":1,\"name\":7}", error.FieldInvalid);
    try expectRefused(.types, "{\"_key\":1,\"name\":\"a\\u0001\"}", error.NameInvalid);
    try expectRefused(.solar_systems, "{\"_key\":1,\"securityStatus\":2.0}", error.FieldInvalid);
    try expectRefused(.types, "{\"_key\":1", error.Syntax);
    try expectRefused(.types, "{\"_key\":1} x", error.Syntax);
    try expectRefused(.types, "[1]", error.Syntax);
    try expectRefused(.types, "{\"_key\":1,\"name\":\"\xff\"}", error.Syntax);
    try expectRefused(.planet_schematics, "{\"_key\":1,\"types\":{\"01\":{\"quantity\":1}}}", error.FieldInvalid);
    try expectRefused(.planet_schematics, "{\"_key\":1,\"types\":[{\"_key\":2}]}", error.FieldInvalid);
}

test "records: a name at the bound is kept and one past it refused" {
    var line: [name_size_max + 64]u8 = undefined;
    const at = "{\"_key\":1,\"name\":\"";
    @memcpy(line[0..at.len], at);
    @memset(line[at.len..][0..name_size_max], 'a');
    @memcpy(line[at.len + name_size_max ..][0..2], "\"}");
    const row = try expectRow(.categories, line[0 .. at.len + name_size_max + 2]);
    try testing.expectEqual(name_size_max, row.name_len);
    @memset(line[at.len..][0 .. name_size_max + 1], 'a');
    @memcpy(line[at.len + name_size_max + 1 ..][0..2], "\"}");
    try expectRefused(.categories, line[0 .. at.len + name_size_max + 3], error.NameInvalid);
}

test "records: a schematic at the types bound is kept and one past it refused" {
    var line: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&line);
    try writer.writeAll("{\"_key\":1,\"types\":[");
    for (0..schematic_types_max) |index| {
        try writer.print("{s}{{\"_key\":{d},\"quantity\":1}}", .{ if (index == 0) "" else ",", index + 1 });
    }
    const at = writer.end;
    try writer.writeAll("]}");
    const row = try expectRow(.planet_schematics, writer.buffered());
    try testing.expectEqual(schematic_types_max, row.types_len);
    writer.end = at;
    try writer.writeAll(",{\"_key\":99,\"quantity\":1}]}");
    try expectRefused(.planet_schematics, writer.buffered(), error.TypesTooMany);
}
