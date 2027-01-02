//! The stand-in's stockpiles (src/users/stockpiles.zig): the stockpiles, their things and
//! their ticked characters, kept as the statements change them, and answered as Postgres
//! answers them.
//!
//!   Each statement is matched by its start (src/pg/stand_in.zig) and answered here from
//!   `Store`. The static data is the shopping stand-in's three known ores
//!   (stand_in_shopping.zig): a name or type ID that isn't one of them matches nothing.
//!   The stand-in keeps no inventory and no industry jobs, so nothing is held or coming,
//!   and every thing of a stockpile is short. Putting what is short on a shopping list
//!   goes through that list's own room, as the statement does. The watches' judgment
//!   isn't answered here: the simulation models it (sim/stockpile_alerts.zig).
//!
//! Limits: `Store.piles_max` stockpiles, `Store.things_max` things and `Store.ticks_max`
//! ticked characters in all; a statement that would need more is refused with 53200, as
//! Postgres out of memory.

const std = @import("std");
const assert = std.debug.assert;
const stand_in = @import("stand_in.zig");
const describe = @import("stand_in_login.zig").describe;
const shop = @import("stand_in_shopping.zig");

/// The limits of src/users/stockpiles.zig, copied as the starts are, and checked with them.
pub const stockpiles = struct {
    pub const stockpiles_max: u32 = 30;
    pub const things_max: u32 = 200;
    pub const found_max: u32 = 50;
    pub const name_size_max: u32 = shop.shopping.name_size_max;
    pub const quantity_max: i64 = shop.shopping.quantity_max;
    /// The kind of alert that ticking a stockpile's alerts chooses (src/alerts/kinds.zig).
    pub const alert_kind: u6 = 8;
};

const Output = stand_in.Output;
const Error = stand_in.Error;
const out_of_memory: *const [5]u8 = "53200";
const check_violation: *const [5]u8 = "23514";
const not_owner: i64 = @backingInt(shop.shopping.Refusal.not_owner);
const Line = shop.Line;

pub const Store = struct {
    pub const piles_max: u32 = stockpiles.stockpiles_max + 4;
    pub const things_max: u32 = stockpiles.things_max + 40;
    pub const ticks_max: u32 = 64;

    pub const Pile = struct {
        id: i64 = 0,
        user: i64 = 0,
        /// A station or structure ID, or null: anywhere.
        place: ?i64 = null,
        every: bool = true,
        alerts: bool = false,
        name_len: u8 = 0,
        name: [stockpiles.name_size_max]u8 = undefined,
    };

    pub const Thing = struct { pile: i64 = 0, type_id: i32 = 0, wanted: i64 = 0, low: ?i64 = null, told: bool = false };
    pub const Tick = struct { pile: i64 = 0, character: i64 = 0 };

    piles: [piles_max]Pile = @splat(.{}),
    things: [things_max]Thing = @splat(.{}),
    ticks: [ticks_max]Tick = @splat(.{}),
    next_id: i64 = 1,
};

/// Each statement's start, to tell them apart. The stand-in is a module of its own, so
/// these are copied; src/live/login_stockpiles_test.zig checks them against the
/// statements. An add's start runs past its `want`, which a shopping list's add shares.
pub const starts = .{
    .{ "WITH piles AS (SELECT id, place_id, every FROM stockpiles WHERE user_id = $1", .stockpiles_read },
    .{ "WITH me AS (SELECT id FROM users WHERE id = $1 FOR NO KEY UPDATE), room AS (SELECT stockpiles_of(", .stockpiles_make },
    .{ "WITH done AS (UPDATE stockpiles SET name = ", .stockpiles_rename },
    .{ "WITH done AS (DELETE FROM stockpiles WHERE ", .stockpiles_delete },
    .{ "WITH done AS (UPDATE stockpiles SET place_id = ", .stockpiles_place },
    .{ "WITH done AS (UPDATE stockpiles SET alerts = ", .stockpiles_alerts },
    .{ "WITH " ++ own_locked ++ ", ids AS", .stockpiles_characters },
    .{ "WITH " ++ own_locked ++ ", done AS (UPDATE stockpile_things", .stockpiles_thing },
    .{ "WITH done AS (DELETE FROM stockpile_things", .stockpiles_remove },
    .{ "WITH want AS (SELECT x.o, t.id, x.a FROM unnest(string_to_array($3, ',')::int4[], string_to_array($4, ',')::int8[]) " ++
        "WITH ORDINALITY AS x (id, a, o) LEFT JOIN sde_types t ON t.id = x.id AND t.published), " ++ own_locked, .stockpiles_add_types },
    .{ "WITH want AS (SELECT x.o, m.id, x.a FROM unnest(string_to_array($3, E'\\n'), string_to_array($4, ',')::int8[]) " ++
        "WITH ORDINALITY AS x (n, a, o) LEFT JOIN LATERAL (SELECT t.id FROM sde_types t " ++
        "WHERE lower(t.name) = lower(x.n) AND t.published ORDER BY t.id LIMIT 1) m ON true), " ++ own_locked, .stockpiles_add_named },
    .{ "WITH want AS (SELECT row_number() OVER (ORDER BY t.type_id) AS o, t.type_id AS id, t.quantity AS a FROM shopping_lists", .stockpiles_add_list },
    .{ "WITH want AS (SELECT x.o, x.id, x.a FROM (WITH piles AS", .stockpiles_to_list },
    .{ "SELECT name, place_id, every, alerts FROM stockpiles", .stockpiles_head },
    .{ "SELECT c.character_id, c.name, s.every OR EXISTS", .stockpiles_counted },
    .{ "WITH piles AS (SELECT id, place_id, every FROM stockpiles WHERE id = $2", .stockpiles_things },
    .{ "SELECT t.id::int8, t.name FROM sde_types t WHERE t.published AND strpos", .stockpiles_find },
};
const own_locked = "own AS (SELECT id FROM stockpiles WHERE id = $2 AND user_id = $1 FOR UPDATE)";

/// The RowDescription of a stockpile statement's answer.
pub fn rowDescription(kind: anytype) []const u8 {
    comptime assert(@typeInfo(@TypeOf(kind)) == .@"enum");
    assert(std.mem.startsWith(u8, @tagName(kind), "stockpiles_"));
    return switch (kind) {
        .stockpiles_read => comptime describe("8t8b88"),
        .stockpiles_add_types, .stockpiles_add_named, .stockpiles_add_list, .stockpiles_to_list => comptime describe("88t"),
        .stockpiles_head => comptime describe("t8bb"),
        .stockpiles_counted => comptime describe("8tb"),
        .stockpiles_things => comptime describe("8t88888b"),
        .stockpiles_find => comptime describe("8t"),
        else => comptime describe("8"),
    };
}

/// Answers a stockpile statement from `users` (the stand-in's users, whose stockpiles,
/// characters and shopping lists it reads): its rows, or the SQLSTATE that refused it.
pub fn answer(self: anytype, users: anytype, out: *Output, kind: anytype) Error!?*const [5]u8 {
    assert(self.state == .ready);
    if (kind == .stockpiles_find) {
        try find(out, try self.boundText(0));
        return null;
    }
    const user = try self.boundId(0);
    assert(user > 0);
    const store: *Store = &users.stockpiles;
    switch (kind) {
        .stockpiles_read => try piles(store, out, user),
        .stockpiles_make => return make(store, out, user, try self.boundText(1)),
        .stockpiles_rename => return rename(store, out, user, try self.boundId(1), try self.boundText(2)),
        .stockpiles_delete => try one(out, delete(store, user, try self.boundId(1))),
        .stockpiles_place => try one(out, setPlace(store, user, try self.boundId(1), try optionalId(self, 2))),
        .stockpiles_alerts => try one(out, setAlerts(users, user, try self.boundId(1), try self.boundBool(2))),
        .stockpiles_characters => return setCharacters(self, users, out, user),
        .stockpiles_thing => return setThing(self, store, out, user),
        .stockpiles_remove => try one(out, remove(store, user, try self.boundId(1), try boundInt4(self, 2))),
        .stockpiles_add_types, .stockpiles_add_named => return add(self, store, out, user, kind == .stockpiles_add_named),
        .stockpiles_add_list => try addList(users, out, user, try self.boundId(1), try self.boundId(2)),
        .stockpiles_to_list => try toList(users, out, user, try self.boundId(1), try self.boundId(2)),
        .stockpiles_head => if (ownPile(store, user, try self.boundId(1))) |pile| try headRow(out, pile),
        .stockpiles_counted => try counted(users, out, user, try self.boundId(1)),
        .stockpiles_things => try things(store, out, user, try self.boundId(1)),
        else => unreachable,
    }
    return null;
}

fn boundInt4(self: anytype, at: u32) Error!i32 {
    const bytes = try self.boundText(at);
    if (bytes.len != 4) return error.Malformed;
    const value = std.mem.readInt(i32, bytes[0..4], .big);
    if (value <= 0) return error.Malformed;
    assert(value > 0 and bytes.len == 4);
    return value;
}

/// Bound value `at` as an int8 above zero, or null for NULL.
fn optionalId(self: anytype, at: u32) Error!?i64 {
    assert(at < self.bound_len.len);
    if (self.bound_len[at] == null) return null;
    const id = try self.boundId(at);
    assert(id > 0);
    return id;
}

fn nameOf(pile: *const Store.Pile) []const u8 {
    assert(pile.id > 0);
    assert(pile.name_len <= pile.name.len);
    return pile.name[0..pile.name_len];
}

/// Whether `name` meets the table's check: 1 to `name_size_max` bytes, no control bytes.
fn nameFits(name: []const u8) bool {
    assert(stockpiles.name_size_max <= std.math.maxInt(u8));
    if (name.len == 0 or name.len > stockpiles.name_size_max) return false;
    for (name) |byte| if (byte < 0x20 or byte == 0x7f) return false;
    assert(name.len >= 1);
    return true;
}

pub fn ownPile(store: *Store, user: i64, id: i64) ?*Store.Pile {
    assert(user > 0);
    assert(id > 0);
    for (&store.piles) |*pile| {
        if (pile.id == id and pile.user == user) return pile;
    }
    return null;
}

fn pilesOf(store: *const Store, user: i64) u32 {
    assert(user > 0);
    var count: u32 = 0;
    for (&store.piles) |*pile| count += @intFromBool(pile.id != 0 and pile.user == user);
    assert(count <= Store.piles_max);
    return count;
}

/// How many of the person's stockpiles are short, as the front page counts them
/// (src/users/stockpiles.zig's short_sql): nothing is held here, so each with a thing.
pub fn shortOf(store: *const Store, user: i64) u32 {
    assert(user > 0);
    var count: u32 = 0;
    for (&store.piles) |*pile| {
        if (pile.id == 0 or pile.user != user) continue;
        count += @intFromBool(thingsOf(store, pile.id) > 0);
    }
    assert(count <= pilesOf(store, user));
    return count;
}

pub fn thingsOf(store: *const Store, pile: i64) i64 {
    assert(pile > 0);
    var count: i64 = 0;
    for (&store.things) |*thing| count += @intFromBool(thing.pile == pile);
    assert(count <= Store.things_max);
    return count;
}

/// The person's stockpiles, the oldest first, one past the limit at most. Nothing is
/// held, so every thing is short.
fn piles(store: *Store, out: *Output, user: i64) Error!void {
    assert(user > 0);
    var last: i64 = 0;
    var sent: u32 = 0;
    while (sent < stockpiles.stockpiles_max + 1) : (sent += 1) {
        var next: ?*const Store.Pile = null;
        for (&store.piles) |*pile| {
            if (pile.user != user or pile.id <= last) continue;
            if (next == null or pile.id < next.?.id) next = pile;
        }
        const pile = next orelse break;
        last = pile.id;
        const count = thingsOf(store, pile.id);
        try out.begin('D');
        try out.int(i16, 6);
        try int8Field(out, pile.id);
        try textField(out, nameOf(pile));
        try optionalField(out, pile.place);
        try boolField(out, pile.alerts);
        try int8Field(out, count);
        try int8Field(out, count);
        out.finish();
    }
    assert(sent <= stockpiles.stockpiles_max + 1);
}

fn make(store: *Store, out: *Output, user: i64, name: []const u8) Error!?*const [5]u8 {
    assert(user > 0);
    assert(store.next_id > 0);
    if (!nameFits(name)) return check_violation;
    if (pilesOf(store, user) >= stockpiles.stockpiles_max) {
        try int8Row(out, -1);
        return null;
    }
    for (&store.piles) |*pile| {
        if (pile.id != 0) continue;
        pile.* = .{ .id = store.next_id, .user = user, .name_len = @intCast(name.len) };
        @memcpy(pile.name[0..name.len], name);
        store.next_id += 1;
        try int8Row(out, pile.id);
        return null;
    }
    return out_of_memory;
}

fn rename(store: *Store, out: *Output, user: i64, id: i64, name: []const u8) Error!?*const [5]u8 {
    assert(user > 0 and id > 0);
    assert(store.next_id > 0);
    const pile = ownPile(store, user, id) orelse {
        try one(out, 0);
        return null;
    };
    if (!nameFits(name)) return check_violation;
    pile.name_len = @intCast(name.len);
    @memcpy(pile.name[0..name.len], name);
    try one(out, 1);
    return null;
}

fn delete(store: *Store, user: i64, id: i64) i64 {
    assert(user > 0 and id > 0);
    const pile = ownPile(store, user, id) orelse return 0;
    for (&store.things) |*thing| {
        if (thing.pile == id) thing.* = .{};
    }
    for (&store.ticks) |*tick| {
        if (tick.pile == id) tick.* = .{};
    }
    pile.* = .{};
    assert(thingsOf(store, id) == 0);
    return 1;
}

fn setPlace(store: *Store, user: i64, id: i64, place: ?i64) i64 {
    assert(user > 0 and id > 0);
    assert(place == null or place.? > 0);
    const pile = ownPile(store, user, id) orelse return 0;
    pile.place = place;
    return 1;
}

/// Turning alerts on also chooses the kind, as the statement's insert into alert_choices.
fn setAlerts(users: anytype, user: i64, id: i64, on: bool) i64 {
    assert(user > 0 and id > 0);
    const pile = ownPile(&users.stockpiles, user, id) orelse return 0;
    pile.alerts = on;
    if (on) {
        if (users.userRow(user)) |row| row.alert_kinds |= @as(i64, 1) << stockpiles.alert_kind;
    }
    assert(pile.alerts == on);
    return 1;
}

fn tickOf(store: *const Store, pile: i64, character: i64) ?usize {
    assert(pile > 0);
    assert(character > 0);
    for (&store.ticks, 0..) |*tick, at| {
        if (tick.pile == pile and tick.character == character) return at;
    }
    return null;
}

fn freeTick(store: *const Store) ?usize {
    assert(store.ticks.len == Store.ticks_max);
    for (&store.ticks, 0..) |*tick, at| {
        if (tick.pile == 0) return at;
    }
    assert(Store.ticks_max > 0);
    return null;
}

/// Whether `id` is among the comma list `ids`.
fn listed(ids: []const u8, id: i64) Error!bool {
    assert(id > 0);
    assert(ids.len <= stand_in.bound_size_max);
    if (ids.len == 0) return false;
    var parts = std.mem.splitScalar(u8, ids, ',');
    var seen: u32 = 0;
    while (parts.next()) |part| : (seen += 1) {
        assert(seen <= ids.len);
        const value = std.fmt.parseInt(i64, part, 10) catch return error.Malformed;
        if (value == id) return true;
    }
    return false;
}

fn setCharacters(self: anytype, users: anytype, out: *Output, user: i64) Error!?*const [5]u8 {
    const store: *Store = &users.stockpiles;
    const id = try self.boundId(1);
    const every = try self.boundBool(2);
    const ids = try self.boundText(3);
    // A list Postgres can't read as int8[] refuses the whole statement.
    var parts = std.mem.splitScalar(u8, ids, ',');
    if (ids.len > 0) while (parts.next()) |part| {
        _ = std.fmt.parseInt(i64, part, 10) catch return "22P02";
    };
    const pile = ownPile(store, user, id) orelse {
        try one(out, 0);
        return null;
    };
    pile.every = every;
    for (&store.ticks) |*tick| {
        if (tick.pile == id and (every or !try listed(ids, tick.character))) tick.* = .{};
    }
    if (!every) for (&users.characters) |*character| {
        if (character.id == 0 or character.user != user or !try listed(ids, character.id)) continue;
        if (tickOf(store, id, character.id) != null) continue;
        const free = freeTick(store) orelse return out_of_memory;
        store.ticks[free] = .{ .pile = id, .character = character.id };
    };
    assert(!every or !ticked(store, id));
    try one(out, 1);
    return null;
}

fn ticked(store: *const Store, pile: i64) bool {
    assert(pile > 0);
    assert(store.ticks.len == Store.ticks_max);
    for (&store.ticks) |*tick| if (tick.pile == pile) return true;
    return false;
}

fn setThing(self: anytype, store: *Store, out: *Output, user: i64) Error!?*const [5]u8 {
    const id = try self.boundId(1);
    const type_id = try boundInt4(self, 2);
    const wanted = try self.boundId(3);
    const low = try optionalId(self, 4);
    if (wanted > stockpiles.quantity_max) return check_violation;
    if (low) |level| if (level >= wanted) return check_violation;
    var count: i64 = 0;
    if (ownPile(store, user, id) != null) for (&store.things) |*thing| {
        if (thing.pile != id or thing.type_id != type_id) continue;
        thing.wanted = wanted;
        thing.low = low;
        count = 1;
    };
    assert(count == 0 or count == 1);
    try one(out, count);
    return null;
}

fn remove(store: *Store, user: i64, id: i64, type_id: i32) i64 {
    assert(user > 0 and id > 0);
    assert(type_id > 0);
    if (ownPile(store, user, id) == null) return 0;
    for (&store.things) |*thing| {
        if (thing.pile != id or thing.type_id != type_id) continue;
        thing.* = .{};
        return 1;
    }
    return 0;
}

/// What `stockpile_room` answers: the things the stockpile would hold, or -1 when an
/// amount or the count of things would pass its limit.
pub fn room(store: *const Store, pile: i64, lines: []const Line) i64 {
    assert(pile > 0);
    assert(lines.len <= shop.shopping.adds_max);
    var after = thingsOf(store, pile);
    for (lines, 0..) |line, at| {
        const type_id = line.type_id orelse continue;
        var total: i64 = 0;
        var first = true;
        for (lines, 0..) |other, place| {
            if (other.type_id != type_id) continue;
            if (place < at) first = false;
            total +|= other.amount;
        }
        if (!first) continue;
        var held: i64 = 0;
        for (&store.things) |*thing| {
            if (thing.pile == pile and thing.type_id == type_id) held = thing.wanted;
        }
        if (held +| total > stockpiles.quantity_max) return -1;
        after += @intFromBool(held == 0);
    }
    return if (after > stockpiles.things_max) -1 else after;
}

fn putThing(store: *Store, pile: i64, type_id: i32, amount: i64) bool {
    assert(pile > 0 and type_id > 0);
    assert(amount >= 1 and amount <= stockpiles.quantity_max);
    for (&store.things) |*thing| {
        if (thing.pile != pile or thing.type_id != type_id) continue;
        thing.wanted += amount;
        return true;
    }
    for (&store.things) |*thing| {
        if (thing.pile != 0) continue;
        thing.* = .{ .pile = pile, .type_id = type_id, .wanted = amount };
        return true;
    }
    return false;
}

fn add(self: anytype, store: *Store, out: *Output, user: i64, named: bool) Error!?*const [5]u8 {
    const id = try self.boundId(1);
    var lines: [shop.shopping.adds_max]Line = undefined;
    const count = try shop.linesOf(self, named, &lines);
    var unmatched: [stand_in.bound_size_max * 2]u8 = undefined;
    var unmatched_len: usize = 0;
    for (lines[0..count], 1..) |line, number| {
        if (line.type_id != null) continue;
        const sep: []const u8 = if (unmatched_len == 0) "" else ",";
        const written = std.fmt.bufPrint(unmatched[unmatched_len..], "{s}{d}", .{ sep, number }) catch return out_of_memory;
        unmatched_len += written.len;
    }
    assert(count >= 1 and unmatched_len <= unmatched.len);
    if (!try putLines(store, out, user, id, lines[0..count], unmatched[0..unmatched_len])) return out_of_memory;
    return null;
}

/// Puts `lines` on stockpile `id` if it is the person's and they fit, and answers as the
/// adds do. False when the stand-in has no room left, as Postgres out of memory.
fn putLines(store: *Store, out: *Output, user: i64, id: i64, lines: []const Line, unmatched: []const u8) Error!bool {
    assert(user > 0 and id > 0);
    assert(lines.len <= shop.shopping.adds_max);
    var after: i64 = not_owner;
    var rows: i64 = 0;
    if (ownPile(store, user, id) != null) {
        after = room(store, id, lines);
        if (after >= 0) {
            const before: usize = @intCast(thingsOf(store, id));
            if (store.things.len - before < lines.len) return false;
            for (lines) |line| {
                if (line.type_id) |type_id| {
                    if (!putThing(store, id, type_id, line.amount)) return false;
                }
            }
            rows = shop.distinctKnown(lines);
        }
    }
    try addedRow(out, after, rows, unmatched);
    return true;
}

fn addedRow(out: *Output, after: i64, rows: i64, unmatched: []const u8) Error!void {
    assert(after >= not_owner);
    assert(rows >= 0);
    try out.begin('D');
    try out.int(i16, 3);
    try int8Field(out, after);
    try int8Field(out, rows);
    try textField(out, unmatched);
    out.finish();
}

/// Every thing of the person's shopping list `list`, by type, added to stockpile `id`; a
/// list that isn't theirs adds nothing.
fn addList(users: anytype, out: *Output, user: i64, id: i64, list: i64) Error!void {
    assert(user > 0 and id > 0);
    assert(list > 0);
    var lines: [shop.Store.things_max]Line = undefined;
    var count: usize = 0;
    if (shop.ownList(&users.shopping, user, list) != null) {
        var last: i32 = 0;
        while (count < lines.len) : (count += 1) {
            var next: ?*const shop.Store.Thing = null;
            for (&users.shopping.things) |*thing| {
                if (thing.list != list or thing.type_id <= last) continue;
                if (next == null or thing.type_id < next.?.type_id) next = thing;
            }
            const thing = next orelse break;
            last = thing.type_id;
            lines[count] = .{ .type_id = thing.type_id, .amount = thing.quantity };
        }
    }
    // A shopping list holds at most as many things as an add may name.
    if (count > shop.shopping.adds_max) return error.Malformed;
    if (!try putLines(&users.stockpiles, out, user, id, lines[0..count], "")) return error.Malformed;
}

/// What the person's stockpile `pile` is short of (all of it: nothing is held), put on
/// their shopping list `list` through that list's room; a stockpile that isn't theirs
/// adds nothing, and a list that isn't theirs answers the shopping refusal.
fn toList(users: anytype, out: *Output, user: i64, list: i64, pile: i64) Error!void {
    assert(user > 0 and list > 0);
    assert(pile > 0);
    const store: *Store = &users.stockpiles;
    var lines: [stockpiles.things_max]Line = undefined;
    var count: usize = 0;
    if (ownPile(store, user, pile) != null) {
        var last: i32 = 0;
        while (count < lines.len) : (count += 1) {
            var next: ?*const Store.Thing = null;
            for (&store.things) |*thing| {
                if (thing.pile != pile or thing.type_id <= last) continue;
                if (next == null or thing.type_id < next.?.type_id) next = thing;
            }
            const thing = next orelse break;
            last = thing.type_id;
            lines[count] = .{ .type_id = thing.type_id, .amount = thing.wanted };
        }
    }
    var after: i64 = not_owner;
    var rows: i64 = 0;
    if (shop.ownList(&users.shopping, user, list) != null) {
        after = shop.room(&users.shopping, list, lines[0..count]);
        if (after >= 0) {
            for (lines[0..count]) |line| {
                if (!shop.putThing(&users.shopping, list, line.type_id.?, line.amount)) return error.Malformed;
            }
            rows = @intCast(count);
        }
    }
    try addedRow(out, after, rows, "");
}

fn headRow(out: *Output, pile: *const Store.Pile) Error!void {
    assert(pile.id > 0);
    assert(pile.name_len >= 1);
    try out.begin('D');
    try out.int(i16, 4);
    try textField(out, nameOf(pile));
    try optionalField(out, pile.place);
    try boolField(out, pile.every);
    try boolField(out, pile.alerts);
    out.finish();
}

/// The person's characters by name (bytewise, then ID), each with whether it counts for
/// their stockpile `id`; none when it isn't theirs.
fn counted(users: anytype, out: *Output, user: i64, id: i64) Error!void {
    assert(user > 0 and id > 0);
    const store: *Store = &users.stockpiles;
    const pile = ownPile(store, user, id) orelse return;
    var last_name: []const u8 = "";
    var last_id: i64 = 0;
    var sent: u32 = 0;
    while (sent < users.characters.len) : (sent += 1) {
        var next: ?usize = null;
        var next_name: []const u8 = "";
        for (&users.characters, 0..) |*character, at| {
            if (character.id == 0 or character.user != user) continue;
            const name = character.name[0..character.name_len];
            if (!sortsAfter(name, character.id, last_name, last_id)) continue;
            if (next == null or sortsAfter(next_name, users.characters[next.?].id, name, character.id)) {
                next = at;
                next_name = name;
            }
        }
        const character = &users.characters[next orelse break];
        last_name = next_name;
        last_id = character.id;
        try out.begin('D');
        try out.int(i16, 3);
        try int8Field(out, character.id);
        try textField(out, next_name);
        try boolField(out, pile.every or tickOf(store, id, character.id) != null);
        out.finish();
    }
    assert(sent <= users.characters.len);
}

/// The stockpile's things by name, then type: wanted, the lower level, held and coming
/// (none here), no job's end, and whether a shortage was told.
fn things(store: *Store, out: *Output, user: i64, id: i64) Error!void {
    assert(user > 0 and id > 0);
    if (ownPile(store, user, id) == null) return;
    var sent: u32 = 0;
    var last_name: []const u8 = "";
    var last_type: i32 = 0;
    while (sent < stockpiles.things_max + 1) : (sent += 1) {
        var next: ?*const Store.Thing = null;
        var next_name: []const u8 = "";
        for (&store.things) |*thing| {
            if (thing.pile != id) continue;
            const name = nameById(thing.type_id);
            if (!sortsAfter(name, thing.type_id, last_name, last_type)) continue;
            if (next == null or sortsAfter(next_name, next.?.type_id, name, thing.type_id)) {
                next = thing;
                next_name = name;
            }
        }
        const thing = next orelse break;
        last_name = next_name;
        last_type = thing.type_id;
        try thingRow(out, thing, next_name);
    }
    assert(sent <= stockpiles.things_max + 1);
}

fn thingRow(out: *Output, thing: *const Store.Thing, name: []const u8) Error!void {
    assert(thing.pile > 0 and thing.wanted > 0);
    assert(thing.low == null or thing.low.? < thing.wanted);
    try out.begin('D');
    try out.int(i16, 8);
    try int8Field(out, thing.type_id);
    try textField(out, name);
    try int8Field(out, thing.wanted);
    try optionalField(out, thing.low);
    try int8Field(out, 0);
    try int8Field(out, 0);
    try optionalField(out, null);
    try boolField(out, thing.told);
    out.finish();
}

/// Whether (name, id) sorts after (last_name, last_id), bytewise as COLLATE "C".
fn sortsAfter(name: []const u8, id: i64, last_name: []const u8, last_id: i64) bool {
    assert(id > 0);
    assert(last_id >= 0);
    return switch (std.mem.order(u8, name, last_name)) {
        .gt => true,
        .lt => false,
        .eq => id > last_id,
    };
}

fn nameById(type_id: i32) []const u8 {
    assert(type_id > 0);
    for (shop.known) |each| {
        if (each.id == type_id) return each.name;
    }
    assert(shop.known.len == 3);
    return "";
}

/// The known types whose name holds `text` in any case: those starting with it first,
/// then by name.
fn find(out: *Output, text: []const u8) Error!void {
    assert(text.len <= stand_in.bound_size_max);
    comptime assert(shop.known.len < stockpiles.found_max);
    const by_name = comptime sorted: {
        var order: [shop.known.len]usize = undefined;
        for (&order, 0..) |*at, index| at.* = index;
        std.mem.sort(usize, &order, {}, struct {
            fn less(_: void, a: usize, b: usize) bool {
                return std.mem.order(u8, shop.known[a].name, shop.known[b].name) == .lt;
            }
        }.less);
        break :sorted order;
    };
    for ([_]bool{ true, false }) |starting| {
        for (by_name) |at| {
            const each = shop.known[at];
            const place = std.ascii.findIgnoreCase(each.name, text) orelse continue;
            if ((place == 0) != starting) continue;
            try out.begin('D');
            try out.int(i16, 2);
            try int8Field(out, each.id);
            try textField(out, each.name);
            out.finish();
        }
    }
}

fn int8Field(out: *Output, value: i64) Error!void {
    try out.int(i32, 8);
    try out.int(i64, value);
}

fn optionalField(out: *Output, value: ?i64) Error!void {
    if (value) |v| try int8Field(out, v) else try out.int(i32, -1);
}

fn boolField(out: *Output, value: bool) Error!void {
    try out.int(i32, 1);
    try out.bytes(&.{@intFromBool(value)});
}

fn textField(out: *Output, text: []const u8) Error!void {
    assert(text.len <= std.math.maxInt(i32));
    try out.int(i32, @intCast(text.len));
    try out.bytes(text);
}

fn int8Row(out: *Output, value: i64) Error!void {
    try out.begin('D');
    try out.int(i16, 1);
    try int8Field(out, value);
    out.finish();
}

fn one(out: *Output, count: i64) Error!void {
    assert(count == 0 or count == 1);
    try int8Row(out, count);
}

comptime {
    assert(Store.piles_max > stockpiles.stockpiles_max);
    assert(Store.things_max > stockpiles.things_max);
    assert(stockpiles.things_max <= shop.shopping.adds_max);
}

const testing = std.testing;

test "stand-in stockpiles: the room counts new types once and refuses past either limit" {
    var store: Store = .{};
    try testing.expect(putThing(&store, 7, 34, 5));
    const lines = [_]Line{
        .{ .type_id = 34, .amount = 1 },
        .{ .type_id = 35, .amount = 2 },
        .{ .type_id = 35, .amount = 3 },
        .{ .type_id = null, .amount = 4 },
    };
    try testing.expectEqual(@as(i64, 2), room(&store, 7, &lines));
    const big = [_]Line{.{ .type_id = 34, .amount = stockpiles.quantity_max - 4 }};
    try testing.expectEqual(@as(i64, -1), room(&store, 7, &big));
    const fits = [_]Line{.{ .type_id = 34, .amount = stockpiles.quantity_max - 5 }};
    try testing.expectEqual(@as(i64, 1), room(&store, 7, &fits));
    var type_id: i32 = 1000;
    while (type_id < 1000 + @as(i32, stockpiles.things_max) - 1) : (type_id += 1) {
        try testing.expect(putThing(&store, 7, type_id, 1));
    }
    const held = [_]Line{.{ .type_id = 34, .amount = 1 }};
    try testing.expectEqual(@as(i64, stockpiles.things_max), room(&store, 7, &held));
    const new = [_]Line{.{ .type_id = 5, .amount = 1 }};
    try testing.expectEqual(@as(i64, -1), room(&store, 7, &new));
}

test "stand-in stockpiles: a comma list is read whole, and an empty one lists nothing" {
    try testing.expect(try listed("3,12,7", 12));
    try testing.expect(!try listed("3,12,7", 1));
    try testing.expect(!try listed("", 3));
    try testing.expectError(error.Malformed, listed("3,x", 4));
    try testing.expect(nameFits("Rorqual fuel"));
    try testing.expect(!nameFits(""));
    try testing.expect(!nameFits("a\tb"));
}
