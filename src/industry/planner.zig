//! The whole chain (roadmap core 85): for one thing, every part down to the raw
//! materials, whether it is bought, built, reacted or made on planets, and how many.
//! Plain code over the book (book.zig), with no page or SQL in it.
//!
//!   A part is made when the person owns a blueprint or formula for it, and bought
//!   otherwise; or every part is made, or every part bought; and each part the person
//!   switched goes the other way. Or each part goes the way the build tree found cheaper
//!   (src/industry/tree.zig), given as the sorted list of parts to make. A part without a
//!   recipe is bought. The product itself
//!   is always made, and what the person holds of it is never used.
//!
//!   Parents come before their parts. A part's need is the sum over every job that takes
//!   it. What the person holds is used first, unless they said not to; then whole runs
//!   are made for the rest, and what the last run makes too many of is left over.
//!
//!   Each manufacturing job runs at the efficiency of the person's own best blueprint,
//!   or else at the one number typed for parts they own none of. The structure's and
//!   rigs' savings count where the structure can run the job and hold the thing.
//!
//!   Recipes can make each other in loops. A part whose making would close a loop is
//!   bought, and says why. The product taking itself is bought for that input alone.
//!
//! Limits (src/constants.zig):
//!   industry_chain_items_max, industry_chain_steps_max: a chain past one, or an amount
//!   that doesn't fit 64 bits, is refused by name, never cut short.

const std = @import("std");
const assert = std.debug.assert;
const constants = @import("../constants.zig");
const book_type = @import("book.zig");
const by_hand = @import("by_hand.zig");
const cost = @import("cost.zig");

const Book = book_type.Book;
const Recipe = book_type.Recipe;
pub const Activity = by_hand.Activity;
pub const parts_max = constants.industry_chain_items_max;
pub const steps_max = constants.industry_chain_steps_max;
/// Most a chain is asked for: a week of the planet planner's most a day
/// (src/industry/planets.zig); the Build page asks for at most `cost.quantity_max`.
pub const quantity_max: u32 = 7 * cost.quantity_max;
/// Slots of the type-to-part table: a power of two, at least twice the parts.
const slots_count: u32 = 2 * parts_max;
const none: u16 = std.math.maxInt(u16);
const recipe_none: u32 = std.math.maxInt(u32);

comptime {
    assert(std.math.isPowerOfTwo(slots_count) and slots_count >= 2 * parts_max);
    assert(parts_max < none);
    assert(steps_max < std.math.maxInt(u8));
    assert(@sizeOf(Planner) <= constants.industry_planner_size_max);
}

pub const Error = cost.Error || error{
    /// The product has no recipe in the book.
    ProductUnknown,
    /// More different items than `parts_max`.
    ItemsTooMany,
    /// More steps than `steps_max`.
    StepsTooMany,
};

/// Which way every part goes before the person's switches.
pub const Mode = enum(u8) { owned, make_all, buy_all, cheaper };
pub const How = enum(u8) { bought, made };
pub const Why = enum(u8) {
    /// The thing asked for.
    product,
    /// The mode or a switch.
    chosen,
    /// No recipe makes it.
    raw,
    /// Making it would close a loop.
    loop,
};

pub const Owned = struct {
    /// The blueprint's or formula's type.
    source: u32,
    efficiency: u8,
};

pub const Held = struct { type_id: u32, quantity: u64 };

pub const Ask = struct {
    product: u32,
    quantity: u32,
    mode: Mode = .owned,
    /// Parts that go the other way from the mode, sorted.
    switched: []const u32 = &.{},
    /// For `Mode.cheaper`: the parts to make, sorted; every other is bought.
    cheaper_made: []const u32 = &.{},
    /// The person's best blueprints and formulas, sorted by source.
    owned: []const Owned = &.{},
    /// What the person holds, sorted by type.
    held: []const Held = &.{},
    use_held: bool = true,
    /// The product's efficiency as typed, which wins over their own blueprint's.
    product_efficiency: ?u8 = null,
    /// The efficiency for parts whose blueprint they own none of.
    efficiency_unowned: u8 = 0,
    structure: by_hand.Structure = .npc_station,
    rigs_bp: u32 = 0,
    tax_bp: u32 = by_hand.npc_tax_bp,
    manufacturing_ppm: ?u32 = null,
    reaction_ppm: ?u32 = null,
};

pub const Part = struct {
    type_id: u32,
    /// Index of its recipe in the book; `recipe_none` for none.
    recipe_at: u32,
    how: How,
    why: Why,
    /// 0 for a bought part; else one more than its highest made part.
    step: u8 = 0,
    need: u64 = 0,
    held_used: u64 = 0,
    bought: u64 = 0,
    runs: u64 = 0,
    made: u64 = 0,
    left_over: u64 = 0,
    savings: cost.Savings = .{},
    /// The structure can run its job and hold it.
    structure_fits: bool = true,
    fee: u64 = 0,
    /// An input has no adjusted price, so the fee is at least what it says.
    fee_unpriced: bool = false,
    visit: Visit = .new,
    next_input: u8 = 0,

    pub fn recipe(part: *const Part, book: *const Book) ?*const Recipe {
        assert(part.recipe_at == recipe_none or part.recipe_at < book.recipe_count);
        assert(part.type_id > 0);
        if (part.recipe_at == recipe_none) return null;
        return &book.recipes[part.recipe_at];
    }
};

const Visit = enum(u8) { new, on_path, done };

pub const Planner = struct {
    parts: [parts_max]Part = undefined,
    count: u32 = 0,
    /// Part indexes, parts before their parents.
    order: [parts_max]u16 = undefined,
    order_count: u32 = 0,
    slots: [slots_count]u16 = undefined,
    stack: [parts_max]u16 = undefined,
    /// Steps of the chain: the product's step.
    steps: u8 = 0,
    /// Parts bought because making them would close a loop.
    loops: u32 = 0,
    /// The item a refused chain was refused at.
    refused_at: u32 = 0,

    /// Empties the planner in place: it is too large to copy, and one just allocated
    /// holds anything, so nothing is read first.
    pub fn clear(planner: *Planner) void {
        planner.count = 0;
        planner.order_count = 0;
        planner.steps = 0;
        planner.loops = 0;
        planner.refused_at = 0;
        assert(planner.count == 0 and planner.order_count == 0);
        assert(planner.steps == 0);
    }

    /// Works out the chain of `ask` over `book`. On an error `refused_at` names the item.
    pub fn plan(planner: *Planner, book: *const Book, ask: *const Ask) Error!void {
        assert(ask.quantity >= 1 and ask.quantity <= quantity_max);
        assert(ask.efficiency_unowned <= cost.efficiency_max and ask.rigs_bp <= by_hand.rig_saving_max_bp);
        planner.reset();
        planner.refused_at = ask.product;
        const product_at = book.recipeIndex(ask.product) orelse return error.ProductUnknown;
        _ = try planner.add(ask.product, product_at, .made, .product);
        try planner.walk(book, ask);
        try planner.stepAll(book);
        try planner.needAll(book, ask);
        planner.refused_at = 0;
        assert(planner.order_count == planner.count);
    }

    fn reset(planner: *Planner) void {
        // Cleared at startup, and only ever counted up to its limits since.
        assert(planner.count <= parts_max and planner.order_count <= parts_max);
        planner.count = 0;
        planner.order_count = 0;
        planner.steps = 0;
        planner.loops = 0;
        @memset(&planner.slots, none);
        assert(planner.steps <= steps_max);
    }

    /// The part for `type_id`, if the chain names it.
    pub fn partOf(planner: *const Planner, type_id: u32) ?*const Part {
        assert(type_id > 0);
        assert(planner.count <= parts_max);
        const at = planner.slotOf(type_id);
        if (planner.slots[at] == none) return null;
        return &planner.parts[planner.slots[at]];
    }

    /// The part's index in `parts`, or null when the chain doesn't name it.
    pub fn indexOf(planner: *const Planner, type_id: u32) ?u16 {
        assert(type_id > 0);
        assert(planner.count <= parts_max);
        const at = planner.slotOf(type_id);
        if (planner.slots[at] == none) return null;
        assert(planner.slots[at] < planner.count);
        return planner.slots[at];
    }

    fn slotOf(planner: *const Planner, type_id: u32) u32 {
        assert(type_id > 0);
        assert(planner.count <= parts_max);
        var at: u32 = @truncate((@as(u64, type_id) *% 0x9E3779B1) >> 7);
        var probes: u32 = 0;
        while (probes < slots_count) : (probes += 1) {
            at &= slots_count - 1;
            const slot = planner.slots[at];
            if (slot == none or planner.parts[slot].type_id == type_id) return at;
            at += 1;
        }
        // The table is never more than half full.
        unreachable;
    }

    fn add(planner: *Planner, type_id: u32, recipe_at: u32, how: How, why: Why) Error!u16 {
        assert(planner.count <= parts_max);
        assert(type_id > 0 and (how == .bought or recipe_at != recipe_none));
        if (planner.count == parts_max) {
            planner.refused_at = type_id;
            return error.ItemsTooMany;
        }
        const at = planner.slotOf(type_id);
        assert(planner.slots[at] == none);
        const index: u16 = @intCast(planner.count);
        planner.parts[index] = .{ .type_id = type_id, .recipe_at = recipe_at, .how = how, .why = why };
        planner.slots[at] = index;
        planner.count += 1;
        return index;
    }

    /// A depth-first walk from the product, with its own stack: each part is decided the
    /// first time it is met, and the order lists parts before their parents.
    fn walk(planner: *Planner, book: *const Book, ask: *const Ask) Error!void {
        assert(planner.count == 1);
        assert(planner.parts[0].how == .made);
        planner.stack[0] = 0;
        planner.parts[0].visit = .on_path;
        var depth: u32 = 1;
        const rounds_max: u32 = parts_max * (book_type.recipe_inputs_max + 1);
        var rounds: u32 = 0;
        while (depth > 0) : (rounds += 1) {
            assert(rounds < rounds_max);
            const top = planner.stack[depth - 1];
            const part = &planner.parts[top];
            const inputs = book.inputsOf(part.recipe(book).?);
            if (part.next_input == inputs.len) {
                part.visit = .done;
                planner.finish(top);
                depth -= 1;
                continue;
            }
            const input = inputs[part.next_input];
            part.next_input += 1;
            if (planner.partOf(input.type_id) != null) continue;
            const child = try planner.meet(book, ask, input.type_id);
            if (planner.parts[child].how == .made) {
                assert(depth < parts_max);
                planner.parts[child].visit = .on_path;
                planner.stack[depth] = child;
                depth += 1;
            } else {
                planner.parts[child].visit = .done;
                planner.finish(child);
            }
        }
        assert(planner.order_count == planner.count);
    }

    fn finish(planner: *Planner, index: u16) void {
        assert(planner.order_count < planner.count);
        assert(planner.parts[index].visit == .done);
        planner.order[planner.order_count] = index;
        planner.order_count += 1;
    }

    /// Adds a part met for the first time, decided by the ask, and bought instead when
    /// making it would close a loop.
    fn meet(planner: *Planner, book: *const Book, ask: *const Ask, type_id: u32) Error!u16 {
        assert(type_id > 0);
        assert(planner.count >= 1);
        const recipe_at = book.recipeIndex(type_id) orelse return planner.add(type_id, recipe_none, .bought, .raw);
        const recipe = &book.recipes[recipe_at];
        const owned = ownedOf(ask.owned, recipe.source) != null;
        const by_mode = switch (ask.mode) {
            .owned => owned,
            .make_all => true,
            .buy_all => false,
            .cheaper => std.sort.binarySearch(u32, ask.cheaper_made, type_id, orderU32) != null,
        };
        const switched = std.sort.binarySearch(u32, ask.switched, type_id, orderU32) != null;
        if (by_mode == switched) return planner.add(type_id, recipe_at, .bought, .chosen);
        for (book.inputsOf(recipe)) |input| {
            const closes = input.type_id == type_id or
                (if (planner.partOf(input.type_id)) |met| met.visit == .on_path else false);
            if (closes) {
                planner.loops += 1;
                return planner.add(type_id, recipe_at, .bought, .loop);
            }
        }
        return planner.add(type_id, recipe_at, .made, .chosen);
    }

    /// Each made part's step, parts before parents; a chain past `steps_max` is refused.
    fn stepAll(planner: *Planner, book: *const Book) Error!void {
        assert(planner.order_count == planner.count);
        assert(planner.count >= 1);
        for (planner.order[0..planner.order_count]) |index| {
            const part = &planner.parts[index];
            if (part.how == .bought) continue;
            var below: u8 = 0;
            for (book.inputsOf(part.recipe(book).?)) |input| {
                if (input.type_id == part.type_id) continue;
                const met = planner.partOf(input.type_id).?;
                assert(met.step <= steps_max and met.visit == .done);
                below = @max(below, met.step);
            }
            if (below == steps_max) {
                planner.refused_at = part.type_id;
                return error.StepsTooMany;
            }
            part.step = below + 1;
        }
        planner.steps = planner.parts[0].step;
        assert(planner.steps >= 1 and planner.steps <= steps_max);
    }

    /// Needs, parents first: held first, then whole runs, then the inputs' needs.
    fn needAll(planner: *Planner, book: *const Book, ask: *const Ask) Error!void {
        assert(planner.order_count == planner.count);
        assert(planner.parts[planner.order[planner.order_count - 1]].why == .product);
        planner.parts[0].need = ask.quantity;
        var left = planner.order_count;
        while (left > 0) {
            left -= 1;
            const index = planner.order[left];
            const part = &planner.parts[index];
            planner.refused_at = part.type_id;
            if (index != 0 and ask.use_held) part.held_used = @min(part.need, heldOf(ask.held, part.type_id));
            const rest = part.need - part.held_used;
            if (part.how == .bought) {
                part.bought += rest;
                continue;
            }
            try planner.runJob(book, ask, part, rest);
        }
        assert(left == 0);
    }

    /// Makes whole runs of `part` for `rest`, and adds what they take to the inputs.
    fn runJob(planner: *Planner, book: *const Book, ask: *const Ask, part: *Part, rest: u64) Error!void {
        assert(part.how == .made);
        assert(rest <= part.need);
        const recipe = part.recipe(book).?;
        part.runs = rest / recipe.per_run + @intFromBool(rest % recipe.per_run != 0);
        part.made = try cost.times(part.runs, recipe.per_run);
        part.left_over = part.made - rest;
        if (part.runs == 0) return;
        planner.savingsOf(book, ask, part, recipe);
        var value_per_run: u64 = 0;
        for (book.inputsOf(recipe)) |input| {
            planner.refused_at = input.type_id;
            const amount = try cost.materialAmount(part.runs, input.quantity, part.savings);
            const target = planner.mutablePart(input.type_id);
            // The product taking itself is bought for that input alone.
            if (target == &planner.parts[0]) {
                target.bought = try cost.plus(target.bought, amount);
            } else target.need = try cost.plus(target.need, amount);
            const adjusted = if (book.itemOf(input.type_id)) |item| item.adjusted_cents else null;
            if (adjusted) |price| {
                value_per_run = try cost.plus(value_per_run, try cost.times(input.quantity, price));
            } else part.fee_unpriced = true;
        }
        planner.refused_at = part.type_id;
        try planner.feeOf(ask, part, recipe, value_per_run);
        assert(part.made >= rest);
    }

    fn mutablePart(planner: *Planner, type_id: u32) *Part {
        assert(type_id > 0);
        const at = planner.slotOf(type_id);
        assert(planner.slots[at] != none);
        return &planner.parts[planner.slots[at]];
    }

    fn savingsOf(planner: *const Planner, book: *const Book, ask: *const Ask, part: *Part, recipe: *const Recipe) void {
        assert(part.runs >= 1);
        assert(planner.count >= 1);
        part.savings = .{};
        if (recipe.activity == .planet) return;
        const group = if (book.itemOf(part.type_id)) |item| book.groupName(item.group_id) else "";
        part.structure_fits = ask.structure.runs(recipe.activity) and by_hand.needsOf(recipe.activity, group).allows(ask.structure);
        if (recipe.activity == .manufacturing) {
            const own = if (ownedOf(ask.owned, recipe.source)) |owned| owned.efficiency else null;
            const typed = if (part.why == .product) ask.product_efficiency else null;
            part.savings.efficiency = typed orelse own orelse ask.efficiency_unowned;
        }
        if (!part.structure_fits) return;
        part.savings.structure_bp = ask.structure.materialSavingBp();
        part.savings.rigs_bp = if (ask.structure == .npc_station) 0 else ask.rigs_bp;
    }

    fn feeOf(planner: *const Planner, ask: *const Ask, part: *Part, recipe: *const Recipe, value_per_run: u64) Error!void {
        assert(part.runs >= 1);
        assert(planner.count >= 1);
        const index: ?u32 = switch (recipe.activity) {
            .manufacturing => ask.manufacturing_ppm,
            .reaction => ask.reaction_ppm,
            .planet => return,
        };
        const saving = if (part.structure_fits) ask.structure.feeSavingBp() else 0;
        part.fee = try cost.fee(.{ .value_per_run_cents = value_per_run, .runs = part.runs, .index_ppm = index, .fee_saving_bp = saving, .tax_bp = ask.tax_bp });
    }

    /// The parts in the order they were met: parts before their parents.
    pub fn partsInOrder(planner: *const Planner) []const u16 {
        assert(planner.order_count <= parts_max);
        assert(planner.order_count == planner.count);
        return planner.order[0..planner.order_count];
    }
};

/// Costs at EVE's average prices and m³ by packaged size, of what is bought.
pub const Sums = struct {
    cost_missing: u64 = 0,
    cost_all: u64 = 0,
    /// An item bought has no average price: the costs are at least what they say.
    unpriced: bool = false,
    volume_missing: u64 = 0,
    volume_all: u64 = 0,
    /// An item has no known size, and is left out of the m³.
    unsized: bool = false,
};

/// What `part` adds to the shopping list: needed (with the product's own share when it
/// takes itself), held and used, and missing.
pub const Line = struct { needed: u64, held: u64, missing: u64 };

pub fn lineOf(part: *const Part) Line {
    assert(part.held_used <= part.need);
    assert(part.how == .bought or part.why == .product);
    if (part.why == .product) return .{ .needed = part.bought, .held = 0, .missing = part.bought };
    return .{ .needed = part.need, .held = part.held_used, .missing = part.bought };
}

/// Sums the shopping list: every part bought, and the product's share bought for itself.
/// On an error `at` names the item whose amount didn't fit.
pub fn sumsOf(planner: *const Planner, book: *const Book, at: *u32) cost.Error!Sums {
    assert(planner.order_count == planner.count);
    assert(planner.count >= 1);
    var sums: Sums = .{};
    for (planner.parts[0..planner.count]) |*part| {
        if (part.how == .made and part.bought == 0) continue;
        at.* = part.type_id;
        const line = lineOf(part);
        const item = book.itemOf(part.type_id);
        if (if (item) |known| known.average_cents else null) |price| {
            sums.cost_all = try cost.plus(sums.cost_all, try cost.times(line.needed, price));
            sums.cost_missing = try cost.plus(sums.cost_missing, try cost.times(line.missing, price));
        } else sums.unpriced = true;
        if (if (item) |known| known.volume_micro else null) |each| {
            sums.volume_all = try cost.plus(sums.volume_all, try cost.times(line.needed, each));
            sums.volume_missing = try cost.plus(sums.volume_missing, try cost.times(line.missing, each));
        } else sums.unsized = true;
    }
    assert(sums.cost_missing <= sums.cost_all);
    return sums;
}

pub const Haul = struct { volume: u64 = 0, unsized: bool = false };

/// The m³ step `step`'s jobs take in, by packaged size: parts are hauled again to where
/// they are put together. On an error `at` names the item whose amount didn't fit.
pub fn haulOf(planner: *const Planner, book: *const Book, step: u8, at: *u32) cost.Error!Haul {
    assert(step >= 1 and step <= planner.steps);
    assert(planner.order_count == planner.count);
    var haul: Haul = .{};
    for (planner.parts[0..planner.count]) |*part| {
        if (part.how != .made or part.step != step or part.runs == 0) continue;
        for (book.inputsOf(part.recipe(book).?)) |input| {
            at.* = input.type_id;
            const amount = try cost.materialAmount(part.runs, input.quantity, part.savings);
            const volume = if (book.itemOf(input.type_id)) |item| item.volume_micro else null;
            if (volume) |each| {
                haul.volume = try cost.plus(haul.volume, try cost.times(amount, each));
            } else haul.unsized = true;
        }
    }
    return haul;
}

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

fn ownedOf(owned: []const Owned, source: u32) ?*const Owned {
    assert(source > 0);
    assert(owned.len <= std.math.maxInt(u32));
    const at = std.sort.lowerBound(Owned, owned, source, struct {
        fn order(key: u32, item: Owned) std.math.Order {
            return std.math.order(key, item.source);
        }
    }.order);
    if (at < owned.len and owned[at].source == source) return &owned[at];
    return null;
}

fn heldOf(held: []const Held, type_id: u32) u64 {
    assert(type_id > 0);
    assert(held.len <= std.math.maxInt(u32));
    const at = std.sort.lowerBound(Held, held, type_id, struct {
        fn order(key: u32, item: Held) std.math.Order {
            return std.math.order(key, item.type_id);
        }
    }.order);
    if (at < held.len and held[at].type_id == type_id) return held[at].quantity;
    return 0;
}

/// What `reach` found.
pub const Reached = struct { types: u16 = 0, sources: u16 = 0, cut: bool = false };

/// Every item any chain of `product` may name, whatever is made or bought, and every
/// source that makes one, each sorted; past `parts_max` the rest is cut. Leaves the
/// planner's parts meaningless: plan again before reading them.
pub fn reach(planner: *Planner, book: *const Book, product: u32, types: *[parts_max]u32, sources: *[parts_max]u32) Reached {
    assert(product > 0);
    assert(book.recipe_count <= book_type.recipes_max);
    planner.reset();
    var found: Reached = .{};
    // An empty planner has room for the product; each input after it is added only below
    // `parts_max`, the one refusal `add` makes.
    comptime assert(1 <= parts_max);
    _ = planner.add(product, recipe_none, .bought, .raw) catch unreachable;
    var head: u32 = 0;
    while (head < planner.count) : (head += 1) {
        assert(head < parts_max);
        const recipe_at = book.recipeIndex(planner.parts[head].type_id) orelse continue;
        const recipe = &book.recipes[recipe_at];
        sources[found.sources] = recipe.source;
        found.sources += 1;
        for (book.inputsOf(recipe)) |input| {
            if (planner.partOf(input.type_id) != null) continue;
            if (planner.count == parts_max) {
                found.cut = true;
                break;
            }
            _ = planner.add(input.type_id, recipe_none, .bought, .raw) catch unreachable;
        }
    }
    for (planner.parts[0..planner.count], 0..) |*part, at| types[at] = part.type_id;
    found.types = @intCast(planner.count);
    std.sort.insertion(u32, types[0..found.types], {}, std.sort.asc(u32));
    std.sort.insertion(u32, sources[0..found.sources], {}, std.sort.asc(u32));
    planner.count = 0;
    assert(found.sources <= found.types);
    return found;
}

/// What working out every thing in the book, made all the way down, found.
pub const Survey = struct {
    worked: u32 = 0,
    refused: u32 = 0,
    /// Things whose chain has a part bought to break a loop.
    looping: u32 = 0,
    longest: u8 = 0,
    longest_of: u32 = 0,
    widest: u32 = 0,
    widest_of: u32 = 0,
};

/// Works out every thing in the book once, one of each, made all the way down with
/// nothing held; logs each refused one by name.
pub fn survey(planner: *Planner, book: *const Book) Survey {
    assert(book.recipe_count <= book_type.recipes_max);
    assert(planner.count <= parts_max);
    var found: Survey = .{};
    for (book.recipes[0..book.recipe_count]) |*recipe| {
        const ask: Ask = .{ .product = recipe.product, .quantity = 1, .mode = .make_all, .use_held = false };
        planner.plan(book, &ask) catch |err| {
            found.refused += 1;
            std.log.warn("industry book: the chain of {s} ({d}) is not worked out: {t} at {s} ({d})", .{
                book.nameOf(recipe.product), recipe.product, err, book.nameOf(planner.refused_at), planner.refused_at,
            });
            continue;
        };
        found.worked += 1;
        if (planner.loops > 0) found.looping += 1;
        if (planner.steps > found.longest) {
            found.longest = planner.steps;
            found.longest_of = recipe.product;
        }
        if (planner.count > found.widest) {
            found.widest = planner.count;
            found.widest_of = recipe.product;
        }
    }
    assert(found.worked + found.refused == book.recipe_count);
    return found;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

/// A made-up recipe: product, per run, activity and "type:quantity" inputs.
const TestRecipe = struct { product: u32, per_run: u32 = 1, activity: Activity = .manufacturing, inputs: []const u8 };

fn testBook(book: *Book, recipes: []const TestRecipe) !void {
    assert(recipes.len <= book_type.recipes_max);
    assert(recipes.len > 0);
    book.clear();
    for (recipes) |recipe| {
        const added = try book.addRecipe(&.{ .product = recipe.product, .source = recipe.product + 100_000, .activity = recipe.activity, .per_run = recipe.per_run, .time = 60, .inputs = recipe.inputs, .skills = "" });
        try testing.expectEqual(book_type.Added.added, added);
    }
}

const static = struct {
    var book: Book = .{};
    var planner: Planner = .{};
    var other: Planner = .{};
};

test "planner: one Rifter is 1 step and 5 items, its minerals bought" {
    const book = &static.book;
    const planner = &static.planner;
    book.clear();
    _ = try book.addRecipe(&book_type.rifter_row);
    try planner.plan(book, &.{ .product = 587, .quantity = 1, .mode = .make_all, .product_efficiency = 10 });
    try testing.expectEqual(@as(u8, 1), planner.steps);
    try testing.expectEqual(@as(u32, 5), planner.count);
    try testing.expectEqual(@as(u64, 28_800), planner.partOf(34).?.bought);
    try testing.expectEqual(Why.raw, planner.partOf(37).?.why);
    try testing.expectEqual(@as(u64, 450), planner.partOf(37).?.need);
    try testing.expectEqual(@as(u64, 1), planner.partOf(587).?.runs);
    try testing.expectError(error.ProductUnknown, planner.plan(book, &.{ .product = 34, .quantity = 1 }));
    try testing.expectEqual(@as(u32, 34), planner.refused_at);
}

test "planner: a part two parents take sums their needs, and the last run's extra is left over" {
    const book = &static.book;
    const planner = &static.planner;
    // 1 takes 3 of 2 and 2 of 3; 2 makes 10 a run and takes 1 of 3 and 4 of 5; 3 makes 4 a run from 6.
    try testBook(book, &.{
        .{ .product = 1, .inputs = "2:3,3:2" },
        .{ .product = 2, .per_run = 10, .inputs = "3:1,5:4" },
        .{ .product = 3, .per_run = 4, .activity = .reaction, .inputs = "6:2" },
    });
    try planner.plan(book, &.{ .product = 1, .quantity = 5, .mode = .make_all });
    const two = planner.partOf(2).?;
    try testing.expectEqual(@as(u64, 15), two.need);
    try testing.expectEqual(@as(u64, 2), two.runs);
    try testing.expectEqual(@as(u64, 5), two.left_over);
    const three = planner.partOf(3).?;
    // 10 for 1's five runs, and 2 for 2's two runs.
    try testing.expectEqual(@as(u64, 12), three.need);
    try testing.expectEqual(@as(u64, 3), three.runs);
    try testing.expectEqual(@as(u64, 0), three.left_over);
    try testing.expectEqual(@as(u64, 6), planner.partOf(6).?.bought);
    try testing.expectEqual(@as(u64, 8), planner.partOf(5).?.bought);
    try testing.expectEqual(@as(u8, 3), planner.steps);
    try testing.expectEqual(@as(u8, 1), three.step);
    try testing.expectEqual(@as(u8, 2), two.step);
    // Parents come after their parts in the order.
    const order = planner.partsInOrder();
    try testing.expectEqual(@as(u32, 1), planner.parts[order[order.len - 1]].type_id);
}

test "planner: what is held is used first unless unticked, never of the product" {
    const book = &static.book;
    const planner = &static.planner;
    try testBook(book, &.{
        .{ .product = 1, .inputs = "2:3,5:2" },
        .{ .product = 2, .inputs = "5:1" },
    });
    const held = [_]Held{ .{ .type_id = 1, .quantity = 9 }, .{ .type_id = 2, .quantity = 4 }, .{ .type_id = 5, .quantity = 100 } };
    try planner.plan(book, &.{ .product = 1, .quantity = 2, .mode = .make_all, .held = &held });
    try testing.expectEqual(@as(u64, 0), planner.partOf(1).?.held_used);
    try testing.expectEqual(@as(u64, 2), planner.partOf(1).?.runs);
    try testing.expectEqual(@as(u64, 4), planner.partOf(2).?.held_used);
    try testing.expectEqual(@as(u64, 2), planner.partOf(2).?.runs);
    try testing.expectEqual(@as(u64, 6), planner.partOf(5).?.need);
    try testing.expectEqual(@as(u64, 0), planner.partOf(5).?.bought);
    try planner.plan(book, &.{ .product = 1, .quantity = 2, .mode = .make_all, .held = &held, .use_held = false });
    try testing.expectEqual(@as(u64, 6), planner.partOf(2).?.runs);
    try testing.expectEqual(@as(u64, 10), planner.partOf(5).?.bought);
}

test "planner: owned parts are made, others bought, and a switch turns one around" {
    const book = &static.book;
    const planner = &static.planner;
    try testBook(book, &.{
        .{ .product = 1, .inputs = "2:1,3:1" },
        .{ .product = 2, .inputs = "5:10" },
        .{ .product = 3, .inputs = "5:10" },
    });
    const owned = [_]Owned{.{ .source = 100_002, .efficiency = 10 }};
    try planner.plan(book, &.{ .product = 1, .quantity = 1, .owned = &owned });
    try testing.expectEqual(How.made, planner.partOf(2).?.how);
    try testing.expectEqual(@as(u8, 10), planner.partOf(2).?.savings.efficiency);
    try testing.expectEqual(How.bought, planner.partOf(3).?.how);
    try testing.expectEqual(@as(u64, 9), planner.partOf(5).?.need);
    try planner.plan(book, &.{ .product = 1, .quantity = 1, .owned = &owned, .switched = &.{ 2, 3 }, .efficiency_unowned = 5 });
    try testing.expectEqual(How.bought, planner.partOf(2).?.how);
    try testing.expectEqual(How.made, planner.partOf(3).?.how);
    try testing.expectEqual(@as(u8, 5), planner.partOf(3).?.savings.efficiency);
    try planner.plan(book, &.{ .product = 1, .quantity = 1, .mode = .buy_all, .switched = &.{3} });
    try testing.expectEqual(How.bought, planner.partOf(2).?.how);
    try testing.expectEqual(How.made, planner.partOf(3).?.how);
    try testing.expectEqual(How.made, planner.partOf(1).?.how);
    // The cheaper way: only the listed parts are made, and a switch still turns one.
    try planner.plan(book, &.{ .product = 1, .quantity = 1, .mode = .cheaper, .cheaper_made = &.{3} });
    try testing.expectEqual(How.bought, planner.partOf(2).?.how);
    try testing.expectEqual(How.made, planner.partOf(3).?.how);
    try planner.plan(book, &.{ .product = 1, .quantity = 1, .mode = .cheaper, .cheaper_made = &.{ 2, 3 }, .switched = &.{2} });
    try testing.expectEqual(How.bought, planner.partOf(2).?.how);
    try testing.expectEqual(How.made, planner.partOf(3).?.how);
}

test "planner: loops of one, two and three are broken by buying the part that closes them" {
    const book = &static.book;
    const planner = &static.planner;
    try testBook(book, &.{
        .{ .product = 1, .inputs = "1:1,9:2" },
        .{ .product = 2, .inputs = "3:1" },
        .{ .product = 3, .inputs = "2:1,9:1" },
        .{ .product = 4, .inputs = "5:1" },
        .{ .product = 5, .inputs = "6:1" },
        .{ .product = 6, .inputs = "4:2,7:1" },
        .{ .product = 7, .inputs = "7:1" },
    });
    // The product taking itself: bought for that input alone.
    try planner.plan(book, &.{ .product = 1, .quantity = 3, .mode = .make_all });
    try testing.expectEqual(@as(u64, 3), planner.partOf(1).?.made);
    try testing.expectEqual(@as(u64, 3), planner.partOf(1).?.bought);
    try planner.plan(book, &.{ .product = 2, .quantity = 1, .mode = .make_all });
    try testing.expectEqual(Why.loop, planner.partOf(3).?.why);
    try testing.expectEqual(@as(u32, 1), planner.loops);
    try testing.expectEqual(@as(u64, 1), planner.partOf(3).?.bought);
    try testing.expect(planner.partOf(9) == null);
    try planner.plan(book, &.{ .product = 4, .quantity = 1, .mode = .make_all });
    try testing.expectEqual(Why.loop, planner.partOf(6).?.why);
    try testing.expectEqual(How.made, planner.partOf(5).?.how);
    try testing.expectEqual(@as(u8, 2), planner.steps);
    // A part taking itself, below the product.
    try planner.plan(book, &.{ .product = 6, .quantity = 1, .mode = .make_all });
    try testing.expectEqual(Why.loop, planner.partOf(7).?.why);
    try testing.expectEqual(Why.loop, planner.partOf(5).?.why);
}

fn writeInputs(buffer: []u8, first: u32, count: u32, quantity: u32) []const u8 {
    assert(count >= 1);
    assert(buffer.len >= count * 22);
    var w: std.Io.Writer = .fixed(buffer);
    for (0..count) |n| w.print("{s}{d}:{d}", .{ if (n == 0) "" else ",", first + n, quantity }) catch unreachable;
    return w.buffered();
}

test "planner: 16 steps are worked out and 17 refused by name" {
    const book = &static.book;
    const planner = &static.planner;
    book.clear();
    var buffer: [32]u8 = undefined;
    for (1..18) |n| {
        const product: u32 = @intCast(n);
        _ = try book.addRecipe(&.{ .product = product, .source = product + 100, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = writeInputs(&buffer, product + 1, 1, 2), .skills = "" });
    }
    try planner.plan(book, &.{ .product = 2, .quantity = 1, .mode = .make_all });
    try testing.expectEqual(@as(u8, 16), planner.steps);
    // Each step doubles: 2^16 of the raw material.
    try testing.expectEqual(@as(u64, 1) << 16, planner.partOf(18).?.bought);
    try testing.expectError(error.StepsTooMany, planner.plan(book, &.{ .product = 1, .quantity = 1, .mode = .make_all }));
    try testing.expectEqual(@as(u32, 1), planner.refused_at);
    // Buying the deepest part brings it back within the limit.
    try planner.plan(book, &.{ .product = 1, .quantity = 1, .mode = .make_all, .switched = &.{17} });
    try testing.expectEqual(@as(u8, 16), planner.steps);
}

/// 1 takes `made` made parts and `raw` raws; each made part takes 16 raws of its own.
fn wideBook(book: *Book, made: u32, raw: u32) !void {
    assert(made + raw <= book_type.recipe_inputs_max);
    assert(made >= 1);
    book.clear();
    var buffer: [32 * 22]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    for (0..made) |n| try w.print("{s}{d}:1", .{ if (n == 0) "" else ",", 2 + n });
    for (0..raw) |n| try w.print(",{d}:1", .{900_000 + n});
    _ = try book.addRecipe(&.{ .product = 1, .source = 1, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = w.buffered(), .skills = "" });
    for (0..made) |n| {
        const product: u32 = @intCast(2 + n);
        _ = try book.addRecipe(&.{ .product = product, .source = product, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = writeInputs(&buffer, 1000 + product * 16, 16, 1), .skills = "" });
    }
}

test "planner: 512 items are worked out and 513 refused by name" {
    const book = &static.book;
    const planner = &static.planner;
    try wideBook(book, 30, 1);
    try planner.plan(book, &.{ .product = 1, .quantity = 1, .mode = .make_all });
    try testing.expectEqual(@as(u32, parts_max), planner.count);
    try wideBook(book, 30, 2);
    try testing.expectError(error.ItemsTooMany, planner.plan(book, &.{ .product = 1, .quantity = 1, .mode = .make_all }));
    try testing.expect(planner.refused_at != 0 and planner.refused_at != 1);
    // Bought instead of made, they are few.
    try planner.plan(book, &.{ .product = 1, .quantity = 1, .mode = .buy_all });
    try testing.expectEqual(@as(u32, 33), planner.count);
}

test "planner: an amount past 64 bits is refused by name" {
    const book = &static.book;
    const planner = &static.planner;
    try testBook(book, &.{
        .{ .product = 1, .inputs = "2:2000000000" },
        .{ .product = 2, .inputs = "3:2000000000" },
        .{ .product = 3, .inputs = "4:2000000000" },
    });
    try planner.plan(book, &.{ .product = 2, .quantity = 1, .mode = .make_all });
    try testing.expectError(error.AmountTooLarge, planner.plan(book, &.{ .product = 1, .quantity = 1_000_000, .mode = .make_all }));
    try testing.expectEqual(@as(u32, 3), planner.refused_at);
}

/// The slow planner: expands every made part on its own, as a tree, and sums what is
/// bought by type. Only right when every run makes one and nothing saves or is held.
fn slowBought(book: *const Book, decided: *const Planner, product: u32, quantity: u64, out: []Held) !u32 {
    assert(out.len > 0);
    assert(quantity >= 1);
    const Entry = struct { type_id: u32, quantity: u64 };
    var stack: [4096]Entry = undefined;
    stack[0] = .{ .type_id = product, .quantity = quantity };
    var depth: u32 = 1;
    var count: u32 = 0;
    var rounds: u32 = 0;
    while (depth > 0) : (rounds += 1) {
        if (rounds > 1 << 20) return error.TestTooLarge;
        depth -= 1;
        const entry = stack[depth];
        const part = decided.partOf(entry.type_id).?;
        if (part.how == .made) {
            for (book.inputsOf(part.recipe(book).?)) |input| {
                if (depth == stack.len) return error.TestTooLarge;
                stack[depth] = .{ .type_id = input.type_id, .quantity = entry.quantity * input.quantity };
                depth += 1;
            }
            continue;
        }
        for (out[0..count]) |*held| {
            if (held.type_id == entry.type_id) {
                held.quantity += entry.quantity;
                break;
            }
        } else {
            out[count] = .{ .type_id = entry.type_id, .quantity = entry.quantity };
            count += 1;
        }
    }
    return count;
}

test "planner: the slow planner agrees when nothing is held and every run makes one" {
    const book = &static.book;
    const planner = &static.planner;
    var prng = std.Random.DefaultPrng.init(85);
    const random = prng.random();
    var buffer: [4 * 22]u8 = undefined;
    for (0..200) |_| {
        book.clear();
        // Products 1 to 8 each take up to 3 of higher numbers, up to 12: no loops.
        for (1..9) |n| {
            var w: std.Io.Writer = .fixed(&buffer);
            const inputs = random.intRangeAtMost(u32, 1, 3);
            for (0..inputs) |i| try w.print("{s}{d}:{d}", .{ if (i == 0) "" else ",", random.intRangeAtMost(u32, @intCast(n + 1), 12), random.intRangeAtMost(u32, 1, 5) });
            _ = try book.addRecipe(&.{ .product = @intCast(n), .source = @intCast(n), .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = w.buffered(), .skills = "" });
        }
        const mode = random.enumValue(Mode);
        const switched = [_]u32{ random.intRangeAtMost(u32, 2, 8), 9 };
        const quantity = random.intRangeAtMost(u32, 1, 1000);
        // Owning most blueprints, at efficiency 0, makes "what I own" go deep too.
        var owned: [8]Owned = undefined;
        var owned_count: u32 = 0;
        for (1..9) |n| {
            if (random.uintLessThan(u8, 4) == 0) continue;
            owned[owned_count] = .{ .source = @intCast(n), .efficiency = 0 };
            owned_count += 1;
        }
        try planner.plan(book, &.{ .product = 1, .quantity = quantity, .mode = mode, .switched = &switched, .owned = owned[0..owned_count] });
        var slow: [parts_max]Held = undefined;
        const count = try slowBought(book, planner, 1, quantity, &slow);
        var bought_parts: u32 = 0;
        for (planner.parts[0..planner.count]) |*part| {
            if (part.how == .bought and part.bought > 0) bought_parts += 1;
        }
        try testing.expectEqual(count, bought_parts);
        for (slow[0..count]) |held| try testing.expectEqual(held.quantity, planner.partOf(held.type_id).?.bought);
    }
}

test "planner: the survey counts every thing, the longest and the widest" {
    const book = &static.book;
    try testBook(book, &.{
        .{ .product = 1, .inputs = "2:1,9:1" },
        .{ .product = 2, .inputs = "3:1" },
        .{ .product = 3, .inputs = "2:1,8:1" },
    });
    const found = survey(&static.other, book);
    try testing.expectEqual(@as(u32, 3), found.worked);
    try testing.expectEqual(@as(u32, 0), found.refused);
    try testing.expectEqual(@as(u32, 3), found.looping);
    try testing.expectEqual(@as(u8, 2), found.longest);
    try testing.expectEqual(@as(u32, 1), found.longest_of);
    try testing.expectEqual(@as(u32, 1), found.widest_of);
    try wideBook(book, 30, 2);
    const wide = survey(&static.other, book);
    try testing.expectEqual(@as(u32, 1), wide.refused);
    try testing.expectEqual(@as(u32, 30), wide.worked);
}

test "planner: reach names every item and source any chain may use, sorted" {
    const book = &static.book;
    const planner = &static.planner;
    try testBook(book, &.{
        .{ .product = 1, .inputs = "9:1,2:1" },
        .{ .product = 2, .inputs = "3:1,1:1" },
        .{ .product = 3, .inputs = "8:1" },
    });
    var types: [parts_max]u32 = undefined;
    var sources: [parts_max]u32 = undefined;
    const found = reach(planner, book, 1, &types, &sources);
    try testing.expect(!found.cut);
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 8, 9 }, types[0..found.types]);
    try testing.expectEqualSlices(u32, &.{ 100_001, 100_002, 100_003 }, sources[0..found.sources]);
    try wideBook(book, 30, 2);
    const wide = reach(planner, book, 1, &types, &sources);
    try testing.expect(wide.cut);
    try testing.expectEqual(@as(u16, parts_max), wide.types);
}

test "planner: the shopping list's sums and each step's haul" {
    const book = &static.book;
    const planner = &static.planner;
    book.clear();
    _ = try book.addRecipe(&book_type.rifter_row);
    const items = [_]book_type.Item{
        book_type.testItem(34, 18, "Tritanium", 10_000, 500, 450),
        book_type.testItem(35, 18, "Pyerite", 10_000, 1_000, 900),
        book_type.testItem(36, 18, "Mexallon", 10_000, null, 5_000),
        book_type.testItem(37, 18, "Isogen", null, 2_000, null),
    };
    for (&items) |*item| try book.addItem(item);
    const held = [_]Held{.{ .type_id = 34, .quantity = 30_000 }};
    try planner.plan(book, &.{ .product = 587, .quantity = 1, .product_efficiency = 10, .held = &held });
    var at: u32 = 0;
    const sums = try sumsOf(planner, book, &at);
    try testing.expect(sums.unpriced and sums.unsized);
    try testing.expectEqual(@as(u64, 28_800 * 500 + 5_400 * 1_000 + 450 * 2_000), sums.cost_all);
    try testing.expectEqual(@as(u64, 5_400 * 1_000 + 450 * 2_000), sums.cost_missing);
    try testing.expectEqual(@as(u64, (28_800 + 5_400 + 2_250) * 10_000), sums.volume_all);
    try testing.expectEqual(@as(u64, (5_400 + 2_250) * 10_000), sums.volume_missing);
    const haul = try haulOf(planner, book, 1, &at);
    try testing.expectEqual(sums.volume_all, haul.volume);
    try testing.expect(haul.unsized);
    // The fee: no system, NPC station, (32,000 × 4.50 + 6,000 × 9 + 2,500 × 50) × 4.25%.
    try testing.expectEqual(@as(u64, (32_000 * 450 + 6_000 * 900 + 2_500 * 5_000) * 425 / 10_000), planner.partOf(587).?.fee);
    try testing.expect(planner.partOf(587).?.fee_unpriced);
}
