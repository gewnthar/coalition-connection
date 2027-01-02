//! Shopping lists (roadmap core 94): a pilot's named lists of things to buy. Their tables
//! and statements.
//!
//! Job:
//!   Own migration 39. A person keeps at most `lists_max` lists, each of at most
//!   `things_max` things with how many are wanted; the same thing added twice adds up.
//!   Every statement names the person, and a list that isn't theirs reads as none: only
//!   the owner of a list sees or changes it.
//!
//!   The limits hold when two forms land at once. Making or copying a list locks the
//!   person's row first; adding to a list locks the list's row first. The count is then
//!   taken by a volatile function (`shopping_lists_of`, `shopping_room`), which reads with
//!   a snapshot of its own taken once the lock is held, so the second form sees the
//!   first one's rows. An add is whole or nothing: past either limit, nothing is added.
//!
//!   Things are added by type (`AddTypes`, from the Blueprints and Build pages) or by name
//!   (`AddNamed`, a pasted list), a name matched in any case through an index on the
//!   static data's names. Either answers the line numbers it couldn't match, so the page
//!   shows them back.
//!
//! Inputs:
//!   Parameters checked by the callers (names are untrusted text, checked again by the
//!   tables); rows read back (untrusted, checked by the page's job).
//!
//! Outputs:
//!   The statements, and the parameters of the adds.
//!
//! Limits (src/constants.zig): shopping_lists_max, shopping_things_max,
//! shopping_name_size_max, shopping_quantity_max, shopping_paste_lines_max.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const query = @import("../pg/query.zig");
const inventory = @import("inventory.zig");
const paste_mod = @import("shopping_paste.zig");

pub const lists_max = constants.shopping_lists_max;
pub const things_max = constants.shopping_things_max;
pub const name_size_max = constants.shopping_name_size_max;
pub const quantity_max = constants.shopping_quantity_max;
/// Things one add names at most: a paste's lines, or a chain's shopping list.
pub const adds_max = constants.shopping_paste_lines_max;
/// Highest type ID: Postgres keeps them as int4.
pub const type_id_max: u32 = std.math.maxInt(i32);

comptime {
    assert(lists_max <= std.math.maxInt(i16) and things_max <= std.math.maxInt(i16));
    assert(name_size_max <= 255 and adds_max >= things_max);
    assert(quantity_max * things_max < std.math.maxInt(i64));
}

/// What an add answered, past the rows it put: the list isn't the person's, an amount
/// would go past `quantity_max`, or the things past `things_max`.
pub const Refusal = enum(i8) { not_owner = -2, too_much = -1 };

/// Flags of an item fitted to a ship: not held for a list, as the Build page counts.
const fitted = "'^(Hi|Med|Lo|Rig|SubSystem|Service)Slot[0-9]$'";

pub const schema_sql = std.fmt.comptimePrint(
    \\CREATE TABLE shopping_lists (
    \\    id int8 GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    \\    user_id int8 NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    \\    name text NOT NULL CHECK (octet_length(name) BETWEEN 1 AND {[name]d} AND name !~ '[[:cntrl:]]')
    \\);
    \\CREATE INDEX shopping_lists_user ON shopping_lists (user_id, id);
    \\CREATE TABLE shopping_things (
    \\    list_id int8 NOT NULL REFERENCES shopping_lists (id) ON DELETE CASCADE,
    \\    type_id int4 NOT NULL CHECK (type_id > 0),
    \\    quantity int8 NOT NULL CHECK (quantity BETWEEN 1 AND {[quantity]d}),
    \\    PRIMARY KEY (list_id, type_id)
    \\);
    \\CREATE INDEX sde_types_lower_name ON sde_types (lower(name));
    \\CREATE FUNCTION shopping_lists_of(u int8) RETURNS int8 LANGUAGE sql VOLATILE AS $lists$
    \\    SELECT count(*) FROM shopping_lists WHERE user_id = u
    \\$lists$;
    \\CREATE FUNCTION shopping_room(l int8, ids int4[], amounts int8[]) RETURNS int8 LANGUAGE sql VOLATILE AS $room$
    \\    WITH w AS (SELECT x.id, sum(x.a) AS a FROM unnest(ids, amounts) AS x (id, a) GROUP BY x.id)
    \\    , j AS (SELECT coalesce(bool_or(coalesce(t.quantity, 0) + w.a > {[quantity]d}), false) AS over,
    \\        (SELECT count(*) FROM shopping_things s WHERE s.list_id = l) + count(*) FILTER (WHERE t.type_id IS NULL) AS after
    \\        FROM w LEFT JOIN shopping_things t ON t.list_id = l AND t.type_id = w.id)
    \\    SELECT CASE WHEN over OR after > {[things]d} THEN -1 ELSE after END FROM j
    \\$room$
, .{ .name = name_size_max, .quantity = quantity_max, .things = things_max });

/// Person $1's lists, the oldest first: ID, name, how many things. One row past the limit
/// is asked for, so a list too many shows as a fault, never silently.
pub const Lists = query.Statement(std.fmt.comptimePrint(
    "SELECT l.id, l.name, (SELECT count(*) FROM shopping_things t WHERE t.list_id = l.id) " ++
        "FROM shopping_lists l WHERE l.user_id = $1 ORDER BY l.id LIMIT {d}",
    .{lists_max + 1},
), &.{.int8}, &.{ .int8, .text, .int8 });

/// The person's row, locked before their lists are counted.
const lock_user = "me AS (SELECT id FROM users WHERE id = $1 FOR NO KEY UPDATE)";
/// Whether the person has room for one more list, counted once the lock is held.
const room_lists = std.fmt.comptimePrint("room AS (SELECT shopping_lists_of(me.id) < {d} AS fits FROM me)", .{lists_max});

/// Person $1 makes a list named $2. Answers its ID, or -1 when they have `lists_max`.
pub const Make = query.Statement(
    "WITH " ++ lock_user ++ ", " ++ room_lists ++ ", " ++
        "made AS (INSERT INTO shopping_lists (user_id, name) SELECT me.id, $2 FROM me, room WHERE room.fits RETURNING id) " ++
        "SELECT coalesce((SELECT id FROM made), -1)",
    &.{ .int8, .text },
    &.{.int8},
);

/// Person $1 copies their list $2 as a new one named $3, with every thing. Answers the
/// new list's ID, -1 when they have `lists_max`, or -2 when list $2 isn't theirs.
pub const Copy = query.Statement(
    "WITH " ++ lock_user ++ ", " ++ room_lists ++ ", " ++
        "source AS (SELECT id FROM shopping_lists WHERE id = $2 AND user_id = $1), " ++
        "made AS (INSERT INTO shopping_lists (user_id, name) SELECT me.id, $3 FROM me, room, source WHERE room.fits RETURNING id), " ++
        "copied AS (INSERT INTO shopping_things (list_id, type_id, quantity) SELECT m.id, t.type_id, t.quantity " ++
        "FROM made m, source s JOIN shopping_things t ON t.list_id = s.id) " ++
        "SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM source) THEN -2 ELSE coalesce((SELECT id FROM made), -1) END",
    &.{ .int8, .int8, .text },
    &.{.int8},
);

/// Person $1 renames their list $2 to $3. Answers how many lists changed: 0 or 1.
pub const Rename = query.Statement(
    "WITH done AS (UPDATE shopping_lists SET name = $3 WHERE id = $2 AND user_id = $1 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8, .text },
    &.{.int8},
);

/// Person $1 deletes their list $2 with its things. Answers how many: 0 or 1.
pub const Delete = query.Statement(
    "WITH done AS (DELETE FROM shopping_lists WHERE id = $2 AND user_id = $1 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8 },
    &.{.int8},
);

/// Person $1 sets how many of thing $3 their list $2 wants to $4, from 1 to
/// `quantity_max`. Answers how many things changed: 0 or 1.
pub const SetAmount = query.Statement(
    "WITH own AS (SELECT id FROM shopping_lists WHERE id = $2 AND user_id = $1 FOR UPDATE), " ++
        "done AS (UPDATE shopping_things t SET quantity = $4 FROM own " ++
        "WHERE t.list_id = own.id AND t.type_id = $3 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8, .int4, .int8 },
    &.{.int8},
);

/// Person $1 takes thing $3 off their list $2. Answers how many: 0 or 1.
pub const Remove = query.Statement(
    "WITH done AS (DELETE FROM shopping_things t USING shopping_lists l " ++
        "WHERE l.id = $2 AND l.user_id = $1 AND t.list_id = l.id AND t.type_id = $3 RETURNING 1) SELECT count(*) FROM done",
    &.{ .int8, .int8, .int4 },
    &.{.int8},
);

/// The rest of an add, after `want (o, id, a)`: line `o` wants `a` of type `id`, or of
/// nothing known (a NULL `id`). The list is locked, the room counted once the lock is
/// held, and every known line put, or none. Answers the things the list then holds, or a
/// `Refusal`; how many rows were put; and the numbers of the lines that matched nothing.
pub fn addSql(comptime want: []const u8) []const u8 {
    comptime assert(std.mem.startsWith(u8, want, "want AS (SELECT x.o, "));
    comptime assert(std.mem.endsWith(u8, want, ")"));
    return std.fmt.comptimePrint(
        "WITH " ++ want ++ ", " ++
            "own AS (SELECT id FROM shopping_lists WHERE id = $2 AND user_id = $1 FOR UPDATE), " ++
            "known AS (SELECT coalesce(array_agg(id ORDER BY o), '{{}}') AS ids, coalesce(array_agg(a ORDER BY o), '{{}}') AS amounts " ++
            "FROM want WHERE id IS NOT NULL), " ++
            "room AS (SELECT shopping_room(own.id, k.ids, k.amounts) AS after FROM own, known k), " ++
            "put AS (INSERT INTO shopping_things (list_id, type_id, quantity) " ++
            "SELECT own.id, w.id, sum(w.a)::int8 FROM own, room, want w WHERE w.id IS NOT NULL AND room.after BETWEEN 0 AND {[things]d} " ++
            "GROUP BY own.id, w.id ON CONFLICT (list_id, type_id) DO UPDATE SET quantity = shopping_things.quantity + excluded.quantity " ++
            "RETURNING 1) " ++
            "SELECT coalesce((SELECT after FROM room), {[not_owner]d}), (SELECT count(*) FROM put), " ++
            "coalesce((SELECT string_agg(o::text, ',' ORDER BY o) FROM want WHERE id IS NULL), '')",
        .{ .things = things_max, .not_owner = @backingInt(Refusal.not_owner) },
    );
}

/// Person $1 adds to their list $2 the types $3 (comma list) in the amounts $4 (comma
/// list, in the same order). A type the static data doesn't know is a line matched to
/// nothing. Answers as `addSql` says.
pub const AddTypes = query.Statement(addSql(
    "want AS (SELECT x.o, t.id, x.a FROM unnest(string_to_array($3, ',')::int4[], string_to_array($4, ',')::int8[]) " ++
        "WITH ORDINALITY AS x (id, a, o) LEFT JOIN sde_types t ON t.id = x.id AND t.published)",
), &.{ .int8, .int8, .text, .text }, &.{ .int8, .int8, .text });

/// Person $1 adds to their list $2 the things named $3 (one name a line) in the amounts
/// $4 (comma list, in the same order). Each name is matched in any case to the published
/// type of that name with the lowest ID, through the names' index. Answers as `addSql`.
pub const AddNamed = query.Statement(addSql(
    "want AS (SELECT x.o, m.id, x.a FROM unnest(string_to_array($3, E'\\n'), string_to_array($4, ',')::int8[]) " ++
        "WITH ORDINALITY AS x (n, a, o) LEFT JOIN LATERAL (SELECT t.id FROM sde_types t " ++
        "WHERE lower(t.name) = lower(x.n) AND t.published ORDER BY t.id LIMIT 1) m ON true)",
), &.{ .int8, .int8, .text, .text }, &.{ .int8, .int8, .text });

/// Person $1's list $2: its name, or no row when it isn't theirs.
pub const Head = query.Statement(
    "SELECT name FROM shopping_lists WHERE id = $2 AND user_id = $1",
    &.{ .int8, .int8 },
    &.{.text},
);

/// Person $1's list $2, a row per thing by name: type, name (empty when the static data
/// lost it), how many are wanted, how many the person's shown inventory reads hold
/// (fitted items left out; 0 unless $3), one's packaged m³ in millionths, and EVE's
/// average price of one in cents (NULL for none, or one past the inventory's cap).
pub const Things = query.Statement(std.fmt.comptimePrint(
    "WITH own AS (SELECT id FROM shopping_lists WHERE id = $2 AND user_id = $1), " ++
        "wanted AS (SELECT t.type_id, t.quantity FROM own JOIN shopping_things t ON t.list_id = own.id), " ++
        "held AS (SELECT it.type_id, sum(greatest(it.quantity, 0))::int8 AS n FROM characters c " ++
        "JOIN character_inventory i ON i.character_id = c.character_id " ++
        "JOIN character_items it ON it.character_id = c.character_id AND it.read = i.shown " ++
        "AND it.type_id IN (SELECT type_id FROM wanted) WHERE $3 AND c.user_id = $1 AND it.flag !~ " ++ fitted ++ " " ++
        "GROUP BY it.type_id) " ++
        "SELECT w.type_id::int8, coalesce(s.name, ''), w.quantity, coalesce(h.n, 0), " ++
        "CASE WHEN coalesce(s.packaged_volume, s.volume) < 1e9 THEN round(coalesce(s.packaged_volume, s.volume) * 1000000)::int8 END, " ++
        "CASE WHEN pr.average_price < {[cap]d} THEN round(pr.average_price * 100)::int8 END " ++
        "FROM wanted w LEFT JOIN sde_types s ON s.id = w.type_id LEFT JOIN held h ON h.type_id = w.type_id " ++
        "LEFT JOIN eve_prices pr ON pr.answer_id = (SELECT answer_id FROM industry_reads WHERE name = 'prices') " ++
        "AND pr.type_id = w.type_id ORDER BY s.name COLLATE \"C\", w.type_id LIMIT {[rows]d}",
    .{ .cap = inventory.price_isk_max, .rows = things_max + 1 },
), &.{ .int8, .int8, .bool }, &.{ .int8, .text, .int8, .int8, .int8, .int8 });

/// Bytes of an add's amounts: each at its most and a comma.
pub const amounts_size_max: u32 = adds_max * (std.fmt.count("{d}", .{quantity_max}) + 1);
/// Bytes of `AddTypes`'s types: each at its most and a comma.
pub const types_size_max: u32 = adds_max * (std.fmt.count("{d}", .{type_id_max}) + 1);

pub const AddError = error{
    /// A type ID of 0 or past int4, or an amount of 0 or past `quantity_max`.
    ThingInvalid,
    TooManyThings,
};

/// One thing to add, by type.
pub const Want = struct { type_id: u32, quantity: u64 };

/// Writes `count` amounts, each `amountOf(index)`, joined by commas into `out`.
fn writeAmounts(context: anytype, count: u32, out: *[amounts_size_max]u8) AddError![]const u8 {
    assert(count <= adds_max);
    var len: u32 = 0;
    for (0..count) |index| {
        const amount = context.amountOf(@intCast(index));
        if (amount == 0 or amount > quantity_max) return error.ThingInvalid;
        if (index > 0) {
            out[len] = ',';
            len += 1;
        }
        // Each amount with its comma fits its share of the buffer.
        comptime assert(adds_max * (std.fmt.count("{d}", .{quantity_max}) + 1) <= amounts_size_max);
        const printed = std.fmt.bufPrint(out[len..], "{d}", .{amount}) catch unreachable;
        len += @intCast(printed.len);
    }
    assert(len <= amounts_size_max);
    return out[0..len];
}

const WantAmounts = struct {
    wants: []const Want,
    fn amountOf(self: WantAmounts, index: u32) u64 {
        return self.wants[index].quantity;
    }
};

/// `AddTypes`'s parameters: person `user` adds `wants` to list `list`.
pub fn addTypesParameters(
    user: u64,
    list: u64,
    wants: []const Want,
    types: *[types_size_max]u8,
    amounts: *[amounts_size_max]u8,
) AddError![AddTypes.parameter_types.len]?query.Value {
    assert(user >= 1 and user <= std.math.maxInt(i64));
    assert(list >= 1 and list <= std.math.maxInt(i64));
    if (wants.len > adds_max) return error.TooManyThings;
    var len: u32 = 0;
    for (wants, 0..) |want, index| {
        if (want.type_id == 0 or want.type_id > type_id_max) return error.ThingInvalid;
        if (index > 0) {
            types[len] = ',';
            len += 1;
        }
        // Each type with its comma fits its share of the buffer.
        comptime assert(adds_max * (std.fmt.count("{d}", .{type_id_max}) + 1) <= types_size_max);
        const printed = std.fmt.bufPrint(types[len..], "{d}", .{want.type_id}) catch unreachable;
        len += @intCast(printed.len);
    }
    const amount_text = try writeAmounts(WantAmounts{ .wants = wants }, @intCast(wants.len), amounts);
    return .{ .{ .int8 = @intCast(user) }, .{ .int8 = @intCast(list) }, .{ .text = types[0..len] }, .{ .text = amount_text } };
}

/// Bytes of `AddNamed`'s names: the paste's names and a newline each fit in the paste.
pub const names_size_max: u32 = constants.shopping_paste_size_max + adds_max;

/// `AddNamed`'s parameters: person `user` adds to list `list` each readable line of
/// `paste`, read from `text`, in order. `sent` maps the statement's line numbers, from 1,
/// back to the paste's lines; `sent_count` says how many were sent.
pub fn addNamedParameters(
    user: u64,
    list: u64,
    text: []const u8,
    paste: *const paste_mod.Paste,
    names: *[names_size_max]u8,
    amounts: *[amounts_size_max]u8,
    sent: *[adds_max]u16,
    sent_count: *u16,
) AddError![AddNamed.parameter_types.len]?query.Value {
    assert(user >= 1 and user <= std.math.maxInt(i64));
    assert(list >= 1 and paste.count <= adds_max);
    var len: u32 = 0;
    var count: u16 = 0;
    for (paste.slice(), 0..) |*line, index| {
        if (!line.readable()) continue;
        const name = paste.nameOf(text, line);
        if (std.mem.findScalar(u8, name, '\n') != null) return error.ThingInvalid;
        if (count > 0) {
            names[len] = '\n';
            len += 1;
        }
        @memcpy(names[len..][0..name.len], name);
        len += @intCast(name.len);
        sent[count] = @intCast(index);
        count += 1;
    }
    sent_count.* = count;
    const context: SentAmounts = .{ .paste = paste, .sent = sent[0..count] };
    const amount_text = try writeAmounts(context, count, amounts);
    return .{ .{ .int8 = @intCast(user) }, .{ .int8 = @intCast(list) }, .{ .text = names[0..len] }, .{ .text = amount_text } };
}

const SentAmounts = struct {
    paste: *const paste_mod.Paste,
    sent: []const u16,
    fn amountOf(self: SentAmounts, index: u32) u64 {
        return self.paste.lines[self.sent[index]].amount;
    }
};

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "shopping: every statement is limited to the person's own lists" {
    for ([_][]const u8{ Rename.text, Delete.text, Head.text }) |text| {
        try testing.expect(std.mem.find(u8, text, "WHERE id = $2 AND user_id = $1") != null);
    }
    try testing.expect(std.mem.find(u8, Remove.text, "l.id = $2 AND l.user_id = $1 AND t.list_id = l.id AND t.type_id = $3") != null);
    try testing.expect(std.mem.find(u8, SetAmount.text, "WHERE t.list_id = own.id AND t.type_id = $3") != null);
    for ([_][]const u8{ AddTypes.text, AddNamed.text, Things.text, Copy.text, SetAmount.text }) |text| {
        try testing.expect(std.mem.find(u8, text, "FROM shopping_lists WHERE id = $2 AND user_id = $1") != null);
    }
    try testing.expect(std.mem.find(u8, Lists.text, "WHERE l.user_id = $1 ORDER BY l.id LIMIT 51") != null);
    try testing.expect(std.mem.find(u8, Things.text, "LIMIT 501") != null);
    try testing.expect(std.mem.find(u8, Things.text, "WHERE $3 AND c.user_id = $1") != null);
}

test "shopping: the limits are counted after the lock, and an add is whole or nothing" {
    for ([_][]const u8{ Make.text, Copy.text }) |text| {
        const lock = std.mem.find(u8, text, "FOR NO KEY UPDATE").?;
        try testing.expect(lock < std.mem.find(u8, text, "shopping_lists_of(me.id) < 50").?);
    }
    for ([_][]const u8{ AddTypes.text, AddNamed.text }) |text| {
        const lock = std.mem.find(u8, text, "user_id = $1 FOR UPDATE").?;
        try testing.expect(lock < std.mem.find(u8, text, "shopping_room(own.id, k.ids, k.amounts)").?);
        try testing.expect(std.mem.find(u8, text, "room.after BETWEEN 0 AND 500") != null);
        try testing.expect(std.mem.find(u8, text, "SET quantity = shopping_things.quantity + excluded.quantity") != null);
        try testing.expect(std.mem.find(u8, text, "'{}'") != null);
    }
    try testing.expect(std.mem.find(u8, schema_sql, "w.a > 1000000000000), false) AS over,") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "CASE WHEN over OR after > 500 THEN -1 ELSE after END") != null);
    // A new amount waits for an add to the same list, so the add's check still holds.
    try testing.expect(std.mem.find(u8, SetAmount.text, "user_id = $1 FOR UPDATE), done AS (UPDATE") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "LANGUAGE sql VOLATILE") != null);
    try testing.expect(std.mem.find(u8, AddNamed.text, "lower(t.name) = lower(x.n) AND t.published ORDER BY t.id LIMIT 1") != null);
    try testing.expect(std.mem.find(u8, schema_sql, "ON sde_types (lower(name))") != null);
}

test "shopping: an add's parameters, and each thing checked" {
    var types: [types_size_max]u8 = undefined;
    var amounts: [amounts_size_max]u8 = undefined;
    const got = try addTypesParameters(7, 9, &.{ .{ .type_id = 34, .quantity = 28800 }, .{ .type_id = type_id_max, .quantity = quantity_max } }, &types, &amounts);
    try testing.expectEqualStrings("34,2147483647", got[2].?.text);
    try testing.expectEqualStrings("28800,1000000000000", got[3].?.text);
    try testing.expectEqual(@as(i64, 9), got[1].?.int8);
    try testing.expectError(error.ThingInvalid, addTypesParameters(7, 9, &.{.{ .type_id = 0, .quantity = 1 }}, &types, &amounts));
    try testing.expectError(error.ThingInvalid, addTypesParameters(7, 9, &.{.{ .type_id = 34, .quantity = 0 }}, &types, &amounts));
    try testing.expectError(error.ThingInvalid, addTypesParameters(7, 9, &.{.{ .type_id = 34, .quantity = quantity_max + 1 }}, &types, &amounts));
    // The most things at their longest fit.
    const most: [adds_max]Want = @splat(.{ .type_id = type_id_max, .quantity = quantity_max });
    const full = try addTypesParameters(7, 9, &most, &types, &amounts);
    try testing.expectEqual(@as(usize, types_size_max - 1), full[2].?.text.len);
    try testing.expectEqual(@as(usize, amounts_size_max - 1), full[3].?.text.len);
    const too_many: [adds_max + 1]Want = @splat(.{ .type_id = 34, .quantity = 1 });
    try testing.expectError(error.TooManyThings, addTypesParameters(7, 9, &too_many, &types, &amounts));
}

test "shopping: a paste sends its readable lines, and maps each back" {
    const text = "Tritanium\t10\nbad\t1.5\nPyerite x 3\n";
    var paste: paste_mod.Paste = .{};
    try paste_mod.parse(text, &paste);
    var names: [names_size_max]u8 = undefined;
    var amounts: [amounts_size_max]u8 = undefined;
    var sent: [adds_max]u16 = undefined;
    var sent_count: u16 = 0;
    const got = try addNamedParameters(7, 9, text, &paste, &names, &amounts, &sent, &sent_count);
    try testing.expectEqualStrings("Tritanium\nPyerite", got[2].?.text);
    try testing.expectEqualStrings("10,3", got[3].?.text);
    try testing.expectEqual(@as(u16, 2), sent_count);
    try testing.expectEqual(@as(u16, 0), sent[0]);
    try testing.expectEqual(@as(u16, 2), sent[1]);
    // The longest paste's names, each with its newline, fit.
    const long = paste_mod.testRepeat("aaaaaaaaaaaaaaa\n", constants.shopping_paste_size_max / 16);
    try paste_mod.parse(long[0 .. paste_mod.lines_max * 16], &paste);
    const full = try addNamedParameters(7, 9, long, &paste, &names, &amounts, &sent, &sent_count);
    try testing.expectEqual(@as(u16, paste_mod.lines_max), sent_count);
    try testing.expect(full[2].?.text.len <= names_size_max);
}
