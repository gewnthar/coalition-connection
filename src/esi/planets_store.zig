//! What planets reads keep in Postgres (roadmap core 75): migration 29's tables of
//! colonies, and the statements that store a read colony by colony and switch to it only
//! once it is whole.
//!
//! Job:
//!   A read takes a new read number (`Begin`), which also deletes the rows of every read
//!   but the one shown. Each colony is stored under that number with its pins and their
//!   contents (`StoreColony`), one statement a colony. `Switch` is the last statement: it
//!   makes the number the one shown, deletes every older row, and writes the esi_reads row
//!   that vouches for the read. A read that fails before it leaves the shown set as it was,
//!   so a page never shows half a read.
//!
//!   Every store locks the character's token and its person's tick of Planets first, and
//!   writes only while the token holds the scope and the read number is still the latest;
//!   one that writes nothing tells the job the character, its token or its tick went.
//!   `Stop` notes why a read was given up (too many colonies, pins or contents, or a failed
//!   answer), for the page to tell, and asks nothing again before the Expires ESI gave.
//!
//!   esi_reads has no link to characters, so triggers delete everything read for a
//!   character, with its esi_reads row, whenever the character, its token or its person's
//!   tick goes; a new grant clears a refused mark.
//!
//! Inputs:
//!   Parsed colonies and layouts; read numbers read back (untrusted, decoded with named
//!   errors).
//!
//! Outputs:
//!   Statement texts and their parameters, written into a `Texts`.
//!
//! Limits (src/constants.zig):
//!   planets_colonies_max, planets_pins_max, planets_layout_contents_max,
//!   postgres_send_size_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const scopes = @import("../sso/scopes.zig");
const features = @import("../users/features.zig");
const route = @import("route.zig");
const planets = @import("planets.zig");
const inventory_store = @import("inventory_store.zig");

/// The feature whose tick lets planets be read.
pub const feature_id: u8 = 4;
/// The route whose esi_reads row vouches for a whole read: the list's.
pub const route_number: u8 = @backingInt(route.Route.planets);
/// The scope a read needs.
pub const scope_mask: scopes.Mask = (features.byId(feature_id) catch unreachable).scopes;

/// Why a read was given up, kept for the page to tell.
pub const Failure = enum(u8) {
    /// More colonies, pins or contents than the limits allow.
    too_many = 1,
    /// An answer failed or couldn't be read: the next read is an hour on.
    failed = 2,
};

comptime {
    assert(scope_mask == scopes.bitOf("esi-planets.manage_planets.v1").?);
    // The routes esi_reads took before, and this one.
    assert(route_number == 15 and inventory_store.route_number == 9);
}

/// Migration 29's tables of colonies, with the triggers that forget them.
pub const schema_sql = std.fmt.comptimePrint(
    \\ALTER TABLE esi_reads DROP CONSTRAINT esi_reads_route_check,
    \\    ADD CONSTRAINT esi_reads_route_check CHECK (route BETWEEN 0 AND 6 OR route IN (8, {[inventory]d}, {[route]d}));
    \\CREATE TABLE character_planets (
    \\    character_id int8 PRIMARY KEY REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    shown int8 NOT NULL CHECK (shown >= 0),
    \\    latest int8 NOT NULL CHECK (latest >= 1 AND latest >= shown),
    \\    shown_at timestamptz,
    \\    failure int2 CHECK (failure BETWEEN 1 AND 2),
    \\    CHECK ((shown = 0) = (shown_at IS NULL))
    \\);
    \\CREATE TABLE planet_colonies (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    planet_id int8 NOT NULL CHECK (planet_id > 0),
    \\    planet_type int2 NOT NULL CHECK (planet_type BETWEEN 0 AND {[types]d}),
    \\    system_id int8 NOT NULL CHECK (system_id > 0),
    \\    level int2 NOT NULL CHECK (level BETWEEN 0 AND {[level]d}),
    \\    last_update timestamptz NOT NULL,
    \\    PRIMARY KEY (character_id, read, planet_id)
    \\);
    \\CREATE TABLE planet_pins (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    planet_id int8 NOT NULL CHECK (planet_id > 0),
    \\    pin_id int8 NOT NULL CHECK (pin_id > 0),
    \\    type_id int4 NOT NULL CHECK (type_id > 0),
    \\    schematic_id int4 CHECK (schematic_id > 0),
    \\    last_cycle_start timestamptz,
    \\    product_type_id int4 CHECK (product_type_id > 0),
    \\    cycle_s int4 CHECK (cycle_s BETWEEN 1 AND {[cycle]d}),
    \\    qty_per_cycle int4 CHECK (qty_per_cycle >= 0),
    \\    expiry_at timestamptz,
    \\    CHECK ((product_type_id IS NULL) = (cycle_s IS NULL) AND (product_type_id IS NULL) = (qty_per_cycle IS NULL)),
    \\    PRIMARY KEY (character_id, read, planet_id, pin_id)
    \\);
    \\CREATE TABLE planet_contents (
    \\    character_id int8 NOT NULL REFERENCES characters (character_id) ON DELETE CASCADE,
    \\    read int8 NOT NULL CHECK (read >= 1),
    \\    planet_id int8 NOT NULL CHECK (planet_id > 0),
    \\    pin_id int8 NOT NULL CHECK (pin_id > 0),
    \\    type_id int4 NOT NULL CHECK (type_id > 0),
    \\    amount int8 NOT NULL CHECK (amount BETWEEN 0 AND {[amount]d}),
    \\    PRIMARY KEY (character_id, read, planet_id, pin_id, type_id)
    \\);
    \\CREATE FUNCTION character_planets_forget(ids int8[]) RETURNS void LANGUAGE sql AS $forget$
    \\    DELETE FROM planet_contents WHERE character_id = ANY (ids);
    \\    DELETE FROM planet_pins WHERE character_id = ANY (ids);
    \\    DELETE FROM planet_colonies WHERE character_id = ANY (ids);
    \\    DELETE FROM character_planets WHERE character_id = ANY (ids);
    \\    DELETE FROM esi_reads WHERE route = {[route]d} AND subject = ANY (ids);
    \\$forget$;
    \\CREATE FUNCTION character_planets_gone() RETURNS trigger LANGUAGE plpgsql AS $gone$
    \\BEGIN
    \\    PERFORM character_planets_forget(ARRAY[OLD.character_id]);
    \\    RETURN NULL;
    \\END
    \\$gone$;
    \\CREATE TRIGGER character_planets_token_gone AFTER DELETE ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_planets_gone();
    \\CREATE TRIGGER character_planets_character_gone AFTER DELETE ON characters
    \\    FOR EACH ROW EXECUTE FUNCTION character_planets_gone();
    \\CREATE FUNCTION character_planets_unticked() RETURNS trigger LANGUAGE plpgsql AS $unticked$
    \\BEGIN
    \\    IF OLD.feature = {[feature]d} THEN
    \\        PERFORM character_planets_forget(ARRAY(SELECT character_id FROM characters WHERE user_id = OLD.user_id));
    \\    END IF;
    \\    RETURN NULL;
    \\END
    \\$unticked$;
    \\CREATE TRIGGER character_planets_tick_gone AFTER DELETE ON user_features
    \\    FOR EACH ROW EXECUTE FUNCTION character_planets_unticked();
    \\CREATE FUNCTION character_planets_granted() RETURNS trigger LANGUAGE plpgsql AS $granted$
    \\BEGIN
    \\    UPDATE esi_reads SET refused_at = NULL WHERE route = {[route]d} AND subject = NEW.character_id
    \\        AND refused_at IS NOT NULL;
    \\    RETURN NULL;
    \\END
    \\$granted$;
    \\CREATE TRIGGER character_planets_regranted AFTER UPDATE OF scopes ON esi_tokens
    \\    FOR EACH ROW EXECUTE FUNCTION character_planets_granted()
, .{
    .route = route_number,
    .inventory = inventory_store.route_number,
    .types = std.enums.values(planets.PlanetType).len - 1,
    .level = planets.level_max,
    .cycle = planets.cycle_max_s,
    .amount = planets.amount_max,
    .feature = feature_id,
});

/// The lock every store takes first: the character's token and its person's tick, while
/// the character is person $2's and its token holds the scope.
pub const guard = std.fmt.comptimePrint("WITH ok AS (SELECT t.character_id FROM esi_tokens t JOIN characters c ON c.character_id = t.character_id " ++
    "JOIN user_features f ON f.user_id = c.user_id AND f.feature = {d} WHERE t.character_id = $1 AND c.user_id = $2 " ++
    "AND t.scopes & {d} = {d} FOR SHARE OF t, f), ", .{ feature_id, scope_mask, scope_mask });

/// The guarded character while read $3 is still its latest.
const current = "cur AS (SELECT p.character_id FROM character_planets p JOIN ok ON ok.character_id = p.character_id " ++
    "WHERE p.latest = $3), ";

/// Deletes the rows of every read but `keep` for the characters `from` selects.
fn dropOthers(comptime from: []const u8, comptime keep: []const u8) []const u8 {
    var text: []const u8 = "";
    for (.{ "planet_colonies", "planet_pins", "planet_contents" }, 0..) |table, index| {
        text = text ++ std.fmt.comptimePrint("{s}d{d} AS (DELETE FROM {s} d USING {s} x WHERE d.character_id = x.character_id AND d.read <> {s})", .{ if (index == 0) "" else ", ", index, table, from, keep });
    }
    return text;
}

/// A new read number for character $1 of person $2: the latest plus one. Rows of every
/// read but the shown one go.
pub const Begin = query.Statement(
    guard ++ "began AS (INSERT INTO character_planets (character_id, shown, latest) SELECT character_id, 0, 1 FROM ok " ++
        "ON CONFLICT (character_id) DO UPDATE SET latest = character_planets.latest + 1 RETURNING character_id, shown, latest), " ++
        dropOthers("began", "x.shown") ++ " SELECT latest FROM began",
    &.{ .int8, .int8 },
    &.{.int8},
);

/// One colony of read $3: planet $4, its type $5, system $6, level $7 and last update $8
/// (Unix seconds); lists of its pins' IDs $9, types $10, schematics $11, last cycle starts
/// $12, products $13, cycles $14, amounts a cycle $15 and ends $16 (an empty field for
/// none); and lists of its contents' pins $17, types $18 and amounts $19.
pub const StoreColony = query.Statement(
    guard ++ current ++ "colony AS (INSERT INTO planet_colonies (character_id, read, planet_id, planet_type, system_id, level, last_update) " ++
        "SELECT character_id, $3, $4, $5, $6, $7, to_timestamp($8) FROM cur ON CONFLICT (character_id, read, planet_id) DO NOTHING), " ++
        "pins AS (INSERT INTO planet_pins (character_id, read, planet_id, pin_id, type_id, schematic_id, last_cycle_start, product_type_id, " ++
        "cycle_s, qty_per_cycle, expiry_at) SELECT cur.character_id, $3, $4, p.pin, p.type, p.schematic, to_timestamp(p.cycle_start), p.product, " ++
        "p.cycle, p.qty, to_timestamp(p.expiry) FROM cur, unnest(string_to_array($9, ',')::int8[], string_to_array($10, ',')::int4[], " ++
        "string_to_array($11, ',', '')::int4[], string_to_array($12, ',', '')::int8[], string_to_array($13, ',', '')::int4[], " ++
        "string_to_array($14, ',', '')::int4[], string_to_array($15, ',', '')::int4[], string_to_array($16, ',', '')::int8[]) " ++
        "AS p(pin, type, schematic, cycle_start, product, cycle, qty, expiry) ON CONFLICT (character_id, read, planet_id, pin_id) DO NOTHING), " ++
        "contents AS (INSERT INTO planet_contents (character_id, read, planet_id, pin_id, type_id, amount) " ++
        "SELECT cur.character_id, $3, $4, c.pin, c.type, c.amount FROM cur, unnest(string_to_array($17, ',')::int8[], " ++
        "string_to_array($18, ',')::int4[], string_to_array($19, ',')::int8[]) AS c(pin, type, amount) " ++
        "ON CONFLICT (character_id, read, planet_id, pin_id, type_id) DO NOTHING) SELECT character_id FROM cur",
    &.{ .int8, .int8, .int8, .int8, .int2, .int8, .int2, .int8, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text, .text },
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
    guard ++ "cur AS (UPDATE character_planets p SET shown = $3, shown_at = now(), failure = NULL FROM ok " ++
        "WHERE p.character_id = ok.character_id AND p.latest = $3 RETURNING p.character_id), " ++
        dropOthers("cur", "$3") ++ ", " ++ vouch("cur") ++ "SELECT subject FROM vouched",
    &.{ .int8, .int8, .int8, .int8 },
    &.{.int8},
);

/// Read $5 given up for `Failure` $3, while it is still the latest: the shown set stays,
/// the failure is noted for the page, and nothing is asked again before Expires $4.
pub const Stop = query.Statement(
    guard ++ "cur AS (UPDATE character_planets p SET failure = $3 FROM ok WHERE p.character_id = ok.character_id " ++
        "AND p.latest = $5 RETURNING p.character_id), " ++ vouch("cur") ++ "SELECT subject FROM vouched",
    &.{ .int8, .int8, .int2, .int8, .int8 },
    &.{.int8},
);

// ---- Parameters --------------------------------------------------------------------------

/// Bytes a colony's pins take in their lists at their longest: a pin ID of 19 digits, a
/// type, schematic, product, cycle and amount of up to 10 each, two times of up to 11,
/// each with its comma.
const pin_row_max: u32 = 20 + 5 * 11 + 2 * 12;
/// Per content: its pin's ID, a type and an amount of up to 13 digits.
const content_row_max: u32 = 20 + 11 + 14;

/// Bytes `Texts` holds: a colony's pins and contents at their most.
pub const texts_size_max: u32 = planets.pins_max * pin_row_max + planets.layout_contents_max * content_row_max;

comptime {
    // The statement's text and parameters, with the protocol's framing, fit one send.
    assert(texts_size_max + StoreColony.text.len + 1024 <= constants.postgres_send_size_max);
}

/// The lists one statement sends, written one after another into one buffer.
pub const Texts = struct {
    len: u32 = 0,
    bytes: [texts_size_max]u8 = undefined,

    fn list(texts: *Texts, rows: anytype, context: anytype, comptime get: anytype) []const u8 {
        assert(texts.len <= texts_size_max);
        // Every list of a colony at its longest: its pins' and its contents'.
        comptime assert(planets.pins_max * pin_row_max + planets.layout_contents_max * content_row_max <= texts.bytes.len);
        const start = texts.len;
        var writer: std.Io.Writer = .fixed(texts.bytes[texts.len..]);
        for (rows, 0..) |*row, index| {
            if (index > 0) writer.writeByte(',') catch unreachable;
            get(context, row, &writer) catch unreachable;
        }
        texts.len += @intCast(writer.end);
        assert(texts.len <= texts_size_max);
        return texts.bytes[start..texts.len];
    }
};

pub fn beginParameters(character_id: u32, user_id: u64) Begin.Parameters {
    const parameters: Begin.Parameters = .{ inventory_store.characterValue(character_id), inventory_store.userValue(user_id) };
    assert(parameters.len == Begin.parameter_types.len);
    assert(parameters[0].?.int8 == character_id);
    return parameters;
}

const W = std.Io.Writer;
const Pin = planets.Pin;
const Layout = planets.Layout;

fn optional(writer: *W, value: anytype) W.Error!void {
    if (value) |known| try writer.print("{d}", .{known});
}
fn writePin(_: *const Layout, pin: *const Pin, writer: *W) W.Error!void {
    try writer.print("{d}", .{pin.pin_id});
}
fn writeType(_: *const Layout, pin: *const Pin, writer: *W) W.Error!void {
    try writer.print("{d}", .{pin.type_id});
}
fn writeSchematic(_: *const Layout, pin: *const Pin, writer: *W) W.Error!void {
    try optional(writer, if (pin.schematic_id == 0) null else pin.schematic_id);
}
fn writeCycleStart(_: *const Layout, pin: *const Pin, writer: *W) W.Error!void {
    try optional(writer, pin.last_cycle_start);
}
fn writeProduct(_: *const Layout, pin: *const Pin, writer: *W) W.Error!void {
    try optional(writer, if (pin.product_type_id == 0) null else pin.product_type_id);
}
fn writeCycle(_: *const Layout, pin: *const Pin, writer: *W) W.Error!void {
    try optional(writer, if (pin.product_type_id == 0) null else pin.cycle_s);
}
fn writeQty(_: *const Layout, pin: *const Pin, writer: *W) W.Error!void {
    try optional(writer, if (pin.product_type_id == 0) null else pin.qty_per_cycle);
}
fn writeExpiry(_: *const Layout, pin: *const Pin, writer: *W) W.Error!void {
    try optional(writer, pin.expiry);
}

/// Each content as its pin's ID, its type or its amount, by `which`.
fn writeContents(texts: *Texts, layout: *const Layout, comptime which: enum { pin, type, amount }) []const u8 {
    assert(texts.len <= texts_size_max);
    // Every list of a colony at its longest: its pins' and its contents'.
    comptime assert(planets.pins_max * pin_row_max + planets.layout_contents_max * content_row_max <= texts_size_max);
    const start = texts.len;
    var writer: W = .fixed(texts.bytes[texts.len..]);
    var first = true;
    for (layout.pinsSlice()) |*pin| {
        for (layout.contentsOf(pin)) |content| {
            if (!first) writer.writeByte(',') catch unreachable;
            first = false;
            switch (which) {
                .pin => writer.print("{d}", .{pin.pin_id}) catch unreachable,
                .type => writer.print("{d}", .{content.type_id}) catch unreachable,
                .amount => writer.print("{d}", .{content.amount}) catch unreachable,
            }
        }
    }
    texts.len += @intCast(writer.end);
    assert(texts.len <= texts_size_max);
    return texts.bytes[start..texts.len];
}

/// `StoreColony`'s parameters for `colony` and its `layout`, its lists written into
/// `texts` from the start.
pub fn colonyParameters(character_id: u32, user_id: u64, read: i64, colony: *const planets.Colony, layout: *const Layout, texts: *Texts) StoreColony.Parameters {
    assert(colony.planet_id >= 1 and colony.level <= planets.level_max);
    assert(layout.pins_count <= planets.pins_max);
    texts.len = 0;
    const pins = layout.pinsSlice();
    const parameters: StoreColony.Parameters = .{
        inventory_store.characterValue(character_id),
        inventory_store.userValue(user_id),
        inventory_store.readValue(read),
        .{ .int8 = colony.planet_id },
        .{ .int2 = @backingInt(colony.planet_type) },
        .{ .int8 = colony.system_id },
        .{ .int2 = colony.level },
        .{ .int8 = colony.last_update },
        .{ .text = texts.list(pins, layout, writePin) },
        .{ .text = texts.list(pins, layout, writeType) },
        .{ .text = texts.list(pins, layout, writeSchematic) },
        .{ .text = texts.list(pins, layout, writeCycleStart) },
        .{ .text = texts.list(pins, layout, writeProduct) },
        .{ .text = texts.list(pins, layout, writeCycle) },
        .{ .text = texts.list(pins, layout, writeQty) },
        .{ .text = texts.list(pins, layout, writeExpiry) },
        .{ .text = writeContents(texts, layout, .pin) },
        .{ .text = writeContents(texts, layout, .type) },
        .{ .text = writeContents(texts, layout, .amount) },
    };
    assert(parameters.len == StoreColony.parameter_types.len);
    assert(texts.len <= texts_size_max);
    return parameters;
}

pub fn switchParameters(character_id: u32, user_id: u64, read: i64, expires: i64) Switch.Parameters {
    const parameters: Switch.Parameters = .{ inventory_store.characterValue(character_id), inventory_store.userValue(user_id), inventory_store.readValue(read), .{ .int8 = expires } };
    assert(parameters.len == Switch.parameter_types.len);
    assert(parameters[2].?.int8 == read);
    return parameters;
}

pub fn stopParameters(character_id: u32, user_id: u64, read: i64, failure: Failure, expires: i64) Stop.Parameters {
    const parameters: Stop.Parameters = .{
        inventory_store.characterValue(character_id), inventory_store.userValue(user_id),
        .{ .int2 = @backingInt(failure) },            .{ .int8 = expires },
        inventory_store.readValue(read),
    };
    assert(parameters.len == Stop.parameter_types.len);
    assert(parameters[4].?.int8 == read);
    return parameters;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "planets store: a colony's lists name each pin's fields, an empty field for none" {
    const static = struct {
        var layout: Layout = .{};
        var texts: Texts = .{};
    };
    const body =
        \\{"pins":[{"pin_id":11,"type_id":2848,"contents":[{"type_id":2268,"amount":3000},{"type_id":2073,"amount":5}]},
        \\{"pin_id":12,"type_id":3060,"expiry_time":"2026-12-26T08:00:00Z","extractor_details":{"cycle_time":1800,"product_type_id":2268,"qty_per_cycle":7012,"heads":[]}},
        \\{"pin_id":13,"type_id":2473,"schematic_id":121,"last_cycle_start":"2026-12-25T20:00:00Z","contents":[{"type_id":2268,"amount":40}]}],"links":[],"routes":[]}
    ;
    try planets.parseLayout(body, &static.layout);
    const colony: planets.Colony = .{ .planet_id = 40000002, .planet_type = .plasma, .system_id = 30000142, .level = 4, .last_update = 1798106400 };
    const p = colonyParameters(7, 3, 2, &colony, &static.layout, &static.texts);
    try testing.expectEqual(@as(i16, @backingInt(planets.PlanetType.plasma)), p[4].?.int2);
    try testing.expectEqualStrings("11,12,13", p[8].?.text);
    try testing.expectEqualStrings(",,121", p[10].?.text);
    try testing.expectEqualStrings(",,1798228800", p[11].?.text);
    try testing.expectEqualStrings(",2268,", p[12].?.text);
    try testing.expectEqualStrings(",1800,", p[13].?.text);
    try testing.expectEqualStrings(",7012,", p[14].?.text);
    try testing.expectEqualStrings(",1798272000,", p[15].?.text);
    try testing.expectEqualStrings("11,11,13", p[16].?.text);
    try testing.expectEqualStrings("2268,2073,2268", p[17].?.text);
    try testing.expectEqualStrings("3000,5,40", p[18].?.text);
}

test "planets store: a colony at every limit fits one send" {
    const static = struct {
        var layout: Layout = .{};
        var texts: Texts = .{};
    };
    static.layout.pins_count = planets.pins_max;
    static.layout.contents_count = planets.layout_contents_max;
    const per_pin = planets.layout_contents_max / planets.pins_max;
    for (&static.layout.pins, 0..) |*pin, index| pin.* = .{
        .pin_id = route.item_id_max - index,
        .type_id = route.id_max,
        .schematic_id = route.id_max,
        .last_cycle_start = 99_999_999_999,
        .product_type_id = route.id_max,
        .cycle_s = planets.cycle_max_s,
        .qty_per_cycle = planets.qty_max,
        .expiry = 99_999_999_999,
        .contents_at = @intCast(index * per_pin),
        .contents_count = @intCast(per_pin),
    };
    for (&static.layout.contents) |*content| content.* = .{ .type_id = route.id_max, .amount = planets.amount_max };
    const colony: planets.Colony = .{ .planet_id = route.id_max, .planet_type = .temperate, .system_id = route.id_max, .level = 5, .last_update = 99_999_999_999 };
    const p = colonyParameters(route.id_max, std.math.maxInt(i64), std.math.maxInt(i64), &colony, &static.layout, &static.texts);
    try testing.expect(static.texts.len > texts_size_max / 2);
    try testing.expectEqual(@as(usize, planets.layout_contents_max * 14 - 1), p[18].?.text.len);
}
