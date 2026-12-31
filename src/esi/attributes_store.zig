//! What a character's attributes keep in Postgres (training plans, roadmap core 88):
//! migration 36's table, the statement that stores one read, and the triggers that forget.
//!
//!   `character_attributes` holds the five attributes ESI last gave for a character.
//!   `StoreAttributes` writes one read, and the esi_reads row that vouches for it, only
//!   while the character still has its token, the skills' scope and its person's tick of
//!   My characters (it locks both rows first, as every character store does).
//!
//!   esi_reads has no link to characters, so triggers delete the row and its esi_reads row
//!   whenever the character, its token or its person's tick goes; a new grant clears the
//!   refused mark.
//!
//! Inputs: parsed attributes (src/esi/character_parts.zig).
//! Outputs: statement texts and their parameters.

const std = @import("std");
const assert = std.debug.assert;
const query = @import("../pg/query.zig");
const scopes = @import("../sso/scopes.zig");
const features = @import("../users/features.zig");
const route = @import("route.zig");
const parts = @import("character_parts.zig");

pub const part: parts.Part = .attributes;
/// The feature whose tick lets the attributes be read: My characters'.
pub const feature_id: u8 = part.feature();
pub const route_number: u8 = @backingInt(part.routeOf());
pub const scope_mask: scopes.Mask = part.scope();

comptime {
    assert((features.byId(feature_id) catch unreachable).scopes & scope_mask == scope_mask);
    // The routes esi_reads took before (src/esi/dens_store.zig), and this one.
    assert(route_number == 26 and @backingInt(route.Route.den_operations) == 24);
    assert(parts.attribute_max <= std.math.maxInt(i16));
}

/// Migration 36's table of attributes, with the triggers that forget them.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE esi_reads DROP CONSTRAINT esi_reads_route_check,
    \\    ADD CONSTRAINT esi_reads_route_check CHECK (route BETWEEN 0 AND 6 OR route IN (8, 9, 15, 17, 18, 19, 21, 24, {[route]d}));
    \\CREATE TABLE character_attributes (
    \\    character_id int8 PRIMARY KEY REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    charisma int2 NOT NULL CHECK (charisma BETWEEN 1 AND {[max]d}),
    \\    intelligence int2 NOT NULL CHECK (intelligence BETWEEN 1 AND {[max]d}),
    \\    memory int2 NOT NULL CHECK (memory BETWEEN 1 AND {[max]d}),
    \\    perception int2 NOT NULL CHECK (perception BETWEEN 1 AND {[max]d}),
    \\    willpower int2 NOT NULL CHECK (willpower BETWEEN 1 AND {[max]d})
    \\);
    \\CREATE FUNCTION character_attributes_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM character_attributes WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\$forget$;
    \\CREATE FUNCTION character_attributes_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM character_attributes_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER character_attributes_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_attributes_gone();
    \\CREATE TRIGGER character_attributes_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION character_attributes_gone();
    \\CREATE FUNCTION character_attributes_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM character_attributes_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER character_attributes_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION character_attributes_unticked();
    \\CREATE FUNCTION character_attributes_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route = {[route]d} AND subject = NEW.character_id
    \\        AND refused_at IS NOT NULL;
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER character_attributes_regranted AFTER UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_attributes_granted()
, .{
    .route = route_number,
    .max = parts.attribute_max,
    .feature = feature_id,
});

/// The lock the store takes first: the character's token and its person's tick, while
/// the character is person $9's and its token holds the scope.
const guard = std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
    "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {d} WHERE t.character_id = $1 AND c.user_id = $9 " ++
    "AND t.scopes & {d} = {d} FOR SHARE OF t, f), ", .{ feature_id, scope_mask, scope_mask });

/// One read of character $1 of person $9, ETag $2 and Expires $3 (Unix seconds):
/// charisma $4, intelligence $5, memory $6, perception $7 and willpower $8. Returns the
/// character's ID, or no row when the guard found none.
pub const StoreAttributes = query.Statement(
    guard ++ "kept AS (INSERT INTO character_attributes (character_id, charisma, intelligence, memory, perception, willpower) " ++
        "SELECT character_id, $4, $5, $6, $7, $8 FROM ok ON CONFLICT (character_id) DO UPDATE SET charisma = EXCLUDED.charisma, " ++
        "intelligence = EXCLUDED.intelligence, memory = EXCLUDED.memory, perception = EXCLUDED.perception, willpower = EXCLUDED.willpower), " ++
        std.fmt.comptimePrint("vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
            "SELECT {d}, character_id, 0, $2, to_timestamp($3), now(), NULL FROM ok ON CONFLICT (route, subject, page) DO UPDATE SET " ++
            "etag = EXCLUDED.etag, expires_at = EXCLUDED.expires_at, read_at = now(), refused_at = NULL RETURNING subject) ", .{route_number}) ++
        "SELECT subject FROM vouched",
    &.{ .int8, .text, .int8, .int2, .int2, .int2, .int2, .int2, .int8 },
    &.{.int8},
);

/// `StoreAttributes`' parameters for one read.
pub fn attributesParameters(character_id: u32, user_id: u64, etag: ?[]const u8, expires: i64, read: parts.Attributes) StoreAttributes.Parameters {
    assert(character_id >= 1 and character_id <= route.id_max);
    assert(user_id >= 1 and user_id <= std.math.maxInt(i64));
    assert(read.charisma >= 1 and read.willpower <= parts.attribute_max);
    return .{
        .{ .int8 = character_id },
        if (etag) |text| .{ .text = text } else null,
        .{ .int8 = expires },
        .{ .int2 = read.charisma },
        .{ .int2 = read.intelligence },
        .{ .int2 = read.memory },
        .{ .int2 = read.perception },
        .{ .int2 = read.willpower },
        .{ .int8 = @intCast(user_id) },
    };
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "attributes store: one read in one statement, guarded, and migration 36 forgets" {
    try testing.expect(std.mem.find(u8, StoreAttributes.text, "f.feature = 1 WHERE t.character_id = $1 AND c.user_id = $9 AND t.scopes & 1 = 1 FOR SHARE OF t, f") != null);
    try testing.expect(std.mem.find(u8, StoreAttributes.text, "SELECT 26, character_id, 0, $2, to_timestamp($3)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "route IN (8, 9, 15, 17, 18, 19, 21, 24, 26)") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "IF OLD.feature = 1 THEN") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "DELETE FROM esi_reads WHERE route = 26 AND subject = ANY (ids)") != null);
}

test "attributes store: the parameters carry each attribute in its place" {
    const read: parts.Attributes = .{ .charisma = 17, .intelligence = 27, .memory = 21, .perception = 20, .willpower = 100 };
    const parameters = attributesParameters(90_000_001, 4, "\"e\"", 1_800_000_300, read);
    try testing.expectEqual(@as(i64, 90_000_001), parameters[0].?.int8);
    try testing.expectEqualStrings("\"e\"", parameters[1].?.text);
    try testing.expectEqual(@as(i16, 17), parameters[3].?.int2);
    try testing.expectEqual(@as(i16, 21), parameters[5].?.int2);
    try testing.expectEqual(@as(i16, 100), parameters[7].?.int2);
    try testing.expectEqual(@as(i64, 4), parameters[8].?.int8);
    try testing.expect(attributesParameters(1, 1, null, 1, read)[1] == null);
}
