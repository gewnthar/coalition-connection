//! What a person's inventory is worth (roadmap core 91): one statement over the rows the
//! inventory page matches (`inventory.matched_sql`), so a total never disagrees with the
//! rows it sums.
//!
//! Statement:
//!   `Sums` groups the matching rows three ways: all of them, by character and by place,
//!   the places the `places_max` worth the most. Each group carries its worth in cents
//!   (EVE's average price times quantity, summed exactly as a numeric and sent as text),
//!   how many rows have no price, how many are blueprint copies (which have no value), and
//!   how many originals, copies and originals with research left to do it holds. Money is
//!   whole cents in integers: no float is summed.
//!
//!   Rows read back are untrusted: each value is checked against what the tables allow,
//!   with a named error; a worth past what the limits allow is refused, never wrapped.
//!
//! Inputs:
//!   The inventory job's first eight parameters; its characters, to check each group's.
//!
//! Outputs:
//!   `Totals`, filled row by row by `take`.
//!
//! Limits (src/constants.zig):
//!   inventory_price_isk_max, inventory_places_shown_max, characters_per_user_max,
//!   inventory_pages_max, inventory_page_rows_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const names = @import("../esi/names.zig");
const inventory = @import("inventory.zig");

pub const places_max = constants.inventory_places_shown_max;
pub const who_max = inventory.who_max;
/// One unit's price at its highest, in cents.
pub const unit_cents_max: i64 = @intCast(inventory.price_isk_max * 100);
/// The most of one item a character holds: every stack of every page at an int4's most.
const quantity_max: u128 = @as(u128, constants.inventory_pages_max) * constants.inventory_page_rows_max * std.math.maxInt(i32);
/// The most one character's rows can be worth, and all of a person's.
pub const character_worth_max: u128 = quantity_max * @as(u128, @intCast(unit_cents_max));
pub const worth_max: u128 = character_worth_max * who_max;
/// The most blueprints or rows a person holds: every item of every character.
const count_max: u64 = @as(u64, constants.inventory_pages_max) * constants.inventory_page_rows_max * 2 * who_max;
/// The most items all of a person's rows hold.
const held_max: u64 = @intCast(quantity_max * who_max);
/// A place told in words: a station's, system's or structure's name, or words and an ID.
pub const spot_size_max: u32 = 256;

comptime {
    assert(worth_max < std.math.maxInt(i128));
    assert(quantity_max * who_max < std.math.maxInt(i64));
    assert(names.name_size_max + 32 <= spot_size_max and inventory.own_name_size_max + 32 <= spot_size_max);
    assert(places_max >= 1 and places_max <= 100);
}

pub const Group = enum(u8) { all = 0, character = 1, place = 2 };

/// One group's sums.
pub const Worth = struct {
    /// Cents, of the rows with a price.
    cents: u128 = 0,
    /// Rows left out of `cents`: those with no price, and copies.
    unpriced: u64 = 0,
    copy_rows: u64 = 0,
};

pub const CharacterWorth = struct { id: u32, worth: Worth };

pub const PlaceWorth = struct {
    spot: [spot_size_max]u8,
    spot_len: u16,
    worth: Worth,

    pub fn spotSlice(place: *const PlaceWorth) []const u8 {
        assert(place.spot_len > 0 and place.spot_len <= spot_size_max);
        return place.spot[0..place.spot_len];
    }
};

pub const Totals = struct {
    /// The row of all of them came back: every real answer has it.
    read: bool = false,
    all: Worth = .{},
    /// Blueprints, by how many of each: originals, copies, originals not fully researched.
    originals: u64 = 0,
    copies: u64 = 0,
    researching: u64 = 0,
    characters: [who_max]CharacterWorth = undefined,
    character_count: u32 = 0,
    places: [places_max]PlaceWorth = undefined,
    place_count: u32 = 0,

    /// Takes one row of `Sums`; `who` are the job's characters, the only ones a group may
    /// name.
    pub fn take(totals: *Totals, row: *query.Row, who: []const inventory.Who) inventory.Error!void {
        assert(row.taken == 0);
        assert(who.len <= who_max);
        const group = try groupOf(try row.field());
        const id = try inventory.optionalId(try row.field());
        const spot = try row.field();
        var worth: Worth = .{ .cents = try centsOf(try row.field()) };
        worth.unpriced = try countOf(try row.field());
        worth.copy_rows = try countOf(try row.field());
        const counts = [3]u64{ try heldOf(try row.field()), try heldOf(try row.field()), try heldOf(try row.field()) };
        if (counts[2] > counts[0]) return error.ValueInvalid;
        switch (group) {
            .all => {
                if (totals.read or id != 0 or spot != null) return error.ValueInvalid;
                totals.read = true;
                totals.all = worth;
                totals.originals = counts[0];
                totals.copies = counts[1];
                totals.researching = counts[2];
            },
            .character => try totals.takeCharacter(id, spot, worth, who),
            .place => try totals.takePlace(id, spot, worth),
        }
        assert(row.taken == columns.len);
    }

    fn takeCharacter(totals: *Totals, id: u32, spot: ?[]const u8, worth: Worth, who: []const inventory.Who) inventory.Error!void {
        assert(totals.character_count <= who_max);
        assert(worth.cents <= worth_max);
        if (id == 0 or spot != null or worth.cents > character_worth_max) return error.ValueInvalid;
        if (totals.ofCharacter(id) != null) return error.ValueInvalid;
        if (totals.character_count == who.len) return error.RowsTooMany;
        for (who) |*one| {
            if (one.id == id) break;
        } else return error.ValueInvalid;
        totals.characters[totals.character_count] = .{ .id = id, .worth = worth };
        totals.character_count += 1;
    }

    fn takePlace(totals: *Totals, id: u32, spot: ?[]const u8, worth: Worth) inventory.Error!void {
        assert(totals.place_count <= places_max);
        assert(worth.cents <= worth_max);
        const bytes = spot orelse return error.ValueInvalid;
        if (id != 0) return error.ValueInvalid;
        if (totals.place_count == places_max) return error.RowsTooMany;
        if (bytes.len == 0 or bytes.len > spot_size_max or !std.unicode.utf8ValidateSlice(bytes)) return error.TextInvalid;
        const place = &totals.places[totals.place_count];
        @memcpy(place.spot[0..bytes.len], bytes);
        place.spot_len = @intCast(bytes.len);
        place.worth = worth;
        totals.place_count += 1;
    }

    /// The worth of character `id`'s rows, or null when none matched.
    pub fn ofCharacter(totals: *const Totals, id: u32) ?Worth {
        assert(id > 0);
        assert(totals.character_count <= who_max);
        for (totals.characters[0..totals.character_count]) |*one| {
            if (one.id == id) return one.worth;
        }
        return null;
    }
};

const columns = [_]query.Type{ .int2, .int8, .text, .text, .int8, .int8, .int8, .int8, .int8 };

/// The matching rows' sums: of all of them first, then each character's, then the places
/// worth the most. Takes the inventory job's parameters $1 to $8.
pub const Sums = query.Statement(
    "SELECT grp::int2, coalesce(character_id, 0)::int8, spot, worth::text, unpriced, copy_rows, originals, copies, researching " ++
        "FROM (" ++ inventory.matched_sql ++ ", g AS (SELECT CASE WHEN GROUPING(character_id) = 0 THEN 1 " ++
        "WHEN GROUPING(spot) = 0 THEN 2 ELSE 0 END AS grp, character_id, spot, coalesce(sum(quantity::numeric * cents), 0) AS worth, " ++
        "count(*) FILTER (WHERE cents IS NULL AND (runs IS NULL OR runs = -1)) AS unpriced, count(*) FILTER (WHERE runs >= 0) AS copy_rows, " ++
        "coalesce(sum(quantity) FILTER (WHERE runs = -1), 0)::int8 AS originals, coalesce(sum(quantity) FILTER (WHERE runs >= 0), 0)::int8 AS copies, " ++
        std.fmt.comptimePrint("coalesce(sum(quantity) FILTER (WHERE runs = -1 AND NOT formula AND (material_efficiency < {d} OR time_efficiency < {d})), 0)::int8 AS researching ", .{ inventory.material_full, inventory.time_full }) ++
        "FROM m GROUP BY GROUPING SETS ((), (character_id), (place, place_id, spot))) " ++
        "SELECT g.*, row_number() OVER (PARTITION BY grp ORDER BY worth DESC, spot COLLATE \"C\", character_id) AS rank FROM g) x " ++
        std.fmt.comptimePrint("WHERE grp <> 2 OR rank <= {d} ORDER BY grp, rank", .{places_max}),
    &.{ .int8, .int8, .text, .text, .text, .text, .text, .int2 },
    &columns,
);

comptime {
    assert(Sums.column_types.len == columns.len);
    assert(Sums.parameter_types.len == 8);
}

fn groupOf(field: ?[]const u8) inventory.Error!Group {
    const number = try inventory.intOf(i16, field);
    if (number < 0 or number > 2) return error.ValueInvalid;
    return @fromBackingInt(@intCast(number));
}

fn countOf(field: ?[]const u8) inventory.Error!u64 {
    const number = try inventory.intOf(i64, field);
    if (number < 0 or number > count_max) return error.ValueInvalid;
    return @intCast(number);
}

/// How many items a group sums: at most every character's most.
fn heldOf(field: ?[]const u8) inventory.Error!u64 {
    const number = try inventory.intOf(i64, field);
    if (number < 0 or number > held_max) return error.ValueInvalid;
    return @intCast(number);
}

/// One character's worth, as My characters reads it: at most `character_worth_max`, so the
/// sum of a person's stays within `worth_max`.
pub fn characterCentsOf(field: ?[]const u8) error{ValueInvalid}!u128 {
    const cents = try centsOf(field);
    if (cents > character_worth_max) return error.ValueInvalid;
    assert(cents <= worth_max);
    return cents;
}

/// A numeric's text of whole cents: digits only, at most `worth_max`.
pub fn centsOf(field: ?[]const u8) error{ValueInvalid}!u128 {
    const text = field orelse return error.ValueInvalid;
    assert(text.len <= constants.postgres_message_size_max);
    if (text.len == 0 or text.len > 39) return error.ValueInvalid;
    var cents: u128 = 0;
    for (text) |byte| {
        if (byte < '0' or byte > '9') return error.ValueInvalid;
        // Past worth_max, which is far below u128's top, stops before any wrap.
        cents = cents * 10 + (byte - '0');
        if (cents > worth_max) return error.ValueInvalid;
    }
    assert(cents <= worth_max);
    return cents;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const TestRow = @import("my_characters.zig").TestRow;

pub fn testSumsRow(out: *TestRow, group: Group, id: i64, spot: ?[]const u8, cents: []const u8) void {
    assert(id >= 0);
    assert(cents.len > 0);
    out.* = .{};
    out.int(i16, @backingInt(group));
    out.int(i64, id);
    if (spot) |text| out.text(text) else out.null_();
    out.text(cents);
    out.int(i64, 2);
    out.int(i64, 1);
    out.int(i64, 5);
    out.int(i64, 3);
    out.int(i64, 4);
    assert(out.columns == columns.len);
}

fn testWho(who: *inventory.Who, id: u32) void {
    who.* = undefined;
    who.id = id;
}

test "inventory value: each group lands in its place, and a worth is whole cents" {
    var totals: Totals = .{};
    var who: [1]inventory.Who = undefined;
    testWho(&who[0], 90000001);
    var buffer: TestRow = undefined;
    testSumsRow(&buffer, .all, 0, null, "123456789012345678901234");
    var row = buffer.row();
    try totals.take(&row, &who);
    try testing.expect(totals.read);
    try testing.expectEqual(@as(u128, 123456789012345678901234), totals.all.cents);
    try testing.expectEqual(@as(u64, 4), totals.researching);
    testSumsRow(&buffer, .character, 90000001, null, "100");
    row = buffer.row();
    try totals.take(&row, &who);
    try testing.expectEqual(@as(u128, 100), totals.ofCharacter(90000001).?.cents);
    try testing.expectEqual(@as(?Worth, null), totals.ofCharacter(90000002));
    // The same character twice is refused.
    row = buffer.row();
    try testing.expectError(error.ValueInvalid, totals.take(&row, &who));
    testSumsRow(&buffer, .place, 0, "Jita IV - Moon 4", "7");
    row = buffer.row();
    try totals.take(&row, &who);
    try testing.expectEqualStrings("Jita IV - Moon 4", totals.places[0].spotSlice());
    try testing.expectEqual(@as(u64, 2), totals.places[0].worth.unpriced);
}

test "inventory value: another person's character, a second total or a bad worth is refused" {
    var totals: Totals = .{};
    var who: [1]inventory.Who = undefined;
    testWho(&who[0], 90000001);
    var buffer: TestRow = undefined;
    testSumsRow(&buffer, .character, 90000002, null, "1");
    var row = buffer.row();
    try testing.expectError(error.ValueInvalid, totals.take(&row, &who));
    testSumsRow(&buffer, .all, 0, null, "1");
    row = buffer.row();
    try totals.take(&row, &who);
    row = buffer.row();
    try testing.expectError(error.ValueInvalid, totals.take(&row, &who));
    testSumsRow(&buffer, .place, 0, null, "1");
    row = buffer.row();
    try testing.expectError(error.ValueInvalid, totals.take(&row, &who));
    try testing.expectError(error.ValueInvalid, centsOf("12.5"));
    try testing.expectError(error.ValueInvalid, centsOf("-1"));
    try testing.expectError(error.ValueInvalid, centsOf(""));
    try testing.expectError(error.ValueInvalid, centsOf("999999999999999999999999999999999999999"));
    var digits: [40]u8 = undefined;
    try testing.expectEqual(worth_max, try centsOf(std.fmt.bufPrint(&digits, "{d}", .{worth_max}) catch unreachable));
    try testing.expectError(error.ValueInvalid, centsOf(std.fmt.bufPrint(&digits, "{d}", .{worth_max + 1}) catch unreachable));
    try testing.expectEqual(character_worth_max, try characterCentsOf(std.fmt.bufPrint(&digits, "{d}", .{character_worth_max}) catch unreachable));
    try testing.expectError(error.ValueInvalid, characterCentsOf(std.fmt.bufPrint(&digits, "{d}", .{character_worth_max + 1}) catch unreachable));
}

test "inventory value: the places stop at their limit, and the sums read the rows' own match" {
    var totals: Totals = .{};
    var buffer: TestRow = undefined;
    for (0..places_max) |_| {
        testSumsRow(&buffer, .place, 0, "Somewhere", "1");
        var row = buffer.row();
        try totals.take(&row, &.{});
    }
    testSumsRow(&buffer, .place, 0, "Somewhere", "1");
    var row = buffer.row();
    try testing.expectError(error.RowsTooMany, totals.take(&row, &.{}));
    try testing.expect(std.mem.startsWith(u8, Sums.text, "SELECT grp::int2"));
    try testing.expect(std.mem.find(u8, Sums.text, inventory.matched_sql) != null);
    try testing.expect(std.mem.find(u8, Sums.text, "float") == null);
}
