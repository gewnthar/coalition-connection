//! The build tree, make or buy (roadmap core 95): for each part of a whole chain, what
//! making it costs beside what buying it costs at EVE's average price, and the chain as
//! a tree of places, walked without recursion. Plain code over the planner
//! (planner.zig), with no page in it.
//!
//!   The values come from a plan where every part is made, at the person's best
//!   blueprints and with nothing held, worked out parts before parents. A part's making
//!   cost is its materials for its whole runs, each at its own cheaper way, and the
//!   job's fee. It is unknown when a material has no price either way, or the fee lacks
//!   an adjusted price. A part is called cheaper one way only when both ways have a
//!   price; a part with only a making cost is counted as made, one with only a price as
//!   bought, and that is the way the cheaper button picks.
//!
//!   A place is one part under one parent. Its amount is its share of what the parent's
//!   whole runs take, in proportion to the parent's own amount there, rounded up. A part
//!   in several places shows its share in each; its total is its need in the plan.
//!
//!   A place's costs are in proportion to the part's totals, so they fit 64 bits
//!   whenever the totals do, and those are checked here.

const std = @import("std");
const assert = std.debug.assert;
const book_type = @import("book.zig");
const cost = @import("cost.zig");
const planner_type = @import("planner.zig");

const Book = book_type.Book;
const Planner = planner_type.Planner;
const Part = planner_type.Part;
const How = planner_type.How;
pub const parts_max = planner_type.parts_max;
pub const steps_max = planner_type.steps_max;

/// Below this many percent, the page says the two ways cost about the same: EVE's
/// averages are rough.
pub const about_same_percent: u8 = 5;

pub const Cheaper = enum(u8) { unknown, make, buy };

pub const Value = struct {
    /// What making the part's whole made amount costs; null when not known.
    make_cents: ?u64 = null,
    /// EVE's average price of one; null when it has none.
    buy_each: ?u64 = null,
    cheaper: Cheaper = .unknown,
    /// The way parents count it, and the cheaper button picks.
    way: How = .bought,
};

pub const Values = struct {
    /// Indexed as the planner's parts.
    values: [parts_max]Value = undefined,
    count: u32 = 0,
    /// The parts whose way is made, sorted by type.
    made: [parts_max]u32 = undefined,
    made_count: u32 = 0,

    pub fn madeSlice(values: *const Values) []const u32 {
        assert(values.made_count <= values.count);
        assert(values.count <= parts_max);
        return values.made[0..values.made_count];
    }
};

/// Works out every part's values, parts before parents; `planner` holds a plan where
/// every part is made.
pub fn valuesOf(values: *Values, planner: *const Planner, book: *const Book) cost.Error!void {
    assert(planner.order_count == planner.count);
    assert(planner.count >= 1 and planner.parts[0].how == .made);
    values.count = planner.count;
    values.made_count = 0;
    for (planner.partsInOrder()) |index| {
        const part = &planner.parts[index];
        const value = try valueOf(values, planner, book, part);
        values.values[index] = value;
        if (value.way == .made) {
            values.made[values.made_count] = part.type_id;
            values.made_count += 1;
        }
    }
    std.mem.sortUnstable(u32, values.made[0..values.made_count], {}, std.sort.asc(u32));
    assert(values.made_count <= values.count);
}

fn valueOf(values: *const Values, planner: *const Planner, book: *const Book, part: *const Part) cost.Error!Value {
    assert(part.type_id > 0);
    assert(part.made >= part.runs);
    var value: Value = .{ .buy_each = if (book.itemOf(part.type_id)) |item| item.average_cents else null };
    // Every place's price is at most the whole need's.
    if (value.buy_each) |each| _ = try cost.times(each, part.need);
    if (part.how == .made and part.runs > 0 and !part.fee_unpriced) {
        value.make_cents = try makeCost(values, planner, book, part, value.buy_each);
    }
    value.cheaper = cheaperOf(&value, part.need);
    value.way = switch (value.cheaper) {
        .make => .made,
        .buy => .bought,
        .unknown => if (value.make_cents != null) .made else .bought,
    };
    assert(value.way == .bought or value.make_cents != null);
    return value;
}

/// The materials of the part's whole runs, each at its own way, and the fee; null when
/// one has no cost either way.
fn makeCost(values: *const Values, planner: *const Planner, book: *const Book, part: *const Part, buy_each: ?u64) cost.Error!?u64 {
    assert(part.how == .made and part.runs >= 1);
    assert(!part.fee_unpriced);
    var sum: u64 = part.fee;
    for (book.inputsOf(part.recipe(book).?)) |input| {
        const amount = try cost.materialAmount(part.runs, input.quantity, part.savings);
        // The product taking itself is bought for that input alone.
        const each = if (input.type_id == part.type_id)
            (if (buy_each) |price| try cost.times(price, amount) else null)
        else
            try costOf(values, planner, planner.indexOf(input.type_id).?, amount);
        sum = try cost.plus(sum, each orelse return null);
    }
    assert(part.runs <= part.made);
    return sum;
}

/// What `amount` of a part costs its own way.
fn costOf(values: *const Values, planner: *const Planner, index: u16, amount: u64) cost.Error!?u64 {
    assert(index < values.count);
    const part = &planner.parts[index];
    assert(part.visit == .done);
    const value = &values.values[index];
    return switch (value.way) {
        .made => try proportion(value.make_cents.?, amount, shareWhole(part)),
        .bought => if (value.buy_each) |each| try cost.times(each, amount) else null,
    };
}

/// Making the whole runs, leftovers and all, against buying only what is needed.
fn cheaperOf(value: *const Value, need: u64) Cheaper {
    const make = value.make_cents orelse return .unknown;
    const each = value.buy_each orelse return .unknown;
    assert(need >= 1);
    assert(value.cheaper == .unknown);
    const buy = @as(u128, each) * need;
    return if (make < buy) .make else .buy;
}

/// What a part's places share: its need, whose whole runs its making cost pays for.
fn shareWhole(part: *const Part) u64 {
    assert(part.made >= part.runs);
    assert(part.type_id > 0);
    return @max(part.need, 1);
}

/// `total` × `amount` / `whole`, rounded up; refused past 64 bits.
pub fn proportion(total: u64, amount: u64, whole: u64) cost.Error!u64 {
    assert(whole >= 1);
    const product = @as(u128, total) * amount;
    const result = product / whole + @intFromBool(product % whole != 0);
    if (result > std.math.maxInt(u64)) return error.AmountTooLarge;
    assert(amount > whole or result <= total);
    return @intCast(result);
}

/// Which way is cheaper for one place, and by how much.
pub const Verdict = struct {
    cheaper: Cheaper = .unknown,
    /// The dearer way's cost less the cheaper's.
    difference: u64 = 0,
    /// The difference in whole percent of the dearer way, rounded down.
    percent: u8 = 0,
    about_same: bool = false,
};

pub fn verdictOf(make: ?u64, buy: ?u64) Verdict {
    const made = make orelse return .{};
    const bought = buy orelse return .{};
    const dear = @max(made, bought);
    const difference = dear - @min(made, bought);
    assert(difference == 0 or made != bought);
    const percent: u8 = if (dear == 0) 0 else @intCast(@as(u128, difference) * 100 / dear);
    assert(percent <= 100);
    return .{
        .cheaper = if (made < bought) .make else .buy,
        .difference = difference,
        .percent = percent,
        .about_same = percent < about_same_percent,
    };
}

/// One place's costs: making its amount, and buying it.
pub const Costs = struct { make: ?u64, buy: ?u64 };

pub fn costsOf(values: *const Values, planner: *const Planner, index: u16, amount: u64) cost.Error!Costs {
    assert(index < values.count);
    const part = &planner.parts[index];
    assert(amount <= part.need or index == 0);
    const value = &values.values[index];
    const buy = if (value.buy_each) |each| try cost.times(each, amount) else null;
    const make = if (value.make_cents) |total| try proportion(total, amount, shareWhole(part)) else null;
    return .{ .make = make, .buy = buy };
}

pub const Kind = enum(u8) { open, leaf, close };

pub const Event = struct {
    kind: Kind,
    /// The part's index in the planner.
    part: u16,
    amount: u64,
    /// Places above it: 0 for the walk's first.
    depth: u8,
};

/// Whether made parts below the first are opened always, or only where making is their way.
pub const Follow = enum(u8) { all, cheaper };

const Frame = struct { part: u16, amount: u64, next_input: u32 };

/// The places under one part, parents before their parts, one event at a time: a part
/// that opens gives an open event, then its parts, then a close.
pub const Walk = struct {
    /// A made part's parts are on earlier steps, so a path holds at most `steps_max`.
    frames: [steps_max]Frame = undefined,
    depth: u8 = 0,
    first: ?Event,
    follow: Follow,

    pub fn init(planner: *const Planner, index: u16, amount: u64, follow: Follow) Walk {
        assert(index < planner.count);
        assert(amount >= 1);
        const part = &planner.parts[index];
        const kind: Kind = if (part.how == .made and part.runs > 0) .open else .leaf;
        return .{ .first = .{ .kind = kind, .part = index, .amount = amount, .depth = 0 }, .follow = follow };
    }

    pub fn next(walk: *Walk, planner: *const Planner, book: *const Book, values: *const Values) cost.Error!?Event {
        assert(walk.depth <= steps_max);
        assert(values.count == planner.count);
        if (walk.first) |first| {
            walk.first = null;
            if (first.kind == .open) walk.push(first.part, first.amount);
            return first;
        }
        if (walk.depth == 0) return null;
        const frame = &walk.frames[walk.depth - 1];
        const parent = &planner.parts[frame.part];
        const inputs = book.inputsOf(parent.recipe(book).?);
        while (frame.next_input < inputs.len) {
            const input = inputs[frame.next_input];
            frame.next_input += 1;
            const total = try cost.materialAmount(parent.runs, input.quantity, parent.savings);
            if (total == 0) continue;
            const amount = try proportion(total, frame.amount, parent.need);
            const index = planner.indexOf(input.type_id).?;
            const event: Event = .{ .kind = walk.kindOf(planner, values, index, frame.part), .part = index, .amount = amount, .depth = walk.depth };
            if (event.kind == .open) walk.push(index, amount);
            return event;
        }
        walk.depth -= 1;
        return .{ .kind = .close, .part = frame.part, .amount = frame.amount, .depth = walk.depth };
    }

    fn kindOf(walk: *const Walk, planner: *const Planner, values: *const Values, index: u16, parent: u16) Kind {
        assert(index < planner.count and parent < planner.count);
        assert(walk.depth >= 1);
        const part = &planner.parts[index];
        // The product taking itself is bought for that input alone.
        if (index == parent or part.how != .made or part.runs == 0) return .leaf;
        if (walk.follow == .cheaper and values.values[index].way != .made) return .leaf;
        return .open;
    }

    fn push(walk: *Walk, index: u16, amount: u64) void {
        assert(walk.depth < steps_max);
        assert(amount >= 1);
        walk.frames[walk.depth] = .{ .part = index, .amount = amount, .next_input = 0 };
        walk.depth += 1;
    }
};

/// Everything to buy below one place, each part's way followed, added into `amounts`
/// (indexed as the planner's parts, zeroed by the caller); false when it takes more
/// than `places_max` places.
pub fn boughtBelow(planner: *const Planner, book: *const Book, values: *const Values, index: u16, amount: u64, places_max: u32, amounts: *[parts_max]u64) cost.Error!bool {
    assert(index < planner.count and planner.parts[index].how == .made);
    assert(places_max >= 1);
    var walk: Walk = .init(planner, index, amount, .cheaper);
    var places: u32 = 0;
    // Each place gives at most two events, and the walk's end one more.
    while (places <= places_max) {
        const event = try walk.next(planner, book, values) orelse return true;
        switch (event.kind) {
            .open => places += 1,
            .close => {},
            .leaf => {
                places += 1;
                amounts[event.part] = try cost.plus(amounts[event.part], event.amount);
            },
        }
    }
    assert(walk.depth <= steps_max);
    return false;
}

const testing = std.testing;

const TestRecipe = struct { product: u32, per_run: u32 = 1, inputs: []const u8 };

fn testBook(book: *Book, recipes: []const TestRecipe, prices: []const [2]u64) !void {
    assert(recipes.len > 0);
    assert(prices.len > 0);
    book.clear();
    for (recipes) |recipe| {
        _ = try book.addRecipe(&.{ .product = recipe.product, .source = recipe.product + 100_000, .activity = .manufacturing, .per_run = recipe.per_run, .time = 60, .inputs = recipe.inputs, .skills = "" });
    }
    // Each item: its type and average price; 0 for none. The adjusted price is 0, so no fee.
    for (prices) |price| {
        const average: ?u64 = if (price[1] == 0) null else price[1];
        try book.addItem(&book_type.testItem(@intCast(price[0]), 18, "An item", 1_000_000, average, 0));
    }
}

const static = struct {
    var book: Book = .{};
    var planner: Planner = .{};
    var values: Values = .{};
};

fn planAll(product: u32, quantity: u32, owned: []const planner_type.Owned) !void {
    assert(quantity >= 1);
    assert(product > 0);
    try static.planner.plan(&static.book, &.{ .product = product, .quantity = quantity, .mode = .make_all, .owned = owned, .use_held = false });
    try valuesOf(&static.values, &static.planner, &static.book);
}

fn valueOfType(type_id: u32) *const Value {
    return &static.values.values[static.planner.indexOf(type_id).?];
}

test "tree: worked by hand, making one part is cheaper and another is not" {
    // 1 takes 2 of part 2 and 3 of part 3. Part 2 takes 10 of 9 (1 ISK each): 10 to
    // make, 50 to buy. Part 3 takes 10 of 9: 10 to make, 5 to buy.
    try testBook(&static.book, &.{
        .{ .product = 1, .inputs = "2:2,3:3" },
        .{ .product = 2, .inputs = "9:10" },
        .{ .product = 3, .inputs = "9:10" },
    }, &.{ .{ 1, 100_000 }, .{ 2, 5_000 }, .{ 3, 500 }, .{ 9, 100 } });
    try planAll(1, 1, &.{});
    try testing.expectEqual(Cheaper.make, valueOfType(2).cheaper);
    try testing.expectEqual(@as(?u64, 2_000), valueOfType(2).make_cents);
    try testing.expectEqual(Cheaper.buy, valueOfType(3).cheaper);
    try testing.expectEqual(@as(?u64, 3_000), valueOfType(3).make_cents);
    // The product: part 2 made (2,000) and part 3 bought (1,500).
    try testing.expectEqual(@as(?u64, 3_500), valueOfType(1).make_cents);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, static.values.madeSlice());
    const verdict = verdictOf(2_000, 10_000);
    try testing.expectEqual(Cheaper.make, verdict.cheaper);
    try testing.expectEqual(@as(u64, 8_000), verdict.difference);
    try testing.expectEqual(@as(u8, 80), verdict.percent);
    try testing.expect(!verdict.about_same);
    // The button's plan makes part 2 and buys part 3.
    try static.planner.plan(&static.book, &.{ .product = 1, .quantity = 1, .mode = .cheaper, .cheaper_made = static.values.madeSlice() });
    try testing.expectEqual(How.made, static.planner.partOf(2).?.how);
    try testing.expectEqual(How.bought, static.planner.partOf(3).?.how);
}

test "tree: a run that makes more than is needed is weighed whole against buying the need" {
    // Part 2 makes 10 a run from 5 of 9 at 10 ISK: 50 ISK a run. It sells for 20 ISK.
    try testBook(&static.book, &.{
        .{ .product = 1, .inputs = "2:1" },
        .{ .product = 2, .per_run = 10, .inputs = "9:5" },
    }, &.{ .{ 1, 100_000 }, .{ 2, 2_000 }, .{ 9, 1_000 } });
    try planAll(1, 1, &.{});
    // One needed: the run's 50 ISK against 20, so it is bought, and the product pays 20.
    try testing.expectEqual(@as(?u64, 5_000), valueOfType(2).make_cents);
    try testing.expectEqual(Cheaper.buy, valueOfType(2).cheaper);
    try testing.expectEqual(@as(?u64, 2_000), valueOfType(1).make_cents);
    const one = try costsOf(&static.values, &static.planner, static.planner.indexOf(2).?, 1);
    try testing.expectEqual(@as(?u64, 5_000), one.make);
    try testing.expectEqual(@as(?u64, 2_000), one.buy);
    // Three needed: still one run, 50 ISK against 60, so it is made, and the product pays 50.
    try planAll(1, 3, &.{});
    try testing.expectEqual(Cheaper.make, valueOfType(2).cheaper);
    try testing.expectEqual(@as(?u64, 5_000), valueOfType(1).make_cents);
}

test "tree: the choice turns when a blueprint's efficiency changes" {
    // Part 2 takes 100 of 9 at 1 ISK: 100 ISK to make at efficiency 0, 90 at 10; it
    // sells for 97.
    try testBook(&static.book, &.{
        .{ .product = 1, .inputs = "2:1" },
        .{ .product = 2, .inputs = "9:100" },
    }, &.{ .{ 1, 100_000 }, .{ 2, 9_700 }, .{ 9, 100 } });
    try planAll(1, 1, &.{});
    try testing.expectEqual(Cheaper.buy, valueOfType(2).cheaper);
    try testing.expect(verdictOf(valueOfType(2).make_cents, 9_700).about_same);
    // Five percent exactly is no longer about the same.
    try testing.expect(!verdictOf(9_500, 10_000).about_same);
    const owned = [_]planner_type.Owned{.{ .source = 100_002, .efficiency = 10 }};
    try planAll(1, 1, &owned);
    try testing.expectEqual(@as(?u64, 9_000), valueOfType(2).make_cents);
    try testing.expectEqual(Cheaper.make, valueOfType(2).cheaper);
    try testing.expectEqual(@as(u8, 7), verdictOf(9_000, 9_700).percent);
}

test "tree: a tie between making and buying is bought, and reads about the same" {
    // Part 2 takes 100 of 9 at 1 ISK: 100 ISK to make, and it sells for 100.
    try testBook(&static.book, &.{
        .{ .product = 1, .inputs = "2:1" },
        .{ .product = 2, .inputs = "9:100" },
    }, &.{ .{ 1, 100_000 }, .{ 2, 10_000 }, .{ 9, 100 } });
    try planAll(1, 1, &.{});
    try testing.expectEqual(@as(?u64, 10_000), valueOfType(2).make_cents);
    try testing.expectEqual(Cheaper.buy, valueOfType(2).cheaper);
    try testing.expectEqualSlices(u32, &.{1}, static.values.madeSlice());
    const verdict = verdictOf(10_000, 10_000);
    try testing.expectEqual(@as(u64, 0), verdict.difference);
    try testing.expect(verdict.about_same);
}

test "tree: a missing price is never called cheaper, and makes a parent's cost unknown" {
    try testBook(&static.book, &.{
        .{ .product = 1, .inputs = "2:1,3:1" },
        .{ .product = 2, .inputs = "9:1" },
        .{ .product = 3, .inputs = "8:1" },
    }, &.{ .{ 1, 100 }, .{ 2, 0 }, .{ 3, 100 }, .{ 8, 0 }, .{ 9, 50 } });
    try planAll(1, 1, &.{});
    // Part 2 has no price but a making cost: made, never called cheaper.
    try testing.expectEqual(Cheaper.unknown, valueOfType(2).cheaper);
    try testing.expectEqual(How.made, valueOfType(2).way);
    // Part 3's material has no price, so it is bought at its own.
    try testing.expectEqual(@as(?u64, null), valueOfType(3).make_cents);
    try testing.expectEqual(How.bought, valueOfType(3).way);
    try testing.expectEqual(@as(?u64, 150), valueOfType(1).make_cents);
    try testing.expectEqual(Cheaper.unknown, verdictOf(null, 10).cheaper);
    try testing.expectEqual(Cheaper.unknown, verdictOf(10, null).cheaper);
    // With part 3's price gone too, the product's making cost is unknown.
    try testBook(&static.book, &.{
        .{ .product = 1, .inputs = "2:1,3:1" },
        .{ .product = 2, .inputs = "9:1" },
        .{ .product = 3, .inputs = "8:1" },
    }, &.{ .{ 1, 100 }, .{ 9, 50 } });
    try planAll(1, 1, &.{});
    try testing.expectEqual(@as(?u64, null), valueOfType(1).make_cents);
    try testing.expectEqual(Cheaper.unknown, valueOfType(1).cheaper);
}

test "tree: a part in two places shows its share in each, and the walk opens step by step" {
    // 1 takes 1 of 2 and 3 of 3; 2 takes 2 of 3; 3 takes 5 of 9, 10 a run.
    try testBook(&static.book, &.{
        .{ .product = 1, .inputs = "2:1,3:3" },
        .{ .product = 2, .inputs = "3:2" },
        .{ .product = 3, .per_run = 10, .inputs = "9:5" },
    }, &.{ .{ 1, 100 }, .{ 2, 100 }, .{ 3, 100 }, .{ 9, 100 } });
    try planAll(1, 2, &.{});
    // Part 3's need: 6 under the product and 4 under part 2; one run makes 10.
    try testing.expectEqual(@as(u64, 10), static.planner.partOf(3).?.need);
    var walk: Walk = .init(&static.planner, 0, 2, .all);
    const expected = [_]struct { Kind, u32, u64, u8 }{
        .{ .open, 1, 2, 0 },  .{ .open, 2, 2, 1 },  .{ .open, 3, 4, 2 }, .{ .leaf, 9, 2, 3 },
        .{ .close, 3, 4, 2 }, .{ .close, 2, 2, 1 }, .{ .open, 3, 6, 1 }, .{ .leaf, 9, 3, 2 },
        .{ .close, 3, 6, 1 }, .{ .close, 1, 2, 0 },
    };
    for (expected) |want| {
        const event = (try walk.next(&static.planner, &static.book, &static.values)).?;
        try testing.expectEqual(want[0], event.kind);
        try testing.expectEqual(want[1], static.planner.parts[event.part].type_id);
        try testing.expectEqual(want[2], event.amount);
        try testing.expectEqual(want[3], event.depth);
    }
    try testing.expectEqual(@as(?Event, null), try walk.next(&static.planner, &static.book, &static.values));
    // Costs of a place are in proportion: 4 of part 3's 10 made for 50.
    const costs = try costsOf(&static.values, &static.planner, static.planner.indexOf(3).?, 4);
    try testing.expectEqual(@as(?u64, 200), costs.make);
    try testing.expectEqual(@as(?u64, 400), costs.buy);
}

test "tree: everything to buy below a place follows each part's way, and stops at its limit" {
    // Part 2 is cheaper to buy, part 3 to make.
    try testBook(&static.book, &.{
        .{ .product = 1, .inputs = "2:1,3:1" },
        .{ .product = 2, .inputs = "9:10" },
        .{ .product = 3, .inputs = "9:10" },
    }, &.{ .{ 1, 100_000 }, .{ 2, 500 }, .{ 3, 5_000 }, .{ 9, 100 } });
    try planAll(1, 3, &.{});
    var amounts: [parts_max]u64 = @splat(0);
    try testing.expect(try boughtBelow(&static.planner, &static.book, &static.values, 0, 3, 16, &amounts));
    try testing.expectEqual(@as(u64, 3), amounts[static.planner.indexOf(2).?]);
    try testing.expectEqual(@as(u64, 30), amounts[static.planner.indexOf(9).?]);
    try testing.expectEqual(@as(u64, 0), amounts[static.planner.indexOf(3).?]);
    amounts = @splat(0);
    try testing.expect(!try boughtBelow(&static.planner, &static.book, &static.values, 0, 3, 2, &amounts));
}

test "tree: proportion rounds up and refuses past 64 bits" {
    try testing.expectEqual(@as(u64, 4), try proportion(10, 1, 3));
    try testing.expectEqual(@as(u64, 10), try proportion(10, 3, 3));
    try testing.expectEqual(@as(u64, 0), try proportion(0, 3, 3));
    try testing.expectError(error.AmountTooLarge, proportion(std.math.maxInt(u64), 2, 1));
}
