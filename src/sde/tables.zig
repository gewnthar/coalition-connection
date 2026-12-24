//! The static data tables the app loads (roadmap core 70), and every name it reads them by.
//!
//! CCP's static data export names its tables and fields; only `types` is named on its
//! page, so the other names come from its older export. Every one of them is here, in
//! one compile-time list, and a field may be accepted under more than one name. A load
//! logs, by name, any field it never found, so a wrong name is a one-line fix.
//!
//! Limits (src/constants.zig):
//!   sde_name_size_max, sde_schematic_types_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const name_size_max = constants.sde_name_size_max;
pub const schematic_types_max = constants.sde_schematic_types_max;

/// A field's names, as the export may write them, first the newer.
pub const Names = []const []const u8;

pub const Table = enum(u8) {
    types,
    groups,
    categories,
    planet_schematics,
    solar_systems,

    /// The table's name in the export's index and file names.
    pub fn file(table: Table) []const u8 {
        return table_files[@backingInt(table)];
    }

    /// The table that stores it.
    pub fn sql(table: Table) []const u8 {
        return table_sql[@backingInt(table)];
    }

    /// The names of the field each record starts with, its key.
    pub fn key(table: Table) Names {
        return table_keys[@backingInt(table)];
    }

    /// The fields read besides the key; any other is skipped.
    pub fn fields(table: Table) []const Field {
        return table_fields[@backingInt(table)];
    }
};

/// By `Table`, in its order.
const table_files = [_][]const u8{ "types", "groups", "categories", "planetSchematics", "mapSolarSystems" };
const table_sql = [_][]const u8{ "sde_types", "sde_groups", "sde_categories", "sde_schematics", "sde_systems" };
const table_keys = [_]Names{
    &.{ "_key", "typeID" },      &.{ "_key", "groupID" },       &.{ "_key", "categoryID" },
    &.{ "_key", "schematicID" }, &.{ "_key", "solarSystemID" },
};
const table_fields = [_][]const Field{
    &.{ .name, .group, .published, .volume, .capacity },
    &.{ .name, .category },
    &.{.name},
    &.{ .name, .cycle_time, .schematic_types },
    &.{ .name, .security },
};

pub const Field = enum(u8) {
    name,
    group,
    category,
    published,
    volume,
    capacity,
    cycle_time,
    schematic_types,
    security,

    pub fn names(field: Field) Names {
        return field_names[@backingInt(field)];
    }
};

/// By `Field`, in its order.
const field_names = [_]Names{
    &.{ "name", "nameID", "solarSystemName" }, &.{"groupID"}, &.{"categoryID"},
    &.{"published"},                           &.{"volume"},  &.{"capacity"},
    &.{"cycleTime"},                           &.{"types"},   &.{ "securityStatus", "security" },
};

/// Inside a schematic's `types`: each type's key, whether it is an input, and how many.
pub const schematic_type_key: Names = &.{ "_key", "typeID" };
pub const schematic_type_input: Names = &.{"isInput"};
pub const schematic_type_quantity: Names = &.{"quantity"};
/// The language a localized name is read in.
pub const language = "en";

/// The index (latest/ and each release's own): its release, its tables, and in each
/// table its name, version and the link to its JSON Lines file.
pub const index_release: Names = &.{"release"};
pub const index_tables: Names = &.{"tables"};
pub const index_table_name: Names = &.{ "name", "table", "key" };
pub const index_table_version: Names = &.{"version"};
pub const index_table_jsonl: Names = &.{"jsonl"};
pub const index_table_url: Names = &.{"url"};

pub const count = std.enums.values(Table).len;

/// Whether `text` is one of `list`.
pub fn among(list: Names, text: []const u8) bool {
    assert(list.len > 0);
    assert(list.len <= 8);
    for (list) |item| {
        if (std.mem.eql(u8, item, text)) return true;
    }
    return false;
}

/// The longest field name the readers compare: a longer member name matches none.
pub const member_name_size_max: u32 = 32;

comptime {
    @setEvalBranchQuota(10_000);
    assert(table_files.len == std.enums.values(Table).len);
    assert(table_sql.len == table_files.len and table_keys.len == table_files.len and table_fields.len == table_files.len);
    assert(field_names.len == std.enums.values(Field).len);
    for (std.enums.values(Table)) |table| {
        for (table.key()) |text| assert(text.len <= member_name_size_max);
        for (table.fields()) |field| {
            for (field.names()) |text| assert(text.len <= member_name_size_max);
            // A field never shares a name with the key.
            for (field.names()) |text| assert(!among(table.key(), text));
        }
    }
    assert(count <= 8);
    assert(name_size_max >= 100);
}

test "tables: every table has distinct file and SQL names" {
    const values = std.enums.values(Table);
    for (values, 0..) |a, i| {
        for (values[i + 1 ..]) |b| {
            try std.testing.expect(!std.mem.eql(u8, a.file(), b.file()));
            try std.testing.expect(!std.mem.eql(u8, a.sql(), b.sql()));
        }
        try std.testing.expect(std.mem.startsWith(u8, a.sql(), "sde_"));
    }
    try std.testing.expectEqualStrings("types", Table.types.file());
    try std.testing.expect(among(Table.types.key(), "typeID"));
    try std.testing.expect(!among(Table.types.key(), "groupID"));
}
