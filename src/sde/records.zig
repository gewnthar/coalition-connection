//! The reader of one static data record: one line of a table's JSON Lines file (roadmap
//! core 70).
//!
//! Job:
//!   Read the line as one JSON object, take its key and the fields the table names
//!   (src/sde/tables.zig), skip every other member, and fill one `Row`. A name may be a
//!   string or an object of languages, of which English is kept. A schematic's types may
//!   be an object keyed by type ID or an array of objects that carry their key. A
//!   blueprint's activities are an object of activities, each with its time and its
//!   materials, products and skills; an activity the app doesn't know is skipped and its
//!   name kept, so a load can log it.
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
pub const materials_max = tables.materials_max;
pub const products_max = tables.products_max;
pub const skills_max = tables.skills_max;
const Activity = tables.Activity;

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
    /// A blueprint activity names more than `materials_max` materials.
    MaterialsTooMany,
    /// A blueprint activity names more than `products_max` products.
    ProductsTooMany,
    /// A blueprint activity names more than `skills_max` skills.
    SkillsTooMany,
};

pub const SchematicType = struct {
    type_id: u32,
    quantity: u32,
    input: bool,
};

/// A material or a product: a type and how many, and for invention the chance of it.
pub const Item = struct {
    type_id: u32 = 0,
    quantity: u32 = 0,
    /// From 0 to 1; null when the record gives none. CCP's are two decimals at most, which
    /// an f32 keeps and prints back as written.
    probability: ?f32 = null,
};

pub const Skill = struct {
    type_id: u32 = 0,
    level: u8 = 0,
};

/// One activity of a blueprint, kept whole.
pub const BlueprintActivity = struct {
    present: bool = false,
    /// Seconds.
    time: u32 = 0,
    materials: [materials_max]Item = undefined,
    materials_len: u32 = 0,
    products: [products_max]Item = undefined,
    products_len: u32 = 0,
    skills: [skills_max]Skill = undefined,
    skills_len: u32 = 0,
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
    /// A type's packaged size in m³: its `packagedVolume`, else its `volume`, else null
    /// (the size isn't known).
    packaged_volume: ?f64 = null,
    max_production_limit: u32 = 0,
    activities: [tables.activity_count]BlueprintActivity = @splat(.{}),
    /// The first activity in the record the app doesn't know, kept to be logged.
    unknown_activity: [tables.member_name_size_max]u8 = undefined,
    unknown_activity_len: u32 = 0,
    /// A skill's training rank, 1 to `tables.rank_max`; 0 for a type that isn't a skill.
    rank: u8 = 0,
    /// A skill's primary and secondary attribute, `tables.attribute_first` to `_last`.
    primary_attribute: u16 = 0,
    secondary_attribute: u16 = 0,
    /// The skills a skill needs, each with its level, in the game's order.
    requires: [tables.requires_max]Skill = undefined,
    requires_len: u8 = 0,

    pub fn requiresSlice(row: *const Row) []const Skill {
        assert(row.requires_len <= tables.requires_max);
        assert(row.rank <= tables.rank_max);
        return row.requires[0..row.requires_len];
    }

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
    // The record's own fields, apart from those other records of the load had.
    var held: Seen = .empty;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        if (len > name.len) {
            reader.skip() catch return error.Syntax;
            continue;
        }
        try member(table, &reader, name[0..len], row, &held);
    } else return error.Syntax;
    seen.setUnion(held);
    const seen_volume = held.contains(.volume);
    reader.end() catch return error.Syntax;
    if (!row.keyed) return error.KeyInvalid;
    // A type with no packaged size is hauled at its own size, when it has one.
    if (table == .types and row.packaged_volume == null and seen_volume) row.packaged_volume = row.volume;
    // Only skills' dogma is kept: a type without a rank reads as the placeholder, which
    // whoever keeps rows drops.
    if (table == .type_dogma and row.rank == 0) row.id = 0;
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
        // A blueprint's activities or a type's dogma twice would merge two records' worth
        // into one row.
        if ((field == .activities or field == .dogma_attributes) and seen.contains(field)) return error.FieldInvalid;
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
        .packaged_volume => row.packaged_volume = try readMeasure(reader),
        .max_production_limit => row.max_production_limit = readIdOrZero(reader) catch return error.FieldInvalid,
        .activities => try readActivities(reader, row),
        .dogma_attributes => try readDogma(reader, row),
    }
}

/// The values a skill is read by, as `readDogma` collects them, by attribute.
const Dogma = struct {
    rank: ?f64 = null,
    primary: ?f64 = null,
    secondary: ?f64 = null,
    skills: [tables.requires_max]?f64 = @splat(null),
    levels: [tables.requires_max]?f64 = @splat(null),

    fn note(dogma: *Dogma, attribute: u32, value: f64) void {
        assert(std.math.isFinite(value));
        assert(attribute <= id_max);
        if (attribute == tables.attribute_rank) dogma.rank = value;
        if (attribute == tables.attribute_primary) dogma.primary = value;
        if (attribute == tables.attribute_secondary) dogma.secondary = value;
        for (tables.attribute_required_skills, tables.attribute_required_levels, 0..) |skill, level, at| {
            if (attribute == skill) dogma.skills[at] = value;
            if (attribute == level) dogma.levels[at] = value;
        }
    }
};

/// A type's `dogmaAttributes`: an array of objects, each an attribute's ID and value. A
/// type with a rank and both attributes in range is a skill, and keeps the needed skills
/// whose ID and level are in range; any other type keeps nothing. Only a list that isn't
/// one, or an attribute without its ID or value, is refused.
fn readDogma(reader: *json.Reader, row: *Row) Error!void {
    assert(reader.at > 0);
    assert(row.rank == 0 and row.requires_len == 0);
    reader.arrayBegin() catch return error.FieldInvalid;
    var dogma: Dogma = .{};
    var first = true;
    const items_max = reader.text.len / 2 + 1;
    var items: u32 = 0;
    while (items < items_max) : (items += 1) {
        if (!(reader.element(first) catch return error.Syntax)) break;
        first = false;
        try readDogmaAttribute(reader, &dogma);
    } else return error.Syntax;
    // A type is kept as a skill only with a rank and both attributes in range: CCP's export
    // gives a few other types a rank too, which aren't skills and are left out.
    const rank = wholeOrNull(dogma.rank orelse return, 1, tables.rank_max) orelse return;
    const primary = wholeOrNull(dogma.primary orelse return, tables.attribute_first, tables.attribute_last) orelse return;
    const secondary = wholeOrNull(dogma.secondary orelse return, tables.attribute_first, tables.attribute_last) orelse return;
    row.rank = @intCast(rank);
    row.primary_attribute = @intCast(primary);
    row.secondary_attribute = @intCast(secondary);
    for (dogma.skills, dogma.levels) |skill, level| {
        // A slot the game leaves empty has neither, or a zero: it names no skill.
        const id = wholeOrNull(skill orelse continue, 1, id_max) orelse continue;
        const needed = wholeOrNull(level orelse continue, 1, 5) orelse continue;
        row.requires[row.requires_len] = .{ .type_id = id, .level = @intCast(needed) };
        row.requires_len += 1;
    }
    assert(row.rank >= 1 and row.requires_len <= tables.requires_max);
}

/// `value` as a whole number from `low` to `high`, or null for anything else.
fn wholeOrNull(value: f64, low: u32, high: u32) ?u32 {
    assert(low <= high);
    assert(high <= id_max);
    return wholeIn(value, low, high) catch null;
}

/// One `{"attributeID": n, "value": x}`; other members are skipped.
fn readDogmaAttribute(reader: *json.Reader, dogma: *Dogma) Error!void {
    assert(reader.at > 0);
    if (!reader.atObject()) return error.FieldInvalid;
    reader.objectBegin() catch return error.Syntax;
    var name: [tables.member_name_size_max]u8 = undefined;
    var attribute: ?u32 = null;
    var value: ?f64 = null;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const text = name[0..@min(len, name.len)];
        if (len <= name.len and tables.among(tables.dogma_attribute_id, text)) {
            attribute = readId(reader) catch return error.FieldInvalid;
        } else if (len <= name.len and tables.among(tables.dogma_value, text)) {
            value = reader.float() catch return error.FieldInvalid;
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    const id = attribute orelse return error.FieldInvalid;
    const number = value orelse return error.FieldInvalid;
    if (!std.math.isFinite(number)) return error.FieldInvalid;
    dogma.note(id, number);
}

/// `value` as a whole number from `low` to `high`; anything else is refused.
fn wholeIn(value: f64, low: u32, high: u32) Error!u32 {
    assert(low <= high);
    assert(high <= id_max);
    if (!(value >= @as(f64, @floatFromInt(low)) and value <= @as(f64, @floatFromInt(high)))) return error.FieldInvalid;
    if (@floor(value) != value) return error.FieldInvalid;
    return @intFromFloat(value);
}

/// A blueprint's activities: an object keyed by activity. One the app doesn't know is
/// skipped and the first such name kept; one named twice is refused.
fn readActivities(reader: *json.Reader, row: *Row) Error!void {
    assert(reader.at > 0);
    assert(row.unknown_activity_len == 0);
    if (!reader.atObject()) return error.FieldInvalid;
    reader.objectBegin() catch return error.Syntax;
    var name: [tables.member_name_size_max]u8 = undefined;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const text = name[0..@min(len, name.len)];
        const known: ?Activity = if (len <= name.len) std.meta.stringToEnum(Activity, text) else null;
        if (known) |activity| {
            const slot = &row.activities[@backingInt(activity)];
            if (slot.present) return error.FieldInvalid;
            try readActivity(reader, slot);
        } else {
            if (row.unknown_activity_len == 0) {
                @memcpy(row.unknown_activity[0..text.len], text);
                row.unknown_activity_len = @intCast(text.len);
            }
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    assert(row.unknown_activity_len <= row.unknown_activity.len);
}

/// One activity's object: its time and its lists; any other member is skipped.
fn readActivity(reader: *json.Reader, out: *BlueprintActivity) Error!void {
    assert(reader.at > 0);
    assert(!out.present);
    if (!reader.atObject()) return error.FieldInvalid;
    reader.objectBegin() catch return error.Syntax;
    out.* = .{ .present = true };
    var name: [tables.member_name_size_max]u8 = undefined;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const text = name[0..@min(len, name.len)];
        if (len > name.len) {
            reader.skip() catch return error.Syntax;
        } else if (tables.among(tables.activity_time, text)) {
            out.time = readIdOrZero(reader) catch return error.FieldInvalid;
        } else if (tables.among(tables.activity_materials, text)) {
            out.materials_len = try readItems(reader, &out.materials, false, error.MaterialsTooMany);
        } else if (tables.among(tables.activity_products, text)) {
            out.products_len = try readItems(reader, &out.products, true, error.ProductsTooMany);
        } else if (tables.among(tables.activity_skills, text)) {
            out.skills_len = try readSkills(reader, &out.skills);
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    assert(out.materials_len <= materials_max and out.products_len <= products_max);
}

/// An array of materials or products, at most `out.len`; one more is `too_many`.
fn readItems(reader: *json.Reader, out: []Item, probability: bool, too_many: Error) Error!u32 {
    assert(reader.at > 0);
    assert(out.len == materials_max or out.len == products_max);
    reader.arrayBegin() catch return error.FieldInvalid;
    var count: u32 = 0;
    var first = true;
    const items_max = reader.text.len / 2 + 1;
    var items: u32 = 0;
    while (items < items_max) : (items += 1) {
        if (!(reader.element(first) catch return error.Syntax)) break;
        first = false;
        if (count == out.len) return too_many;
        out[count] = try readItem(reader, probability);
        count += 1;
    } else return error.Syntax;
    assert(count <= out.len);
    return count;
}

/// One material or product: its type and how many, and a product's chance if it has one.
fn readItem(reader: *json.Reader, probability: bool) Error!Item {
    assert(reader.at > 0);
    if (!reader.atObject()) return error.FieldInvalid;
    reader.objectBegin() catch return error.Syntax;
    var item: Item = .{};
    var name: [tables.member_name_size_max]u8 = undefined;
    var first = true;
    const members_max = reader.text.len / 4 + 1;
    var members: u32 = 0;
    while (members < members_max) : (members += 1) {
        const len = (reader.member(first, &name) catch return error.Syntax) orelse break;
        first = false;
        const text = name[0..@min(len, name.len)];
        if (len <= name.len and tables.among(tables.item_type, text)) {
            item.type_id = readId(reader) catch return error.FieldInvalid;
        } else if (len <= name.len and tables.among(tables.item_quantity, text)) {
            item.quantity = readId(reader) catch return error.FieldInvalid;
        } else if (len <= name.len and probability and tables.among(tables.item_probability, text)) {
            const value = reader.float() catch return error.FieldInvalid;
            if (!(value >= 0 and value <= 1)) return error.FieldInvalid;
            item.probability = @floatCast(value);
        } else {
            reader.skip() catch return error.Syntax;
        }
    } else return error.Syntax;
    if (item.type_id == 0 or item.quantity == 0) return error.FieldInvalid;
    assert(item.type_id <= id_max and item.quantity <= id_max);
    return item;
}

/// An activity's skills, at most `skills_max`: each a type and a level from 0 to 5.
fn readSkills(reader: *json.Reader, out: *[skills_max]Skill) Error!u32 {
    assert(reader.at > 0);
    reader.arrayBegin() catch return error.FieldInvalid;
    var count: u32 = 0;
    var first = true;
    var name: [tables.member_name_size_max]u8 = undefined;
    const items_max = reader.text.len / 2 + 1;
    var items: u32 = 0;
    while (items < items_max) : (items += 1) {
        if (!(reader.element(first) catch return error.Syntax)) break;
        first = false;
        if (count == skills_max) return error.SkillsTooMany;
        if (!reader.atObject()) return error.FieldInvalid;
        reader.objectBegin() catch return error.Syntax;
        var skill: Skill = .{};
        var level: ?i64 = null;
        var inner_first = true;
        var members: u32 = 0;
        while (members < items_max) : (members += 1) {
            const len = (reader.member(inner_first, &name) catch return error.Syntax) orelse break;
            inner_first = false;
            const text = name[0..@min(len, name.len)];
            if (len <= name.len and tables.among(tables.item_type, text)) {
                skill.type_id = readId(reader) catch return error.FieldInvalid;
            } else if (len <= name.len and tables.among(tables.item_level, text)) {
                level = reader.integer() catch return error.FieldInvalid;
            } else {
                reader.skip() catch return error.Syntax;
            }
        } else return error.Syntax;
        const value = level orelse return error.FieldInvalid;
        if (skill.type_id == 0 or value < 0 or value > 5) return error.FieldInvalid;
        skill.level = @intCast(value);
        out[count] = skill;
        count += 1;
    } else return error.Syntax;
    assert(count <= skills_max);
    return count;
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
        .{ .table = .blueprints, .id = 691, .name = "", .line = blueprint_691 },
        .{ .table = .type_dogma, .id = 24625, .name = "", .line = dogma_24625 },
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
            .types => try testing.expect(row.group == 25 and row.volume == 27289 and row.capacity == 140 and row.published and
                row.packaged_volume.? == 2500),
            .groups => try testing.expectEqual(@as(u32, 6), row.category),
            .categories => {},
            .solar_systems => try testing.expectEqual(@as(f64, 0.945913), row.security),
            .planet_schematics => {
                try testing.expectEqual(@as(u32, 3_600), row.cycle_time);
                try testing.expectEqual(@as(u32, 3), row.types_len);
                try testing.expectEqual(SchematicType{ .type_id = 3645, .quantity = 40, .input = true }, row.types[1]);
                try testing.expectEqual(SchematicType{ .type_id = 9838, .quantity = 5, .input = false }, row.types[2]);
            },
            .blueprints => try testing.expectEqual(@as(u32, 30), row.max_production_limit),
            .type_dogma => try testing.expectEqual(@as(u8, 8), row.rank),
        }
    }
}

/// CCP's own blueprint records, as its export of 2026-12-25 holds them.
pub const blueprint_691 =
    \\{"blueprintTypeID":691,"activities":{"copying":{"time":4800},"invention":{"materials":[{"quantity":2,"typeID":20172},{"quantity":2,"typeID":20424}],"products":[{"probability":0.3,"quantity":1,"typeID":11372},{"probability":0.3,"quantity":1,"typeID":11401}],"skills":[{"level":1,"typeID":11445},{"level":1,"typeID":11452},{"level":1,"typeID":21791}],"time":63900},"manufacturing":{"materials":[{"quantity":32000,"typeID":34},{"quantity":6000,"typeID":35},{"quantity":2500,"typeID":36},{"quantity":500,"typeID":37}],"products":[{"quantity":1,"typeID":587}],"skills":[{"level":1,"typeID":3380}],"time":6000},"research_material":{"time":2100},"research_time":{"time":2100}},"maxProductionLimit":30}
;
pub const blueprint_46209 =
    \\{"blueprintTypeID":46209,"activities":{"reaction":{"materials":[{"quantity":5,"typeID":4051},{"quantity":100,"typeID":16659},{"quantity":100,"typeID":16662}],"products":[{"quantity":3000,"typeID":16679}],"skills":[{"level":3,"typeID":45746}],"time":10800}},"maxProductionLimit":1000}
;

test "records: a real blueprint keeps every activity, list and chance" {
    const row = try expectRow(.blueprints, blueprint_691);
    try testing.expectEqual(@as(u32, 691), row.id);
    try testing.expectEqual(@as(u32, 0), row.unknown_activity_len);
    const making = &row.activities[@backingInt(Activity.manufacturing)];
    try testing.expect(making.present);
    try testing.expectEqual(@as(u32, 6000), making.time);
    try testing.expectEqual(@as(u32, 4), making.materials_len);
    try testing.expectEqual(Item{ .type_id = 34, .quantity = 32000 }, making.materials[0]);
    try testing.expectEqual(Item{ .type_id = 37, .quantity = 500 }, making.materials[3]);
    try testing.expectEqual(Item{ .type_id = 587, .quantity = 1 }, making.products[0]);
    try testing.expectEqual(Skill{ .type_id = 3380, .level = 1 }, making.skills[0]);
    const invention = &row.activities[@backingInt(Activity.invention)];
    try testing.expectEqual(@as(u32, 63900), invention.time);
    try testing.expectEqual(@as(u32, 2), invention.products_len);
    try testing.expectEqual(@as(f32, 0.3), invention.products[1].probability.?);
    try testing.expectEqual(@as(u32, 11401), invention.products[1].type_id);
    try testing.expectEqual(@as(u32, 3), invention.skills_len);
    const copying = &row.activities[@backingInt(Activity.copying)];
    try testing.expect(copying.present and copying.time == 4800 and copying.materials_len == 0);
    try testing.expect(row.activities[@backingInt(Activity.research_time)].time == 2100);
    try testing.expect(!row.activities[@backingInt(Activity.reaction)].present);
}

test "records: a real reaction formula keeps its one activity" {
    const row = try expectRow(.blueprints, blueprint_46209);
    try testing.expectEqual(@as(u32, 1000), row.max_production_limit);
    const reaction = &row.activities[@backingInt(Activity.reaction)];
    try testing.expect(reaction.present and reaction.time == 10800);
    try testing.expectEqual(@as(u32, 3), reaction.materials_len);
    try testing.expectEqual(Item{ .type_id = 16679, .quantity = 3000 }, reaction.products[0]);
    try testing.expectEqual(Skill{ .type_id = 45746, .level = 3 }, reaction.skills[0]);
    try testing.expect(!row.activities[@backingInt(Activity.manufacturing)].present);
}

test "records: an unknown activity is skipped and named, the rest still read" {
    const row = try expectRow(.blueprints,
        \\{"_key":5,"activities":{"tinkering":{"time":1,"materials":[{"typeID":-4}]},"zz":{},
        \\"copying":{"time":9}},"maxProductionLimit":1}
    );
    try testing.expectEqualStrings("tinkering", row.unknown_activity[0..row.unknown_activity_len]);
    try testing.expectEqual(@as(u32, 9), row.activities[@backingInt(Activity.copying)].time);
}

test "records: a type without a packaged size keeps its size, and with neither has none" {
    const plain = try expectRow(.types, "{\"_key\":34,\"volume\":0.01}");
    try testing.expectEqual(@as(f64, 0.01), plain.packaged_volume.?);
    const none = try expectRow(.types, "{\"_key\":35}");
    try testing.expectEqual(@as(?f64, null), none.packaged_volume);
    try expectRefused(.types, "{\"_key\":1,\"packagedVolume\":-2}", error.FieldInvalid);
}

test "records: each bad blueprint gives its named error" {
    try expectRefused(.blueprints, "{\"_key\":1,\"activities\":[]}", error.FieldInvalid);
    try expectRefused(.blueprints, "{\"_key\":1,\"activities\":{\"copying\":{},\"copying\":{}}}", error.FieldInvalid);
    try expectRefused(.blueprints, "{\"_key\":1,\"activities\":{\"copying\":{\"time\":-1}}}", error.FieldInvalid);
    try expectRefused(.blueprints, "{\"_key\":1,\"activities\":{\"copying\":{\"materials\":[{\"typeID\":3}]}}}", error.FieldInvalid);
    try expectRefused(.blueprints, "{\"_key\":1,\"activities\":{\"invention\":{\"products\":[{\"typeID\":3,\"quantity\":1,\"probability\":1.5}]}}}", error.FieldInvalid);
    try expectRefused(.blueprints, "{\"_key\":1,\"activities\":{\"copying\":{\"skills\":[{\"typeID\":3,\"level\":6}]}}}", error.FieldInvalid);
    try expectRefused(.blueprints, "{\"_key\":1,\"activities\":{\"copying\":{\"skills\":[{\"typeID\":3}]}}}", error.FieldInvalid);
    try expectRefused(.blueprints, "{\"_key\":1,\"maxProductionLimit\":-1}", error.FieldInvalid);
    try expectRefused(.blueprints, "{\"_key\":1,\"activities\":{\"x\":{}},\"activities\":{}}", error.FieldInvalid);
    // A material's chance is no field of it: skipped, as any other member.
    const row = try expectRow(.blueprints, "{\"_key\":1,\"activities\":{\"copying\":{\"materials\":[{\"typeID\":3,\"quantity\":1,\"probability\":9}]}}}");
    try testing.expectEqual(@as(?f32, null), row.activities[@backingInt(Activity.copying)].materials[0].probability);
}

test "records: each list of an activity at its bound is kept and one past it refused" {
    const cases = [_]struct { list: []const u8, item: []const u8, max: u32, err: Error }{
        .{ .list = "materials", .item = "{\"typeID\":7,\"quantity\":1}", .max = materials_max, .err = error.MaterialsTooMany },
        .{ .list = "products", .item = "{\"typeID\":7,\"quantity\":1}", .max = products_max, .err = error.ProductsTooMany },
        .{ .list = "skills", .item = "{\"typeID\":7,\"level\":1}", .max = skills_max, .err = error.SkillsTooMany },
    };
    for (cases) |case| {
        var line: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&line);
        try writer.print("{{\"_key\":1,\"activities\":{{\"manufacturing\":{{\"{s}\":[", .{case.list});
        for (0..case.max) |n| try writer.print("{s}{s}", .{ if (n == 0) "" else ",", case.item });
        const at = writer.end;
        try writer.writeAll("]}}}");
        const row = try expectRow(.blueprints, writer.buffered());
        const making = &row.activities[@backingInt(Activity.manufacturing)];
        try testing.expectEqual(case.max, making.materials_len + making.products_len + making.skills_len);
        writer.end = at;
        try writer.print(",{s}]}}}}", .{case.item});
        try expectRefused(.blueprints, writer.buffered(), case.err);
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

/// A skill's record in the form of CCP's typeDogma: the values are the test's own, among an
/// attribute the reader skips (280) and the effects it never reads.
pub const dogma_24625 =
    \\{"_key":24625,"dogmaAttributes":[{"attributeID":180,"value":165.0},{"attributeID":181,"value":166.0},{"attributeID":182,"value":3387.0},{"attributeID":183,"value":3380.0},{"attributeID":275,"value":8.0},{"attributeID":277,"value":4.0},{"attributeID":278,"value":5.0},{"attributeID":280,"value":0.0}],"dogmaEffects":[{"effectID":132,"isDefault":false}]}
;

test "records: a skill's dogma keeps its rank, attributes and needed skills" {
    var row: Row = .{};
    var seen: Seen = .empty;
    try parse(.type_dogma, dogma_24625, &row, &seen);
    try testing.expectEqual(@as(u32, 24625), row.id);
    try testing.expectEqual(@as(u8, 8), row.rank);
    try testing.expectEqual(@as(u16, 165), row.primary_attribute);
    try testing.expectEqual(@as(u16, 166), row.secondary_attribute);
    const needs = row.requiresSlice();
    try testing.expectEqual(@as(usize, 2), needs.len);
    try testing.expectEqual(Skill{ .type_id = 3387, .level = 4 }, needs[0]);
    try testing.expectEqual(Skill{ .type_id = 3380, .level = 5 }, needs[1]);
    try testing.expect(seen.contains(.dogma_attributes));
}

test "records: a type without a rank keeps no dogma and reads as the placeholder" {
    var row: Row = .{};
    var seen: Seen = .empty;
    try parse(.type_dogma, "{\"_key\":587,\"dogmaAttributes\":[{\"attributeID\":182,\"value\":3327.0},{\"attributeID\":277,\"value\":1.0}]}", &row, &seen);
    try testing.expectEqual(@as(u32, 0), row.id);
    try testing.expectEqual(@as(u8, 0), row.requires_len);
    try parse(.type_dogma, "{\"_key\":588}", &row, &seen);
    try testing.expectEqual(@as(u32, 0), row.id);
}

test "records: a type whose dogma isn't a skill's is left out, and a needed skill out of range skipped" {
    const dropped = [_][]const u8{
        // Rank 17, past the game's highest.
        "{\"_key\":1,\"dogmaAttributes\":[{\"attributeID\":275,\"value\":17.0},{\"attributeID\":180,\"value\":165.0},{\"attributeID\":181,\"value\":166.0}]}",
        // A rank that isn't whole.
        "{\"_key\":1,\"dogmaAttributes\":[{\"attributeID\":275,\"value\":1.5},{\"attributeID\":180,\"value\":165.0},{\"attributeID\":181,\"value\":166.0}]}",
        // No secondary attribute.
        "{\"_key\":1,\"dogmaAttributes\":[{\"attributeID\":275,\"value\":1.0},{\"attributeID\":180,\"value\":165.0}]}",
        // An attribute that isn't one of the five.
        "{\"_key\":1,\"dogmaAttributes\":[{\"attributeID\":275,\"value\":1.0},{\"attributeID\":180,\"value\":169.0},{\"attributeID\":181,\"value\":166.0}]}",
    };
    for (dropped) |line| {
        var row: Row = .{};
        var seen: Seen = .empty;
        try parse(.type_dogma, line, &row, &seen);
        try testing.expectEqual(@as(u32, 0), row.id);
    }
    // A needed skill without its level, at level 6, or of ID 0 is skipped; the rest stay.
    var row: Row = .{};
    var seen: Seen = .empty;
    try parse(.type_dogma, "{\"_key\":1,\"dogmaAttributes\":[{\"attributeID\":275,\"value\":1.0},{\"attributeID\":180,\"value\":165.0},{\"attributeID\":181,\"value\":166.0}," ++
        "{\"attributeID\":182,\"value\":3380.0},{\"attributeID\":183,\"value\":3381.0},{\"attributeID\":278,\"value\":6.0}," ++
        "{\"attributeID\":184,\"value\":0.0},{\"attributeID\":279,\"value\":0.0},{\"attributeID\":1285,\"value\":3387.0},{\"attributeID\":1286,\"value\":4.0}]}", &row, &seen);
    try testing.expectEqual(@as(u32, 1), row.id);
    try testing.expectEqual(@as(u8, 1), row.requires_len);
    try testing.expectEqual(Skill{ .type_id = 3387, .level = 4 }, row.requires[0]);
}

test "records: each badly formed dogma gives FieldInvalid" {
    const bad = [_][]const u8{
        // An attribute without its value.
        "{\"_key\":1,\"dogmaAttributes\":[{\"attributeID\":275}]}",
        "{\"_key\":1,\"dogmaAttributes\":{}}",
        // The list twice.
        "{\"_key\":1,\"dogmaAttributes\":[],\"dogmaAttributes\":[]}",
    };
    for (bad) |line| {
        var row: Row = .{};
        var seen: Seen = .empty;
        try testing.expectError(error.FieldInvalid, parse(.type_dogma, line, &row, &seen));
    }
}

test "records: a skill at the rank bounds and with all six needed skills is kept" {
    var row: Row = .{};
    var seen: Seen = .empty;
    try parse(.type_dogma, "{\"_key\":9,\"dogmaAttributes\":[{\"attributeID\":275,\"value\":16.0},{\"attributeID\":180,\"value\":164.0},{\"attributeID\":181,\"value\":168.0}," ++
        "{\"attributeID\":182,\"value\":1.0},{\"attributeID\":277,\"value\":1.0},{\"attributeID\":183,\"value\":2.0},{\"attributeID\":278,\"value\":2.0}," ++
        "{\"attributeID\":184,\"value\":3.0},{\"attributeID\":279,\"value\":3.0},{\"attributeID\":1285,\"value\":4.0},{\"attributeID\":1286,\"value\":4.0}," ++
        "{\"attributeID\":1289,\"value\":5.0},{\"attributeID\":1287,\"value\":5.0},{\"attributeID\":1290,\"value\":2147483647.0},{\"attributeID\":1288,\"value\":5.0}]}", &row, &seen);
    try testing.expectEqual(@as(u8, 16), row.rank);
    try testing.expectEqual(@as(u8, 6), row.requires_len);
    try testing.expectEqual(Skill{ .type_id = 2147483647, .level = 5 }, row.requires[5]);
    try parse(.type_dogma, "{\"_key\":9,\"dogmaAttributes\":[{\"attributeID\":275,\"value\":1.0},{\"attributeID\":180,\"value\":164.0},{\"attributeID\":181,\"value\":168.0}]}", &row, &seen);
    try testing.expectEqual(@as(u8, 1), row.rank);
    try testing.expectEqual(@as(u8, 0), row.requires_len);
}
