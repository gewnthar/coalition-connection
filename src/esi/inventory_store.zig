//! What inventory reads keep in Postgres (roadmap core 71): migration 22, and the
//! statements that store a read page by page and switch to it only once it is whole.
//!
//! Job:
//!   A read takes a new read number (`Begin`), which also deletes the rows of every read
//!   but the one shown: leftovers of a read that never finished go there. Each page of
//!   assets or blueprints is stored under that number, and so are the names asked for
//!   after the last page. `Switch` is the last statement: it makes the number the one
//!   shown, deletes every older row, and writes the esi_reads row that vouches for the
//!   read. A read that fails before it leaves the shown set as it was, so nobody is ever
//!   shown half a set, or a mix of two.
//!
//!   Every store locks the character's token and its person's tick of Inventory first, and
//!   writes only while the token holds both scopes and the read number is still the
//!   latest; one that writes nothing tells the job the character, its token or its tick
//!   went. `Stop` notes why a read was given up (too many pages, or EVE's data changed
//!   while it was read), for the page to tell, and asks nothing again before the Expires
//!   ESI gave.
//!
//!   esi_reads has no link to characters, so triggers delete everything read for a
//!   character, with its esi_reads row, whenever the character, its token or its person's
//!   tick goes; a new grant clears a refused mark.
//!
//! Inputs:
//!   Parsed pages and names; read numbers and item IDs read back (untrusted, decoded with
//!   named errors).
//!
//! Outputs:
//!   Statement texts and their parameters, written into a `Texts`.
//!
//! Limits (src/constants.zig):
//!   inventory_page_rows_max, inventory_flag_size_max, inventory_name_size_max,
//!   inventory_names_ids_max, postgres_send_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const scopes = @import("../sso/scopes.zig");
const features = @import("../users/features.zig");
const route = @import("route.zig");
const names = @import("names.zig");
const inventory = @import("inventory.zig");

/// The feature whose tick lets inventory be read.
pub const feature_id: u8 = 3;
/// The route whose esi_reads row vouches for a whole read: assets'.
pub const route_number: u8 = @backingInt(route.Route.assets);
/// Both scopes a read needs.
pub const scope_mask: scopes.Mask = (features.byId(feature_id) catch unreachable).scopes;
/// Item IDs one `NamesWanted` returns at most.
pub const wanted_max = inventory.names_ids_max;

/// Why a read was given up, kept for the page to tell.
pub const Failure = enum(u8) {
    /// More than `inventory_pages_max` pages of assets or of blueprints.
    too_many_pages = 1,
    /// EVE's data changed between pages: the next read is after ESI's Expires.
    changed = 2,
    /// A page failed, couldn't be read, or its token was refused mid-read: the next read
    /// is ten minutes on (`inventory_retry_s`).
    failed = 3,
};

/// The static data's category of ships, and its groups of containers a pilot can name.
const ship_category: u32 = 6;
const container_groups = "12, 340, 448, 649";

comptime {
    assert(scope_mask == (scopes.bitOf("esi-assets.read_assets.v1").? | scopes.bitOf("esi-characters.read_blueprints.v1").? |
        scopes.bitOf("esi-universe.read_structures.v1").?));
    assert(route_number == 9 and @backingInt(route.Route.wallet_journal) == 6);
}

/// Migration 22.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE esi_reads DROP CONSTRAINT esi_reads_route_check,
    \\    ADD CONSTRAINT esi_reads_route_check CHECK (route BETWEEN 0 AND 6 OR route IN (8, {[route]d}));
    \\CREATE TABLE character_inventory (
    \\    character_id int8 PRIMARY KEY REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    shown int8 NOT NULL CHECK (shown >= 0),
    \\    latest int8 NOT NULL CHECK (latest >= 1 AND latest >= shown),
    \\    shown_at timestamptz,
    \\    failure int2 CHECK (failure BETWEEN 1 AND 3),
    \\    CHECK ((shown = 0) = (shown_at IS NULL))
    \\);
    \\CREATE TABLE character_items (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    item_id int8 NOT NULL CHECK (item_id > 0),
    \\    type_id int4 NOT NULL CHECK (type_id > 0),
    \\    quantity int4 NOT NULL,
    \\    location_id int8 NOT NULL CHECK (location_id > 0),
    \\    flag text NOT NULL CHECK (octet_length(flag) BETWEEN 1 AND {[flag]d}),
    \\    singleton bool NOT NULL,
    \\    PRIMARY KEY (character_id, read, item_id)
    \\);
    \\CREATE TABLE character_blueprints (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    item_id int8 NOT NULL CHECK (item_id > 0),
    \\    type_id int4 NOT NULL CHECK (type_id > 0),
    \\    location_id int8 NOT NULL CHECK (location_id > 0),
    \\    flag text NOT NULL CHECK (octet_length(flag) BETWEEN 1 AND {[flag]d}),
    \\    runs int4 NOT NULL CHECK (runs >= -1),
    \\    material_efficiency int2 NOT NULL CHECK (material_efficiency BETWEEN 0 AND {[efficiency]d}),
    \\    time_efficiency int2 NOT NULL CHECK (time_efficiency BETWEEN 0 AND {[efficiency]d}),
    \\    PRIMARY KEY (character_id, read, item_id)
    \\);
    \\CREATE TABLE character_item_names (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    item_id int8 NOT NULL CHECK (item_id > 0),
    \\    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND {[name]d}),
    \\    PRIMARY KEY (character_id, read, item_id)
    \\);
    \\CREATE FUNCTION character_inventory_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM character_item_names WHERE character_id = ANY (ids);
    \\    DELETE FROM character_blueprints WHERE character_id = ANY (ids);
    \\    DELETE FROM character_items WHERE character_id = ANY (ids);
    \\    DELETE FROM character_inventory WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\$forget$;
    \\CREATE FUNCTION character_inventory_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM character_inventory_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER character_inventory_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_inventory_gone();
    \\CREATE TRIGGER character_inventory_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION character_inventory_gone();
    \\CREATE FUNCTION character_inventory_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM character_inventory_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER character_inventory_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION character_inventory_unticked();
    \\CREATE FUNCTION character_inventory_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route = {[route]d} AND subject = NEW.character_id
    \\        AND refused_at IS NOT NULL;
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER character_inventory_regranted AFTER UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_inventory_granted()
, .{
    .route = route_number,
    .flag = inventory.flag_size_max,
    .efficiency = inventory.efficiency_max,
    .name = inventory.name_size_max,
    .feature = feature_id,
});

/// The most steps from an item that holds others up to the place it is finally in; more,
/// or a loop, is an unknown place (src/live/inventory_page.zig).
pub const place_steps_max: u8 = 8;

/// Where a row of the inventory page is, by the ID its items are finally in and, for an ID
/// that isn't a station, system or asset safety, the flag of the item there
/// (src/live/inventory_page.zig says each in words).
pub const Place = enum(u8) {
    station = 1,
    system = 2,
    asset_safety = 3,
    /// Hangar or Deliveries: a player structure.
    structure = 4,
    /// A slot, bay, hold, cargo, hangar or tube of a ship CCP leaves out: the one being
    /// flown, in space.
    flying = 5,
    other = 6,
    /// More than `place_steps_max` steps up, or a loop.
    unknown = 7,

    /// Whether the place is told apart by its ID.
    pub fn hasId(place: Place) bool {
        return switch (place) {
            .station, .system, .structure, .other => true,
            .asset_safety, .flying, .unknown => false,
        };
    }
};

comptime {
    // The statements name the places by number.
    assert(@backingInt(Place.system) == 2);
    for (std.enums.values(Place)) |place| {
        const number = @backingInt(place);
        assert(place.hasId() == (number == 1 or number == 2 or number == 4 or number == 6));
    }
}

/// The SQL that gives the `Place` of ID `at` (NULL: unknown) and flag `flag`.
fn placeOf(comptime at: []const u8, comptime flag: []const u8) []const u8 {
    comptime assert(at.len > 0 and flag.len > 0);
    comptime assert(std.mem.findScalar(u8, at, '\'') == null and std.mem.findScalar(u8, flag, '\'') == null);
    return std.fmt.comptimePrint("CASE WHEN {[a]s} IS NULL THEN {[unknown]d} WHEN {[a]s} = 2004 THEN {[safety]d} " ++
        "WHEN {[a]s} BETWEEN 30000000 AND 32999999 THEN {[system]d} WHEN {[a]s} BETWEEN 60000000 AND 63999999 THEN {[station]d} " ++
        "WHEN {[f]s} IN ('Hangar', 'Deliveries') THEN {[structure]d} WHEN strpos({[f]s}, 'Slot') > 0 OR strpos({[f]s}, 'Bay') > 0 " ++
        "OR strpos({[f]s}, 'Hold') > 0 OR strpos({[f]s}, 'Cargo') > 0 OR strpos({[f]s}, 'Hangar') > 0 OR strpos({[f]s}, 'Tube') > 0 " ++
        "THEN {[flying]d} ELSE {[other]d} END", .{
        .a = at,
        .f = flag,
        .unknown = @backingInt(Place.unknown),
        .safety = @backingInt(Place.asset_safety),
        .system = @backingInt(Place.system),
        .station = @backingInt(Place.station),
        .structure = @backingInt(Place.structure),
        .flying = @backingInt(Place.flying),
        .other = @backingInt(Place.other),
    });
}

/// Migration 23: for each item of a read that holds others, the place it is finally in,
/// the flag of the item there, and how many steps up that is; no place (NULL) is more than
/// `place_steps_max` steps, or a loop. And the read's rows as the inventory page shows them
/// (src/users/inventory.zig): stacks alike in item, own name, place, holder and blueprint
/// as one, with the static data's names and the lower-cased words a search looks in, so
/// the page neither walks nor groups. `Switch` fills both in. A read shown before has
/// neither, so none is shown and each is due at once: the next read has both.
pub const places_sql = std.fmt.comptimePrint(
    \\CREATE TABLE character_item_places (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    item_id int8 NOT NULL CHECK (item_id > 0),
    \\    place_id int8 CHECK (place_id > 0),
    \\    flag text CHECK (octet_length(flag) BETWEEN 1 AND {[flag]d}),
    \\    steps int2 CHECK (steps BETWEEN 1 AND {[steps]d}),
    \\    CHECK ((place_id IS NULL) = (flag IS NULL) AND (place_id IS NULL) = (steps IS NULL)),
    \\    PRIMARY KEY (character_id, read, item_id)
    \\);
    \\CREATE TABLE character_item_rows (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    first_id int8 NOT NULL CHECK (first_id > 0),
    \\    type_id int4 NOT NULL CHECK (type_id > 0),
    \\    type_name text,
    \\    group_name text,
    \\    own_name text CHECK (octet_length(own_name) BETWEEN 1 AND {[name]d}),
    \\    place int2 NOT NULL CHECK (place BETWEEN 1 AND 7),
    \\    place_id int8 NOT NULL CHECK (place_id >= 0),
    \\    system_name text,
    \\    holder_type int4 CHECK (holder_type > 0),
    \\    holder_type_name text,
    \\    holder_name text CHECK (octet_length(holder_name) BETWEEN 1 AND {[name]d}),
    \\    deeper bool NOT NULL,
    \\    runs int4 CHECK (runs >= -1),
    \\    material_efficiency int2,
    \\    time_efficiency int2,
    \\    in_job bool NOT NULL,
    \\    quantity int8 NOT NULL CHECK (quantity >= 1),
    \\    stacks int4 NOT NULL CHECK (stacks >= 1),
    \\    words text NOT NULL,
    \\    PRIMARY KEY (character_id, read, first_id)
    \\);
    \\CREATE OR REPLACE FUNCTION character_inventory_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM character_item_rows WHERE character_id = ANY (ids);
    \\    DELETE FROM character_item_places WHERE character_id = ANY (ids);
    \\    DELETE FROM character_item_names WHERE character_id = ANY (ids);
    \\    DELETE FROM character_blueprints WHERE character_id = ANY (ids);
    \\    DELETE FROM character_items WHERE character_id = ANY (ids);
    \\    DELETE FROM character_inventory WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\$forget$;
    \\UPDATE character_inventory SET shown = 0, shown_at = NULL;
    \\DELETE FROM esi_reads WHERE route = {[route]d}
, .{ .flag = inventory.flag_size_max, .steps = place_steps_max, .route = route_number, .name = inventory.name_size_max });

/// The lock every store takes first, as src/esi/character_store.zig's: the character's
/// token and its person's tick, while the character is person $2's and its token holds
/// both scopes.
pub const guard = std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
    "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {d} WHERE t.character_id = $1 AND c.user_id = $2 " ++
    "AND t.scopes & {d} = {d} FOR SHARE OF t, f), ", .{ feature_id, scope_mask, scope_mask });

/// The guarded character while read $3 is still its latest.
const current = "cur AS (SELECT i.character_id FROM character_inventory i JOIN ok ON ok.character_id = i.character_id " ++
    "WHERE i.latest = $3), ";

/// Deletes the rows of every read but `keep` for the characters `from` selects.
fn dropOthers(comptime from: []const u8, comptime keep: []const u8) []const u8 {
    var text: []const u8 = "";
    for (.{ "character_items", "character_blueprints", "character_item_names", "character_item_rows" }, 0..) |table, index| {
        text = text ++ std.fmt.comptimePrint("{s}d{d} AS (DELETE FROM {s} d USING {s} x WHERE d.character_id = x.character_id AND d.read <> {s})", .{ if (index == 0) "" else ", ", index, table, from, keep });
    }
    return text;
}

/// A new read number for character $1 of person $2: the latest plus one. Rows of every
/// read but the shown one go.
pub const Begin = query.Statement(
    guard ++ "began AS (INSERT INTO character_inventory (character_id, shown, latest) SELECT character_id, 0, 1 FROM ok " ++
        "ON CONFLICT (character_id) DO UPDATE SET latest = character_inventory.latest + 1 RETURNING character_id, shown, latest), " ++
        dropOthers("began", "x.shown") ++ " SELECT latest FROM began",
    &.{ .int8, .int8 },
    &.{.int8},
);

/// Stations in the stored rows go into eve_names, as a location's does.
fn stations(comptime rows: []const u8) []const u8 {
    return "named AS (" ++ names.addDue("SELECT r.location FROM cur, " ++ rows ++ " r WHERE r.location BETWEEN 60000000 AND 63999999") ++ ") ";
}

/// A page of assets under read $3: lists of item IDs $4, types $5, quantities $6,
/// locations $7, flags $8 and whether each is a single unpacked item $9 (t or f).
pub const StoreItems = query.Statement(
    guard ++ current ++ "rows AS (SELECT * FROM unnest(string_to_array($4, ',')::int8[], string_to_array($5, ',')::int4[], " ++
        "string_to_array($6, ',')::int4[], string_to_array($7, ',')::int8[], string_to_array($8, ','), string_to_array($9, ',')::bool[]) " ++
        "AS r(item, type, quantity, location, flag, singleton)), " ++
        "kept AS (INSERT INTO character_items (character_id, read, item_id, type_id, quantity, location_id, flag, singleton) " ++
        "SELECT cur.character_id, $3, r.item, r.type, r.quantity, r.location, r.flag, r.singleton FROM cur, rows r " ++
        "ON CONFLICT (character_id, read, item_id) DO NOTHING), " ++ stations("rows") ++ "SELECT character_id FROM cur",
    &.{ .int8, .int8, .int8, .text, .text, .text, .text, .text, .text },
    &.{.int8},
);

/// A page of blueprints under read $3: lists of item IDs $4, types $5, locations $6,
/// flags $7, runs $8, material $9 and time efficiencies $10.
pub const StoreBlueprints = query.Statement(
    guard ++ current ++ "rows AS (SELECT * FROM unnest(string_to_array($4, ',')::int8[], string_to_array($5, ',')::int4[], " ++
        "string_to_array($6, ',')::int8[], string_to_array($7, ','), string_to_array($8, ',')::int4[], " ++
        "string_to_array($9, ',')::int2[], string_to_array($10, ',')::int2[]) AS r(item, type, location, flag, runs, me, te)), " ++
        "kept AS (INSERT INTO character_blueprints (character_id, read, item_id, type_id, location_id, flag, runs, material_efficiency, time_efficiency) " ++
        "SELECT cur.character_id, $3, r.item, r.type, r.location, r.flag, r.runs, r.me, r.te FROM cur, rows r " ++
        "ON CONFLICT (character_id, read, item_id) DO NOTHING), " ++ stations("rows") ++ "SELECT character_id FROM cur",
    &.{ .int8, .int8, .int8, .text, .text, .text, .text, .text, .text, .text },
    &.{.int8},
);

/// Up to `wanted_max` items of character $1's read $2 past item $3 that a pilot can name:
/// unpacked ships and containers, by the static data. In item order, through the key.
pub const NamesWanted = query.Statement(
    std.fmt.comptimePrint("SELECT i.item_id FROM character_items i JOIN sde_types t ON t.id = i.type_id " ++
        "JOIN sde_groups g ON g.id = t.group_id WHERE i.character_id = $1 AND i.read = $2 AND i.item_id > $3 " ++
        "AND i.singleton AND (g.category_id = {d} OR g.id IN ({s})) ORDER BY i.item_id LIMIT {d}", .{ ship_category, container_groups, wanted_max }),
    &.{ .int8, .int8, .int8 },
    &.{.int8},
);

/// Names under read $3: lists of item IDs $4 and names $5, between which goes
/// src/esi/names.zig's separator.
pub const StoreNames = query.Statement(
    guard ++ current ++ std.fmt.comptimePrint("kept AS (INSERT INTO character_item_names (character_id, read, item_id, name) " ++
        "SELECT cur.character_id, $3, n.item, n.name FROM cur, unnest(string_to_array($4, ',')::int8[], string_to_array($5, chr({d}))) " ++
        "AS n(item, name) ON CONFLICT (character_id, read, item_id) DO NOTHING) SELECT character_id FROM cur", .{names.separator}),
    &.{ .int8, .int8, .int8, .text, .text },
    &.{.int8},
);

/// The esi_reads row that vouches for a read, its Expires $4 (Unix seconds), from the
/// characters `from` selects.
fn vouch(comptime from: []const u8, comptime read_at: []const u8) []const u8 {
    comptime assert(from.len > 0 and read_at.len > 0);
    return std.fmt.comptimePrint("vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
        "SELECT {d}, character_id, 0, NULL, to_timestamp($4), {s}, NULL FROM {s} ON CONFLICT (route, subject, page) DO UPDATE SET " ++
        "etag = NULL, expires_at = EXCLUDED.expires_at, read_at = EXCLUDED.read_at, refused_at = NULL RETURNING subject) ", .{ route_number, read_at, from });
}

/// A subquery for the one row of `table` of character $1's read $3 and item `key`, run
/// once per row through the table's key, which LIMIT makes Postgres do. Reason: the
/// planner can't know how many rows a read holds and expects about one, so a plain join may
/// compare every item with every other: seconds for 10,000 items, minutes for 100,000.
fn lookup(comptime table: []const u8, comptime columns: []const u8, comptime key: []const u8) []const u8 {
    comptime assert(table.len > 0 and columns.len > 0);
    comptime assert(key.len > 0);
    return "LATERAL (SELECT " ++ columns ++ " FROM " ++ table ++ " i WHERE i.character_id = $1 AND i.read = $3 AND i.item_id = " ++ key ++ " LIMIT 1)";
}

/// Read $3's rows before they are grouped: every item, and every blueprint that isn't one
/// (it may be in a running job). Only for the characters `cur` selects.
const fill_source = "src AS (SELECT it.item_id, it.type_id, it.location_id, it.flag, greatest(it.quantity, 1)::int8 AS quantity, " ++
    "own.name AS own, b.runs, b.material_efficiency AS me, b.time_efficiency AS te, false AS in_job FROM cur JOIN character_items it " ++
    "ON it.character_id = cur.character_id AND it.read = $3 LEFT JOIN " ++
    lookup("character_blueprints", "i.runs, i.material_efficiency, i.time_efficiency", "it.item_id") ++ " b ON true LEFT JOIN " ++
    lookup("character_item_names", "i.name", "it.item_id") ++ " own ON true " ++
    "UNION ALL SELECT b.item_id, b.type_id, b.location_id, b.flag, 1, NULL, b.runs, b.material_efficiency, b.time_efficiency, true " ++
    "FROM cur JOIN character_blueprints b ON b.character_id = cur.character_id AND b.read = $3 LEFT JOIN " ++
    lookup("character_items", "i.item_id", "b.item_id") ++ " x ON true WHERE x.item_id IS NULL), ";

/// The places of the items that hold others, walked up from each of them alone, at most
/// one step past `place_steps_max`: the walk's last step is the place, unless it went that
/// far. Only the page's rows keep them (migration 26 dropped the table that kept each).
const fill_places = "held AS (SELECT h.*, n.name FROM (SELECT DISTINCT location_id FROM src) l CROSS JOIN " ++
    lookup("character_items", "i.item_id, i.type_id, i.location_id, i.flag", "l.location_id") ++ " h LEFT JOIN " ++
    lookup("character_item_names", "i.name", "l.location_id") ++ " n ON true), " ++
    "walk (item, type, name, at, flag, steps) AS (SELECT item_id, type_id, name, location_id, flag, 1 FROM held UNION ALL " ++
    "SELECT w.item, w.type, w.name, p.location_id, p.flag, w.steps + 1 FROM walk w CROSS JOIN " ++
    lookup("character_items", "i.location_id, i.flag", "w.at") ++ std.fmt.comptimePrint(" p WHERE w.steps <= {[steps]d}), " ++
    "ends AS (SELECT DISTINCT ON (w.item) w.item, w.type, w.name, CASE WHEN w.steps <= {[steps]d} THEN w.at END AS place_id, " ++
    "CASE WHEN w.steps <= {[steps]d} THEN w.flag END AS flag, CASE WHEN w.steps <= {[steps]d} THEN w.steps END AS steps " ++
    "FROM walk w ORDER BY w.item, w.steps DESC), ", .{ .steps = place_steps_max });

/// The read's rows for the page: the source's, each with its holder's type, name and place
/// when an item holds it, grouped, with names. A holder reaches the rows it holds through a
/// window over their common location, never a join, for `lookup`'s reason.
const fill_rows = "mixed AS (SELECT s.*, NULL::int4 AS h_type, NULL::text AS h_name, NULL::int8 AS h_at, NULL::text AS h_flag, " ++
    "NULL::int4 AS h_steps FROM src s UNION ALL SELECT NULL, NULL, e.item, NULL, NULL, NULL, NULL, NULL, NULL, NULL, " ++
    "e.type, e.name, e.place_id, e.flag, e.steps FROM ends e), " ++
    "at AS (SELECT m.*, max(m.h_type) OVER l AS holder_type, max(m.h_name) OVER l AS holder_name, max(m.h_at) OVER l AS held_at, " ++
    "max(m.h_flag) OVER l AS held_flag, coalesce(max(m.h_steps) OVER l > 1, false) AS deeper FROM mixed m WINDOW l AS (PARTITION BY m.location_id)), " ++
    "kinds AS (SELECT a.*, " ++ placeOf("a.spot", "a.spot_flag") ++ " AS place FROM (SELECT t.*, " ++
    "CASE WHEN t.holder_type IS NULL THEN t.location_id ELSE t.held_at END AS spot, " ++
    "CASE WHEN t.holder_type IS NULL THEN t.flag ELSE t.held_flag END AS spot_flag FROM at t WHERE t.item_id IS NOT NULL) a), " ++
    "grouped AS (SELECT type_id, own, place, CASE WHEN place IN (1, 2, 4, 6) THEN spot ELSE 0 END AS place_id, holder_type, holder_name, " ++
    "deeper, runs, me, te, in_job, sum(quantity)::int8 AS quantity, count(*)::int4 AS stacks, min(item_id) AS first_id FROM kinds " ++
    "GROUP BY 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11), " ++
    "ranked AS (INSERT INTO character_item_rows (character_id, read, first_id, type_id, type_name, group_name, own_name, place, place_id, " ++
    "system_name, holder_type, holder_type_name, holder_name, deeper, runs, material_efficiency, time_efficiency, in_job, quantity, stacks, words) " ++
    "SELECT $1, $3, g.first_id, g.type_id, t.name, gr.name, g.own, g.place, g.place_id, sy.name, g.holder_type, ht.name, g.holder_name, " ++
    "g.deeper, g.runs, g.me, g.te, g.in_job, g.quantity, g.stacks, lower(concat_ws(' ', coalesce(t.name, 'Type ' || g.type_id), gr.name, " ++
    "g.own, ht.name, g.holder_name)) FROM grouped g LEFT JOIN sde_types t ON t.id = g.type_id LEFT JOIN sde_groups gr ON gr.id = t.group_id " ++
    "LEFT JOIN sde_types ht ON ht.id = g.holder_type LEFT JOIN sde_systems sy ON g.place = 2 AND sy.id = g.place_id " ++
    "ON CONFLICT (character_id, read, first_id) DO NOTHING), ";

/// The last statement of a whole read $3: it is shown from now, every other read's rows
/// go, its rows for the page are filled in, and its Expires is $4.
pub const Switch = query.Statement(
    "WITH RECURSIVE " ++ guard["WITH ".len..] ++ "cur AS (UPDATE character_inventory i SET shown = $3, shown_at = now(), failure = NULL FROM ok " ++
        "WHERE i.character_id = ok.character_id AND i.latest = $3 RETURNING i.character_id), " ++
        dropOthers("cur", "$3") ++ ", " ++ fill_source ++ fill_places ++ fill_rows ++ vouch("cur", "now()") ++ "SELECT subject FROM vouched",
    &.{ .int8, .int8, .int8, .int8 },
    &.{.int8},
);

/// When a read that stopped counts as made. The plan asks again `inventory_read_gap_s` after
/// that: a whole gap on for a character with too much to show, since asking again changes
/// nothing, but `inventory_retry_s` on when EVE didn't answer.
const stopped_at = std.fmt.comptimePrint("CASE WHEN $3 = {d} THEN now() - interval '{d} seconds' ELSE now() END", .{
    @backingInt(Failure.failed), constants.inventory_read_gap_s - constants.inventory_retry_s,
});

/// Read $5 given up for `Failure` $3, while it is still the latest: the shown set stays,
/// the failure is noted for the page, and nothing is asked again before Expires $4 or the
/// time `stopped_at` leaves.
pub const Stop = query.Statement(
    guard ++ "cur AS (UPDATE character_inventory i SET failure = $3 FROM ok WHERE i.character_id = ok.character_id " ++
        "AND i.latest = $5 RETURNING i.character_id), " ++ vouch("cur", stopped_at) ++ "SELECT subject FROM vouched",
    &.{ .int8, .int8, .int2, .int8, .int8 },
    &.{.int8},
);

// ---- Parameters --------------------------------------------------------------------------

/// Bytes a page's lists take at their longest: per row, an item ID and a location of up to
/// 19 digits, a type of up to 10, a quantity of up to 11 with its sign, a flag, a t or f,
/// each with its comma.
const item_row_max: u32 = 20 + 11 + 12 + 20 + (inventory.flag_size_max + 1) + 2;
/// Per blueprint: item ID, type, location, flag, runs (11), two efficiencies (3 each).
const blueprint_row_max: u32 = 20 + 11 + 20 + (inventory.flag_size_max + 1) + 12 + 4 + 4;
/// Per name: an item ID and a name, each with its separator.
const name_row_max: u32 = 20 + inventory.name_size_max + 1;

/// Bytes `Texts` holds: the longest of a page of assets, of blueprints and of names.
pub const texts_size_max: u32 = @max(
    inventory.page_rows_max * item_row_max,
    inventory.page_rows_max * blueprint_row_max,
    inventory.names_ids_max * name_row_max,
);

comptime {
    // A statement's text and parameters, with the protocol's framing, fit one send.
    const longest_text = @max(StoreItems.text.len, StoreBlueprints.text.len, StoreNames.text.len);
    assert(texts_size_max + longest_text + 1024 <= constants.postgres_send_size_max);
}

/// The lists one statement sends, written one after another into one buffer.
pub const Texts = struct {
    len: u32 = 0,
    bytes: [texts_size_max]u8 = undefined,

    /// Writes `values` of `rows`, each by `format` and `get`, separated by `separator`; returns
    /// the list's text.
    fn list(texts: *Texts, rows: anytype, separator: u8, comptime get: anytype) []const u8 {
        assert(texts.len <= texts_size_max);
        // Every list of one statement at its longest: a page of assets, of blueprints, or of names.
        comptime assert(@max(inventory.page_rows_max * @max(item_row_max, blueprint_row_max),
            inventory.names_ids_max * name_row_max) <= texts.bytes.len);
        const start = texts.len;
        var writer: std.Io.Writer = .fixed(texts.bytes[texts.len..]);
        for (rows, 0..) |*row, index| {
            if (index > 0) writer.writeByte(separator) catch unreachable;
            get(row, &writer) catch unreachable;
        }
        texts.len += @intCast(writer.end);
        assert(texts.len <= texts_size_max);
        return texts.bytes[start..texts.len];
    }
};

pub fn userValue(user_id: u64) query.Value {
    assert(user_id > 0 and user_id <= std.math.maxInt(i64));
    const value: query.Value = .{ .int8 = @intCast(user_id) };
    assert(value.int8 > 0);
    return value;
}

pub fn characterValue(character_id: u32) query.Value {
    assert(character_id >= 1 and character_id <= route.id_max);
    const value: query.Value = .{ .int8 = character_id };
    assert(value.int8 >= 1);
    return value;
}

pub fn readValue(read: i64) query.Value {
    assert(read >= 1);
    const value: query.Value = .{ .int8 = read };
    assert(value.int8 == read);
    return value;
}

pub fn beginParameters(character_id: u32, user_id: u64) Begin.Parameters {
    const parameters: Begin.Parameters = .{ characterValue(character_id), userValue(user_id) };
    assert(parameters.len == Begin.parameter_types.len);
    assert(parameters[0].?.int8 == character_id);
    return parameters;
}

fn writeItemId(row: anytype, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}", .{row.item_id});
}
fn writeType(row: anytype, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}", .{row.type_id});
}
fn writeLocation(row: anytype, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}", .{row.location_id});
}
fn writeFlag(row: anytype, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(row.flag.slice());
}
fn writeQuantity(row: *const inventory.Item, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}", .{row.quantity});
}
fn writeSingleton(row: *const inventory.Item, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeByte(if (row.singleton) 't' else 'f');
}
fn writeRuns(row: *const inventory.Blueprint, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}", .{row.runs});
}
fn writeMaterial(row: *const inventory.Blueprint, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}", .{row.material_efficiency});
}
fn writeTime(row: *const inventory.Blueprint, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{d}", .{row.time_efficiency});
}
fn writeName(row: *const inventory.Name, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll(row.slice());
}

pub fn itemsParameters(character_id: u32, user_id: u64, read: i64, rows: []const inventory.Item, texts: *Texts) StoreItems.Parameters {
    assert(rows.len <= inventory.page_rows_max);
    texts.len = 0;
    const parameters: StoreItems.Parameters = .{
        characterValue(character_id),                      userValue(user_id),                            readValue(read),
        .{ .text = texts.list(rows, ',', writeItemId) },   .{ .text = texts.list(rows, ',', writeType) }, .{ .text = texts.list(rows, ',', writeQuantity) },
        .{ .text = texts.list(rows, ',', writeLocation) }, .{ .text = texts.list(rows, ',', writeFlag) }, .{ .text = texts.list(rows, ',', writeSingleton) },
    };
    assert(texts.len <= rows.len * item_row_max);
    return parameters;
}

pub fn blueprintsParameters(character_id: u32, user_id: u64, read: i64, rows: []const inventory.Blueprint, texts: *Texts) StoreBlueprints.Parameters {
    assert(rows.len <= inventory.page_rows_max);
    texts.len = 0;
    const parameters: StoreBlueprints.Parameters = .{
        characterValue(character_id),                    userValue(user_id),                            readValue(read),
        .{ .text = texts.list(rows, ',', writeItemId) }, .{ .text = texts.list(rows, ',', writeType) }, .{ .text = texts.list(rows, ',', writeLocation) },
        .{ .text = texts.list(rows, ',', writeFlag) },   .{ .text = texts.list(rows, ',', writeRuns) }, .{ .text = texts.list(rows, ',', writeMaterial) },
        .{ .text = texts.list(rows, ',', writeTime) },
    };
    assert(texts.len <= rows.len * blueprint_row_max);
    return parameters;
}

pub fn wantedParameters(character_id: u32, read: i64, after: u64) NamesWanted.Parameters {
    assert(after <= route.item_id_max);
    const parameters: NamesWanted.Parameters = .{ characterValue(character_id), readValue(read), .{ .int8 = @intCast(after) } };
    assert(parameters[2].?.int8 >= 0);
    return parameters;
}

pub fn namesParameters(character_id: u32, user_id: u64, read: i64, rows: []const inventory.Name, texts: *Texts) StoreNames.Parameters {
    assert(rows.len >= 1 and rows.len <= inventory.names_ids_max);
    texts.len = 0;
    const parameters: StoreNames.Parameters = .{
        characterValue(character_id),                    userValue(user_id),                                        readValue(read),
        .{ .text = texts.list(rows, ',', writeItemId) }, .{ .text = texts.list(rows, names.separator, writeName) },
    };
    assert(texts.len <= rows.len * name_row_max);
    return parameters;
}

pub fn switchParameters(character_id: u32, user_id: u64, read: i64, expires: i64) Switch.Parameters {
    const parameters: Switch.Parameters = .{ characterValue(character_id), userValue(user_id), readValue(read), .{ .int8 = expires } };
    assert(parameters[2].?.int8 >= 1);
    assert(parameters[3].?.int8 == expires);
    return parameters;
}

pub fn stopParameters(character_id: u32, user_id: u64, read: i64, failure: Failure, expires: i64) Stop.Parameters {
    const parameters: Stop.Parameters = .{ characterValue(character_id), userValue(user_id), .{ .int2 = @backingInt(failure) }, .{ .int8 = expires }, readValue(read) };
    assert(parameters[2].?.int2 >= 1);
    assert(parameters[3].?.int8 == expires);
    return parameters;
}

pub const RowError = error{
    /// A read number or item ID read back null, not 8 bytes, or out of range.
    RowInvalid,
};

/// A read number or item ID read back: a positive int8.
pub fn decodePositive(field: ?[]const u8) RowError!u64 {
    const bytes = field orelse return error.RowInvalid;
    if (bytes.len != 8) return error.RowInvalid;
    const value = std.mem.readInt(i64, bytes[0..8], .big);
    return if (value >= 1) @intCast(value) else error.RowInvalid;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

fn contains(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

test "inventory store: every store is guarded on every scope and the tick, and on the latest read" {
    inline for (.{ StoreItems, StoreBlueprints, StoreNames }) |Statement| {
        try testing.expect(std.mem.startsWith(u8, Statement.text, guard));
        try testing.expect(contains(Statement.text, "AND t.scopes & 448 = 448 FOR SHARE OF t, f"));
        try testing.expect(contains(Statement.text, "f.feature = 3"));
        try testing.expect(contains(Statement.text, "WHERE i.latest = $3"));
        try testing.expect(contains(Statement.text, "ON CONFLICT (character_id, read, item_id) DO NOTHING"));
    }
    inline for (.{ Begin, Stop }) |Statement| try testing.expect(std.mem.startsWith(u8, Statement.text, guard));
    try testing.expect(std.mem.startsWith(u8, Switch.text, "WITH RECURSIVE " ++ guard["WITH ".len..]));
    try testing.expect(contains(Switch.text, "WHERE w.steps <= 8)"));
    // Every other row of the read is found through its key, one at a time (`lookup`).
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, Switch.text, "i.character_id = $1 AND i.read = $3 AND i.item_id = "));
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, Switch.text, " LIMIT 1) "));
    try testing.expect(contains(Switch.text, "DELETE FROM character_item_rows d USING cur x"));
    try testing.expect(contains(Begin.text, "DELETE FROM character_item_rows d USING began x"));
    // Migration 26 dropped the places' table: nothing writes it any more.
    try testing.expect(!contains(Switch.text, "character_item_places") and !contains(Begin.text, "character_item_places"));
    try testing.expect(contains(Switch.text, "AND i.latest = $3 RETURNING"));
    try testing.expect(contains(Switch.text, "d.read <> $3"));
    try testing.expect(contains(Begin.text, "d.read <> x.shown"));
    try testing.expect(contains(Switch.text, "SELECT 9, character_id, 0, NULL, to_timestamp($4)"));
    try testing.expect(contains(StoreItems.text, "INSERT INTO eve_names"));
    try testing.expect(contains(StoreBlueprints.text, "BETWEEN 60000000 AND 63999999"));
    try testing.expect(contains(NamesWanted.text, "g.category_id = 6 OR g.id IN (12, 340, 448, 649)) ORDER BY i.item_id LIMIT 500"));
    try testing.expect(contains(StoreNames.text, "chr(31)"));
}

test "inventory store: migration 23 keeps places, and forgets them with the rest" {
    try testing.expect(contains(places_sql, "steps int2 CHECK (steps BETWEEN 1 AND 8)"));
    try testing.expect(contains(places_sql, "DELETE FROM character_item_places WHERE character_id = ANY (ids);"));
    try testing.expect(contains(places_sql, "DELETE FROM esi_reads WHERE route = 9 AND subject = ANY (ids);"));
    try testing.expect(std.mem.endsWith(u8, places_sql, "UPDATE character_inventory SET shown = 0, shown_at = NULL;\nDELETE FROM esi_reads WHERE route = 9"));
}

test "inventory store: migration 22 lets esi_reads hold the read, and forgets it with the rest" {
    try testing.expect(contains(schema_sql, "CHECK (route BETWEEN 0 AND 6 OR route IN (8, 9))"));
    try testing.expect(contains(schema_sql, "DELETE FROM esi_reads WHERE route = 9 AND subject = ANY (ids);"));
    try testing.expect(contains(schema_sql, "IF OLD.feature = 3 THEN"));
    try testing.expect(contains(schema_sql, "octet_length(flag) BETWEEN 1 AND 40"));
    try testing.expect(contains(schema_sql, "octet_length(name) BETWEEN 1 AND 192"));
    for ([_][]const u8{ "AFTER DELETE ON esi_tokens", "AFTER DELETE ON characters", "AFTER DELETE ON user_features", "AFTER UPDATE OF scopes ON esi_tokens" }) |trigger| {
        try testing.expect(contains(schema_sql, trigger));
    }
}

fn item(id: u64, flag: []const u8, singleton: bool) inventory.Item {
    var row: inventory.Item = .{ .item_id = id, .location_id = 60003760, .type_id = 587, .quantity = -2, .singleton = singleton, .flag = .{} };
    @memcpy(row.flag.bytes[0..flag.len], flag);
    row.flag.len = @intCast(flag.len);
    return row;
}

test "inventory store: a page's lists line up row by row" {
    const static = struct {
        var texts: Texts = .{};
    };
    const rows = [_]inventory.Item{ item(1, "Hangar", true), item(route.item_id_max, "Cargo", false) };
    const parameters = itemsParameters(90000001, 4, 2, &rows, &static.texts);
    try testing.expectEqual(@as(i64, 90000001), parameters[0].?.int8);
    try testing.expectEqual(@as(i64, 2), parameters[2].?.int8);
    try testing.expectEqualStrings("1,9223372036854775807", parameters[3].?.text);
    try testing.expectEqualStrings("587,587", parameters[4].?.text);
    try testing.expectEqualStrings("-2,-2", parameters[5].?.text);
    try testing.expectEqualStrings("60003760,60003760", parameters[6].?.text);
    try testing.expectEqualStrings("Hangar,Cargo", parameters[7].?.text);
    try testing.expectEqualStrings("t,f", parameters[8].?.text);
    const empty = itemsParameters(90000001, 4, 2, &.{}, &static.texts);
    try testing.expectEqualStrings("", empty[3].?.text);
    try testing.expectEqual(@as(u32, 0), static.texts.len);
}

test "inventory store: a full page at its longest fits the texts" {
    const static = struct {
        var texts: Texts = .{};
        var items: [inventory.page_rows_max]inventory.Item = undefined;
        var blueprints: [inventory.page_rows_max]inventory.Blueprint = undefined;
        var names: [inventory.names_ids_max]inventory.Name = undefined;
    };
    const flag = &@as([inventory.flag_size_max]u8, @splat('F'));
    for (&static.items) |*row| {
        row.* = item(route.item_id_max, flag, true);
        row.type_id = route.id_max;
        row.location_id = route.item_id_max;
        row.quantity = std.math.minInt(i32);
    }
    _ = itemsParameters(1, 1, 1, &static.items, &static.texts);
    try testing.expectEqual(inventory.page_rows_max * item_row_max - 6, static.texts.len);
    for (&static.blueprints) |*row| {
        row.* = .{ .item_id = route.item_id_max, .location_id = route.item_id_max, .type_id = route.id_max, .runs = std.math.maxInt(i32), .material_efficiency = 100, .time_efficiency = 100, .flag = .{} };
        @memcpy(row.flag.bytes[0..flag.len], flag);
        row.flag.len = flag.len;
    }
    const parameters = blueprintsParameters(1, 1, 1, &static.blueprints, &static.texts);
    try testing.expectEqual(@as(usize, inventory.page_rows_max * 4 - 1), parameters[8].?.text.len);
    for (&static.names) |*row| {
        row.* = .{ .item_id = route.item_id_max, .len = inventory.name_size_max, .bytes = @splat('n') };
    }
    const named = namesParameters(1, 1, 1, &static.names, &static.texts);
    try testing.expectEqual(@as(usize, inventory.names_ids_max * (inventory.name_size_max + 1) - 1), named[4].?.text.len);
}

test "inventory store: a read number read back must be a positive int8" {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, 7, .big);
    try testing.expectEqual(@as(u64, 7), try decodePositive(&bytes));
    std.mem.writeInt(i64, &bytes, 0, .big);
    try testing.expectError(error.RowInvalid, decodePositive(&bytes));
    std.mem.writeInt(i64, &bytes, -1, .big);
    try testing.expectError(error.RowInvalid, decodePositive(&bytes));
    try testing.expectError(error.RowInvalid, decodePositive(null));
    try testing.expectError(error.RowInvalid, decodePositive(bytes[0..4]));
}
