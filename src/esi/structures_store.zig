//! Names of player structures (roadmap core 71, third part): migration 26, and the
//! statements an inventory read uses to ask for the names of the structures its items are
//! in, and to keep each answer.
//!
//! Job:
//!   CCP shows a structure's name only to a character that may dock there, on purpose.
//!   So a name read with one character's token is kept for that character alone, in
//!   character_structures: the name and solar system, or the refusal (a 403), and when it
//!   was asked. The inventory page and My characters show a person a name that any of
//!   that person's own characters was given, and never one another person's was.
//!
//!   After a read is switched to, `Wanted` gives the structures its items are in, at most
//!   `per_read_max`, leaving out each this character was answered about lately (a name
//!   within `name_kept_s`, a refusal within `refusal_kept_s`) and each another of the
//!   person's characters already has a name for. `Keep` stores one answer under the same
//!   guard as the read's stores: the character's token holding every Inventory scope and
//!   its person's tick. The rows go with the character, its token or the tick, as its
//!   items do (`character_inventory_forget`).
//!
//!   Migration 26 also drops character_item_places, which nothing read: the switch walks
//!   to each place for the page's rows alone.
//!
//! Inputs:
//!   Structure IDs read back (untrusted, decoded with named errors); parsed answers.
//!
//! Outputs:
//!   Statement texts and their parameters.
//!
//! Limits (src/constants.zig):
//!   structure_names_per_read_max, structure_name_kept_s, structure_refusal_kept_s,
//!   inventory_name_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const inventory = @import("inventory.zig");
const inventory_store = @import("inventory_store.zig");

pub const per_read_max = constants.structure_names_per_read_max;
pub const name_kept_s = constants.structure_name_kept_s;
pub const refusal_kept_s = constants.structure_refusal_kept_s;
pub const name_size_max = inventory.name_size_max;

comptime {
    assert(per_read_max >= 1 and refusal_kept_s < name_kept_s);
    // The pages read a name back as they read EVE's names.
    assert(name_size_max <= constants.eve_name_size_max);
    assert(@backingInt(inventory_store.Place.structure) == 4);
}

/// Migration 26.
pub const schema_sql = std.fmt.comptimePrint(
    \\DROP TABLE character_item_places;
    \\CREATE TABLE character_structures (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    structure_id int8 NOT NULL CHECK (structure_id > 0),
    \\    name text CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    system_id int4 CHECK (system_id BETWEEN {[system_min]d} AND {[system_max]d}),
    \\    asked_at timestamptz NOT NULL,
    \\    CHECK ((name IS NULL) = (system_id IS NULL)),
    \\    PRIMARY KEY (character_id, structure_id)
    \\);
    \\CREATE OR REPLACE FUNCTION character_inventory_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM character_structures WHERE character_id = ANY (ids);
    \\    DELETE FROM character_item_rows WHERE character_id = ANY (ids);
    \\    DELETE FROM character_item_names WHERE character_id = ANY (ids);
    \\    DELETE FROM character_blueprints WHERE character_id = ANY (ids);
    \\    DELETE FROM character_items WHERE character_id = ANY (ids);
    \\    DELETE FROM character_inventory WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\$forget$
, .{
    .name = name_size_max,
    .system_min = inventory.system_id_min,
    .system_max = inventory.system_id_max,
    .route = inventory_store.route_number,
});

/// The SQL of a subquery for the name (column `name`) of structure `id` that any character
/// of person `user` was given: the newest, through character_structures' key for each of
/// the person's characters, and only while `when` holds, so other rows cost nothing. The
/// page and My characters use it, joined as LATERAL.
pub fn personName(comptime user: []const u8, comptime id: []const u8, comptime when: []const u8) []const u8 {
    comptime assert(user.len > 0 and id.len > 0 and when.len > 0);
    comptime assert(std.mem.findScalar(u8, user ++ id ++ when, ';') == null);
    return "LATERAL (SELECT k.name FROM characters kc JOIN character_structures k ON k.character_id = kc.character_id " ++
        "AND k.structure_id = " ++ id ++ " WHERE " ++ when ++ " AND kc.user_id = " ++ user ++ " AND k.name IS NOT NULL " ++
        "ORDER BY k.asked_at DESC LIMIT 1)";
}

/// Up to `per_read_max` structures the items of character $1's read $2 are in, in ID
/// order: none this character was answered about lately, and none another of its person's
/// characters has a name for.
pub const Wanted = query.Statement(
    std.fmt.comptimePrint("SELECT s.id FROM (SELECT DISTINCT r.place_id AS id FROM character_item_rows r WHERE r.character_id = $1 " ++
        "AND r.read = $2 AND r.place = {[place]d} AND r.place_id > 0) s WHERE NOT EXISTS (SELECT 1 FROM character_structures k " ++
        "WHERE k.character_id = $1 AND k.structure_id = s.id AND k.asked_at > now() - CASE WHEN k.name IS NULL " ++
        "THEN interval '{[refusal]d} seconds' ELSE interval '{[kept]d} seconds' END) AND NOT EXISTS (SELECT 1 FROM characters me " ++
        "JOIN characters kc ON kc.user_id = me.user_id AND kc.character_id <> me.character_id JOIN character_structures k " ++
        "ON k.character_id = kc.character_id AND k.structure_id = s.id WHERE me.character_id = $1 AND k.name IS NOT NULL) " ++
        "ORDER BY s.id LIMIT {[limit]d}", .{
        .place = @backingInt(inventory_store.Place.structure),
        .refusal = refusal_kept_s,
        .kept = name_kept_s,
        .limit = per_read_max,
    }),
    &.{ .int8, .int8 },
    &.{.int8},
);

/// Character $1 of person $2 was answered about structure $3: name $4 and system $5, or
/// a refusal ('' and 0). Returns the character while the guard holds.
pub const Keep = query.Statement(
    inventory_store.guard ++ "kept AS (INSERT INTO character_structures (character_id, structure_id, name, system_id, asked_at) " ++
        "SELECT character_id, $3, NULLIF($4, ''), NULLIF($5, 0), now() FROM ok ON CONFLICT (character_id, structure_id) DO UPDATE " ++
        "SET name = EXCLUDED.name, system_id = EXCLUDED.system_id, asked_at = EXCLUDED.asked_at) SELECT character_id FROM ok",
    &.{ .int8, .int8, .int8, .text, .int4 },
    &.{.int8},
);

pub fn wantedParameters(character_id: u32, read: i64) Wanted.Parameters {
    const parameters: Wanted.Parameters = .{ inventory_store.characterValue(character_id), inventory_store.readValue(read) };
    assert(parameters.len == Wanted.parameter_types.len);
    assert(parameters[1].?.int8 == read);
    return parameters;
}

/// `name` empty and `system_id` 0 for a refusal; otherwise a kept name and a system.
pub fn keepParameters(character_id: u32, user_id: u64, structure_id: u64, name: []const u8, system_id: u32) Keep.Parameters {
    assert(structure_id >= 1 and structure_id <= inventory.item_id_max);
    assert((name.len == 0) == (system_id == 0));
    assert(name.len == 0 or (inventory.nameKept(name) and system_id >= inventory.system_id_min and system_id <= inventory.system_id_max));
    const parameters: Keep.Parameters = .{
        inventory_store.characterValue(character_id), inventory_store.userValue(user_id),
        .{ .int8 = @intCast(structure_id) },          .{ .text = name },
        .{ .int4 = @intCast(system_id) },
    };
    assert(parameters.len == Keep.parameter_types.len);
    return parameters;
}

/// The SQL of a common table `sn` (structure_id, name): for each structure any character
/// of person `user` was given the name of, the newest. The page joins its rows to it by
/// hash; a lookup for each row, as `personName` makes, took a second for 100,000 rows.
pub fn personNames(comptime user: []const u8) []const u8 {
    comptime assert(user.len > 0);
    comptime assert(std.mem.findScalar(u8, user, ';') == null);
    return "sn AS (SELECT DISTINCT ON (k.structure_id) k.structure_id, k.name FROM characters kc JOIN character_structures k " ++
        "ON k.character_id = kc.character_id WHERE kc.user_id = " ++ user ++ " AND k.name IS NOT NULL ORDER BY k.structure_id, k.asked_at DESC)";
}

/// A structure ID read back: a positive int8.
pub const decodeId = inventory_store.decodePositive;

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "structures store: the migration drops the places, keeps names per character, and forgets them with the items" {
    try testing.expect(std.mem.startsWith(u8, schema_sql, "DROP TABLE character_item_places;\n"));
    try testing.expect(contains(schema_sql, "PRIMARY KEY (character_id, structure_id)"));
    try testing.expect(contains(schema_sql, "system_id int4 CHECK (system_id BETWEEN 30000000 AND 32999999)"));
    try testing.expect(contains(schema_sql, "DELETE FROM character_structures WHERE character_id = ANY (ids);"));
    try testing.expect(contains(schema_sql, "DELETE FROM esi_reads WHERE route = 9 AND subject = ANY (ids);"));
    try testing.expect(!contains(schema_sql, "DELETE FROM character_item_places"));
    // The forget function keeps every table the last one deleted from, but the dropped one.
    inline for (.{ "character_item_rows", "character_item_names", "character_blueprints", "character_items", "character_inventory" }) |table| {
        try testing.expect(contains(schema_sql, "DELETE FROM " ++ table ++ " WHERE character_id = ANY (ids);"));
        try testing.expect(contains(inventory_store.places_sql, "DELETE FROM " ++ table ++ " WHERE character_id = ANY (ids);"));
    }
}

test "structures store: wanted leaves out fresh answers and names a person already has" {
    try testing.expect(contains(Wanted.text, "r.place = 4 AND r.place_id > 0"));
    try testing.expect(contains(Wanted.text, "THEN interval '604800 seconds' ELSE interval '2592000 seconds' END"));
    try testing.expect(contains(Wanted.text, "kc.character_id <> me.character_id"));
    try testing.expect(std.mem.endsWith(u8, Wanted.text, "ORDER BY s.id LIMIT 20"));
}

test "structures store: keep is guarded on every Inventory scope and the tick" {
    try testing.expect(std.mem.startsWith(u8, Keep.text, inventory_store.guard));
    try testing.expect(contains(Keep.text, "t.scopes & 448 = 448"));
    try testing.expect(contains(Keep.text, "NULLIF($4, ''), NULLIF($5, 0)"));
    const refused = keepParameters(9, 4, 1035466617946, "", 0);
    try testing.expectEqual(@as(i64, 1035466617946), refused[2].?.int8);
    try testing.expectEqualStrings("", refused[3].?.text);
    const named = keepParameters(9, 4, 1035466617946, "Fort", 30000142);
    try testing.expectEqualStrings("Fort", named[3].?.text);
    try testing.expectEqual(@as(i32, 30000142), named[4].?.int4);
}

test "structures store: a person's names are read through each of the person's characters" {
    const names = personNames("$1");
    try testing.expect(contains(names, "WHERE kc.user_id = $1 AND k.name IS NOT NULL ORDER BY k.structure_id, k.asked_at DESC)"));
    const text = personName("$9", "r.place_id", "r.place = 4");
    try testing.expect(contains(text, "k.structure_id = r.place_id WHERE r.place = 4 AND kc.user_id = $9 AND k.name IS NOT NULL"));
}
