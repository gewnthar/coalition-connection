//! The planet planners (roadmap core 76): plain code over the book (book.zig), with no
//! page or SQL in it.
//!
//!   A thing made on planets has a tier: 1 when it is made from raw materials alone, else
//!   one more than its highest input's. Tier 1 is made in a Basic Industry Facility, 2 and
//!   3 in an Advanced one, and 4 in a High-Tech Production Plant, which only a Barren or a
//!   Temperate planet can hold. Which kinds of planet have which raw material is kept by
//!   hand (by_hand.zig), by the raw material's English name.
//!
//!   The chain runs the planner (planner.zig) for a week's worth, everything made and
//!   nothing held. A part's factories are its runs × its cycle time ÷ 604,800 seconds,
//!   rounded up.
//!
//! Limits (src/constants.zig):
//!   planet_products_max, planet_tiers_max: more things made on planets, or a chain deeper
//!   or looping, is refused by name.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const book_type = @import("book.zig");
const by_hand = @import("by_hand.zig");
const cost = @import("cost.zig");
const planner_type = @import("planner.zig");

const Book = book_type.Book;
const Recipe = book_type.Recipe;
const PlanetType = by_hand.PlanetType;
pub const products_max = constants.planet_products_max;
pub const tiers_max = constants.planet_tiers_max;
/// The most a day the chain takes.
pub const daily_max: u32 = cost.quantity_max;
pub const week_seconds: u64 = 7 * 24 * 3600;
pub const week_hours: u64 = 7 * 24;
/// The tier made in a High-Tech Production Plant.
pub const tier_high_tech: u8 = 4;
/// Bits of `PlanetType`, for every kind.
pub const planets_all: u8 = 0xff;

comptime {
    assert(by_hand.planet_types_count == 8);
    assert(week_hours == 168 and week_seconds == week_hours * 3600);
    assert(@as(u64, daily_max) * 7 <= planner_type.quantity_max);
    assert(products_max <= std.math.maxInt(u16) and tiers_max >= tier_high_tech);
}

pub const Error = error{
    /// More things made on planets than `products_max`.
    ProductsTooMany,
    /// A chain deeper than `tiers_max`, or one that loops.
    TiersTooMany,
};

pub const Facility = enum(u8) {
    basic,
    advanced,
    high_tech,

    pub fn of(tier: u8) Facility {
        assert(tier >= 1 and tier <= tiers_max);
        const facility: Facility = if (tier == 1) .basic else if (tier < tier_high_tech) .advanced else .high_tech;
        assert((facility == .high_tech) == (tier >= tier_high_tech));
        return facility;
    }

    pub fn label(facility: Facility) []const u8 {
        const text = switch (facility) {
            .basic => "Basic Industry Facility",
            .advanced => "Advanced Industry Facility",
            .high_tech => "High-Tech Production Plant",
        };
        assert(text.len > 0);
        assert(std.ascii.isUpper(text[0]));
        return text;
    }
};

/// The bit of `planet` in a set of kinds.
pub fn bitOf(planet: PlanetType) u8 {
    const bit = @as(u8, 1) << @intCast(@backingInt(planet));
    assert(@popCount(bit) == 1);
    assert(@backingInt(planet) < by_hand.planet_types_count);
    return bit;
}

/// The kinds that can hold a High-Tech Production Plant.
pub fn highTechPlanets() u8 {
    const planets = bitOf(.barren) | bitOf(.temperate);
    assert(@popCount(planets) == 2);
    assert(PlanetType.barren.holdsHighTech());
    return planets;
}

/// The raw materials the kinds of `planets` have between them.
pub fn rawsOf(planets: u8) u16 {
    assert(by_hand.planet_types_count == 8);
    var raws: u16 = 0;
    for (std.enums.values(PlanetType)) |planet| {
        if (planets & bitOf(planet) != 0) raws |= planet.raws();
    }
    assert(planets == 0 or @popCount(raws) >= by_hand.planet_raws_each);
    return raws;
}

/// The kinds of planet that have the raw material `type_id`, by its name; 0 for none.
pub fn planetsOfRaw(book: *const Book, type_id: u32) u8 {
    assert(type_id > 0);
    assert(book.item_count <= book_type.items_max);
    const bit = by_hand.planetRawBit(book.nameOf(type_id)) orelse return 0;
    const planets = by_hand.planetsWith(bit);
    assert(planets != 0);
    return planets;
}

pub const Product = struct {
    type_id: u32,
    /// 0 until it is worked out.
    tier: u8 = 0,
    /// The raw materials its whole chain takes, as bits of `by_hand.planet_raw_names`.
    raws: u16 = 0,
    /// Its chain takes a raw material no kind of planet has.
    foreign: bool = false,

    /// Whether the kinds of `planets` can make it between them.
    pub fn madeBy(product: *const Product, planets: u8) bool {
        assert(product.tier >= 1 and product.tier <= tiers_max);
        assert(product.type_id > 0);
        if (product.foreign) return false;
        if (product.tier >= tier_high_tech and planets & highTechPlanets() == 0) return false;
        return product.raws & rawsOf(planets) == product.raws;
    }

    /// The kinds of planet that can make it alone, from raw materials to the end.
    pub fn alone(product: *const Product) u8 {
        assert(product.tier >= 1 and product.tier <= tiers_max);
        var planets: u8 = 0;
        for (std.enums.values(PlanetType)) |planet| {
            if (product.madeBy(bitOf(planet))) planets |= bitOf(planet);
        }
        assert(planets & ~highTechPlanets() == 0 or product.tier < tier_high_tech);
        return planets;
    }
};

/// Every thing made on planets, sorted by type, with its tier and raw materials.
pub const Survey = struct {
    products: [products_max]Product = undefined,
    count: u16 = 0,
    /// The thing a refused survey was refused at.
    refused_at: u32 = 0,

    pub fn slice(survey: *const Survey) []const Product {
        assert(survey.count <= products_max);
        assert(survey.count == 0 or survey.products[0].type_id > 0);
        return survey.products[0..survey.count];
    }

    pub fn of(survey: *const Survey, type_id: u32) ?*const Product {
        assert(type_id > 0);
        const at = std.sort.lowerBound(Product, survey.slice(), type_id, orderProduct);
        if (at < survey.count and survey.products[at].type_id == type_id) return &survey.products[at];
        return null;
    }

    /// Lists every thing the book makes on planets and works out each one's tier.
    pub fn fill(survey: *Survey, book: *const Book) Error!void {
        assert(book.recipe_count <= book_type.recipes_max);
        survey.count = 0;
        survey.refused_at = 0;
        for (book.recipes[0..book.recipe_count]) |*recipe| {
            if (recipe.activity != .planet) continue;
            if (survey.count == products_max) {
                survey.refused_at = recipe.product;
                return error.ProductsTooMany;
            }
            survey.products[survey.count] = .{ .type_id = recipe.product };
            survey.count += 1;
        }
        var pass: u8 = 0;
        var left: u32 = survey.count;
        while (left > 0) : (pass += 1) {
            assert(pass <= tiers_max);
            if (pass == tiers_max) return survey.refuse();
            left = survey.workOut(book);
        }
        assert(std.sort.isSorted(Product, survey.slice(), {}, lessProduct));
    }

    fn refuse(survey: *Survey) Error {
        assert(survey.count > 0);
        for (survey.slice()) |*product| {
            if (product.tier == 0) {
                survey.refused_at = product.type_id;
                break;
            }
        }
        assert(survey.refused_at != 0);
        return error.TiersTooMany;
    }

    /// Works out every thing whose inputs are all worked out; returns how many are left.
    fn workOut(survey: *Survey, book: *const Book) u32 {
        assert(survey.count <= products_max);
        var left: u32 = 0;
        for (survey.products[0..survey.count]) |*product| {
            if (product.tier != 0) continue;
            const recipe = book.recipeOf(product.type_id).?;
            assert(recipe.activity == .planet);
            var worked: Product = .{ .type_id = product.type_id };
            const known = for (book.inputsOf(recipe)) |input| {
                if (survey.of(input.type_id)) |made| {
                    if (made.tier == 0) break false;
                    worked.tier = @max(worked.tier, made.tier);
                    worked.raws |= made.raws;
                    worked.foreign = worked.foreign or made.foreign;
                } else if (by_hand.planetRawBit(book.nameOf(input.type_id))) |bit| {
                    worked.raws |= bit;
                } else worked.foreign = true;
            } else true;
            if (!known or worked.tier == tiers_max) {
                left += 1;
                continue;
            }
            worked.tier += 1;
            product.* = worked;
        }
        return left;
    }
};

fn orderProduct(key: u32, item: Product) std.math.Order {
    return std.math.order(key, item.type_id);
}

fn lessProduct(_: void, a: Product, b: Product) bool {
    return a.type_id < b.type_id;
}

/// How many things each kind of planet can make alone, in `PlanetType`'s order.
pub fn aloneCounts(survey: *const Survey) [by_hand.planet_types_count]u16 {
    assert(survey.count <= products_max);
    var counts: [by_hand.planet_types_count]u16 = @splat(0);
    for (survey.slice()) |*product| {
        const planets = product.alone();
        for (std.enums.values(PlanetType), 0..) |planet, at| {
            if (planets & bitOf(planet) != 0) counts[at] += 1;
        }
    }
    for (counts) |count| assert(count <= survey.count);
    return counts;
}

/// What one factory making `recipe`'s product is worth an hour at `average_cents` each,
/// in cents; null when it doesn't fit.
pub fn valuePerHour(recipe: *const Recipe, average_cents: u64) ?u64 {
    assert(recipe.activity == .planet);
    assert(recipe.per_run >= 1);
    if (recipe.time == 0) return null;
    const value = @as(u128, average_cents) * recipe.per_run * 3600 / recipe.time;
    if (value > std.math.maxInt(u64)) return null;
    return @intCast(value);
}

/// The planner's ask for a week of `daily` a day of `product`: everything made, nothing
/// held.
pub fn chainAsk(product: u32, daily: u32) planner_type.Ask {
    assert(product > 0);
    assert(daily >= 1 and daily <= daily_max);
    const ask: planner_type.Ask = .{ .product = product, .quantity = daily * 7, .mode = .make_all, .use_held = false };
    assert(ask.quantity <= planner_type.quantity_max);
    return ask;
}

/// One line of the chain, worked out from its part.
pub const Line = struct {
    /// What it takes an hour to feed the next step, or for the product what it makes, in
    /// hundredths.
    hour_hundredths: u64,
    /// Factories, and how busy they are in basis points; 0 for a raw material.
    factories: u64 = 0,
    busy_bp: u32 = 0,
    /// Its m³ an hour, in millionths; null when its size isn't known.
    volume_micro: ?u64,
};

/// The line of `part`, in a chain of `ask`.
pub fn lineOf(book: *const Book, ask: *const planner_type.Ask, part: *const planner_type.Part) cost.Error!Line {
    assert(part.type_id > 0);
    assert(ask.quantity >= 1 and ask.quantity <= planner_type.quantity_max);
    // The thing's own need is what was asked for; a part's, what its parents take.
    assert(part.why != .product or part.need == ask.quantity);
    const week = part.need;
    const each = if (book.itemOf(part.type_id)) |item| item.volume_micro else null;
    var line: Line = .{
        .hour_hundredths = try perHour(week, 100),
        .volume_micro = if (each) |micro| try perHour(week, micro) else null,
    };
    if (part.how == .made and part.runs > 0) {
        const recipe = part.recipe(book).?;
        const busy = try cost.times(part.runs, recipe.time);
        // A cycle of no time, which the book allows, needs no factory.
        if (busy == 0) return line;
        line.factories = busy / week_seconds + @intFromBool(busy % week_seconds != 0);
        line.busy_bp = @intCast(@as(u128, busy) * by_hand.whole_bp / (@as(u128, line.factories) * week_seconds));
        assert(line.busy_bp <= by_hand.whole_bp);
    }
    return line;
}

/// `week` a week, times `unit`, an hour: rounded half up.
fn perHour(week: u64, unit: u64) cost.Error!u64 {
    assert(unit > 0);
    const scaled = try cost.times(week, unit);
    const hour = scaled / week_hours + @intFromBool(scaled % week_hours >= week_hours / 2);
    assert(hour <= scaled);
    return hour;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const static = struct {
    var book: Book = .{};
    var planner: planner_type.Planner = .{};
    var survey: Survey = .{};
};

pub const TestThing = struct { id: u32, name: []const u8, per_run: u32 = 0, time: u32 = 0, inputs: []const u8 = "", volume: u64 = 10_000 };

/// Robotics as the export has it, from four tier 1 materials, and a tier 4 thing made
/// of Robotics and Reactive Metals directly; sorted by type.
pub const robotics_chain = [_]TestThing{
    .{ .id = 2267, .name = "Base Metals" },
    .{ .id = 2270, .name = "Noble Metals" },
    .{ .id = 2272, .name = "Heavy Metals" },
    .{ .id = 2306, .name = "Non-CS Crystals" },
    .{ .id = 2398, .name = "Reactive Metals", .per_run = 20, .time = 1800, .inputs = "2267:3000", .volume = 380_000 },
    .{ .id = 2399, .name = "Precious Metals", .per_run = 20, .time = 1800, .inputs = "2270:3000", .volume = 380_000 },
    .{ .id = 2400, .name = "Toxic Metals", .per_run = 20, .time = 1800, .inputs = "2272:3000", .volume = 380_000 },
    .{ .id = 2401, .name = "Chiral Structures", .per_run = 20, .time = 1800, .inputs = "2306:3000", .volume = 380_000 },
    .{ .id = 3689, .name = "Mechanical Parts", .per_run = 5, .time = 3600, .inputs = "2398:40,2399:40", .volume = 1_500_000 },
    .{ .id = 9836, .name = "Consumer Electronics", .per_run = 5, .time = 3600, .inputs = "2400:40,2401:40", .volume = 1_500_000 },
    .{ .id = 9848, .name = "Robotics", .per_run = 3, .time = 3600, .inputs = "3689:10,9836:10", .volume = 6_000_000 },
    .{ .id = 9900, .name = "Test Node", .per_run = 1, .time = 3600, .inputs = "2398:40,9848:6", .volume = 100_000_000 },
};

pub fn testBook(book: *Book, things: []const TestThing) !void {
    assert(things.len > 0);
    assert(things.len <= book_type.items_max);
    book.clear();
    for (things) |thing| {
        try book.addItem(&book_type.testItem(thing.id, 1334, thing.name, thing.volume, thing.id * 100, null));
        if (thing.per_run == 0) continue;
        const added = try book.addRecipe(&.{ .product = thing.id, .source = thing.id + 100_000, .activity = .planet, .per_run = thing.per_run, .time = thing.time, .inputs = thing.inputs, .skills = "" });
        try testing.expectEqual(book_type.Added.added, added);
    }
}

test "planets: 72 Robotics a day take the factories and raw materials the game says" {
    const book = &static.book;
    const planner = &static.planner;
    try testBook(book, &robotics_chain);
    const ask = chainAsk(9848, 72);
    try planner.plan(book, &ask);
    const robotics = try lineOf(book, &ask, planner.partOf(9848).?);
    try testing.expectEqual(@as(u64, 1), robotics.factories);
    try testing.expectEqual(@as(u32, 10_000), robotics.busy_bp);
    try testing.expectEqual(@as(u64, 300), robotics.hour_hundredths);
    try testing.expectEqual(@as(?u64, 18_000_000), robotics.volume_micro);
    try testing.expectEqual(@as(u8, 3), planner.partOf(9848).?.step);
    for ([_]u32{ 3689, 9836 }) |advanced| {
        const line = try lineOf(book, &ask, planner.partOf(advanced).?);
        try testing.expectEqual(@as(u64, 2), line.factories);
        try testing.expectEqual(@as(u64, 1_000), line.hour_hundredths);
        try testing.expectEqual(Facility.advanced, Facility.of(planner.partOf(advanced).?.step));
    }
    for ([_]u32{ 2398, 2399, 2400, 2401 }) |basic| {
        const line = try lineOf(book, &ask, planner.partOf(basic).?);
        try testing.expectEqual(@as(u64, 2), line.factories);
        try testing.expectEqual(Facility.basic, Facility.of(planner.partOf(basic).?.step));
    }
    for ([_]u32{ 2267, 2270, 2272, 2306 }) |raw| {
        const line = try lineOf(book, &ask, planner.partOf(raw).?);
        try testing.expectEqual(@as(u64, 1_200_000), line.hour_hundredths);
        try testing.expectEqual(@as(u64, 0), line.factories);
        try testing.expect(planetsOfRaw(book, raw) & bitOf(.plasma) != 0);
    }
    try testing.expectEqual(@as(u32, 11), planner.count);
}

test "planets: the survey's tiers match the chain's steps, and Plasma makes Robotics alone" {
    const book = &static.book;
    const survey = &static.survey;
    try testBook(book, &robotics_chain);
    try survey.fill(book);
    try testing.expectEqual(@as(u16, 8), survey.count);
    const robotics = survey.of(9848).?;
    try testing.expectEqual(@as(u8, 3), robotics.tier);
    try testing.expectEqual(bitOf(.plasma), robotics.alone());
    try testing.expect(robotics.madeBy(bitOf(.lava) | bitOf(.barren)));
    try testing.expect(!robotics.madeBy(bitOf(.lava)));
    try testing.expectEqual(@as(u8, 1), survey.of(2398).?.tier);
    try testing.expectEqual(@as(?*const Product, null), survey.of(2267));
    const counts = aloneCounts(survey);
    // All but the tier 4 thing, whose plant Plasma can't hold.
    try testing.expectEqual(@as(u16, 7), counts[@backingInt(PlanetType.plasma)]);
    try testing.expectEqual(@as(u16, 1), counts[@backingInt(PlanetType.ice)]);
    try testing.expectEqual(@as(u16, 0), counts[@backingInt(PlanetType.oceanic)]);
}

test "planets: a tier 4 thing that takes a tier 1 material directly needs a Barren or Temperate planet" {
    const book = &static.book;
    const planner = &static.planner;
    const survey = &static.survey;
    try testBook(book, &robotics_chain);
    try survey.fill(book);
    const node = survey.of(9900).?;
    try testing.expectEqual(@as(u8, 4), node.tier);
    try testing.expectEqual(Facility.high_tech, Facility.of(node.tier));
    // Plasma has every raw material but can't hold the plant; with Barren it can.
    try testing.expectEqual(@as(u8, 0), node.alone());
    try testing.expect(!node.madeBy(bitOf(.plasma)));
    try testing.expect(node.madeBy(bitOf(.plasma) | bitOf(.barren)));
    try testing.expect(node.madeBy(planets_all));
    try testing.expect(!node.madeBy(0));
    const ask = chainAsk(9900, 1);
    try planner.plan(book, &ask);
    try testing.expectEqual(@as(u8, 4), planner.partOf(9900).?.step);
    // 7 runs take 280 Reactive Metals directly; their 42 Robotics take 140 Mechanical
    // Parts, whose 28 runs take 1,120 more.
    try testing.expectEqual(@as(u64, 280 + 1_120), planner.partOf(2398).?.need);
}

test "planets: no kind ticked makes nothing, every kind makes everything" {
    const book = &static.book;
    const survey = &static.survey;
    try testBook(book, &robotics_chain);
    try survey.fill(book);
    for (survey.slice()) |*product| {
        try testing.expect(!product.madeBy(0));
        try testing.expect(product.madeBy(planets_all));
    }
    try testing.expectEqual(@as(u16, 0), rawsOf(0));
    try testing.expectEqual(@as(u32, by_hand.planet_raw_names.len), @popCount(rawsOf(planets_all)));
}

test "planets: a raw material no planet has, and a loop, are named" {
    const book = &static.book;
    const survey = &static.survey;
    try testBook(book, &.{
        .{ .id = 1, .name = "Moon Dust" },
        .{ .id = 2, .name = "Dusty Thing", .per_run = 1, .time = 60, .inputs = "1:10" },
        .{ .id = 3, .name = "Loop A", .per_run = 1, .time = 60, .inputs = "4:1" },
        .{ .id = 4, .name = "Loop B", .per_run = 1, .time = 60, .inputs = "3:1" },
    });
    try testing.expectError(error.TiersTooMany, survey.fill(book));
    try testing.expectEqual(@as(u32, 3), survey.refused_at);
    try testBook(book, &.{
        .{ .id = 1, .name = "Moon Dust" },
        .{ .id = 2, .name = "Dusty Thing", .per_run = 1, .time = 60, .inputs = "1:10" },
    });
    try survey.fill(book);
    try testing.expect(survey.of(2).?.foreign);
    try testing.expectEqual(@as(u8, 0), survey.of(2).?.alone());
    try testing.expect(!survey.of(2).?.madeBy(planets_all));
    try testing.expectEqual(@as(u8, 0), planetsOfRaw(book, 1));
}

test "planets: a cycle of no time needs no factory" {
    const book = &static.book;
    const planner = &static.planner;
    try testBook(book, &.{
        .{ .id = 2267, .name = "Base Metals" },
        .{ .id = 2398, .name = "Reactive Metals", .per_run = 20, .time = 0, .inputs = "2267:3000" },
    });
    const ask = chainAsk(2398, 20);
    try planner.plan(book, &ask);
    const line = try lineOf(book, &ask, planner.partOf(2398).?);
    try testing.expectEqual(@as(u64, 0), line.factories);
    try testing.expectEqual(@as(u32, 0), line.busy_bp);
    try testing.expectEqual(@as(?u64, null), valuePerHour(book.recipeOf(2398).?, 100));
}

test "planets: the most a day fits, and a factory's value an hour" {
    const book = &static.book;
    const planner = &static.planner;
    try testBook(book, &robotics_chain);
    const ask = chainAsk(9848, daily_max);
    try planner.plan(book, &ask);
    const line = try lineOf(book, &ask, planner.partOf(9848).?);
    try testing.expectEqual(@as(u64, 7_000_000 * 3600 / 3 / week_seconds + 1), line.factories);
    const recipe = book.recipeOf(9848).?;
    // 3 a run, a run an hour, at 984,800 cents each.
    try testing.expectEqual(@as(?u64, 3 * 984_800), valuePerHour(recipe, 984_800));
    try testing.expectEqual(@as(?u64, null), valuePerHour(recipe, std.math.maxInt(u64)));
}
