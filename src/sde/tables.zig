//! The static data tables the app loads (roadmap core 70), and every name it reads them by.
//!
//! CCP's static data export names its tables and fields. Its names of 2026-12-17 are all
//! here, in one compile-time list, with the ones its older exports used for the same field.
//! A load logs, by name, any field it never found, so a changed name is a one-line fix.
//!
//! Limits (src/constants.zig):
//!   sde_name_size_max, sde_schematic_types_max, sde_activity_materials_max,
//!   sde_activity_products_max, sde_activity_skills_max, sde_batch_rows_max,
//!   sde_blueprint_batch_rows_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");

pub const name_size_max = constants.sde_name_size_max;
pub const schematic_types_max = constants.sde_schematic_types_max;
pub const materials_max = constants.sde_activity_materials_max;
pub const products_max = constants.sde_activity_products_max;
pub const skills_max = constants.sde_activity_skills_max;

/// A field's names, as the export may write them.
pub const Names = []const []const u8;

pub const Table = enum(u8) {
    types,
    groups,
    categories,
    planet_schematics,
    solar_systems,
    blueprints,
    /// Each type's dogma attributes, of which only a skill's are kept (src/sde/records.zig
    /// drops every record without a training rank): its rank, its two attributes and the
    /// skills it needs (roadmap core 88).
    type_dogma,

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

    /// The most rows one batch of it holds: a blueprint at its longest is some 30 KiB of
    /// JSON, so its batches are smaller (src/sde/store.zig checks each fits a statement).
    pub fn batchRows(table: Table) u32 {
        return if (table == .blueprints) constants.sde_blueprint_batch_rows_max else constants.sde_batch_rows_max;
    }
};

/// By `Table`, in its order.
const table_files = [_][]const u8{ "types", "groups", "categories", "planetSchematics", "mapSolarSystems", "blueprints", "typeDogma" };
const table_sql = [_][]const u8{ "sde_types", "sde_groups", "sde_categories", "sde_schematics", "sde_systems", "sde_blueprints", "sde_skills" };
const table_keys = [_]Names{
    &.{ "_key", "typeID" },      &.{ "_key", "groupID" },       &.{ "_key", "categoryID" },
    &.{ "_key", "schematicID" }, &.{ "_key", "solarSystemID" }, &.{ "_key", "blueprintTypeID" },
    &.{ "_key", "typeID" },
};
const table_fields = [_][]const Field{
    &.{ .name, .group, .published, .volume, .capacity, .packaged_volume },
    &.{ .name, .category },
    &.{.name},
    &.{ .name, .cycle_time, .schematic_types },
    &.{ .name, .security },
    &.{ .max_production_limit, .activities },
    &.{.dogma_attributes},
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
    packaged_volume,
    max_production_limit,
    activities,
    dogma_attributes,

    pub fn names(field: Field) Names {
        return field_names[@backingInt(field)];
    }
};

/// By `Field`, in its order.
const field_names = [_]Names{
    &.{ "name", "nameID", "solarSystemName" }, &.{"groupID"},            &.{"categoryID"},
    &.{"published"},                           &.{"volume"},             &.{"capacity"},
    &.{"cycleTime"},                           &.{"types"},              &.{ "securityStatus", "security" },
    &.{"packagedVolume"},                      &.{"maxProductionLimit"}, &.{"activities"},
    &.{"dogmaAttributes"},
};

/// Inside `dogmaAttributes`: each attribute's ID and value.
pub const dogma_attribute_id: Names = &.{"attributeID"};
pub const dogma_value: Names = &.{"value"};

/// The dogma attributes a skill is read by, as CCP numbers them (dgmAttributeTypes):
/// its training rank, its primary and secondary attribute, and up to six skills it needs,
/// each with the level, in the order the game lists them.
pub const attribute_rank: u32 = 275;
pub const attribute_primary: u32 = 180;
pub const attribute_secondary: u32 = 181;
pub const attribute_required_skills = [_]u32{ 182, 183, 184, 1285, 1289, 1290 };
pub const attribute_required_levels = [_]u32{ 277, 278, 279, 1286, 1287, 1288 };
/// Charisma, intelligence, memory, perception and willpower: the values a skill's primary
/// and secondary attribute name.
pub const attribute_first: u32 = 164;
pub const attribute_last: u32 = 168;
/// The highest rank a skill has in the game is 16; a record above it is refused.
pub const rank_max: u32 = 16;
pub const requires_max: u32 = attribute_required_skills.len;

/// A blueprint's activities, as its `activities` object names them. One the app doesn't
/// know is skipped, and a load logs its name once.
pub const Activity = enum(u8) {
    manufacturing,
    reaction,
    invention,
    copying,
    research_material,
    research_time,

    pub fn file(activity: Activity) []const u8 {
        return @tagName(activity);
    }
};

pub const activity_count = std.enums.values(Activity).len;

/// Inside an activity: its time in seconds and its lists; inside each list, an item's
/// fields.
pub const activity_time: Names = &.{"time"};
pub const activity_materials: Names = &.{"materials"};
pub const activity_products: Names = &.{"products"};
pub const activity_skills: Names = &.{"skills"};
pub const item_type: Names = &.{"typeID"};
pub const item_quantity: Names = &.{"quantity"};
pub const item_probability: Names = &.{"probability"};
pub const item_level: Names = &.{"level"};

/// Inside a schematic's `types`: each type's key, whether it is an input, and how many.
pub const schematic_type_key: Names = &.{ "_key", "typeID" };
pub const schematic_type_input: Names = &.{"isInput"};
pub const schematic_type_quantity: Names = &.{"quantity"};
/// The language a localized name is read in.
pub const language = "en";

/// The index (latest/ and each release's own): its release and its tables, each under its
/// name (`Table.file`) with its version and the link to its JSON Lines file.
pub const index_release: Names = &.{"release"};
pub const index_tables: Names = &.{"tables"};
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
    for (std.enums.values(Activity)) |activity| assert(activity.file().len <= member_name_size_max);
    for (std.enums.values(Table)) |table| assert(table.batchRows() >= 1 and table.batchRows() <= constants.sde_batch_rows_max);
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
