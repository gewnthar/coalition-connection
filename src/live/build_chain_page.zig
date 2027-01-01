//! The Build page's whole chain (roadmap core 85), down to the raw materials, inside the
//! page's form (build_page.zig).
//!
//!   Three buttons set every part: what the person owns a blueprint or formula for is
//!   made, or everything, or nothing; a box on each part with a recipe turns that one
//!   around, and the address keeps the button and the parts that differ from it. The
//!   person types one efficiency for parts whose blueprint they own none of, and may leave
//!   out what they hold. Then one shopping list: everything bought, with needed, held and
//!   used, missing, cost and m³, and the sums. Then the steps, from raw materials up: each
//!   step's jobs with their runs, what is left over, time before skills, fee, and what
//!   they have to be built in; and the m³ to haul for the step, with its trips.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const by_hand = @import("../industry/by_hand.zig");
const book_type = @import("../industry/book.zig");
const cost = @import("../industry/cost.zig");
const mine = @import("../industry/mine.zig");
const planner_type = @import("../industry/planner.zig");
const address = @import("build_address.zig");
const page = @import("build_page.zig");
const who_page = @import("build_who_page.zig");
const planets_address = @import("planets_address.zig");
const lists_page = @import("lists_page.zig");
const shopping = @import("../users/shopping.zig");
const tree = @import("../industry/tree.zig");
const tree_page = @import("build_tree_page.zig");

const Book = book_type.Book;
const Writer = html.Writer;
const Error = html.render.Error;
const Ask = address.Ask;
const Planner = planner_type.Planner;
const Part = planner_type.Part;

const p_start = html.markup("<p>");
const p_end = html.markup("</p>\n");
const chain_head = html.markup("<h3>The whole chain</h3>\n<p>Set every part: <button type=\"submit\" name=\"set\" value=\"own\">What I own</button> <button type=\"submit\" name=\"set\" value=\"all\">Make everything</button> <button type=\"submit\" name=\"set\" value=\"buy\">Buy everything</button> <button type=\"submit\" name=\"set\" value=\"cheap\">The cheaper way for each part</button></p>\n<input type=\"hidden\" name=\"make\"");
const chain_unowned = html.markup(">\n<p><label>Material efficiency for parts whose blueprint you don't own <input type=\"number\" name=\"ume\" min=\"0\" max=\"10\"");
const chain_held = html.markup("></label>\n<label>What your characters hold of the parts <select name=\"held\">");
const option_use = html.markup("<option value=\"use\"");
const option_skip = html.markup("<option value=\"skip\"");
const selected = html.markup(" selected");
const option_use_end = html.markup(">is used first</option>");
const option_skip_end = html.markup(">is left out</option>");
const chain_choices_end = html.markup("</select></label></p>\n");
const h4_start = html.markup("<h4>");
const h4_end = html.markup("</h4>\n");
const shopping_start = html.markup("<table>\n<thead><tr><th>Bought</th><th>Needed</th><th>Held, used</th><th>Missing</th><th>Cost of what is missing</th><th>m³ of what is missing</th><th>Change</th></tr></thead>\n<tbody>\n");
const step_start = html.markup("<table>\n<thead><tr><th>Job</th><th>Runs</th><th>Makes</th><th>Left over</th><th>Time before skills</th><th>Fee</th><th>Built in</th><th>Change</th></tr></thead>\n<tbody>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</tbody>\n</table>\n");
const box_start = html.markup("<label><input type=\"checkbox\" name=\"sw\"");
const box_checked = html.markup(" checked");
const box_end = html.markup("> ");
const label_end = html.markup("</label>");
const link_end = html.markup("</a>");
const chain_end = html.markup("<p><button type=\"submit\">Work it out</button></p>\n");

/// Writes the chain's section: its choices, then the chain or why it can't be worked out.
/// Answers whether the chain was worked out, so its shopping list may be sent to a list.
pub fn write(writer: *Writer, book: *const Book, ask: *const Ask, job: *const mine.Job, planner: *Planner, cut: bool) Error!bool {
    assert(ask.product > 0);
    assert(job.done and job.failure == null);
    try writeChoices(writer, ask);
    var chain_ask = askOf(ask, job);
    // The tree works out every part made first; the cheaper way takes its choices.
    var values: tree.Values = undefined;
    const valued = try tree_page.write(writer, book, &chain_ask, planner, &values);
    if (chain_ask.mode == .cheaper) {
        if (valued) chain_ask.cheaper_made = values.madeSlice() else {
            try page.sentence(writer, "Without the tree the cheaper way isn't known, so each part goes by what you own.");
            chain_ask.mode = .owned;
        }
    }
    planner.plan(book, &chain_ask) catch |err| {
        try writeRefused(writer, book, ask, err, planner.refused_at);
        return false;
    };
    // Every sum is worked out before any of the chain is written, so none is cut short.
    var at: u32 = 0;
    const sums = planner_type.sumsOf(planner, book, &at) catch |err| {
        try writeRefused(writer, book, ask, err, at);
        return false;
    };
    var hauls: [planner_type.steps_max]planner_type.Haul = undefined;
    for (hauls[0..planner.steps], 1..) |*haul, step| {
        haul.* = planner_type.haulOf(planner, book, @intCast(step), &at) catch |err| {
            try writeRefused(writer, book, ask, err, at);
            return false;
        };
    }
    try writeSummary(writer, ask, job, planner, cut);
    try writeShopping(writer, book, ask, job, planner, &sums);
    try writeMultibuy(writer, book, planner);
    try writeChainWho(writer, book, job, planner, ask.product);
    for (hauls[0..planner.steps], 1..) |*haul, step| try writeStep(writer, book, ask, planner, @intCast(step), haul);
    try writeHiddenSwitches(writer, ask, planner);
    try writer.raw(chain_end);
    assert(planner.order_count == planner.count);
    return true;
}

const lists_head = html.markup("<h4>To a shopping list</h4>\n");

/// Two forms, each of its own, that send the worked-out chain's shopping list to one of
/// the person's lists: everything, and what is missing. Written after the page's form,
/// under the heading unless `headed` says it stands above already.
pub fn writeListForms(writer: *Writer, planner: *const Planner, headed: bool) Error!void {
    assert(planner.order_count == planner.count);
    assert(writer.context == .text);
    var wants: [planner_type.parts_max]shopping.Want = undefined;
    comptime assert(planner_type.parts_max <= std.math.maxInt(u32));
    var written = headed;
    inline for ([2]bool{ false, true }) |missing_only| {
        var count: u32 = 0;
        for (planner.partsInOrder()) |index| {
            const part = &planner.parts[index];
            if (!shopped(part)) continue;
            const line = planner_type.lineOf(part);
            const amount = if (missing_only) line.missing else line.needed;
            if (amount == 0) continue;
            // An amount no list takes is left to the Multibuy box.
            if (amount > shopping.quantity_max or part.type_id > shopping.type_id_max) return;
            wants[count] = .{ .type_id = part.type_id, .quantity = amount };
            count += 1;
        }
        if (count > 0) {
            if (!written) try writer.raw(lists_head);
            written = true;
            try lists_page.writeSendForm(writer, if (missing_only) "Add what is missing to a list" else "Add everything to a list", wants[0..count]);
        }
    }
}

/// Why the chain can't be worked out, naming the item; the switches are kept.
fn writeRefused(writer: *Writer, book: *const Book, ask: *const Ask, err: planner_type.Error, at: u32) Error!void {
    assert(at > 0);
    assert(writer.context == .text);
    var buffer: [64]u8 = undefined;
    try writer.raw(p_start);
    try writer.text("The whole chain can't be worked out: ");
    try writer.text(switch (err) {
        error.ItemsTooMany => fits.print(&buffer, "it names more than {d} different items, ", .{planner_type.parts_max}),
        error.StepsTooMany => fits.print(&buffer, "it takes more than {d} steps, ", .{planner_type.steps_max}),
        error.AmountTooLarge => "an amount doesn't fit in 64 bits, ",
        error.ProductUnknown => "nothing in the game's data makes it, ",
    });
    try writer.text("at ");
    try page.writeName(writer, book, at);
    try writer.text(". Buy some parts instead, or ask for fewer.");
    try writer.raw(p_end);
    for (ask.switchedSlice()) |part| try writeHiddenSwitch(writer, part);
    try writer.raw(chain_end);
}

const hidden_switch = html.markup("<input type=\"hidden\" name=\"sw\"");
const hidden_end = html.markup(">\n");

/// Keeps each switched part the page shows no box for, so the next answer still has it.
fn writeHiddenSwitches(writer: *Writer, ask: *const Ask, planner: *const Planner) Error!void {
    assert(ask.switched_count <= address.switched_max);
    assert(planner.order_count == planner.count);
    for (ask.switchedSlice()) |type_id| {
        const part = planner.partOf(type_id) orelse {
            try writeHiddenSwitch(writer, type_id);
            continue;
        };
        if (!hasBox(part)) try writeHiddenSwitch(writer, type_id);
    }
}

fn writeHiddenSwitch(writer: *Writer, type_id: u32) Error!void {
    assert(type_id > 0);
    assert(writer.context == .text);
    var buffer: [12]u8 = undefined;
    try writer.raw(hidden_switch);
    try writer.attribute("value", fits.print(&buffer, "{d}", .{type_id}));
    try writer.raw(hidden_end);
}

/// Whether the page shows `part` with its box: a made part in its step, or a bought one
/// on the shopping list.
fn hasBox(part: *const Part) bool {
    assert(part.type_id > 0);
    assert(part.held_used <= part.need);
    if (part.why == .product or part.why == .raw) return false;
    return part.how == .made or part.need > 0;
}

/// The planner's ask from the address and what the person's job read.
fn askOf(ask: *const Ask, job: *const mine.Job) planner_type.Ask {
    assert(ask.quantity >= 1 and ask.quantity <= cost.quantity_max);
    assert(ask.efficiency_unowned <= cost.efficiency_max);
    const system = job.system;
    return .{
        .product = ask.product,
        .quantity = ask.quantity,
        .mode = ask.mode,
        .switched = ask.switchedSlice(),
        .owned = job.ownedSlice(),
        .held = if (job.inventory_ticked) job.stockSlice() else &.{},
        .use_held = ask.use_held,
        .product_efficiency = ask.efficiency,
        .efficiency_unowned = ask.efficiency_unowned,
        .structure = ask.structure,
        .rigs_bp = ask.rigs_bp,
        .tax_bp = ask.taxBp(),
        .manufacturing_ppm = if (system) |known| known.manufacturing_ppm else null,
        .reaction_ppm = if (system) |known| known.reaction_ppm else null,
    };
}

fn writeChoices(writer: *Writer, ask: *const Ask) Error!void {
    assert(ask.switched_count <= address.switched_max);
    assert(writer.context == .text);
    try writer.raw(chain_head);
    try writer.attribute("value", address.mode_names[@backingInt(ask.mode)]);
    try writer.raw(chain_unowned);
    var buffer: [4]u8 = undefined;
    try writer.attribute("value", fits.print(&buffer, "{d}", .{ask.efficiency_unowned}));
    try writer.raw(chain_held);
    try writer.raw(option_use);
    if (ask.use_held) try writer.raw(selected);
    try writer.raw(option_use_end);
    try writer.raw(option_skip);
    if (!ask.use_held) try writer.raw(selected);
    try writer.raw(option_skip_end);
    try writer.raw(chain_choices_end);
}

fn writeSummary(writer: *Writer, ask: *const Ask, job: *const mine.Job, planner: *const Planner, cut: bool) Error!void {
    assert(planner.steps >= 1);
    assert(writer.context == .text);
    var buffer: [64]u8 = undefined;
    const summary = if (planner.steps == 1)
        fits.print(&buffer, "{d} step, {d} different items.", .{ planner.steps, planner.count })
    else
        fits.print(&buffer, "{d} steps, {d} different items.", .{ planner.steps, planner.count });
    try page.sentence(writer, summary);
    if (ask.switched_count == address.switched_max) try page.sentence(writer, "The address holds at most 64 changed parts: pick another button to change more.");
    if (!job.inventory_ticked) try page.sentence(writer, "Tick Inventory to use what your characters hold.");
    if (cut) try page.sentence(writer, "The chain may name more items, or the game's data changed, since what you hold and own was read: some of it may be left out.");
    if (job.system == null) try page.sentence(writer, "Without a solar system the cost index part of each fee is left out.");
}

fn writeShopping(writer: *Writer, book: *const Book, ask: *const Ask, job: *const mine.Job, planner: *const Planner, sums: *const planner_type.Sums) Error!void {
    assert(planner.order_count == planner.count);
    assert(sums.cost_missing <= sums.cost_all);
    try writer.raw(h4_start);
    try writer.text("Shopping list");
    try writer.raw(h4_end);
    try writer.raw(shopping_start);
    for (planner.partsInOrder()) |index| {
        const part = &planner.parts[index];
        if (!shopped(&planner.parts[index])) continue;
        try writeShoppingRow(writer, book, ask, job, part);
    }
    try writer.raw(table_end);
    const at_least = if (sums.unpriced) "at least " else "";
    try writer.raw(p_start);
    try writer.text("At EVE's average prices, what is missing costs ");
    try writer.text(at_least);
    try page.writeIsk(writer, sums.cost_missing);
    try writer.text(", and all of it ");
    try writer.text(at_least);
    try page.writeIsk(writer, sums.cost_all);
    try writer.text(". To haul, by packaged size: what is missing ");
    try writeHaul(writer, ask, sums.volume_missing);
    try writer.text("; all of it ");
    try writeHaul(writer, ask, sums.volume_all);
    try writer.text(if (sums.unsized) ". An item without a known size is left out." else ".");
    try writer.raw(p_end);
}

const multibuy_all = html.markup("<p><label>Everything, for EVE&#39;s Multibuy<br><textarea readonly rows=\"6\" cols=\"40\">");
const multibuy_missing = html.markup("<p><label>What is missing, for EVE&#39;s Multibuy<br><textarea readonly rows=\"6\" cols=\"40\">");
const multibuy_end = html.markup("</textarea></label></p>\n");

/// Whether the shopping list has a row for `part`.
fn shopped(part: *const Part) bool {
    assert(part.type_id > 0);
    assert(part.bought <= part.need or part.how == .made);
    if (part.how == .made) return part.bought > 0;
    return part.need > 0;
}

/// The shopping list twice as lines of a name, a tab and an amount, as EVE's Multibuy
/// takes them: once for everything, once for what is missing. No script: select and copy.
fn writeMultibuy(writer: *Writer, book: *const Book, planner: *const Planner) Error!void {
    assert(planner.order_count == planner.count);
    assert(writer.context == .text);
    inline for ([2]bool{ false, true }) |missing_only| {
        try writer.raw(if (missing_only) multibuy_missing else multibuy_all);
        for (planner.partsInOrder()) |index| {
            const part = &planner.parts[index];
            if (!shopped(part)) continue;
            const line = planner_type.lineOf(part);
            const amount = if (missing_only) line.missing else line.needed;
            if (amount == 0) continue;
            try page.writeName(writer, book, part.type_id);
            var buffer: [24]u8 = undefined;
            try writer.text(fits.print(&buffer, "\t{d}\n", .{amount}));
        }
        try writer.raw(multibuy_end);
    }
}

/// Who can make each part the chain makes.
fn writeChainWho(writer: *Writer, book: *const Book, job: *const mine.Job, planner: *const Planner, product: u32) Error!void {
    assert(planner.order_count == planner.count);
    assert(planner.count <= planner_type.parts_max);
    var made: [planner_type.parts_max]u32 = undefined;
    var count: u32 = 0;
    for (planner.partsInOrder()) |index| {
        const part = &planner.parts[index];
        if (part.how != .made) continue;
        made[count] = part.type_id;
        count += 1;
    }
    try who_page.writeChainWho(writer, book, job, made[0..count], product);
}

fn writeShoppingRow(writer: *Writer, book: *const Book, ask: *const Ask, job: *const mine.Job, part: *const Part) Error!void {
    assert(part.how == .bought or part.why == .product);
    assert(writer.context == .text);
    const line = planner_type.lineOf(part);
    const item = book.itemOf(part.type_id);
    try writer.raw(row_start);
    try page.writeName(writer, book, part.type_id);
    try writePlanetLink(writer, book, part.type_id);
    try writer.raw(cell);
    try page.writeCount(writer, line.needed);
    try writer.raw(cell);
    if (job.inventory_ticked and ask.use_held) try page.writeCount(writer, line.held) else try writer.text("-");
    try writer.raw(cell);
    try page.writeCount(writer, line.missing);
    try writer.raw(cell);
    // sumsOf checked every product and sum.
    if (if (item) |known| known.average_cents else null) |price| try page.writeIsk(writer, line.missing * price) else try writer.text("no price");
    try writer.raw(cell);
    if (if (item) |known| known.volume_micro else null) |each| try page.writeVolume(writer, line.missing * each) else try writer.text("size not known");
    try writer.raw(cell);
    try writeChange(writer, ask, part);
    try writer.raw(row_end);
}

/// " m³, N trips" for a hold, or just the m³.
fn writeHaul(writer: *Writer, ask: *const Ask, micro: u64) Error!void {
    assert(writer.context == .text);
    assert(ask.cargo_m3 <= address.cargo_max);
    try page.writeVolume(writer, micro);
    if (ask.cargo_m3 == 0) return;
    var buffer: [32]u8 = undefined;
    try writer.text(fits.print(&buffer, ", {d} trips", .{cost.trips(micro, ask.cargo_m3)}));
}

/// The box that turns a part around, or why it has none.
fn writeChange(writer: *Writer, ask: *const Ask, part: *const Part) Error!void {
    assert(part.type_id > 0);
    assert(writer.context == .text);
    switch (part.why) {
        .product => return,
        .raw => return writer.text("nothing makes it"),
        .chosen, .loop => {},
    }
    const switched = std.sort.binarySearch(u32, ask.switchedSlice(), part.type_id, orderU32) != null;
    // The way the button sends it is the other way from now when it is switched; a loop
    // only ever turns a made part bought.
    const now_made = part.how == .made or part.why == .loop;
    const by_button_made = now_made != switched;
    try writer.raw(box_start);
    var buffer: [12]u8 = undefined;
    try writer.attribute("value", fits.print(&buffer, "{d}", .{part.type_id}));
    if (switched) try writer.raw(box_checked);
    try writer.raw(box_end);
    try writer.text(if (by_button_made) "buy it" else "make it");
    try writer.raw(label_end);
    if (part.why == .loop) try writer.text(" (bought: making it would close a loop)");
}

fn writeStep(writer: *Writer, book: *const Book, ask: *const Ask, planner: *const Planner, step: u8, haul: *const planner_type.Haul) Error!void {
    assert(step >= 1 and step <= planner.steps);
    assert(writer.context == .text);
    var buffer: [32]u8 = undefined;
    try writer.raw(h4_start);
    try writer.text(fits.print(&buffer, "Step {d}", .{step}));
    try writer.raw(h4_end);
    try writer.raw(step_start);
    for (planner.partsInOrder()) |index| {
        const part = &planner.parts[index];
        if (part.how != .made or part.step != step) continue;
        try writeJob(writer, book, ask, part);
    }
    try writer.raw(table_end);
    try writer.raw(p_start);
    try writer.text("To haul to where this step's jobs run: ");
    try writeHaul(writer, ask, haul.volume);
    try writer.text(if (haul.unsized) ". An item without a known size is left out." else ".");
    try writer.raw(p_end);
}

/// For a part made on planets, a link to its chain on the planet planners.
fn writePlanetLink(writer: *Writer, book: *const Book, type_id: u32) Error!void {
    assert(type_id > 0);
    assert(writer.context == .text);
    const recipe = book.recipeOf(type_id) orelse return;
    if (recipe.activity != .planet) return;
    var buffer: [24]u8 = undefined;
    try writer.text(" (");
    try writer.queryLink(planets_address.path, fits.print(&buffer, "p={d}", .{type_id}));
    try writer.text("its chain on planets");
    try writer.raw(link_end);
    try writer.text(")");
}

fn writeJob(writer: *Writer, book: *const Book, ask: *const Ask, part: *const Part) Error!void {
    assert(part.how == .made);
    assert(part.made >= part.left_over);
    const recipe = part.recipe(book).?;
    try writer.raw(row_start);
    try writer.text(switch (recipe.activity) {
        .manufacturing => "Build ",
        .reaction => "React ",
        .planet => "Make on a planet: ",
    });
    try page.writeName(writer, book, part.type_id);
    try writePlanetLink(writer, book, part.type_id);
    try writer.raw(cell);
    try page.writeCount(writer, part.runs);
    try writer.raw(cell);
    try page.writeCount(writer, part.made);
    try writer.raw(cell);
    try page.writeCount(writer, part.left_over);
    try writer.raw(cell);
    // At most 2^64 seconds: a part's runs × a run's time is shown saturated.
    try page.writeTime(writer, std.math.mul(u64, part.runs, recipe.time) catch std.math.maxInt(u64));
    try writer.raw(cell);
    if (recipe.activity == .planet) try writer.text("-") else {
        if (part.fee_unpriced) try writer.text("at least ");
        try page.writeIsk(writer, part.fee);
    }
    try writer.raw(cell);
    try writeBuiltIn(writer, book, ask, part, recipe);
    try writer.raw(cell);
    try writeChange(writer, ask, part);
    try writer.raw(row_end);
}

fn writeBuiltIn(writer: *Writer, book: *const Book, ask: *const Ask, part: *const Part, recipe: *const book_type.Recipe) Error!void {
    assert(part.how == .made);
    assert(writer.context == .text);
    if (recipe.activity == .planet) return writer.text("a planet");
    const group = if (book.itemOf(part.type_id)) |item| book.groupName(item.group_id) else "";
    const needs = by_hand.needsOf(recipe.activity, group);
    try writer.text(switch (needs) {
        .any => "any station or structure that runs it",
        .reactor => "an Athanor or Tatara with a reactor, security 0.4 or less",
        .capital_shipyard => "an Azbel or Sotiyo with a capital shipyard, outside high security",
        .supercapital_shipyard => "a Sotiyo with a supercapital shipyard",
    });
    if (!part.structure_fits) {
        try writer.text("; not ");
        try writer.text(ask.structure.label());
        try writer.text(", so no structure saving");
    }
}

fn orderU32(key: u32, item: u32) std.math.Order {
    return std.math.order(key, item);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;
const plan_type = @import("build_plan.zig");

const Fixture = struct {
    book: Book = .{},
    ask: Ask = .{},
    mine_ask: mine.Ask = .{},
    job: mine.Job = undefined,
    planner: Planner = .{},
    buffer: [256 * 1024]u8 = undefined,

    /// The Rifter, and a made-up part of it built from a reaction's product.
    fn setUp(fixture: *Fixture, target: []const u8) !void {
        assert(target.len > 0);
        assert(fixture.buffer.len > 0);
        fixture.book.clear();
        _ = try fixture.book.addRecipe(&.{ .product = 35, .source = 900, .activity = .manufacturing, .per_run = 100, .time = 60, .inputs = "16679:1", .skills = "" });
        _ = try fixture.book.addRecipe(&book_type.rifter_row);
        _ = try fixture.book.addRecipe(&book_type.reaction_row);
        const items = [_]book_type.Item{
            book_type.testItem(34, 18, "Tritanium", 10_000, 500, 450),
            book_type.testItem(35, 18, "Pyerite", 10_000, 1_000, 900),
            book_type.testItem(36, 18, "Mexallon", 10_000, null, 5_000),
            book_type.testItem(37, 18, "Isogen", null, 2_000, null),
            book_type.testItem(587, 25, "Rifter", 2_500_000_000, 50_000_000, 40_000_000),
            book_type.testItem(16679, 428, "Fullerides", 100_000, 3_000, 3_000),
        };
        for (&items) |*item| try fixture.book.addItem(item);
        address.parse(target, &fixture.ask);
        fixture.mine_ask = .{};
        fixture.job.init(1, &fixture.mine_ask);
        fixture.job.done = true;
    }

    fn render(fixture: *Fixture) ![]const u8 {
        assert(fixture.job.done);
        assert(fixture.ask.product > 0);
        var writer: Writer = .init(&fixture.buffer);
        try writer.raw(p_start);
        try writer.raw(p_end);
        if (try write(&writer, &fixture.book, &fixture.ask, &fixture.job, &fixture.planner, false)) {
            try writeListForms(&writer, &fixture.planner, false);
        }
        return writer.written();
    }
};

const static = struct {
    var fixture: Fixture = .{};
};

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, text, needle) != null;
}

test "build chain page: what I own buys the rest, and the shopping list sums it" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/587?me=10&cargo=1000");
    fixture.job.inventory_ticked = true;
    fixture.mine_ask.chain_types[0] = 34;
    fixture.mine_ask.chain_type_count = 1;
    fixture.job.stock[0] = .{ .type_id = 34, .quantity = 30_000 };
    fixture.job.stock_count = 1;
    const text = try fixture.render();
    try testing.expect(has(text, "<input type=\"hidden\" name=\"make\" value=\"own\">"));
    try testing.expect(has(text, "1 step, 5 different items."));
    try testing.expect(has(text, "<tr><td>Tritanium</td><td>28,800</td><td>28,800</td><td>0</td><td>0.00 ISK</td><td>0.00 m³</td><td>nothing makes it</td></tr>"));
    try testing.expect(has(text, "<td>Pyerite</td><td>5,400</td><td>0</td><td>5,400</td><td>54,000.00 ISK</td><td>54.00 m³</td><td><label><input type=\"checkbox\" name=\"sw\" value=\"35\"> make it</label></td></tr>"));
    try testing.expect(has(text, "<td>Isogen</td><td>450</td><td>0</td><td>450</td><td>9,000.00 ISK</td><td>size not known</td>"));
    try testing.expect(has(text, "what is missing costs at least 63,000.00 ISK"));
    try testing.expect(has(text, "<h4>Step 1</h4>"));
    try testing.expect(has(text, "<tr><td>Build Rifter</td><td>1</td><td>1</td><td>0</td><td>1h 40m</td><td>at least "));
    try testing.expect(has(text, "Without a solar system the cost index part of each fee is left out."));
    // Multibuy's lines: a name, a tab and an amount; what is held in full is only in the first.
    try testing.expect(has(text, "for EVE&#39;s Multibuy<br><textarea readonly rows=\"6\" cols=\"40\">Tritanium\t28800\nPyerite\t5400\n"));
    const missing = std.mem.find(u8, text, "What is missing, for").?;
    try testing.expect(std.mem.startsWith(u8, text[std.mem.findPos(u8, text, missing, "\">").? + 2 ..], "Pyerite\t5400\n"));
    try testing.expect(!has(text[missing..], "Tritanium\t"));
    // The same two lists go to a shopping list, each from a form of its own.
    try testing.expect(has(text, "<h4>To a shopping list</h4>\n<form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"pick\"><input type=\"hidden\" name=\"things\" value=\"34-28800.35-5400.36-2250.37-450.\"><button type=\"submit\">Add everything to a list</button></form>"));
    try testing.expect(has(text, "value=\"35-5400.36-2250.37-450.\"><button type=\"submit\">Add what is missing to a list</button>"));
    try testing.expect(!html.layout.formsNest(text));
    try testing.expect(has(text, "<h4>Who can make each part</h4>\n<p>You have no characters yet.</p>"));
}

test "build chain page: a part made on planets links to its chain there, made or bought" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/587?make=all");
    fixture.book.clear();
    _ = try fixture.book.addRecipe(&.{ .product = 37, .source = 901, .activity = .planet, .per_run = 5, .time = 3600, .inputs = "34:10", .skills = "" });
    _ = try fixture.book.addRecipe(&book_type.rifter_row);
    for ([_]u32{ 34, 37, 587 }) |type_id| try fixture.book.addItem(&book_type.testItem(type_id, 18, if (type_id == 37) "Isogen" else "Other", 10_000, 100, 100));
    const made = try fixture.render();
    try testing.expect(has(made, "<tr><td>Make on a planet: Isogen (<a href=\"/planets/plan?p=37\">its chain on planets</a>)</td>"));
    fixture.ask.mode = .buy_all;
    const bought = try fixture.render();
    try testing.expect(has(bought, "<tr><td>Isogen (<a href=\"/planets/plan?p=37\">its chain on planets</a>)</td>"));
    try testing.expect(!has(bought, "p=587"));
}

test "build chain page: make everything goes down two steps, and a switch turns one back" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/587?set=all&sw=35");
    var text = try fixture.render();
    // A button drops the switches.
    try testing.expect(has(text, "name=\"make\" value=\"all\""));
    try testing.expect(has(text, "3 steps, 9 different items."));
    try testing.expect(has(text, "<tr><td>React Fullerides</td><td>1</td><td>3,000</td><td>2,940</td><td>3h</td>"));
    try testing.expect(has(text, "an Athanor or Tatara with a reactor, security 0.4 or less; not NPC station, so no structure saving"));
    try testing.expect(has(text, "<tr><td>Build Pyerite</td><td>60</td><td>6,000</td><td>0</td><td>1h</td>"));
    try testing.expect(has(text, "Tick Inventory to use"));
    try fixture.setUp("/build/587?make=all&sw=35");
    text = try fixture.render();
    try testing.expect(has(text, "1 step, 5 different items."));
    try testing.expect(has(text, "value=\"35\" checked> buy it</label>"));
}

test "build chain page: a chain past a limit is refused by name" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/587?n=1000000&make=all");
    fixture.book.clear();
    _ = try fixture.book.addRecipe(&.{ .product = 587, .source = 691, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = "588:2000000000", .skills = "" });
    _ = try fixture.book.addRecipe(&.{ .product = 588, .source = 692, .activity = .manufacturing, .per_run = 1, .time = 1, .inputs = "34:2000000000", .skills = "" });
    const text = try fixture.render();
    try testing.expect(has(text, "The whole chain can&#39;t be worked out: an amount doesn&#39;t fit in 64 bits, at Type 34."));
    try testing.expect(has(text, "<button type=\"submit\">Work it out</button>"));
}

test "build chain page: the whole page holds the chain inside its form" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/587?make=buy");
    var snapshot: plan_type.Snapshot = undefined;
    snapshot.take(&fixture.book, fixture.book.recipeOf(587).?);
    snapshot.askOf(&fixture.ask, &fixture.mine_ask);
    const view: page.View = .{ .book = &fixture.book, .snapshot = &snapshot, .job = &fixture.job, .planner = &fixture.planner };
    const text = page.render(&fixture.buffer, &fixture.ask, &view);
    const form_open = std.mem.find(u8, text, "action=\"/build/587\"").?;
    const chain = std.mem.find(u8, text, "<h3>The whole chain</h3>").?;
    // The search's form, then the page's, then the training plan's two, empty: none inside another.
    try testing.expect(!html.layout.formsNest(text));
    const form_closed = form_open + std.mem.find(u8, text[form_open..], "</form>").?;
    try testing.expect(form_open < chain and chain < form_closed);
    try testing.expect(std.mem.find(u8, text[form_open..chain], "</form>") == null);
    try testing.expect(has(text, "value=\"buy\""));
}

fn monotonicNs() u64 {
    var time: std.os.linux.timespec = undefined;
    const rc = std.os.linux.clock_gettime(.MONOTONIC, &time);
    assert(std.os.linux.errno(rc) == .SUCCESS);
    assert(time.sec >= 0 and time.nsec >= 0);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

const large = struct {
    var buffer: [@import("../constants.zig").login_characters_page_size_max]u8 = undefined;
};

test "build chain page: the largest chain, 512 named and priced items, fits the page and is timed" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/1?make=all&cargo=1000");
    fixture.book.clear();
    var text: [32 * 22]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    for (0..30) |n| try w.print("{s}{d}:1000", .{ if (n == 0) "" else ",", 2 + n });
    try w.writeAll(",900000:7");
    _ = try fixture.book.addRecipe(&.{ .product = 1, .source = 100_000, .activity = .manufacturing, .per_run = 1, .time = 3600, .inputs = w.buffered(), .skills = "" });
    for (2..32) |n| {
        var raws: std.Io.Writer = .fixed(&text);
        for (0..16) |r| try raws.print("{s}{d}:{d}", .{ if (r == 0) "" else ",", 1000 + n * 16 + r, 1 + r });
        _ = try fixture.book.addRecipe(&.{ .product = @intCast(n), .source = @intCast(100_000 + n), .activity = .manufacturing, .per_run = 10, .time = 600, .inputs = raws.buffered(), .skills = "" });
    }
    var type_id: u32 = 1;
    while (type_id < 2000) : (type_id += 1) try fixture.book.addItem(&book_type.testItem(type_id, 18, "An item with a long enough name", 12_345, 123_456, 100_000));
    try fixture.book.addItem(&book_type.testItem(900_000, 18, "A raw material", 10_000, 99, 99));
    fixture.job.inventory_ticked = true;
    var snapshot: plan_type.Snapshot = undefined;
    snapshot.take(&fixture.book, fixture.book.recipeOf(1).?);
    snapshot.askOf(&fixture.ask, &fixture.mine_ask);
    const view: page.View = .{ .book = &fixture.book, .snapshot = &snapshot, .job = &fixture.job, .planner = &fixture.planner };
    const started = monotonicNs();
    const written = page.render(&large.buffer, &fixture.ask, &view);
    const took = monotonicNs() - started;
    try testing.expectEqual(@as(u32, planner_type.parts_max), fixture.planner.count);
    try testing.expect(has(written, "2 steps, 512 different items."));
    try testing.expect(std.mem.endsWith(u8, written, "</html>\n"));
    // Well under a second even in Debug; the real server builds ReleaseSafe.
    try testing.expect(took < std.time.ns_per_s);
    // The tree shows every place, within its share of the page.
    const tree_at = std.mem.find(u8, written, "<h4>As a tree</h4>").?;
    const tree_to = std.mem.find(u8, written, "2 steps, 512").?;
    try testing.expect(tree_to - tree_at <= tree_page.tree_bytes_max);
    try testing.expectEqual(@as(usize, planner_type.parts_max), std.mem.count(u8, written[tree_at..tree_to], "<li>"));
    try testing.expect(!has(written, "The tree stops here"));
}

test "build chain page: the cheaper way makes a part that is cheaper made, and the tree says so" {
    const fixture = &static.fixture;
    fixture.* = .{};
    // Pyerite sells for 10 ISK and is made from a hundredth of Fullerides at 30, with a fee.
    try fixture.setUp("/build/587?make=buy&sw=34&set=cheap");
    const text = try fixture.render();
    try testing.expect(has(text, "value=\"cheap\">The cheaper way for each part</button>"));
    try testing.expect(has(text, "<input type=\"hidden\" name=\"make\" value=\"cheap\">"));
    try testing.expect(has(text, "<summary>Pyerite ×"));
    try testing.expect(has(text, "<summary>Pyerite ×6,000: make it, 96% cheaper, saving 58,123.50 ISK</summary>"));
    try testing.expect(has(text, "<tr><td>Build Pyerite</td>"));
    try testing.expect(!html.layout.formsNest(text));
    // Bought everything instead, Pyerite is on the shopping list, and the tree stays.
    fixture.ask.mode = .buy_all;
    const bought = try fixture.render();
    try testing.expect(!has(bought, "<tr><td>Build Pyerite</td>"));
    try testing.expect(has(bought, "<summary>Pyerite ×"));
}

test "build chain page: a switched part the page shows no box for is kept" {
    const fixture = &static.fixture;
    fixture.* = .{};
    // Pyerite is all held, so Fullerides, switched to bought, is needed by nothing and
    // has no row; 999 isn't in the chain at all.
    try fixture.setUp("/build/587?make=all&sw=16679&sw=999");
    fixture.job.inventory_ticked = true;
    fixture.mine_ask.chain_types[0] = 35;
    fixture.mine_ask.chain_type_count = 1;
    fixture.job.stock[0] = .{ .type_id = 35, .quantity = 1_000_000 };
    fixture.job.stock_count = 1;
    const text = try fixture.render();
    try testing.expect(has(text, "<input type=\"hidden\" name=\"sw\" value=\"999\">"));
    try testing.expect(has(text, "<input type=\"hidden\" name=\"sw\" value=\"16679\">"));
    try testing.expect(!has(text, "value=\"16679\" checked>"));
    // Without what is held, Fullerides is needed and shows its box instead.
    fixture.ask.use_held = false;
    const unheld = try fixture.render();
    try testing.expect(has(unheld, "value=\"16679\" checked> buy it"));
    try testing.expect(!has(unheld, "name=\"sw\" value=\"16679\">"));
}
