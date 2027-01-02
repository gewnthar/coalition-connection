//! Fuzz target for the whole chain's planner (`cc.industry.planner`).
//!
//! Each iteration makes up a book: up to 40 recipes whose inputs name any type, the
//! recipes' own included, so loops of every length come; runs that make one or many;
//! amounts small or near the 32-bit limit; and sometimes a chain one step too deep or a
//! book one item too wide. Then choices: a button, switched parts, owned blueprints with
//! their efficiencies, holdings, whether they are used, a structure and rigs. A chain
//! that works out never passes a limit, each part's need is exactly the sum of what the
//! jobs that take it take, what is needed never exceeds what is held, made and bought,
//! and whole runs leave less than one run over. A refused chain names an item, by one of
//! the planner's errors.
//!
//! Items get average and adjusted prices, some missing. Each chain that works out gets
//! the build tree's values (`cc.industry.tree`): a part is called cheaper only with both
//! prices, one counted made has a making cost, every place of the tree walk holds at
//! most its part's need and the walk ends closed, and the cheaper button's chain makes
//! only parts the values name.
//!
//! The run fails with `error.LimitMissed` unless it worked out chains, met a loop, and
//! was refused for each limit, and the tree called some part cheaper each way. Every loop is bounded; a failing seed replays.

const std = @import("std");
const assert = std.debug.assert;
const cc = @import("coalition_connection");

const planner_type = cc.industry.planner;
const book_type = cc.industry.book;
const cost = cc.industry.cost;
const by_hand = cc.industry.by_hand;
const Planner = planner_type.Planner;
const Part = planner_type.Part;
const tree = cc.industry.tree;

pub const Error = error{ Mismatch, LimitMissed };

const recipes_max: u32 = 40;
const types_max: u32 = 60;
const iterations: u32 = cc.constants.fuzz_iterations_max / 4;

const Counts = struct {
    iterations: u32 = 0,
    worked: u32 = 0,
    looping: u32 = 0,
    items: u32 = 0,
    steps: u32 = 0,
    amounts: u32 = 0,
    cheaper_made: u32 = 0,
    cheaper_bought: u32 = 0,
};

const World = struct {
    book: book_type.Book = .{},
    planner: Planner = .{},
    values: tree.Values = .{},
    switched: [types_max]u32 = undefined,
    owned: [types_max]planner_type.Owned = undefined,
    held: [types_max]planner_type.Held = undefined,
    text: [book_type.recipe_inputs_max * 22]u8 = undefined,
};

var world: World = .{};

const Shape = enum(u8) { random, deep, wide };

/// A made-up book of `shape`; returns how many products it has, 1 to its count.
fn makeBook(random: std.Random, shape: Shape) u32 {
    assert(@backingInt(shape) < 3);
    assert(world.text.len >= 32 * 22);
    world.book.clear();
    return switch (shape) {
        .random => randomBook(random),
        .deep => deepBook(random),
        .wide => wideBook(),
    };
}

fn randomBook(random: std.Random) u32 {
    assert(recipes_max < types_max);
    assert(world.book.recipe_count == 0);
    const count = random.intRangeAtMost(u32, 1, recipes_max);
    const big = random.uintLessThan(u8, 8) == 0;
    var product: u32 = 1;
    while (product <= count) : (product += 1) {
        var w: std.Io.Writer = .fixed(&world.text);
        const inputs = random.intRangeAtMost(u32, 1, 6);
        for (0..inputs) |n| {
            const quantity = if (big) random.intRangeAtMost(u32, 1_000_000_000, 2_000_000_000) else random.intRangeAtMost(u32, 1, 50);
            w.print("{s}{d}:{d}", .{ if (n == 0) "" else ",", random.intRangeAtMost(u32, 1, types_max), quantity }) catch unreachable;
        }
        const per_run = if (random.boolean()) 1 else random.intRangeAtMost(u32, 1, 5000);
        const activity = random.enumValue(by_hand.Activity);
        _ = world.book.addRecipe(&.{ .product = product, .source = product + 1000, .activity = activity, .per_run = per_run, .time = 60, .inputs = w.buffered(), .skills = "" }) catch unreachable;
    }
    return count;
}

/// Products 1 to 17, each taking the next: 17 steps from 1, 16 from 2.
fn deepBook(random: std.Random) u32 {
    assert(world.book.recipe_count == 0);
    assert(planner_type.steps_max == 16);
    var product: u32 = 1;
    while (product <= 17) : (product += 1) {
        var w: std.Io.Writer = .fixed(&world.text);
        w.print("{d}:{d}", .{ product + 1, random.intRangeAtMost(u32, 1, 2) }) catch unreachable;
        _ = world.book.addRecipe(&.{ .product = product, .source = product + 1000, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = w.buffered(), .skills = "" }) catch unreachable;
    }
    return 2;
}

/// 1 takes 30 made parts and two raws; each made part takes 16 raws: 513 items.
fn wideBook() u32 {
    assert(world.book.recipe_count == 0);
    assert(planner_type.parts_max == 512);
    var w: std.Io.Writer = .fixed(&world.text);
    for (0..30) |n| w.print("{s}{d}:1", .{ if (n == 0) "" else ",", 2 + n }) catch unreachable;
    w.writeAll(",900000:1,900001:1") catch unreachable;
    _ = world.book.addRecipe(&.{ .product = 1, .source = 1, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = w.buffered(), .skills = "" }) catch unreachable;
    var product: u32 = 2;
    while (product <= 31) : (product += 1) {
        var raws: std.Io.Writer = .fixed(&world.text);
        for (0..16) |n| raws.print("{s}{d}:1", .{ if (n == 0) "" else ",", 1000 + product * 16 + n }) catch unreachable;
        _ = world.book.addRecipe(&.{ .product = product, .source = product, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = raws.buffered(), .skills = "" }) catch unreachable;
    }
    return 1;
}

/// Random choices over types 1 to `types_max`, each list sorted.
fn choicesOf(random: std.Random, products: u32) planner_type.Ask {
    assert(products >= 1);
    assert(products <= recipes_max);
    var switched: u32 = 0;
    var owned: u32 = 0;
    var held: u32 = 0;
    var type_id: u32 = 1;
    while (type_id <= types_max) : (type_id += 1) {
        if (random.uintLessThan(u8, 6) == 0) {
            world.switched[switched] = type_id;
            switched += 1;
        }
        if (random.uintLessThan(u8, 3) == 0) {
            world.owned[owned] = .{ .source = type_id + 1000, .efficiency = random.uintAtMost(u8, 10) };
            owned += 1;
        }
        if (random.uintLessThan(u8, 3) == 0) {
            world.held[held] = .{ .type_id = type_id, .quantity = random.uintAtMost(u64, 100_000) };
            held += 1;
        }
    }
    return .{
        .product = random.intRangeAtMost(u32, 1, products),
        .quantity = if (random.boolean()) random.intRangeAtMost(u32, 1, 100) else random.intRangeAtMost(u32, 1, cost.quantity_max),
        .mode = random.enumValue(planner_type.Mode),
        .switched = world.switched[0..switched],
        .owned = world.owned[0..owned],
        .held = world.held[0..held],
        .use_held = random.boolean(),
        .product_efficiency = if (random.boolean()) random.uintAtMost(u8, 10) else null,
        .efficiency_unowned = random.uintAtMost(u8, 10),
        .structure = random.enumValue(by_hand.Structure),
        .rigs_bp = random.uintAtMost(u32, by_hand.rig_saving_max_bp),
    };
}

/// Each part's need, worked out again from every job that takes it.
fn checkNeeds(ask: *const planner_type.Ask) Error!void {
    const planner = &world.planner;
    assert(planner.count >= 1);
    assert(planner.count <= planner_type.parts_max);
    for (planner.parts[0..planner.count]) |*target| {
        var need: u64 = if (target.why == .product) ask.quantity else 0;
        var own: u64 = 0;
        for (planner.parts[0..planner.count]) |*job| {
            if (job.how != .made or job.runs == 0) continue;
            for (world.book.inputsOf(job.recipe(&world.book).?)) |input| {
                if (input.type_id != target.type_id) continue;
                const amount = cost.materialAmount(job.runs, input.quantity, job.savings) catch return error.Mismatch;
                if (target.why == .product) own += amount else need += amount;
            }
        }
        if (need != target.need) return error.Mismatch;
        if (target.why == .product and own != target.bought) return error.Mismatch;
    }
}

fn checkPart(part: *const Part, planner: *const Planner) Error!void {
    assert(part.type_id > 0);
    assert(planner.steps >= 1);
    if (part.held_used > part.need) return error.Mismatch;
    const rest = part.need - part.held_used;
    if (part.how == .bought) {
        if (part.bought != rest or part.step != 0 or part.runs != 0) return error.Mismatch;
        return;
    }
    const per_run = part.recipe(&world.book).?.per_run;
    if (part.made != part.runs * per_run or part.made < rest) return error.Mismatch;
    if (part.left_over != part.made - rest or part.left_over >= per_run) return error.Mismatch;
    if (part.step < 1 or part.step > planner.steps) return error.Mismatch;
    if (part.why != .product and part.bought != 0) return error.Mismatch;
    // What is needed never exceeds what is held, made and bought.
    if (part.need > part.held_used + part.made + part.bought) return error.Mismatch;
    for (world.book.inputsOf(part.recipe(&world.book).?)) |input| {
        const met = planner.partOf(input.type_id) orelse return error.Mismatch;
        if (met != part and met.how == .made and met.step >= part.step) return error.Mismatch;
    }
}

fn step(random: std.Random, counts: *Counts) Error!void {
    const roll = random.uintLessThan(u8, 20);
    const shape: Shape = if (roll == 0) .deep else if (roll == 1) .wide else .random;
    const products = makeBook(random, shape);
    try addItems(random);
    var ask = choicesOf(random, products);
    if (shape != .random) {
        ask.mode = .make_all;
        ask.switched = &.{};
        ask.product = if (random.boolean()) 1 else products;
    }
    const planner = &world.planner;
    planner.plan(&world.book, &ask) catch |err| {
        if (planner.refused_at == 0) return error.Mismatch;
        switch (err) {
            error.ItemsTooMany => counts.items += 1,
            error.StepsTooMany => counts.steps += 1,
            error.AmountTooLarge => counts.amounts += 1,
            error.ProductUnknown => return error.Mismatch,
        }
        return;
    };
    counts.worked += 1;
    if (planner.loops > 0) counts.looping += 1;
    if (planner.count > planner_type.parts_max or planner.steps < 1 or planner.steps > planner_type.steps_max) return error.Mismatch;
    if (planner.partsInOrder().len != planner.count) return error.Mismatch;
    const product = planner.partOf(ask.product) orelse return error.Mismatch;
    if (product.why != .product or product.how != .made or product.held_used != 0) return error.Mismatch;
    for (planner.parts[0..planner.count]) |*part| try checkPart(part, planner);
    try checkNeeds(&ask);
    try checkTree(&ask, counts);
}

/// Every type gets an item, in order; a price is missing one time in eight.
fn addItems(random: std.Random) Error!void {
    assert(world.book.item_count == 0);
    assert(types_max >= 1);
    var type_id: u32 = 1;
    while (type_id <= types_max) : (type_id += 1) {
        const average: ?u64 = if (random.uintLessThan(u8, 8) == 0) null else random.uintLessThan(u64, 1_000_000_000);
        const adjusted: ?u64 = if (random.uintLessThan(u8, 8) == 0) null else random.uintLessThan(u64, 1_000_000_000);
        world.book.addItem(&book_type.testItem(type_id, 18, "Thing", 10_000, average, adjusted)) catch return error.Mismatch;
    }
}

/// The tree's values of the chain just worked out, its walk, and the cheaper button's chain.
fn checkTree(ask: *const planner_type.Ask, counts: *Counts) Error!void {
    const planner = &world.planner;
    assert(planner.count >= 1);
    // The values come from the chain with every part made, as the page works it out.
    var all = ask.*;
    all.mode = .make_all;
    all.switched = &.{};
    all.held = &.{};
    all.use_held = false;
    planner.plan(&world.book, &all) catch return;
    assert(planner.count >= 1);
    tree.valuesOf(&world.values, planner, &world.book) catch return;
    const values = &world.values;
    if (!std.sort.isSorted(u32, values.madeSlice(), {}, std.sort.asc(u32))) return error.Mismatch;
    for (values.values[0..values.count], 0..) |*value, index| {
        if (value.cheaper != .unknown and (value.make_cents == null or value.buy_each == null)) return error.Mismatch;
        if (value.way == .made and value.make_cents == null) return error.Mismatch;
        try checkCheaper(value, &planner.parts[index]);
        counts.cheaper_made += @intFromBool(value.cheaper == .make);
        counts.cheaper_bought += @intFromBool(value.cheaper == .buy);
    }
    var walk: tree.Walk = .init(planner, 0, planner.parts[0].need, .all);
    var opened: u32 = 0;
    var ended = false;
    // A random chain's tree may be far larger than this; only an ended walk is checked closed.
    for (0..4096) |_| {
        const event = walk.next(planner, &world.book, values) catch return error.Mismatch;
        const found = event orelse {
            ended = true;
            break;
        };
        if (found.amount == 0 or found.depth > planner.steps) return error.Mismatch;
        if (found.part != 0 and found.amount > planner.parts[found.part].need) return error.Mismatch;
        switch (found.kind) {
            .open => opened += 1,
            .close => opened -= 1,
            .leaf => {},
        }
        if (found.kind == .close and found.depth == 0 and opened != 0) return error.Mismatch;
    }
    if (ended and (opened != 0 or walk.depth != 0)) return error.Mismatch;
    var cheaper = ask.*;
    cheaper.mode = .cheaper;
    cheaper.switched = &.{};
    cheaper.cheaper_made = values.madeSlice();
    planner.plan(&world.book, &cheaper) catch |err| switch (err) {
        error.AmountTooLarge => return,
        else => return error.Mismatch,
    };
    for (planner.parts[0..planner.count]) |*part| {
        if (part.how != .made or part.why == .product) continue;
        if (std.sort.binarySearch(u32, cheaper.cheaper_made, part.type_id, orderU32) == null) return error.Mismatch;
    }
}

/// Making, called cheaper, costs less than buying only the need; leftovers don't make it cheap.
fn checkCheaper(value: *const tree.Value, part: *const Part) Error!void {
    assert(part.type_id > 0);
    assert(part.made >= part.runs);
    if (value.cheaper == .unknown) return;
    const buy = @as(u128, value.buy_each.?) * part.need;
    if ((value.cheaper == .make) != (value.make_cents.? < buy)) return error.Mismatch;
}

fn orderU32(key: u32, item: u32) std.math.Order {
    assert(key > 0 and item > 0);
    return std.math.order(key, item);
}

pub fn run(seed: u64) Error!void {
    var prng = std.Random.DefaultPrng.init(seed ^ 0x9a17_c4a1_9a17_c4a1);
    const random = prng.random();
    var counts: Counts = .{};
    while (counts.iterations < iterations) : (counts.iterations += 1) {
        step(random, &counts) catch |err| {
            std.debug.print("fuzz planner: seed={d} failed at iteration {d}\n", .{ seed, counts.iterations });
            return err;
        };
    }
    assert(counts.iterations == iterations);
    std.debug.print("fuzz planner: seed={d} worked={d} looping={d} refused items={d} steps={d} amounts={d} cheaper made={d} bought={d}\n", .{ seed, counts.worked, counts.looping, counts.items, counts.steps, counts.amounts, counts.cheaper_made, counts.cheaper_bought });
    if (counts.worked == 0 or counts.looping == 0) return error.LimitMissed;
    if (counts.items == 0 or counts.steps == 0 or counts.amounts == 0) return error.LimitMissed;
    if (counts.cheaper_made == 0 or counts.cheaper_bought == 0) return error.LimitMissed;
}
