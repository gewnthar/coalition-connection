//! What the Build page works out for one thing (roadmap core 84), from the book, the
//! address and what the person's job read; plain code, no page or SQL in it.
//!
//!   Runs are the quantity divided by what a run makes, rounded up. Each material's amount
//!   follows src/industry/cost.zig, with the efficiency the pilot typed or of their own
//!   best blueprint (0 when they own none), and the structure's and rigs' savings where the
//!   structure can run the job at all. Planets have none of these and no fee. For each
//!   material: needed, held and missing; costs at EVE's average price, for what is missing
//!   and for all, "at least" when one has no price; the fee from adjusted prices; and the
//!   m³ to haul by packaged size, with the items that have no size or don't fit the hold.

const std = @import("std");
const assert = std.debug.assert;
const by_hand = @import("../industry/by_hand.zig");
const book_type = @import("../industry/book.zig");
const cost = @import("../industry/cost.zig");
const mine = @import("../industry/mine.zig");
const address = @import("build_address.zig");

const Book = book_type.Book;
pub const inputs_max = book_type.recipe_inputs_max;
pub const skills_max = book_type.recipe_skills_max;

/// The recipe as the book had it when the job started: the book may change before the
/// page is written.
pub const Snapshot = struct {
    recipe: book_type.Recipe,
    inputs: [inputs_max]book_type.Input,
    skills: [skills_max]book_type.Skill,

    pub fn take(snapshot: *Snapshot, book: *const Book, recipe: *const book_type.Recipe) void {
        assert(recipe.inputs_len <= inputs_max and recipe.skills_len <= skills_max);
        assert(book.recipe_count > 0);
        snapshot.recipe = recipe.*;
        @memcpy(snapshot.inputs[0..recipe.inputs_len], book.inputsOf(recipe));
        @memcpy(snapshot.skills[0..recipe.skills_len], book.skillsOf(recipe));
    }

    pub fn inputSlice(snapshot: *const Snapshot) []const book_type.Input {
        assert(snapshot.recipe.inputs_len <= inputs_max);
        assert(snapshot.recipe.per_run >= 1);
        return snapshot.inputs[0..snapshot.recipe.inputs_len];
    }

    pub fn skillSlice(snapshot: *const Snapshot) []const book_type.Skill {
        assert(snapshot.recipe.skills_len <= skills_max);
        assert(snapshot.recipe.per_run >= 1);
        return snapshot.skills[0..snapshot.recipe.skills_len];
    }

    /// What the person's job asks for this recipe and address.
    pub fn askOf(snapshot: *const Snapshot, ask: *const address.Ask, out: *mine.Ask) void {
        assert(ask.system_len <= mine.system_name_size_max);
        assert(snapshot.recipe.inputs_len <= mine.inputs_max);
        out.* = .{};
        if (snapshot.recipe.activity == .manufacturing) out.blueprint = snapshot.recipe.source;
        for (snapshot.inputSlice(), 0..) |input, at| out.materials[at] = input.type_id;
        out.material_count = snapshot.recipe.inputs_len;
        for (snapshot.skillSlice()) |skill| out.addSkill(skill.type_id);
        @memcpy(out.system[0..ask.system_len], ask.systemSlice());
        out.system_len = ask.system_len;
    }
};

/// Where the efficiency came from.
pub const From = enum(u8) { typed, own, none_owned, not_applicable };

pub const Line = struct {
    type_id: u32,
    needed: u64,
    held: u64,

    pub fn missing(line: *const Line) u64 {
        assert(line.type_id > 0);
        const short = line.needed -| line.held;
        assert(short <= line.needed);
        return short;
    }
};

pub const Plan = struct {
    runs: u32 = 0,
    made: u64 = 0,
    efficiency: u8 = 0,
    from: From = .not_applicable,
    /// The structure can run the job, so its savings count.
    structure_fits: bool = true,
    lines: [inputs_max]Line = undefined,
    count: u8 = 0,
    cost_missing: u64 = 0,
    cost_all: u64 = 0,
    /// A material has no average price, so the costs are at least what they say.
    unpriced: bool = false,
    fee: u64 = 0,
    /// A material has no adjusted price, so the fee is at least what it says.
    fee_unpriced: bool = false,
    /// The system's cost index is known and counted.
    index_known: bool = false,
    volume_missing: u64 = 0,
    volume_all: u64 = 0,
    volume_product: u64 = 0,
    /// An item, the product included, has no known size.
    unsized: bool = false,
};

/// Works out the plan; a value past 64 bits is refused by name.
pub fn compute(book: *const Book, snapshot: *const Snapshot, ask: *const address.Ask, job: *const mine.Job, plan: *Plan) cost.Error!void {
    const recipe = &snapshot.recipe;
    assert(recipe.per_run >= 1 and recipe.inputs_len <= inputs_max);
    assert(ask.quantity >= 1 and ask.quantity <= cost.quantity_max);
    plan.* = .{};
    plan.runs = cost.runsFor(ask.quantity, recipe.per_run);
    plan.made = try cost.times(plan.runs, recipe.per_run);
    const group = if (book.itemOf(recipe.product)) |item| book.groupName(item.group_id) else "";
    const savings = savingsOf(snapshot, by_hand.needsOf(recipe.activity, group), ask, job, plan);
    var value_per_run: u64 = 0;
    for (snapshot.inputSlice(), 0..) |input, at| {
        const needed = try cost.materialAmount(plan.runs, input.quantity, savings);
        const held = if (job.inventory_ticked) job.held[at] else 0;
        plan.lines[at] = .{ .type_id = input.type_id, .needed = needed, .held = held };
        const item = book.itemOf(input.type_id);
        const average = if (item) |known| known.average_cents else null;
        if (average) |price| {
            plan.cost_all = try cost.plus(plan.cost_all, try cost.times(needed, price));
            plan.cost_missing = try cost.plus(plan.cost_missing, try cost.times(plan.lines[at].missing(), price));
        } else plan.unpriced = true;
        const adjusted = if (item) |known| known.adjusted_cents else null;
        if (adjusted) |price| {
            value_per_run = try cost.plus(value_per_run, try cost.times(input.quantity, price));
        } else plan.fee_unpriced = true;
        const volume = if (item) |known| known.volume_micro else null;
        if (volume) |each| {
            plan.volume_all = try cost.plus(plan.volume_all, try cost.times(needed, each));
            plan.volume_missing = try cost.plus(plan.volume_missing, try cost.times(plan.lines[at].missing(), each));
        } else plan.unsized = true;
    }
    plan.count = recipe.inputs_len;
    const product_volume = if (book.itemOf(recipe.product)) |item| item.volume_micro else null;
    if (product_volume) |each| plan.volume_product = try cost.times(plan.made, each) else plan.unsized = true;
    try feeOf(snapshot, ask, job, plan, value_per_run);
    assert(plan.count == recipe.inputs_len);
}

fn savingsOf(snapshot: *const Snapshot, needs: by_hand.Needs, ask: *const address.Ask, job: *const mine.Job, plan: *Plan) cost.Savings {
    const activity = snapshot.recipe.activity;
    assert(ask.rigs_bp <= by_hand.rig_saving_max_bp);
    assert(plan.runs >= 1);
    if (activity == .planet) return .{};
    // A structure that can't run the job, or can't hold this thing, saves nothing.
    plan.structure_fits = ask.structure.runs(activity) and needs.allows(ask.structure);
    if (activity == .manufacturing) {
        if (ask.efficiency) |typed| {
            plan.efficiency = typed;
            plan.from = .typed;
        } else if (job.best) |best| {
            plan.efficiency = best.efficiency;
            plan.from = .own;
        } else plan.from = .none_owned;
    }
    if (!plan.structure_fits) return .{ .efficiency = plan.efficiency };
    // An NPC station has no rigs.
    const rigs = if (ask.structure == .npc_station) 0 else ask.rigs_bp;
    return .{ .efficiency = plan.efficiency, .structure_bp = ask.structure.materialSavingBp(), .rigs_bp = rigs };
}

fn feeOf(snapshot: *const Snapshot, ask: *const address.Ask, job: *const mine.Job, plan: *Plan, value_per_run: u64) cost.Error!void {
    const activity = snapshot.recipe.activity;
    assert(plan.runs >= 1);
    assert(ask.tax_bp <= by_hand.tax_max_bp);
    if (activity == .planet) return;
    const index: ?u32 = if (job.system) |system| switch (activity) {
        .manufacturing => system.manufacturing_ppm,
        .reaction => system.reaction_ppm,
        .planet => unreachable,
    } else null;
    plan.index_known = index != null;
    const fee_saving = if (plan.structure_fits) ask.structure.feeSavingBp() else 0;
    plan.fee = try cost.fee(.{ .value_per_run_cents = value_per_run, .runs = plan.runs, .index_ppm = index, .fee_saving_bp = fee_saving, .tax_bp = ask.taxBp() });
}

/// Whether character `who` of the job has every skill the recipe names at its level.
pub fn canBuild(snapshot: *const Snapshot, job: *const mine.Job, who: u32) bool {
    assert(who < job.who_count);
    assert(snapshot.recipe.skills_len <= skills_max);
    return missingCount(snapshot.skillSlice(), job, who) == 0;
}

/// How many of `skills` character `who` lacks at the level named; a skill not read counts
/// as lacking.
pub fn missingCount(skills: []const book_type.Skill, job: *const mine.Job, who: u32) u32 {
    assert(who < job.who_count);
    assert(skills.len <= skills_max);
    var count: u32 = 0;
    for (skills) |skill| {
        const held = job.levelOf(who, skill.type_id) orelse 0;
        if (held < skill.level) count += 1;
    }
    assert(count <= skills.len);
    return count;
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    book: Book = .{},
    snapshot: Snapshot = undefined,
    ask: address.Ask = .{},
    mine_ask: mine.Ask = .{},
    job: mine.Job = undefined,
    plan: Plan = .{},

    fn setUp(fixture: *Fixture, row: *const book_type.RecipeRow) !void {
        assert(row.per_run >= 1);
        assert(row.product > 0);
        fixture.book.clear();
        _ = try fixture.book.addRecipe(row);
        const items = [_]book_type.Item{
            book_type.testItem(34, 18, "Tritanium", 10_000, 500, 450),
            book_type.testItem(35, 18, "Pyerite", 10_000, 1_000, 900),
            book_type.testItem(36, 18, "Mexallon", 10_000, null, 5_000),
            book_type.testItem(37, 18, "Isogen", null, 2_000, null),
            book_type.testItem(587, 25, "Rifter", 2_500_000_000, 50_000_000, 40_000_000),
        };
        for (&items) |*item| try fixture.book.addItem(item);
        fixture.snapshot.take(&fixture.book, fixture.book.recipeOf(row.product).?);
        fixture.snapshot.askOf(&fixture.ask, &fixture.mine_ask);
        fixture.job.init(1, &fixture.mine_ask);
        fixture.job.inventory_ticked = true;
    }
};

const static = struct {
    var fixture: Fixture = .{};
};

test "build plan: one Rifter at efficiency 10 in an NPC station, with what is held" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(&book_type.rifter_row);
    fixture.job.best = .{ .character_id = 1, .runs = -1, .efficiency = 10 };
    fixture.job.held[0] = 30_000;
    fixture.job.held[1] = 100;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    const plan = &fixture.plan;
    try testing.expectEqual(From.own, plan.from);
    try testing.expectEqual(@as(u64, 28_800), plan.lines[0].needed);
    try testing.expectEqual(@as(u64, 0), plan.lines[0].missing());
    try testing.expectEqual(@as(u64, 5_300), plan.lines[1].missing());
    try testing.expectEqual(@as(u64, 2_250), plan.lines[2].needed);
    try testing.expectEqual(@as(u64, 450), plan.lines[3].needed);
    // Mexallon has no average price; Isogen no size and no adjusted price.
    try testing.expect(plan.unpriced and plan.fee_unpriced and plan.unsized);
    try testing.expectEqual(@as(u64, 28_800 * 500 + 5_400 * 1_000 + 450 * 2_000), plan.cost_all);
    try testing.expectEqual(@as(u64, 5_300 * 1_000 + 450 * 2_000), plan.cost_missing);
    // The fee: (32,000 × 4.50 + 6,000 × 9 + 2,500 × 50) ISK × 4.25%, no system.
    try testing.expect(!plan.index_known);
    try testing.expectEqual(@as(u64, (32_000 * 450 + 6_000 * 900 + 2_500 * 5_000) * 425 / 10_000), plan.fee);
    try testing.expectEqual(@as(u64, 2_500_000_000), plan.volume_product);
}

test "build plan: a typed efficiency wins, a Sotiyo and rigs save, and none owned is 0" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(&book_type.rifter_row);
    fixture.job.best = .{ .character_id = 1, .runs = -1, .efficiency = 10 };
    fixture.ask.efficiency = 0;
    fixture.ask.structure = .sotiyo;
    fixture.ask.rigs_bp = 200;
    fixture.ask.quantity = 2;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    // 2 × 32,000 × 0.99 × 0.98 = 62,092.8 → 62,093.
    try testing.expectEqual(@as(u64, 62_093), fixture.plan.lines[0].needed);
    try testing.expectEqual(From.typed, fixture.plan.from);
    fixture.ask = .{};
    fixture.job.best = null;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    try testing.expectEqual(From.none_owned, fixture.plan.from);
    try testing.expectEqual(@as(u64, 32_000), fixture.plan.lines[0].needed);
}

test "build plan: a reaction in an NPC station gets no structure saving, and runs round up" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(&book_type.reaction_row);
    fixture.ask.quantity = 3001;
    fixture.ask.rigs_bp = 200;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    try testing.expect(!fixture.plan.structure_fits);
    try testing.expectEqual(@as(u32, 2), fixture.plan.runs);
    try testing.expectEqual(@as(u64, 6000), fixture.plan.made);
    try testing.expectEqual(@as(u64, 200), fixture.plan.lines[1].needed);
    try testing.expectEqual(From.not_applicable, fixture.plan.from);
    fixture.ask.structure = .tatara;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    // 2 × 100 × 0.98 = 196.
    try testing.expectEqual(@as(u64, 196), fixture.plan.lines[1].needed);
}

test "build plan: a system's index counts after the structure's fee saving" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(&book_type.rifter_row);
    fixture.ask.structure = .raitaru;
    fixture.ask.tax_bp = 100;
    fixture.job.system = .{ .id = 1, .name = undefined, .name_len = 0, .security = 9, .manufacturing_ppm = 50_000, .reaction_ppm = null };
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    try testing.expect(fixture.plan.index_known);
    const value: u64 = 32_000 * 450 + 6_000 * 900 + 2_500 * 5_000;
    // × (0.05 × 0.97 + 0.01 + 0.04) = × 0.0985.
    try testing.expectEqual(value * 985 / 10_000, fixture.plan.fee);
}

test "build plan: who can build has every skill at its level" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(&book_type.reaction_row);
    fixture.job.who_count = 2;
    fixture.job.levels[0][0] = 2;
    fixture.job.levels[1][0] = 3;
    try testing.expect(!canBuild(&fixture.snapshot, &fixture.job, 0));
    try testing.expect(canBuild(&fixture.snapshot, &fixture.job, 1));
}

test "build plan: rigs save nothing at an NPC station, nor a structure that can't hold the thing" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(&book_type.rifter_row);
    fixture.ask.efficiency = 10;
    fixture.ask.rigs_bp = 200;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    try testing.expectEqual(@as(u64, 28_800), fixture.plan.lines[0].needed);
    // As if the Rifter were a Dreadnought: a Raitaru can't hold it, an Azbel can.
    try fixture.book.addGroup(25, "Dreadnought");
    fixture.ask.structure = .raitaru;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    try testing.expect(!fixture.plan.structure_fits);
    try testing.expectEqual(@as(u64, 28_800), fixture.plan.lines[0].needed);
    fixture.ask.structure = .azbel;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    try testing.expect(fixture.plan.structure_fits);
    // 32,000 × 0.9 × 0.99 × 0.98 = 27,941.76 → 27,942.
    try testing.expectEqual(@as(u64, 27_942), fixture.plan.lines[0].needed);
}

test "build plan: a material named twice counts what is held once" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp(&.{ .product = 587, .source = 691, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = "34:10,34:10", .skills = "" });
    fixture.job.held[0] = 15;
    try compute(&fixture.book, &fixture.snapshot, &fixture.ask, &fixture.job, &fixture.plan);
    try testing.expectEqual(@as(u64, 0), fixture.plan.lines[0].missing());
    try testing.expectEqual(@as(u64, 10), fixture.plan.lines[1].missing());
}
