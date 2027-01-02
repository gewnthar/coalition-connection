//! The stand-in's shopping lists (src/users/shopping.zig): the lists and their things, kept
//! as the statements change them, and answered as Postgres answers them.
//!
//!   Each statement is matched by its start (src/pg/stand_in.zig) and answered here from
//!   `Store`. The static data is three known ores (`known`): a name or type ID that isn't
//!   one of them matches nothing. Nothing is held, and Mexallon has no price. A bound value
//!   longer than the stand-in's `bound_size_max` is refused as malformed, so the tests paste
//!   short lists; the paste's reader has its own fuzzer.
//!
//! Limits: `Store.lists_max` lists and `Store.things_max` things in all; a statement that
//! would need more is refused with 53200, as Postgres out of memory.

const std = @import("std");
const assert = std.debug.assert;
/// The limits of src/users/shopping.zig, copied as the starts are, and checked with them.
pub const shopping = struct {
    pub const lists_max: u32 = 50;
    pub const things_max: u32 = 500;
    pub const name_size_max: u32 = 64;
    pub const quantity_max: i64 = 1_000_000_000_000;
    pub const adds_max: u32 = 500;
    pub const Refusal = enum(i8) { not_owner = -2, too_much = -1 };
};
const stand_in = @import("stand_in.zig");
const describe = @import("stand_in_login.zig").describe;

const Output = stand_in.Output;
const Error = stand_in.Error;
const out_of_memory: *const [5]u8 = "53200";

pub const Store = struct {
    pub const lists_max: u32 = shopping.lists_max + 14;
    pub const things_max: u32 = shopping.things_max + 100;

    pub const List = struct {
        id: i64 = 0,
        user: i64 = 0,
        name_len: u8 = 0,
        name: [shopping.name_size_max]u8 = undefined,
    };

    pub const Thing = struct { list: i64 = 0, type_id: i32 = 0, quantity: i64 = 0 };

    lists: [lists_max]List = @splat(.{}),
    things: [things_max]Thing = @splat(.{}),
    next_id: i64 = 1,
};

/// The static data's three known types.
pub const Known = struct { id: i32, name: []const u8, price_cents: ?i64 };
pub const known = [_]Known{
    .{ .id = 34, .name = "Tritanium", .price_cents = 500 },
    .{ .id = 35, .name = "Pyerite", .price_cents = 1000 },
    .{ .id = 36, .name = "Mexallon", .price_cents = null },
};
/// One ore's packaged m³ in millionths.
const volume_millionths: i64 = 10_000;

/// Each statement's start, to tell them apart. The stand-in is a module of its own, so
/// these are copied; src/live/login_shopping_test.zig checks them against the statements.
pub const starts = .{
    .{ "SELECT l.id, l.name, (SELECT count(*) FROM shopping_things", .shopping_lists },
    .{ lock_and_room ++ "made AS", .shopping_make },
    .{ lock_and_room ++ "source AS", .shopping_copy },
    .{ "WITH done AS (UPDATE shopping_lists", .shopping_rename },
    .{ "WITH done AS (DELETE FROM shopping_lists", .shopping_delete },
    .{ "WITH own AS (SELECT id FROM shopping_lists WHERE id = $2 AND user_id = $1 FOR UPDATE), done AS (UPDATE shopping_things", .shopping_amount },
    .{ "WITH done AS (DELETE FROM shopping_things", .shopping_remove },
    .{ "WITH want AS (SELECT x.o, t.id", .shopping_add_types },
    .{ "WITH want AS (SELECT x.o, m.id", .shopping_add_named },
    .{ "SELECT name FROM shopping_lists", .shopping_head },
    .{ "WITH own AS (SELECT id FROM shopping_lists WHERE id = $2 AND user_id = $1), wanted AS", .shopping_things },
};
const lock_and_room = std.fmt.comptimePrint(
    "WITH me AS (SELECT id FROM users WHERE id = $1 FOR NO KEY UPDATE), room AS (SELECT shopping_lists_of(me.id) < {d} AS fits FROM me), ",
    .{shopping.lists_max},
);

/// The RowDescription of a shopping statement's answer.
pub fn rowDescription(kind: anytype) []const u8 {
    comptime assert(@typeInfo(@TypeOf(kind)) == .@"enum");
    assert(@tagName(kind).len > "shopping_".len);
    return switch (kind) {
        .shopping_lists => comptime describe("8t8"),
        .shopping_add_types, .shopping_add_named => comptime describe("88t"),
        .shopping_head => comptime describe("t"),
        .shopping_things => comptime describe("8t8888"),
        else => comptime describe("8"),
    };
}

/// Answers a shopping statement from `store`: its rows, or the SQLSTATE that refused it.
pub fn answer(self: anytype, store: *Store, out: *Output, kind: anytype) Error!?*const [5]u8 {
    assert(self.state == .ready);
    const user = try self.boundId(0);
    assert(user > 0);
    switch (kind) {
        .shopping_lists => try lists(store, out, user),
        .shopping_make => return make(self, store, out, user),
        .shopping_copy => return copy(self, store, out, user),
        .shopping_rename => try one(out, rename(store, user, try self.boundId(1), try self.boundText(2))),
        .shopping_delete => try one(out, delete(store, user, try self.boundId(1))),
        .shopping_amount => try one(out, setAmount(store, user, try self.boundId(1), try boundInt4(self, 2), try self.boundId(3))),
        .shopping_remove => try one(out, remove(store, user, try self.boundId(1), try boundInt4(self, 2))),
        .shopping_add_types, .shopping_add_named => return add(self, store, out, user, kind == .shopping_add_named),
        .shopping_head => if (ownList(store, user, try self.boundId(1))) |list| try textRow(out, nameOf(list)),
        .shopping_things => try things(store, out, user, try self.boundId(1), try self.boundBool(2)),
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

fn nameOf(list: *const Store.List) []const u8 {
    assert(list.id > 0);
    assert(list.name_len <= list.name.len);
    return list.name[0..list.name_len];
}

pub fn ownList(store: *Store, user: i64, id: i64) ?*Store.List {
    assert(user > 0);
    assert(id > 0);
    for (&store.lists) |*list| {
        if (list.id == id and list.user == user) return list;
    }
    return null;
}

fn listsOf(store: *const Store, user: i64) u32 {
    assert(user > 0);
    var count: u32 = 0;
    for (&store.lists) |*list| count += @intFromBool(list.id != 0 and list.user == user);
    assert(count <= Store.lists_max);
    return count;
}

pub fn thingsOf(store: *const Store, list: i64) i64 {
    assert(list > 0);
    var count: i64 = 0;
    for (&store.things) |*thing| count += @intFromBool(thing.list == list);
    assert(count <= Store.things_max);
    return count;
}

/// The person's lists, the oldest first, one past the limit at most.
fn lists(store: *Store, out: *Output, user: i64) Error!void {
    assert(user > 0);
    var last: i64 = 0;
    var sent: u32 = 0;
    while (sent < shopping.lists_max + 1) : (sent += 1) {
        var next: ?*const Store.List = null;
        for (&store.lists) |*list| {
            if (list.user != user or list.id <= last) continue;
            if (next == null or list.id < next.?.id) next = list;
        }
        const list = next orelse break;
        last = list.id;
        try out.begin('D');
        try out.int(i16, 3);
        try int8Field(out, list.id);
        try textField(out, nameOf(list));
        try int8Field(out, thingsOf(store, list.id));
        out.finish();
    }
    assert(sent <= shopping.lists_max + 1);
}

/// A new list for `user` named `name`: its ID, or -1 when they have the limit.
fn put(store: *Store, user: i64, name: []const u8) ?i64 {
    assert(user > 0);
    assert(name.len >= 1 and name.len <= shopping.name_size_max);
    if (listsOf(store, user) >= shopping.lists_max) return -1;
    for (&store.lists) |*list| {
        if (list.id != 0) continue;
        list.* = .{ .id = store.next_id, .user = user, .name_len = @intCast(name.len) };
        @memcpy(list.name[0..name.len], name);
        store.next_id += 1;
        return list.id;
    }
    return null;
}

fn make(self: anytype, store: *Store, out: *Output, user: i64) Error!?*const [5]u8 {
    const name = try self.boundText(1);
    if (name.len == 0 or name.len > shopping.name_size_max) return "23514";
    const id = put(store, user, name) orelse return out_of_memory;
    assert(id == -1 or id > 0);
    try int8Row(out, id);
    return null;
}

fn copy(self: anytype, store: *Store, out: *Output, user: i64) Error!?*const [5]u8 {
    const source = try self.boundId(1);
    const name = try self.boundText(2);
    if (name.len == 0 or name.len > shopping.name_size_max) return "23514";
    if (ownList(store, user, source) == null) {
        try int8Row(out, -2);
        return null;
    }
    const wanted = thingsOf(store, source);
    var free: i64 = 0;
    for (&store.things) |*thing| free += @intFromBool(thing.list == 0);
    if (free < wanted) return out_of_memory;
    const id = put(store, user, name) orelse return out_of_memory;
    if (id > 0) {
        for (0..store.things.len) |at| {
            const thing = store.things[at];
            if (thing.list == source) _ = putThing(store, id, thing.type_id, thing.quantity);
        }
    }
    assert(id == -1 or thingsOf(store, id) == wanted);
    try int8Row(out, id);
    return null;
}

pub fn putThing(store: *Store, list: i64, type_id: i32, quantity: i64) bool {
    assert(list > 0 and type_id > 0);
    assert(quantity >= 1 and quantity <= shopping.quantity_max);
    for (&store.things) |*thing| {
        if (thing.list != list or thing.type_id != type_id) continue;
        thing.quantity += quantity;
        return true;
    }
    for (&store.things) |*thing| {
        if (thing.list != 0) continue;
        thing.* = .{ .list = list, .type_id = type_id, .quantity = quantity };
        return true;
    }
    return false;
}

fn rename(store: *Store, user: i64, id: i64, name: []const u8) i64 {
    assert(user > 0 and id > 0);
    if (name.len == 0 or name.len > shopping.name_size_max) return 0;
    const list = ownList(store, user, id) orelse return 0;
    list.name_len = @intCast(name.len);
    @memcpy(list.name[0..name.len], name);
    assert(std.mem.eql(u8, nameOf(list), name));
    return 1;
}

fn delete(store: *Store, user: i64, id: i64) i64 {
    assert(user > 0 and id > 0);
    const list = ownList(store, user, id) orelse return 0;
    for (&store.things) |*thing| {
        if (thing.list == id) thing.* = .{};
    }
    list.* = .{};
    assert(thingsOf(store, id) == 0);
    return 1;
}

fn setAmount(store: *Store, user: i64, id: i64, type_id: i32, quantity: i64) i64 {
    assert(user > 0 and id > 0);
    assert(type_id > 0 and quantity > 0);
    if (ownList(store, user, id) == null) return 0;
    for (&store.things) |*thing| {
        if (thing.list != id or thing.type_id != type_id) continue;
        thing.quantity = quantity;
        return 1;
    }
    return 0;
}

fn remove(store: *Store, user: i64, id: i64, type_id: i32) i64 {
    assert(user > 0 and id > 0);
    assert(type_id > 0);
    if (ownList(store, user, id) == null) return 0;
    for (&store.things) |*thing| {
        if (thing.list != id or thing.type_id != type_id) continue;
        thing.* = .{};
        return 1;
    }
    return 0;
}

/// One line of an add: its known type, or none, and its amount.
pub const Line = struct { type_id: ?i32, amount: i64 };

fn knownByName(name: []const u8) ?i32 {
    assert(name.len <= stand_in.bound_size_max);
    for (known) |each| {
        if (std.ascii.eqlIgnoreCase(each.name, name)) return each.id;
    }
    assert(known.len == 3);
    return null;
}

fn knownById(text: []const u8) Error!?i32 {
    const id = std.fmt.parseInt(i32, text, 10) catch return error.Malformed;
    for (known) |each| {
        if (each.id == id) return id;
    }
    assert(known.len == 3);
    return null;
}

/// The add's lines from its bound texts: names one a line, or type IDs, with the amounts.
pub fn linesOf(self: anytype, named: bool, lines: *[shopping.adds_max]Line) Error!u32 {
    var keys = std.mem.splitScalar(u8, try self.boundText(2), if (named) '\n' else ',');
    var amounts = std.mem.splitScalar(u8, try self.boundText(3), ',');
    var count: u32 = 0;
    while (keys.next()) |key| : (count += 1) {
        if (count == lines.len) return error.Malformed;
        const amount_text = amounts.next() orelse return error.Malformed;
        const amount = std.fmt.parseInt(i64, amount_text, 10) catch return error.Malformed;
        if (amount < 1) return error.Malformed;
        lines[count] = .{ .type_id = if (named) knownByName(key) else try knownById(key), .amount = amount };
    }
    if (amounts.next() != null) return error.Malformed;
    assert(count >= 1 and count <= lines.len);
    return count;
}

/// What `shopping_room` answers: the things the list would hold, or -1 when an amount
/// or the count of things would pass its limit.
pub fn room(store: *const Store, list: i64, lines: []const Line) i64 {
    assert(list > 0);
    assert(lines.len <= shopping.adds_max);
    var after = thingsOf(store, list);
    for (lines, 0..) |line, at| {
        const type_id = line.type_id orelse continue;
        var total: i64 = 0;
        var first = true;
        for (lines[0..], 0..) |other, place| {
            if (other.type_id != type_id) continue;
            if (place < at) first = false;
            total +|= other.amount;
        }
        if (!first) continue;
        var held: i64 = 0;
        for (&store.things) |*thing| {
            if (thing.list == list and thing.type_id == type_id) held = thing.quantity;
        }
        if (held +| total > shopping.quantity_max) return -1;
        after += @intFromBool(held == 0);
    }
    return if (after > shopping.things_max) -1 else after;
}

fn add(self: anytype, store: *Store, out: *Output, user: i64, named: bool) Error!?*const [5]u8 {
    const id = try self.boundId(1);
    var lines: [shopping.adds_max]Line = undefined;
    const count = try linesOf(self, named, &lines);
    var unmatched: [stand_in.bound_size_max * 2]u8 = undefined;
    var unmatched_len: usize = 0;
    for (lines[0..count], 1..) |line, number| {
        if (line.type_id != null) continue;
        const sep: []const u8 = if (unmatched_len == 0) "" else ",";
        const written = std.fmt.bufPrint(unmatched[unmatched_len..], "{s}{d}", .{ sep, number }) catch return out_of_memory;
        unmatched_len += written.len;
    }
    var after: i64 = @backingInt(shopping.Refusal.not_owner);
    var rows: i64 = 0;
    if (ownList(store, user, id) != null) {
        after = room(store, id, lines[0..count]);
        if (after >= 0 and after <= shopping.things_max) {
            const before = thingsOf(store, id);
            if (store.things.len - @as(usize, @intCast(before)) < count) return out_of_memory;
            for (lines[0..count]) |line| {
                if (line.type_id) |type_id| {
                    if (!putThing(store, id, type_id, line.amount)) return out_of_memory;
                }
            }
            rows = distinctKnown(lines[0..count]);
        }
    }
    assert(unmatched_len <= unmatched.len);
    try out.begin('D');
    try out.int(i16, 3);
    try int8Field(out, after);
    try int8Field(out, rows);
    try textField(out, unmatched[0..unmatched_len]);
    out.finish();
    return null;
}

pub fn distinctKnown(lines: []const Line) i64 {
    assert(lines.len <= shopping.adds_max);
    var count: i64 = 0;
    for (lines, 0..) |line, at| {
        const type_id = line.type_id orelse continue;
        for (lines[0..at]) |other| {
            if (other.type_id == type_id) break;
        } else count += 1;
    }
    assert(count <= lines.len);
    return count;
}

/// The list's things by name, then type: wanted, held (none here), m³ and price.
fn things(store: *Store, out: *Output, user: i64, id: i64, shown: bool) Error!void {
    assert(user > 0 and id > 0);
    if (ownList(store, user, id) == null) return;
    var sent: u32 = 0;
    var last_name: []const u8 = "";
    var last_type: i32 = 0;
    while (sent < shopping.things_max + 1) : (sent += 1) {
        var next: ?*const Store.Thing = null;
        var next_name: []const u8 = "";
        for (&store.things) |*thing| {
            if (thing.list != id) continue;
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
    assert(sent <= shopping.things_max + 1);
    _ = shown; // The stand-in holds nothing, shown or not.
}

/// Whether (name, type) sorts after (last_name, last_type), bytewise as COLLATE "C".
fn sortsAfter(name: []const u8, type_id: i32, last_name: []const u8, last_type: i32) bool {
    assert(type_id > 0);
    assert(last_type >= 0);
    return switch (std.mem.order(u8, name, last_name)) {
        .gt => true,
        .lt => false,
        .eq => type_id > last_type,
    };
}

fn nameById(type_id: i32) []const u8 {
    assert(type_id > 0);
    for (known) |each| {
        if (each.id == type_id) return each.name;
    }
    assert(known.len == 3);
    return "";
}

fn thingRow(out: *Output, thing: *const Store.Thing, name: []const u8) Error!void {
    assert(thing.list > 0 and thing.quantity > 0);
    const is_known = name.len > 0;
    var price: ?i64 = null;
    for (known) |each| {
        if (each.id == thing.type_id) price = each.price_cents;
    }
    try out.begin('D');
    try out.int(i16, 6);
    try int8Field(out, thing.type_id);
    try textField(out, name);
    try int8Field(out, thing.quantity);
    try int8Field(out, 0);
    if (is_known) try int8Field(out, volume_millionths) else try out.int(i32, -1);
    if (price) |cents| try int8Field(out, cents) else try out.int(i32, -1);
    out.finish();
    assert(is_known or price == null);
}

fn int8Field(out: *Output, value: i64) Error!void {
    try out.int(i32, 8);
    try out.int(i64, value);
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

fn textRow(out: *Output, text: []const u8) Error!void {
    try out.begin('D');
    try out.int(i16, 1);
    try textField(out, text);
    out.finish();
}

fn one(out: *Output, count: i64) Error!void {
    assert(count == 0 or count == 1);
    try int8Row(out, count);
}

comptime {
    assert(Store.lists_max > shopping.lists_max);
    assert(Store.things_max > shopping.things_max);
}

const testing = std.testing;

test "stand-in shopping: the room counts new types once and refuses an amount past the limit" {
    var store: Store = .{};
    try testing.expect(putThing(&store, 7, 34, 5));
    const lines = [_]Line{
        .{ .type_id = 34, .amount = 1 },
        .{ .type_id = 35, .amount = 2 },
        .{ .type_id = 35, .amount = 3 },
        .{ .type_id = null, .amount = 4 },
    };
    try testing.expectEqual(@as(i64, 2), room(&store, 7, &lines));
    try testing.expectEqual(@as(i64, 2), distinctKnown(&lines));
    const big = [_]Line{.{ .type_id = 34, .amount = shopping.quantity_max }};
    try testing.expectEqual(@as(i64, -1), room(&store, 7, &big));
}

test "stand-in shopping: a full list refuses a new thing and still adds to a known one" {
    var store: Store = .{};
    var type_id: i32 = 1000;
    while (type_id < 1000 + @as(i32, shopping.things_max)) : (type_id += 1) {
        try testing.expect(putThing(&store, 7, type_id, 1));
    }
    const held = [_]Line{.{ .type_id = 1000, .amount = 1 }};
    try testing.expectEqual(@as(i64, shopping.things_max), room(&store, 7, &held));
    const new = [_]Line{ .{ .type_id = 1000, .amount = 1 }, .{ .type_id = 5, .amount = 1 } };
    try testing.expectEqual(@as(i64, -1), room(&store, 7, &new));
}

test "stand-in shopping: names sort bytewise, then by type" {
    try testing.expect(sortsAfter("Tritanium", 34, "Pyerite", 35));
    try testing.expect(!sortsAfter("Mexallon", 36, "Pyerite", 35));
    try testing.expect(sortsAfter("", 9, "", 8));
    try testing.expect(sortsAfter("Mexallon", 36, "", 0));
}
