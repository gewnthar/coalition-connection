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
    /// is an hour on, as after a whole one.
    failed = 3,
};

/// The static data's category of ships, and its groups of containers a pilot can name.
const ship_category: u32 = 6;
const container_groups = "12, 340, 448, 649";

comptime {
    assert(scope_mask == (scopes.bitOf("esi-assets.read_assets.v1").? | scopes.bitOf("esi-characters.read_blueprints.v1").?));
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

/// The lock every store takes first, as src/esi/character_store.zig's: the character's
/// token and its person's tick, while the character is person $2's and its token holds
/// both scopes.
const guard = std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
    "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {d} WHERE t.character_id = $1 AND c.user_id = $2 " ++
    "AND t.scopes & {d} = {d} FOR SHARE OF t, f), ", .{ feature_id, scope_mask, scope_mask });

/// The guarded character while read $3 is still its latest.
const current = "cur AS (SELECT i.character_id FROM character_inventory i JOIN ok ON ok.character_id = i.character_id " ++
    "WHERE i.latest = $3), ";

/// Deletes the rows of every read but `keep` for the characters `from` selects.
fn dropOthers(comptime from: []const u8, comptime keep: []const u8) []const u8 {
    var text: []const u8 = "";
    for (.{ "character_items", "character_blueprints", "character_item_names" }, 0..) |table, index| {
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
fn vouch(comptime from: []const u8) []const u8 {
    return std.fmt.comptimePrint("vouched AS (INSERT INTO esi_reads (route, subject, page, etag, expires_at, read_at, refused_at) " ++
        "SELECT {d}, character_id, 0, NULL, to_timestamp($4), now(), NULL FROM {s} ON CONFLICT (route, subject, page) DO UPDATE SET " ++
        "etag = NULL, expires_at = EXCLUDED.expires_at, read_at = now(), refused_at = NULL RETURNING subject) ", .{ route_number, from });
}

/// The last statement of a whole read $3: it is shown from now, every other read's rows
/// go, and its Expires is $4.
pub const Switch = query.Statement(
    guard ++ "cur AS (UPDATE character_inventory i SET shown = $3, shown_at = now(), failure = NULL FROM ok " ++
        "WHERE i.character_id = ok.character_id AND i.latest = $3 RETURNING i.character_id), " ++
        dropOthers("cur", "$3") ++ ", " ++ vouch("cur") ++ "SELECT subject FROM vouched",
    &.{ .int8, .int8, .int8, .int8 },
    &.{.int8},
);

/// Read $5 given up for `Failure` $3, while it is still the latest: the shown set stays,
/// the failure is noted for the page, and nothing is asked again before Expires $4 or an
/// hour after now.
pub const Stop = query.Statement(
    guard ++ "cur AS (UPDATE character_inventory i SET failure = $3 FROM ok WHERE i.character_id = ok.character_id " ++
        "AND i.latest = $5 RETURNING i.character_id), " ++ vouch("cur") ++ "SELECT subject FROM vouched",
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

fn userValue(user_id: u64) query.Value {
    assert(user_id > 0 and user_id <= std.math.maxInt(i64));
    const value: query.Value = .{ .int8 = @intCast(user_id) };
    assert(value.int8 > 0);
    return value;
}

fn characterValue(character_id: u32) query.Value {
    assert(character_id >= 1 and character_id <= route.id_max);
    const value: query.Value = .{ .int8 = character_id };
    assert(value.int8 >= 1);
    return value;
}

fn readValue(read: i64) query.Value {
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

test "inventory store: every store is guarded on both scopes and the tick, and on the latest read" {
    inline for (.{ StoreItems, StoreBlueprints, StoreNames }) |Statement| {
        try testing.expect(std.mem.startsWith(u8, Statement.text, guard));
        try testing.expect(contains(Statement.text, "AND t.scopes & 192 = 192 FOR SHARE OF t, f"));
        try testing.expect(contains(Statement.text, "f.feature = 3"));
        try testing.expect(contains(Statement.text, "WHERE i.latest = $3"));
        try testing.expect(contains(Statement.text, "ON CONFLICT (character_id, read, item_id) DO NOTHING"));
    }
    inline for (.{ Begin, Switch, Stop }) |Statement| try testing.expect(std.mem.startsWith(u8, Statement.text, guard));
    try testing.expect(contains(Switch.text, "AND i.latest = $3 RETURNING"));
    try testing.expect(contains(Switch.text, "d.read <> $3"));
    try testing.expect(contains(Begin.text, "d.read <> x.shown"));
    try testing.expect(contains(Switch.text, "SELECT 9, character_id, 0, NULL, to_timestamp($4)"));
    try testing.expect(contains(StoreItems.text, "INSERT INTO eve_names"));
    try testing.expect(contains(StoreBlueprints.text, "BETWEEN 60000000 AND 63999999"));
    try testing.expect(contains(NamesWanted.text, "g.category_id = 6 OR g.id IN (12, 340, 448, 649)) ORDER BY i.item_id LIMIT 500"));
    try testing.expect(contains(StoreNames.text, "chr(31)"));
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
