//! The Build page's words (roadmap core 84): "Can I build it?" for anyone signed in.
//!
//!   /build searches things by name (at least two letters, at most 50 found). /build/<type>
//!   shows one thing and what it takes to make it from its own blueprint, formula or
//!   schematic: the choices as a form whose answer is the address (build_address.zig);
//!   what it has to be built in; the efficiency and whose blueprint it is; each
//!   material's needed, held and missing amounts; the costs, the fee; who can build it;
//!   and the m³ to haul with the trips for a hold. What a person ticked decides what the
//!   page can say: without Inventory it says what to tick and shows the rest, and so
//!   without My characters for who can build it. Below, the whole chain down to the raw
//!   materials (build_chain_page.zig), in the same form.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const by_hand = @import("../industry/by_hand.zig");
const book_type = @import("../industry/book.zig");
const cost = @import("../industry/cost.zig");
const mine = @import("../industry/mine.zig");
const address = @import("build_address.zig");
const plan_type = @import("build_plan.zig");
const training_page = @import("training_page.zig");
const chain_page = @import("build_chain_page.zig");
const who_page = @import("build_who_page.zig");
const planner_type = @import("../industry/planner.zig");
const tree_page = @import("build_tree_page.zig");
const lists_page = @import("lists_page.zig");
const shopping = @import("../users/shopping.zig");

const Book = book_type.Book;
const Writer = html.Writer;
const Error = html.render.Error;
const Ask = address.Ask;
const Plan = plan_type.Plan;
const Snapshot = plan_type.Snapshot;
pub const path = address.path;

/// What the page knows besides its address.
pub const View = struct {
    /// The book, or null before the first fill.
    book: ?*const Book,
    /// The recipe as it was when the job started; null on the search page or for a thing
    /// nothing makes.
    snapshot: ?*const Snapshot,
    /// The person's job, ended well; null when none ran.
    job: ?*const mine.Job,
    /// Works out the whole chain; null leaves it out.
    planner: ?*planner_type.Planner = null,
    /// The chain names more items than the job read holdings of.
    chain_cut: bool = false,
};

// ---- Words -------------------------------------------------------------------------------

const page_head = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Build - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Can I build it?</h1>
    \\<form method="get" action="/build">
    \\<p><label>Find a thing to build <input type="search" name="q" maxlength="64"
);
const search_end = html.markup("></label> <button type=\"submit\">Find</button></p>\n</form>\n");
const body_end = html.markup("</body>\n</html>\n");
const too_long = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Build - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Can I build it?</h1>
    \\<p>This page has more to show than it can hold.</p>
    \\</body>
    \\</html>
    \\
);
const no_book = html.markup("<p>The game's data isn't loaded yet. Look again in a few minutes.</p>\n");
const search_refused = html.markup("<p>A search is 2 to 64 bytes of text. Nothing was searched.</p>\n");
const search_short = html.markup("<p>Type at least two letters of the name.</p>\n");
const none_found = html.markup("<p>Nothing that can be built has that in its name.</p>\n");
const more_found = html.markup("<p>More than 50 things match: type more of the name.</p>\n");
const list_start = html.markup("<ul>\n");
const item_start = html.markup("<li>");
const link_end = html.markup("</a>");
const item_end = html.markup("</li>\n");
const list_end = html.markup("</ul>\n");
const unknown_thing = html.markup("<p>Nothing in the game's data is made from that, or it isn't loaded yet.</p>\n");
const p_start = html.markup("<p>");
const p_end = html.markup("</p>\n");
const h2_start = html.markup("<h2>");
const h2_end = html.markup("</h2>\n");
const h3_start = html.markup("<h3>");
const h3_end = html.markup("</h3>\n");

/// The name of a type the book hasn't got.
pub fn writeName(writer: *Writer, book: *const Book, type_id: u32) Error!void {
    assert(type_id > 0);
    assert(writer.context == .text);
    const name = book.nameOf(type_id);
    if (name.len > 0) return writer.text(name);
    var buffer: [24]u8 = undefined;
    try writer.text(fits.print(&buffer, "Type {d}", .{type_id}));
}

/// `value` with a comma every three digits.
pub fn writeCount(writer: *Writer, value: u64) Error!void {
    assert(writer.context == .text);
    var digits: [20]u8 = undefined;
    const plain = fits.print(&digits, "{d}", .{value});
    var out: [27]u8 = undefined;
    var len: u32 = 0;
    for (plain, 0..) |digit, at| {
        if (at > 0 and (plain.len - at) % 3 == 0) {
            out[len] = ',';
            len += 1;
        }
        out[len] = digit;
        len += 1;
    }
    assert(len >= plain.len and len <= plain.len + plain.len / 3);
    try writer.text(out[0..len]);
}

/// Hundredths as a number with two decimals: cents as ISK.
fn writeHundredths(writer: *Writer, value: u64) Error!void {
    assert(writer.context == .text);
    try writeCount(writer, value / 100);
    var buffer: [4]u8 = undefined;
    const decimals = fits.print(&buffer, ".{d:0>2}", .{@as(u7, @intCast(value % 100))});
    assert(decimals.len == 3);
    try writer.text(decimals);
}

pub fn writeIsk(writer: *Writer, cents: u64) Error!void {
    try writeHundredths(writer, cents);
    try writer.text(" ISK");
}

/// Millionths of a m³ as m³ with two decimals, rounded up so a size is never shown as 0.
pub fn writeVolume(writer: *Writer, micro: u64) Error!void {
    assert(writer.context == .text);
    const hundredths = micro / 10_000 + @intFromBool(micro % 10_000 != 0);
    assert(hundredths >= micro / 10_000);
    try writeHundredths(writer, hundredths);
    try writer.text(" m³");
}

/// Seconds as days, hours, minutes and seconds, leaving out what is zero.
pub fn writeTime(writer: *Writer, seconds: u64) Error!void {
    assert(writer.context == .text);
    assert(writer.written().len > 0);
    var buffer: [48]u8 = undefined;
    // Days as a u64, then hours, minutes and seconds, each below 60, with their spaces.
    comptime assert(fits.longest("{d}{c}", struct { u64, u8 }) + 3 * fits.longest(" {d}{c}", struct { u6, u8 }) <= buffer.len);
    var w: std.Io.Writer = .fixed(&buffer);
    const parts = [_]struct { size: u64, unit: u8 }{ .{ .size = 86_400, .unit = 'd' }, .{ .size = 3_600, .unit = 'h' }, .{ .size = 60, .unit = 'm' }, .{ .size = 1, .unit = 's' } };
    var left = seconds;
    for (parts) |part| {
        const count = left / part.size;
        left -= count * part.size;
        if (count == 0) continue;
        w.print("{s}{d}{c}", .{ if (w.end == 0) "" else " ", count, part.unit }) catch unreachable;
    }
    if (w.end == 0) w.writeAll("0s") catch unreachable;
    try writer.text(w.buffered());
}

// ---- The page ----------------------------------------------------------------------------

/// Renders the page; a page that overflows is answered with a short page that says so.
pub fn render(buffer: []u8, ask: *const Ask, view: *const View) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len);
    assert(view.snapshot == null or (view.job != null and view.book != null));
    const written = write(buffer, ask, view) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, ask: *const Ask, view: *const View) Error![]const u8 {
    assert(buffer.len > 0);
    assert(ask.search_len <= book_type.search_size_max);
    var writer: Writer = .init(buffer);
    try writer.raw(page_head);
    try writer.attribute("value", ask.searchSlice());
    try writer.raw(search_end);
    if (view.book) |book| {
        if (ask.product == 0) {
            try writeFound(&writer, book, ask, view);
        } else if (view.snapshot) |snapshot| {
            try writeThing(&writer, book, snapshot, ask, view);
        } else try writer.raw(unknown_thing);
    } else try writer.raw(no_book);
    try writer.raw(body_end);
    return writer.written();
}

fn writeFound(writer: *Writer, book: *const Book, ask: *const Ask, view: *const View) Error!void {
    const job = view.job;
    assert(ask.product == 0);
    assert(job == null or job.?.done);
    assert(book.recipe_count <= book_type.recipes_max);
    if (ask.search_refused) return writer.raw(search_refused);
    const needle = ask.searchSlice();
    if (needle.len == 0) return;
    if (needle.len < book_type.search_size_min) return writer.raw(search_short);
    var found: [book_type.found_max]u32 = undefined;
    const result = book.search(needle, &found);
    if (result.count == 0) return writer.raw(none_found);
    // How many can make each thing, once the person's characters and skills are read.
    const counted = if (job) |read| read.who_count > 0 and read.mine_ticked else false;
    if (job != null and !counted) {
        if (job.?.who_count == 0) try sentence(writer, "You have no characters yet.") else try writer.raw(tick_mine_found);
    }
    try writer.raw(list_start);
    for (found[0..result.count]) |product| {
        try writer.raw(item_start);
        try writer.numberedLink("/build/", product);
        try writeName(writer, book, product);
        try writer.raw(link_end);
        try writeFoundDetail(writer, book, needle, product);
        if (counted) try writeAble(writer, book, product, job.?);
        try writer.raw(item_end);
    }
    try writer.raw(list_end);
    if (counted and job.?.skills_cut) try sentence(writer, "Some skills couldn't be checked: there were too many. A count may be low.");
    if (counted and view.chain_cut) try sentence(writer, "The game's data changed since your skills were read: a count may be low.");
    if (result.more) try writer.raw(more_found);
}

const tick_mine_found = html.markup("<p>Tick My characters on <a href=\"/characters\">Manage characters and features</a> to see how many of your characters can make each.</p>\n");

/// The thing's group, and the blueprint or formula when the search found that name.
fn writeFoundDetail(writer: *Writer, book: *const Book, needle: []const u8, product: u32) Error!void {
    assert(product > 0);
    assert(needle.len >= book_type.search_size_min);
    const recipe = book.recipeOf(product).?;
    if (std.ascii.findIgnoreCase(book.nameOf(product), needle) == null) {
        try writer.text(", from ");
        try writeName(writer, book, recipe.source);
    }
    const item = book.itemOf(product) orelse return;
    const group = book.groupName(item.group_id);
    if (group.len == 0) return;
    try writer.text(" (");
    try writer.text(group);
    try writer.text(")");
}

/// ": 2 of your 5 characters can make it".
fn writeAble(writer: *Writer, book: *const Book, product: u32, job: *const mine.Job) Error!void {
    assert(job.who_count > 0);
    assert(product > 0);
    const recipe = book.recipeOf(product).?;
    const able = who_page.ableCount(book.skillsOf(recipe), job);
    var buffer: [64]u8 = undefined;
    try writer.text(fits.print(&buffer, ": {d} of your {d} characters can make it", .{ able, job.who_count }));
}

fn writeThing(writer: *Writer, book: *const Book, snapshot: *const Snapshot, ask: *const Ask, view: *const View) Error!void {
    const job = view.job.?;
    const recipe = &snapshot.recipe;
    assert(recipe.product == ask.product);
    assert(job.done and job.failure == null);
    try writer.raw(h2_start);
    try writeName(writer, book, recipe.product);
    try writer.raw(h2_end);
    try writeSource(writer, book, snapshot);
    // The form holds the choices and, below, the chain's switches.
    try writeChoices(writer, recipe, ask);
    const made = try writeWorkedOut(writer, book, snapshot, ask, job);
    const planned = if (view.planner) |planner| try chain_page.write(writer, book, ask, job, planner, view.chain_cut) else false;
    try writer.raw(form_end);
    // The tree's buttons name this form from inside the page's.
    if (view.planner != null) try writer.raw(tree_page.list_form);
    // The forms to a shopping list stand outside the page's form.
    const headed = if (made) |found| try writeMakingForms(writer, book, recipe, job, &found) else false;
    if (planned) try chain_page.writeListForms(writer, view.planner.?, headed);
    // The training plan's forms stand outside this one: their fields, above, name them.
    try writer.raw(training_page.goal_forms);
}

/// What the forms to a shopping list take from the worked-out plan: its runs, the
/// material efficiency used, and the best blueprint's runs left when it is a copy (else 0).
const Made = struct { runs: u32, efficiency: u8, left: u32 };

/// Writes what making it takes; null when the amounts don't fit.
fn writeWorkedOut(writer: *Writer, book: *const Book, snapshot: *const Snapshot, ask: *const Ask, job: *const mine.Job) Error!?Made {
    const recipe = &snapshot.recipe;
    assert(recipe.product == ask.product);
    assert(writer.context == .text);
    var plan: Plan = undefined;
    plan_type.compute(book, snapshot, ask, job, &plan) catch {
        try writer.raw(p_start);
        try writer.text("These amounts don't fit in 64 bits: ask for fewer.");
        try writer.raw(p_end);
        return null;
    };
    try writeWhere(writer, book, snapshot, ask, job, &plan);
    try writeEfficiency(writer, snapshot, job, &plan);
    try writeMaterials(writer, book, snapshot, job, &plan);
    try writeFee(writer, recipe, ask, job, &plan);
    const invention = if (plan.runs > 0) try who_page.writeInvention(writer, book, job, plan.runs, plan.cost_all) else 0;
    try who_page.writeWorth(writer, book, snapshot, &plan, invention);
    try who_page.writeTable(writer, snapshot, job);
    try writeHauling(writer, book, snapshot, ask, &plan);
    const copy_left: u32 = if (plan.from == .own and job.best.?.runs > 0) @intCast(job.best.?.runs) else 0;
    assert(plan.efficiency <= cost.efficiency_max);
    return .{ .runs = plan.runs, .efficiency = plan.efficiency, .left = copy_left };
}

const lists_head = html.markup("<h4>To a shopping list</h4>\n");

/// The forms, each of its own, that send this thing's runs and its invention to a list;
/// answers whether it wrote the heading. Written after the page's form.
fn writeMakingForms(writer: *Writer, book: *const Book, recipe: *const book_type.Recipe, job: *const mine.Job, made: *const Made) Error!bool {
    assert(made.efficiency <= cost.efficiency_max);
    assert(writer.context == .text);
    const runs_sent = recipe.activity != .planet and made.runs >= 1 and recipe.product <= shopping.type_id_max;
    const activity = if (made.runs >= 1) job.activityOf(.invented_from) else null;
    if (!runs_sent and activity == null) return false;
    try writer.raw(lists_head);
    if (runs_sent) try writeRunsForm(writer, recipe.product, made);
    if (activity) |found| try writeInventForm(writer, book, job, found, made.runs);
    return true;
}

const runs_start = html.markup("<form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"runs\"><input type=\"hidden\" name=\"product\"");
const runs_me = html.markup("><input type=\"hidden\" name=\"me\"");
const runs_left = html.markup("><input type=\"hidden\" name=\"left\"");
const runs_field = html.markup(std.fmt.comptimePrint("><label>Materials for <input type=\"number\" name=\"runs\" min=\"1\" max=\"{d}\" required", .{lists_page.runs_max}));
const runs_end = html.markup("> runs</label> <button type=\"submit\">Add materials</button></form>\n");

/// The materials for a number of runs at the efficiency used above, the page's runs at
/// first; past a copy's runs left is taken, with a note.
fn writeRunsForm(writer: *Writer, product: u32, made: *const Made) Error!void {
    assert(product >= 1 and product <= shopping.type_id_max);
    assert(made.runs >= 1 and made.efficiency <= cost.efficiency_max);
    var digits: [24]u8 = undefined;
    try writer.raw(runs_start);
    try writer.attribute("value", fits.print(&digits, "{d}", .{product}));
    try writer.raw(runs_me);
    try writer.attribute("value", fits.print(&digits, "{d}", .{made.efficiency}));
    try writer.raw(runs_left);
    try writer.attribute("value", fits.print(&digits, "{d}", .{made.left}));
    try writer.raw(runs_field);
    try writer.attribute("value", fits.print(&digits, "{d}", .{@min(made.runs, lists_page.runs_max)}));
    try writer.raw(runs_end);
}

const invent_start = html.markup("<form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"invent\"><input type=\"hidden\" name=\"things\"");
const invent_ppm = html.markup("><input type=\"hidden\" name=\"ppm\"");
const invent_count = html.markup(std.fmt.comptimePrint("><label>Invention for <input type=\"number\" name=\"count\" min=\"1\" max=\"{d}\" required", .{lists_page.tries_max}));
const invent_by = html.markup("></label> <select name=\"by\"><option value=\"successes\" selected>successes</option><option value=\"tries\">tries</option></select> <label>Decryptor <select name=\"decryptor\"><option value=\"0\" selected>None</option>");
const invent_end = html.markup("</select></label> <button type=\"submit\">Add invention materials</button></form>\n");

/// Each try's things for a number of tries, or for the successes wanted at the chance
/// shown above, the copies the runs need at first; a decryptor adds one a try.
fn writeInventForm(writer: *Writer, book: *const Book, job: *const mine.Job, activity: *const mine.Activity, runs: u32) Error!void {
    assert(activity.kind == .invented_from and runs >= 1);
    assert(writer.context == .text);
    const materials = activity.materialSlice();
    if (materials.len == 0 or materials.len > shopping.adds_max or activity.chance_ppm == 0 or activity.runs == 0) return;
    var wants: [mine.inputs_max]shopping.Want = undefined;
    for (materials, 0..) |material, at| {
        if (material.type_id > shopping.type_id_max or material.quantity == 0 or material.quantity > shopping.quantity_max) return;
        wants[at] = .{ .type_id = material.type_id, .quantity = material.quantity };
    }
    const best = if (job.mine_ticked) who_page.bestChance(activity, job) else null;
    const ppm = if (best) |found| found.ppm else activity.chance_ppm;
    const copies = who_page.inventedFor(book, activity, runs, ppm).copies;
    var things: [lists_page.things_size_max]u8 = undefined;
    var digits: [24]u8 = undefined;
    try writer.raw(invent_start);
    try writer.attribute("value", lists_page.writeThings(wants[0..materials.len], &things));
    try writer.raw(invent_ppm);
    try writer.attribute("value", fits.print(&digits, "{d}", .{ppm}));
    try writer.raw(invent_count);
    try writer.attribute("value", fits.print(&digits, "{d}", .{@min(@max(copies, 1), lists_page.tries_max)}));
    try writer.raw(invent_by);
    for (&by_hand.decryptors) |*decryptor| {
        try writer.raw(option_start);
        try writer.attribute("value", fits.print(&digits, "{d}", .{decryptor.id}));
        try writer.raw(option_plain);
        try writer.text(decryptor.name);
        try writer.raw(option_end);
    }
    try writer.raw(invent_end);
}

fn writeSource(writer: *Writer, book: *const Book, snapshot: *const Snapshot) Error!void {
    const recipe = &snapshot.recipe;
    assert(recipe.per_run >= 1);
    assert(writer.context == .text);
    try writer.raw(p_start);
    if (book.itemOf(recipe.product)) |item| {
        const group = book.groupName(item.group_id);
        if (group.len > 0) {
            try writer.text(group);
            try writer.text(". ");
        }
    }
    switch (recipe.activity) {
        .manufacturing, .reaction => {
            try writer.text(if (recipe.activity == .manufacturing) "Made from " else "Reacted from ");
            try writeName(writer, book, recipe.source);
        },
        .planet => try writer.text("Made on a planet"),
    }
    try writer.text(": ");
    try writeCount(writer, recipe.per_run);
    try writer.text(" a run, each run ");
    try writeTime(writer, recipe.time);
    try writer.text(" before skills.");
    try writer.raw(p_end);
}

const choices_quantity = html.markup("<p><label>How many <input type=\"number\" name=\"n\" min=\"1\" max=\"1000000\"");
const choices_efficiency = html.markup("></label>\n<label>Material efficiency, empty for your own best blueprint <input type=\"number\" name=\"me\" min=\"0\" max=\"10\"");
const choices_where = html.markup("></label></p>\n<p><label>Where <select name=\"at\">");
const option_start = html.markup("<option");
const option_selected = html.markup(" selected>");
const option_plain = html.markup(">");
const option_end = html.markup("</option>");
const choices_rigs = html.markup("</select></label>\n<label>Rigs' material saving, % <input type=\"text\" name=\"rig\" inputmode=\"decimal\" maxlength=\"5\"");
const choices_tax = html.markup("></label>\n<label>Tax at a structure, % <input type=\"text\" name=\"tax\" inputmode=\"decimal\" maxlength=\"5\"");
const choices_system = html.markup("></label>\n<label>Solar system <input type=\"text\" name=\"sys\" maxlength=\"64\"");
const choices_cargo = html.markup("></label>\n<label>Cargo hold, m³ <input type=\"number\" name=\"cargo\" min=\"0\" max=\"100000000\"");
const choices_end = html.markup("></label></p>\n<p><button type=\"submit\">Work it out</button></p>\n");
const form_end = html.markup("</form>\n");

fn writeChoices(writer: *Writer, recipe: *const book_type.Recipe, ask: *const Ask) Error!void {
    assert(recipe.product == ask.product);
    assert(writer.context == .text);
    var buffer: [16]u8 = undefined;
    try writer.numberedForm("/build/", recipe.product);
    try writer.raw(choices_quantity);
    try writer.attribute("value", fits.print(&buffer, "{d}", .{ask.quantity}));
    try writer.raw(choices_efficiency);
    try writer.attribute("value", if (ask.efficiency) |typed| fits.print(&buffer, "{d}", .{typed}) else "");
    try writer.raw(choices_where);
    for (std.enums.values(by_hand.Structure)) |structure| {
        try writer.raw(option_start);
        try writer.attribute("value", @tagName(structure));
        if (structure == ask.structure) try writer.raw(option_selected) else try writer.raw(option_plain);
        try writer.text(structure.label());
        try writer.raw(option_end);
    }
    try writer.raw(choices_rigs);
    try writer.attribute("value", percentText(&buffer, ask.rigs_bp));
    try writer.raw(choices_tax);
    try writer.attribute("value", percentText(&buffer, ask.tax_bp));
    try writer.raw(choices_system);
    try writer.attribute("value", ask.systemSlice());
    try writer.raw(choices_cargo);
    try writer.attribute("value", if (ask.cargo_m3 > 0) fits.print(&buffer, "{d}", .{ask.cargo_m3}) else "");
    try writer.raw(choices_end);
}

/// Basis points as a percent with two decimals, as the address takes it back.
pub fn percentText(buffer: *[16]u8, bp: u32) []const u8 {
    assert(bp <= by_hand.whole_bp);
    comptime assert(by_hand.whole_bp / 100 <= std.math.maxInt(u7));
    return fits.print(buffer, "{d}.{d:0>2}", .{ @as(u7, @intCast(bp / 100)), @as(u7, @intCast(bp % 100)) });
}

fn writeWhere(writer: *Writer, book: *const Book, snapshot: *const Snapshot, ask: *const Ask, job: *const mine.Job, plan: *const Plan) Error!void {
    const activity = snapshot.recipe.activity;
    assert(writer.context == .text);
    assert(ask.tax_bp <= by_hand.tax_max_bp);
    const group = if (book.itemOf(snapshot.recipe.product)) |item| book.groupName(item.group_id) else "";
    const needs = by_hand.needsOf(activity, group);
    if (needs != .any) try sentence(writer, needs.sentence());
    if (activity == .planet) return sentence(writer, "A planet schematic has no efficiency, structure or fee.");
    if (!plan.structure_fits) {
        try writer.raw(p_start);
        try writer.text(ask.structure.label());
        try writer.text(" can't hold this job, so the amounts below have no structure or rig saving.");
        try writer.raw(p_end);
    }
    if (plan.structure_fits and ask.structure == .npc_station and ask.rigs_bp > 0) {
        try sentence(writer, "An NPC station has no rigs, so their saving is left out.");
    }
    if (ask.system_refused) try sentence(writer, "A solar system's name is at most 64 bytes of text.");
    if (ask.system_len == 0) return;
    const system = job.system orelse return sentence(writer, "No solar system has that name.");
    try writer.raw(p_start);
    try writer.text(system.nameSlice());
    var buffer: [24]u8 = undefined;
    const tenths: u8 = @intCast(@abs(system.security));
    try writer.text(if (system.security < 0)
        fits.print(&buffer, ": security -{d}.{d}.", .{ tenths / 10, tenths % 10 })
    else
        fits.print(&buffer, ": security {d}.{d}.", .{ tenths / 10, tenths % 10 }));
    const limit: ?i32 = switch (needs) {
        .reactor => by_hand.reaction_security_max,
        .capital_shipyard, .supercapital_shipyard => by_hand.capital_security_max,
        .any => null,
    };
    if (limit) |max| {
        if (@as(i32, system.security) * 10 > max) try writer.text(" That is too high a security for this job.");
    }
    try writer.raw(p_end);
}

pub fn sentence(writer: *Writer, text: []const u8) Error!void {
    assert(text.len > 0);
    assert(writer.context == .text);
    try writer.raw(p_start);
    try writer.text(text);
    try writer.raw(p_end);
}

fn writeEfficiency(writer: *Writer, snapshot: *const Snapshot, job: *const mine.Job, plan: *const Plan) Error!void {
    assert(plan.efficiency <= cost.efficiency_max);
    assert(writer.context == .text);
    if (plan.from == .not_applicable) return;
    var buffer: [48]u8 = undefined;
    try writer.raw(p_start);
    try writer.text(fits.print(&buffer, "Material efficiency {d}: ", .{plan.efficiency}));
    switch (plan.from) {
        .typed => try writer.text("as typed."),
        .none_owned => try writer.text(if (job.inventory_ticked) "you own no blueprint for it." else "tick Inventory to use your own blueprints."),
        .own => {
            const best = job.best.?;
            try writer.text("your best blueprint, ");
            const who = job.characterAt(best.character_id).?;
            try writer.text(job.who[who].nameSlice());
            if (best.runs < 0) {
                try writer.text("'s original.");
            } else {
                try writer.text(fits.print(&buffer, "'s copy with {d} runs left.", .{best.runs}));
            }
        },
        .not_applicable => unreachable,
    }
    try writer.raw(p_end);
    assert(snapshot.recipe.activity == .manufacturing);
}

const table_start = html.markup("<table>\n<thead><tr><th>Material</th><th>Needed</th><th>Held</th><th>Missing</th><th>Average price</th><th>Cost of what is missing</th></tr></thead>\n<tbody>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</tbody>\n</table>\n");
const tick_inventory = html.markup("<p>Tick Inventory on <a href=\"/characters\">Manage characters and features</a> to see what your characters hold.</p>\n");

fn writeMaterials(writer: *Writer, book: *const Book, snapshot: *const Snapshot, job: *const mine.Job, plan: *const Plan) Error!void {
    assert(plan.count == snapshot.recipe.inputs_len);
    assert(writer.context == .text);
    try writer.raw(h3_start);
    try writer.text("Materials");
    try writer.raw(h3_end);
    var runs: [48]u8 = undefined;
    try sentence(writer, fits.print(&runs, "{d} runs make {d}.", .{ plan.runs, plan.made }));
    if (!job.inventory_ticked) try writer.raw(tick_inventory);
    try writer.raw(table_start);
    for (plan.lines[0..plan.count]) |*line| {
        try writer.raw(row_start);
        try writeName(writer, book, line.type_id);
        try writer.raw(cell);
        try writeCount(writer, line.needed);
        try writer.raw(cell);
        if (job.inventory_ticked) try writeCount(writer, line.held) else try writer.text("-");
        try writer.raw(cell);
        try writeCount(writer, line.missing());
        try writer.raw(cell);
        const price = if (book.itemOf(line.type_id)) |item| item.average_cents else null;
        if (price) |cents| {
            try writeIsk(writer, cents);
            try writer.raw(cell);
            // compute checked every product and sum.
            try writeIsk(writer, line.missing() * cents);
        } else {
            try writer.text("no price");
            try writer.raw(cell);
        }
        try writer.raw(row_end);
    }
    try writer.raw(table_end);
    try writeCosts(writer, plan);
}

fn writeCosts(writer: *Writer, plan: *const Plan) Error!void {
    assert(plan.cost_missing <= plan.cost_all);
    assert(writer.context == .text);
    const at_least = if (plan.unpriced) "at least " else "";
    try writer.raw(p_start);
    try writer.text("At EVE's average prices, what is missing costs ");
    try writer.text(at_least);
    try writeIsk(writer, plan.cost_missing);
    try writer.text(", and all of it ");
    try writer.text(at_least);
    try writeIsk(writer, plan.cost_all);
    try writer.text(if (plan.unpriced) ". A material without a price is left out." else ".");
    try writer.raw(p_end);
}

fn writeFee(writer: *Writer, recipe: *const book_type.Recipe, ask: *const Ask, job: *const mine.Job, plan: *const Plan) Error!void {
    assert(writer.context == .text);
    assert(ask.tax_bp <= by_hand.tax_max_bp);
    if (recipe.activity == .planet) return;
    try writer.raw(p_start);
    try writer.text("The job's fee: ");
    if (plan.fee_unpriced) try writer.text("at least ");
    try writeIsk(writer, plan.fee);
    var buffer: [16]u8 = undefined;
    try writer.text(", with a tax of ");
    try writer.text(percentText(&buffer, ask.taxBp()));
    try writer.text("% and the SCC surcharge of 4%.");
    if (!plan.index_known) {
        try writer.text(if (job.system == null) " Without a solar system the cost index part is left out." else " That system has no cost index for this job, so that part is left out.");
    }
    try writer.raw(p_end);
}

fn writeHauling(writer: *Writer, book: *const Book, snapshot: *const Snapshot, ask: *const Ask, plan: *const Plan) Error!void {
    assert(plan.volume_missing <= plan.volume_all);
    assert(writer.context == .text);
    try writer.raw(h3_start);
    try writer.text("Hauling, by packaged size");
    try writer.raw(h3_end);
    const volumes = [_]struct { label: []const u8, micro: u64 }{
        .{ .label = "What is missing: ", .micro = plan.volume_missing },
        .{ .label = "All the materials: ", .micro = plan.volume_all },
        .{ .label = "What is made: ", .micro = plan.volume_product },
    };
    var buffer: [48]u8 = undefined;
    for (volumes) |volume| {
        try writer.raw(p_start);
        try writer.text(volume.label);
        try writeVolume(writer, volume.micro);
        if (ask.cargo_m3 > 0) {
            try writer.text(fits.print(&buffer, ", {d} trips.", .{cost.trips(volume.micro, ask.cargo_m3)}));
        } else try writer.text(".");
        try writer.raw(p_end);
    }
    try writeOdd(writer, book, snapshot, ask);
}

/// Names each item without a known size, and each one larger than the hold.
fn writeOdd(writer: *Writer, book: *const Book, snapshot: *const Snapshot, ask: *const Ask) Error!void {
    assert(snapshot.recipe.inputs_len <= plan_type.inputs_max);
    assert(writer.context == .text);
    const hold: u64 = @as(u64, ask.cargo_m3) * 1_000_000;
    for (0..@as(u32, snapshot.recipe.inputs_len) + 1) |at| {
        const type_id = if (at < snapshot.recipe.inputs_len) snapshot.inputs[at].type_id else snapshot.recipe.product;
        const volume = if (book.itemOf(type_id)) |item| item.volume_micro else null;
        const unsized = volume == null;
        const too_big = !unsized and hold > 0 and volume.? > hold;
        if (!unsized and !too_big) continue;
        try writer.raw(p_start);
        try writeName(writer, book, type_id);
        try writer.text(if (unsized) ": its size isn't known, so it is left out." else ": one is larger than the hold.");
        try writer.raw(p_end);
    }
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    book: Book = .{},
    snapshot: Snapshot = undefined,
    ask: Ask = .{},
    mine_ask: mine.Ask = .{},
    job: mine.Job = undefined,
    buffer: [64 * 1024]u8 = undefined,

    fn setUp(fixture: *Fixture, target: []const u8) !void {
        assert(target.len > 0);
        assert(std.mem.startsWith(u8, target, address.path));
        fixture.book.clear();
        fixture.book.stamp = 1;
        _ = try fixture.book.addRecipe(&book_type.rifter_row);
        _ = try fixture.book.addRecipe(&book_type.reaction_row);
        const items = [_]book_type.Item{
            book_type.testItem(34, 18, "Tritanium", 10_000, 500, 450),
            book_type.testItem(35, 18, "Pyerite", 10_000, 1_000, 900),
            book_type.testItem(36, 18, "Mexallon", 10_000, null, 5_000),
            book_type.testItem(37, 18, "Isogen", null, 2_000, null),
            book_type.testItem(587, 25, "Rifter <b>", 2_500_000_000, 50_000_000, 40_000_000),
            book_type.testItem(691, 105, "Rifter Blueprint", 10_000, null, null),
        };
        for (&items) |*item| try fixture.book.addItem(item);
        try fixture.book.addGroup(25, "Frigate");
        address.parse(target, &fixture.ask);
        fixture.mine_ask = .{};
        if (fixture.book.recipeOf(fixture.ask.product)) |recipe| {
            fixture.snapshot.take(&fixture.book, recipe);
            fixture.snapshot.askOf(&fixture.ask, &fixture.mine_ask);
        }
        fixture.job.init(1, &fixture.mine_ask);
        fixture.job.done = true;
        fixture.job.who_count = 2;
        fixture.job.who[0] = .{ .id = 90000001, .name = undefined, .name_len = 7, .shown = true };
        @memcpy(fixture.job.who[0].name[0..7], "Ann Bee");
        fixture.job.who[1] = .{ .id = 90000002, .name = undefined, .name_len = 7, .shown = true };
        @memcpy(fixture.job.who[1].name[0..7], "Cat Dee");
    }

    fn page(fixture: *Fixture, with_recipe: bool) []const u8 {
        const view: View = .{ .book = &fixture.book, .snapshot = if (with_recipe) &fixture.snapshot else null, .job = &fixture.job };
        return render(&fixture.buffer, &fixture.ask, &view);
    }
};

const static = struct {
    var fixture: Fixture = .{};
    var planner: planner_type.Planner = .{};
};

fn has(page: []const u8, text: []const u8) bool {
    return std.mem.find(u8, page, text) != null;
}

test "build page: the Rifter with what is held, whose blueprint, and who can build it" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/587?cargo=1000&sys=Jita");
    fixture.job.inventory_ticked = true;
    fixture.job.mine_ticked = true;
    fixture.job.best = .{ .character_id = 90000002, .runs = 4, .efficiency = 10 };
    fixture.job.held[0] = 30_000;
    fixture.job.levels[0][0] = 0;
    fixture.job.levels[1][0] = 1;
    fixture.mine_ask.names = true;
    fixture.job.names[0] = .{ .bytes = undefined, .len = 17 };
    @memcpy(fixture.job.names[0].bytes[0..17], "Spaceship Command");
    const page = fixture.page(true);
    try testing.expect(has(page, "<h2>Rifter &lt;b&gt;</h2>"));
    try testing.expect(has(page, "Frigate. Made from Rifter Blueprint: 1 a run, each run 1h 40m before skills."));
    try testing.expect(has(page, "<form method=\"get\" action=\"/build/587\">"));
    try testing.expect(has(page, "Material efficiency 10: your best blueprint, Cat Dee&#39;s copy with 4 runs left."));
    try testing.expect(has(page, "<tr><td>Tritanium</td><td>28,800</td><td>30,000</td><td>0</td><td>5.00 ISK</td><td>0.00 ISK</td></tr>"));
    try testing.expect(has(page, "<td>Mexallon</td><td>2,250</td><td>0</td><td>2,250</td><td>no price</td><td></td></tr>"));
    try testing.expect(has(page, "what is missing costs at least "));
    try testing.expect(has(page, "No solar system has that name."));
    try testing.expect(has(page, "<tr><td>Cat Dee</td><td>yes</td></tr>"));
    try testing.expect(has(page, "<tr><td>Ann Bee</td><td>Spaceship Command 0 of 1</td></tr>"));
    try testing.expect(std.mem.find(u8, page, "Cat Dee</td>").? < std.mem.find(u8, page, "Ann Bee</td>").?);
    // The training plan's buttons stand inside the page's form and belong to their own.
    try testing.expect(has(page, " form=\"plan-thing\">") and has(page, "<form id=\"plan-thing\""));
    try testing.expect(!html.layout.formsNest(page));
    // The runs go to a list at the best blueprint's efficiency, its copy's runs left beside.
    try testing.expect(std.mem.find(u8, page, "<h4>To a shopping list</h4>").? > std.mem.find(u8, page, "</form>").?);
    try testing.expect(has(page, "value=\"runs\"><input type=\"hidden\" name=\"product\" value=\"587\"><input type=\"hidden\" name=\"me\" value=\"10\"><input type=\"hidden\" name=\"left\" value=\"4\"><label>Materials for <input type=\"number\" name=\"runs\" min=\"1\" max=\"1000000\" required value=\"1\"> runs</label> <button type=\"submit\">Add materials</button></form>"));
    try testing.expect(!has(page, "value=\"invent\""));
    // A price is missing (Mexallon), so the worth gives no number.
    try testing.expect(has(page, "What it is worth isn&#39;t worked out: a price is missing."));
    try testing.expect(has(page, "What is made: 2,500.00 m³, 3 trips."));
    try testing.expect(has(page, "Isogen: its size isn&#39;t known"));
    try testing.expect(has(page, "Rifter &lt;b&gt;: one is larger than the hold."));
    try testing.expect(!has(page, "Tick Inventory"));
    // With the chain worked out, its shopping list goes to a list from forms after the page's.
    const chained_view: View = .{ .book = &fixture.book, .snapshot = &fixture.snapshot, .job = &fixture.job, .planner = &static.planner };
    const chained = render(&fixture.buffer, &fixture.ask, &chained_view);
    const page_form = std.mem.find(u8, chained, "<form method=\"get\" action=\"/build/587\">").?;
    const page_form_end = std.mem.findPos(u8, chained, page_form, "</form>").?;
    try testing.expect(std.mem.find(u8, chained, "Work it out").? < page_form_end);
    try testing.expect(std.mem.find(u8, chained, "<h4>To a shopping list</h4>").? > page_form_end);
    try testing.expect(has(chained, "Add everything to a list</button>"));
    try testing.expect(!html.layout.formsNest(chained));
    // One heading above the runs' form and the chain's.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, chained, "<h4>To a shopping list</h4>"));
    try testing.expect(std.mem.find(u8, chained, "value=\"runs\">").? < std.mem.find(u8, chained, "Add everything to a list").?);
}

test "build page: without ticks it says what to tick and shows the rest" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/16679?at=npc_station&n=3001");
    const page = fixture.page(true);
    try testing.expect(has(page, "A reaction needs an Athanor or Tatara with a reactor"));
    try testing.expect(has(page, "NPC station can&#39;t hold this job"));
    try testing.expect(has(page, "Tick Inventory on"));
    try testing.expect(has(page, "Tick My characters on"));
    try testing.expect(has(page, "2 runs make 6000."));
    try testing.expect(has(page, "Without a solar system the cost index part is left out."));
    try testing.expect(!has(page, "Material efficiency 0"));
    // A reaction's runs go to a list too, with no efficiency.
    try testing.expect(has(page, "name=\"product\" value=\"16679\"><input type=\"hidden\" name=\"me\" value=\"0\"><input type=\"hidden\" name=\"left\" value=\"0\"><label>Materials for <input type=\"number\" name=\"runs\" min=\"1\" max=\"1000000\" required value=\"2\">"));
    try testing.expect(!html.layout.formsNest(page));
}

test "build page: an invention's tries go to a list from a form of its own, with a decryptor" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/587?n=25");
    const datacores = [_]book_type.Input{ .{ .type_id = 20172, .quantity = 2 }, .{ .type_id = 20424, .quantity = 3 } };
    const activity = &fixture.job.activities[fixture.job.activity_count];
    activity.* = .{ .kind = .invented_from, .source = 681, .chance_ppm = 300_000, .runs = 10, .materials = undefined, .materials_len = 2, .skills = undefined, .skills_len = 0 };
    @memcpy(activity.materials[0..2], &datacores);
    fixture.job.activity_count += 1;
    var page = fixture.page(true);
    // Without the characters' skills, the base chance; 25 runs need 3 copies of 10.
    try testing.expect(has(page, "value=\"invent\"><input type=\"hidden\" name=\"things\" value=\"20172-2.20424-3.\"><input type=\"hidden\" name=\"ppm\" value=\"300000\"><label>Invention for <input type=\"number\" name=\"count\" min=\"1\" max=\"100000\" required value=\"3\"></label>"));
    try testing.expect(has(page, "<option value=\"0\" selected>None</option><option value=\"34201\">Accelerant Decryptor</option>"));
    try testing.expect(has(page, "<option value=\"34206\">Symmetry Decryptor</option></select></label> <button type=\"submit\">Add invention materials</button></form>"));
    try testing.expect(has(page, "name=\"runs\" min=\"1\" max=\"1000000\" required value=\"25\">"));
    try testing.expect(!html.layout.formsNest(page));
    try testing.expect(std.mem.find(u8, page, "value=\"invent\"").? > std.mem.find(u8, page, "</form>").?);
    // A datacore past what a list holds leaves the form out, never the page.
    fixture.job.activities[fixture.job.activity_count - 1].materials[1].type_id = shopping.type_id_max + 1;
    page = fixture.page(true);
    try testing.expect(!has(page, "value=\"invent\""));
    try testing.expect(has(page, "value=\"runs\""));
}

test "build page: a search lists things by name, and refuses what is too short" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build?q=rif");
    var page = fixture.page(false);
    try testing.expect(has(page, "<li><a href=\"/build/587\">Rifter &lt;b&gt;</a> (Frigate)</li>"));
    try testing.expect(has(page, "value=\"rif\""));
    try fixture.setUp("/build?q=r");
    page = fixture.page(false);
    try testing.expect(has(page, "Type at least two letters"));
    try fixture.setUp("/build?q=zzz");
    page = fixture.page(false);
    try testing.expect(has(page, "Nothing that can be built has that in its name."));
    const view: View = .{ .book = null, .snapshot = null, .job = null };
    page = render(&fixture.buffer, &fixture.ask, &view);
    try testing.expect(has(page, "isn't loaded yet"));
}

test "build page: a search finds a blueprint by its name and says how many can make each" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build?q=blueprint");
    var page = fixture.page(false);
    try testing.expect(has(page, "<li><a href=\"/build/587\">Rifter &lt;b&gt;</a>, from Rifter Blueprint (Frigate)</li>"));
    try testing.expect(has(page, "Tick My characters on"));
    fixture.mine_ask.addSkill(3380);
    fixture.job.init(1, &fixture.mine_ask);
    fixture.job.done = true;
    fixture.job.who_count = 2;
    fixture.job.mine_ticked = true;
    fixture.job.levels[0][0] = 1;
    fixture.job.levels[1][0] = 0;
    page = fixture.page(false);
    try testing.expect(has(page, "(Frigate): 1 of your 2 characters can make it</li>"));
    try testing.expect(!has(page, "Tick My characters on"));
    fixture.job.levels[1][0] = 5;
    try testing.expect(has(fixture.page(false), ": 2 of your 2 characters can make it"));
}

test "build page: a page that doesn't fit says so" {
    const fixture = &static.fixture;
    fixture.* = .{};
    try fixture.setUp("/build/587");
    const view: View = .{ .book = &fixture.book, .snapshot = &fixture.snapshot, .job = &fixture.job };
    const page = render(fixture.buffer[0..1024], &fixture.ask, &view);
    try testing.expect(has(page, "more to show than it can hold"));
}

test "build page: numbers have commas, cents two decimals, sizes round up" {
    var buffer: [256]u8 = undefined;
    var writer: Writer = .init(&buffer);
    try writeCount(&writer, 1_234_567);
    try writer.text(" ");
    try writeIsk(&writer, 100_005);
    try writer.text(" ");
    try writeVolume(&writer, 1);
    try writer.text(" ");
    try writeTime(&writer, 90_061);
    try testing.expectEqualStrings("1,234,567 1,000.05 ISK 0.01 m³ 1d 1h 1m 1s", writer.written());
}

test "build page: a whole percent and its least" {
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("100.00", percentText(&buffer, by_hand.whole_bp));
    try testing.expectEqualStrings("0.01", percentText(&buffer, 1));
}
