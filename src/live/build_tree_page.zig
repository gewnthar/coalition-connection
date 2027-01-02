//! The build tree on a thing's Build page (roadmap core 95): the whole chain with every
//! part made, as a tree that opens step by step with details and summary and no script,
//! beside the list by steps. Each place says how many, what making that many costs and
//! what buying it costs at EVE's average price, which is cheaper and by how much, the
//! time, and the m³ to haul either way (src/industry/tree.zig works them out).
//!
//!   The tree stands inside the page's form, so its buttons to a shopping list or to a
//!   stockpile name the empty forms written after the page's own, `list_form`, with form=.
//!
//! Limits: `places_max` places and `tree_bytes_max` bytes; past either the tree stops,
//! says so, and the list by steps below still has every part.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const book_type = @import("../industry/book.zig");
const cost = @import("../industry/cost.zig");
const planner_type = @import("../industry/planner.zig");
const tree = @import("../industry/tree.zig");
const page = @import("build_page.zig");
const lists_page = @import("lists_page.zig");
const shopping = @import("../users/shopping.zig");

const Book = book_type.Book;
const Writer = html.Writer;
const Error = html.render.Error;
const Planner = planner_type.Planner;
const Event = tree.Event;

/// Most places the tree shows. Reason: the largest chain, 512 items, is a few hundred.
pub const places_max: u32 = 2048;
/// Most bytes the tree takes of the page.
pub const tree_bytes_max: u32 = 320 * 1024;
/// Most one place writes: its name escaped, its words and numbers, and three buttons.
const place_bytes_max: u32 = 4 * 1024 + 3 * lists_page.send_size_max;
/// Levels open when the page loads: the product and its parts.
const open_levels: u8 = 2;

comptime {
    assert(place_bytes_max < tree_bytes_max);
    assert(tree_bytes_max + 192 * 1024 <= lists_page.page_size_max);
}

const tree_head = html.markup("<h4>As a tree</h4>\n<p>Each part with what making it costs, its materials each the cheaper way, and what buying it costs. These are EVE&#39;s average prices, so a small difference means little: below 5 percent it reads about the same.</p>\n<ul class=\"tree\">\n");
const tree_end = html.markup("</ul>\n");
const open_start = html.markup("<li><details");
const open_attribute = html.markup(" open");
const summary_start = html.markup("><summary>");
const summary_end = html.markup("</summary>\n<p>");
const details_end = html.markup("</p>\n<ul>\n");
const close_start = html.markup("</ul>\n");
const close_end = html.markup("</details></li>\n");
const leaf_start = html.markup("<li>");
const leaf_end = html.markup("</li>\n");
const p_start = html.markup("<p>");
const p_end = html.markup("</p>\n");
const list_button_start = html.markup(" <button type=\"submit\" form=\"tree-list\" name=\"things\"");
const pile_button_start = html.markup(" <button type=\"submit\" form=\"tree-pile\" name=\"things\"");
const button_middle = html.markup(">");
const button_end = html.markup("</button>");

/// The empty forms the tree's buttons name, a shopping list's and a stockpile's, written
/// after the page's own form.
pub const list_form = html.markup("<form id=\"tree-list\" method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"pick\"></form>\n" ++
    "<form id=\"tree-pile\" method=\"post\" action=\"/stockpiles/do\"><input type=\"hidden\" name=\"do\" value=\"pick\"></form>\n");

/// Works out the chain with every part made into `planner` and `values`, and writes its
/// tree; false, with the reason, when it can't be worked out.
pub fn write(writer: *Writer, book: *const Book, chain_ask: *const planner_type.Ask, planner: *Planner, values: *tree.Values) Error!bool {
    assert(chain_ask.product > 0);
    assert(writer.context == .text);
    var all = chain_ask.*;
    all.mode = .make_all;
    all.switched = &.{};
    all.held = &.{};
    all.use_held = false;
    planner.plan(book, &all) catch {
        try page.sentence(writer, "The tree can't be shown: with every part made, the chain is past the page's limits.");
        return false;
    };
    tree.valuesOf(values, planner, book) catch {
        try page.sentence(writer, "The tree can't be shown: its costs are too large to add up.");
        return false;
    };
    try writeTree(writer, book, planner, values);
    assert(values.count == planner.count);
    return true;
}

fn writeTree(writer: *Writer, book: *const Book, planner: *const Planner, values: *const tree.Values) Error!void {
    assert(values.count == planner.count);
    assert(planner.parts[0].need >= 1);
    try writer.raw(tree_head);
    const start = writer.len;
    var walk: tree.Walk = .init(planner, 0, planner.parts[0].need, .all);
    var places: u32 = 0;
    var cut = false;
    // Each place gives at most two events.
    for (0..2 * places_max + 1) |_| {
        if (places == places_max or writer.len - start + place_bytes_max > tree_bytes_max) {
            cut = true;
            break;
        }
        const next = walk.next(planner, book, values) catch {
            cut = true;
            break;
        };
        const event = next orelse break;
        switch (event.kind) {
            .open => try writeOpen(writer, book, planner, values, &event),
            .leaf => try writeLeaf(writer, book, planner, &event),
            .close => try writeClose(writer, book, planner, values, &event),
        }
        if (event.kind != .close) places += 1;
    } else unreachable;
    // What is still open is closed.
    for (0..walk.depth) |_| {
        try writer.raw(close_start);
        try writer.raw(close_end);
    }
    try writer.raw(tree_end);
    if (cut) try page.sentence(writer, "The tree stops here: the whole of it is too large for one page. The list by steps below has every part.");
}

/// A made part's place: its summary, then its details and buttons; its parts follow.
fn writeOpen(writer: *Writer, book: *const Book, planner: *const Planner, values: *const tree.Values, event: *const Event) Error!void {
    assert(event.kind == .open);
    assert(planner.parts[event.part].how == .made);
    var too_large = false;
    const costs = tree.costsOf(values, planner, event.part, event.amount) catch costs: {
        too_large = true;
        break :costs tree.Costs{ .make = null, .buy = null };
    };
    try writer.raw(open_start);
    if (event.depth < open_levels) try writer.raw(open_attribute);
    try writer.raw(summary_start);
    try writeAmount(writer, book, planner, event);
    try writer.text(": ");
    if (too_large) try writer.text("a cost too large to show, so not compared") else try writeVerdict(writer, &costs);
    try writer.raw(summary_end);
    try writeMake(writer, book, planner, event, costs.make, too_large);
    try writeBuy(writer, book, planner, event);
    try writePartButton(writer, planner, event);
    try writeMaterialsButton(writer, book, planner, event);
    try writer.raw(details_end);
}

/// A bought part's place, whole on one line.
fn writeLeaf(writer: *Writer, book: *const Book, planner: *const Planner, event: *const Event) Error!void {
    assert(event.kind == .leaf);
    assert(event.amount >= 1 and event.part < planner.count);
    const part = &planner.parts[event.part];
    try writer.raw(leaf_start);
    try writeAmount(writer, book, planner, event);
    try writer.text(": ");
    try writer.text(switch (part.why) {
        .loop => "bought, as making it would close a loop. ",
        .product => "the product taking itself, bought. ",
        .raw, .chosen => "bought: nothing makes it. ",
    });
    try writeBuy(writer, book, planner, event);
    try writePartButton(writer, planner, event);
    try writer.raw(leaf_end);
}

/// After a made part's parts: everything to buy below it, then the end of its place.
fn writeClose(writer: *Writer, book: *const Book, planner: *const Planner, values: *const tree.Values, event: *const Event) Error!void {
    assert(event.kind == .close);
    assert(planner.parts[event.part].how == .made);
    try writer.raw(close_start);
    var amounts: [tree.parts_max]u64 = @splat(0);
    const whole = tree.boughtBelow(planner, book, values, event.part, event.amount, places_max, &amounts) catch false;
    if (whole) {
        var wants: [tree.parts_max]shopping.Want = undefined;
        var count: u32 = 0;
        for (planner.partsInOrder()) |index| {
            if (amounts[index] == 0) continue;
            wants[count] = .{ .type_id = planner.parts[index].type_id, .quantity = amounts[index] };
            count += 1;
        }
        assert(count <= planner.count);
        try writer.raw(p_start);
        try writeButton(writer, .list, "Add everything to buy below it to a list", wants[0..count]);
        try writer.raw(p_end);
    }
    try writer.raw(close_end);
}

/// "Name ×amount", and the part's total when this place holds only its share.
fn writeAmount(writer: *Writer, book: *const Book, planner: *const Planner, event: *const Event) Error!void {
    assert(event.amount >= 1);
    assert(event.part < planner.count);
    const part = &planner.parts[event.part];
    try page.writeName(writer, book, part.type_id);
    try writer.text(" ×");
    try page.writeCount(writer, event.amount);
    if (event.amount == part.need or event.depth == 0) return;
    try writer.text(" (");
    try page.writeCount(writer, part.need);
    try writer.text(" in all)");
}

fn writeVerdict(writer: *Writer, costs: *const tree.Costs) Error!void {
    assert(writer.context == .text);
    const verdict = tree.verdictOf(costs.make, costs.buy);
    assert(verdict.percent <= 100);
    if (verdict.cheaper == .unknown) return writer.text(if (costs.buy == null and costs.make == null)
        "no price either way"
    else if (costs.buy == null)
        "no average price, so not compared"
    else
        "making cost not known, so not compared");
    if (verdict.about_same) return writer.text("about the same either way");
    var buffer: [48]u8 = undefined;
    try writer.text(if (verdict.cheaper == .make) "make it, " else "buy it, ");
    try writer.text(fits.print(&buffer, "{d}% cheaper, saving ", .{verdict.percent}));
    try page.writeIsk(writer, verdict.difference);
}

fn writeMake(writer: *Writer, book: *const Book, planner: *const Planner, event: *const Event, make: ?u64, too_large: bool) Error!void {
    assert(event.kind == .open);
    assert(writer.context == .text);
    const part = &planner.parts[event.part];
    const recipe = part.recipe(book).?;
    try writer.text("Make: ");
    if (make) |cents| try page.writeIsk(writer, cents) else try writer.text(if (too_large) "too large to show" else "cost not known, as a material or the fee has no price");
    const runs = event.amount / recipe.per_run + @intFromBool(event.amount % recipe.per_run != 0);
    try writer.text("; ");
    try page.writeTime(writer, std.math.mul(u64, runs, recipe.time) catch std.math.maxInt(u64));
    try writer.text(" at the blueprint's base time, before skills and time efficiency; to haul its materials ");
    var unsized = false;
    var micro: ?u64 = 0;
    for (book.inputsOf(recipe)) |input| {
        const each = if (book.itemOf(input.type_id)) |item| item.volume_micro else null;
        const size = each orelse {
            unsized = true;
            continue;
        };
        const total = cost.materialAmount(part.runs, input.quantity, part.savings) catch null;
        const amount = if (total) |whole| tree.proportion(whole, event.amount, part.need) catch null else null;
        const volume = if (amount) |known| volumeOf(known, size) else null;
        micro = if (micro != null and volume != null) std.math.add(u64, micro.?, volume.?) catch null else null;
    }
    if (micro) |known| try page.writeVolume(writer, known) else try writer.text("too much to show");
    try writer.text(if (unsized) ", an item without a known size left out. " else ". ");
}

/// `amount` items of `size_micro` each, in millionths of a cubic metre; null past 64 bits.
fn volumeOf(amount: u64, size_micro: u64) ?u64 {
    const volume = std.math.mul(u64, amount, size_micro) catch return null;
    assert(amount == 0 or volume / amount == size_micro);
    assert(volume >= amount or size_micro == 0);
    return volume;
}

fn writeBuy(writer: *Writer, book: *const Book, planner: *const Planner, event: *const Event) Error!void {
    assert(event.kind != .close);
    assert(writer.context == .text);
    const item = book.itemOf(planner.parts[event.part].type_id);
    try writer.text("Buy: ");
    if (if (item) |known| known.average_cents else null) |each| {
        const cents = std.math.mul(u64, each, event.amount) catch null;
        if (cents) |known| try page.writeIsk(writer, known) else try writer.text("too much to show");
    } else try writer.text("no average price");
    try writer.text("; to haul ");
    const size = if (item) |known| known.volume_micro else null;
    if (size) |each| {
        const volume = volumeOf(event.amount, each);
        if (volume) |micro| try page.writeVolume(writer, micro) else try writer.text("too much to show");
    } else try writer.text("size not known");
    try writer.text(".");
}

fn writePartButton(writer: *Writer, planner: *const Planner, event: *const Event) Error!void {
    assert(event.kind != .close);
    assert(event.part < planner.count);
    const want = [1]shopping.Want{.{ .type_id = planner.parts[event.part].type_id, .quantity = event.amount }};
    try writeButton(writer, .list, "Add it to a list", &want);
    try writeButton(writer, .pile, "Add it to a stockpile", &want);
}

fn writeMaterialsButton(writer: *Writer, book: *const Book, planner: *const Planner, event: *const Event) Error!void {
    assert(event.kind == .open);
    assert(writer.context == .text);
    const part = &planner.parts[event.part];
    const inputs = book.inputsOf(part.recipe(book).?);
    var wants: [book_type.recipe_inputs_max]shopping.Want = undefined;
    var count: u32 = 0;
    for (inputs) |input| {
        const total = cost.materialAmount(part.runs, input.quantity, part.savings) catch return;
        if (total == 0) continue;
        const amount = tree.proportion(total, event.amount, part.need) catch return;
        wants[count] = .{ .type_id = input.type_id, .quantity = amount };
        count += 1;
    }
    assert(count <= inputs.len);
    try writeButton(writer, .list, "Add its materials to a list", wants[0..count]);
}

/// A button to a shopping list or a stockpile, which take the same things; when one
/// couldn't take what it sends, words that say so.
fn writeButton(writer: *Writer, comptime to: enum { list, pile }, comptime label: []const u8, wants: []const shopping.Want) Error!void {
    assert(label.len > 0);
    assert(writer.context == .text);
    if (wants.len == 0) return;
    const too_much = " " ++ label ++ (if (to == .list) ": too many or too much for one list." else ": too many or too much for one stockpile.");
    if (!listTakes(wants)) return writer.text(too_much);
    var buffer: [lists_page.things_size_max]u8 = undefined;
    const things = lists_page.writeThings(wants, &buffer);
    if (things.len > lists_page.send_size_max) return writer.text(too_much);
    try writer.raw(if (to == .list) list_button_start else pile_button_start);
    try writer.attribute("value", things);
    try writer.raw(button_middle);
    try writer.raw(html.markup(label));
    try writer.raw(button_end);
}

fn listTakes(wants: []const shopping.Want) bool {
    assert(wants.len > 0);
    assert(shopping.adds_max >= 1);
    if (wants.len > shopping.adds_max) return false;
    for (wants) |want| {
        if (want.quantity == 0 or want.quantity > shopping.quantity_max) return false;
        if (want.type_id == 0 or want.type_id > shopping.type_id_max) return false;
    }
    return true;
}

const testing = std.testing;

const static = struct {
    var book: Book = .{};
    var planner: Planner = .{};
    var values: tree.Values = .{};
    var buffer: [lists_page.page_size_max]u8 = undefined;
};

fn addRecipe(product: u32, per_run: u32, inputs: []const u8) !void {
    assert(product > 0 and per_run >= 1);
    assert(inputs.len > 0);
    _ = try static.book.addRecipe(&.{ .product = product, .source = product + 100_000, .activity = .manufacturing, .per_run = per_run, .time = 60, .inputs = inputs, .skills = "" });
}

fn render(product: u32, quantity: u32) ![]const u8 {
    assert(product > 0 and quantity >= 1);
    var writer: Writer = .init(&static.buffer);
    try writer.raw(html.markup("<form method=\"get\" action=\"/build\">"));
    const ask: planner_type.Ask = .{ .product = product, .quantity = quantity, .mode = .buy_all, .switched = &.{9}, .use_held = true };
    try testing.expect(try write(&writer, &static.book, &ask, &static.planner, &static.values));
    try writer.raw(html.markup("</form>\n"));
    try writer.raw(list_form);
    return writer.written();
}

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, text, needle) != null;
}

test "build tree page: each place says make or buy, its share and total, and its buttons name the list form" {
    static.book.clear();
    // 1 takes 1 of 2 and 3 of 3; 2 takes 2 of 3; 3 takes 5 of 9, 10 a run; 4 has no price.
    try addRecipe(1, 1, "2:1,3:3,4:1");
    try addRecipe(2, 1, "3:2");
    try addRecipe(3, 10, "9:5");
    try addRecipe(4, 1, "9:1");
    const items = [_]book_type.Item{
        book_type.testItem(1, 18, "Ship", 1_000_000, 1_000_000, 0),
        book_type.testItem(2, 18, "Part <b>", 1_000_000, 10_000, 0),
        book_type.testItem(3, 18, "Plate", 1_000_000, 5_100, 0),
        book_type.testItem(4, 18, "Odd", null, null, 0),
        book_type.testItem(9, 18, "Ore", 10_000, 1_000, 0),
    };
    for (&items) |*item| try static.book.addItem(item);
    const text = try render(1, 2);
    try testing.expect(!html.layout.formsNest(text));
    try testing.expectEqual(std.mem.count(u8, text, "<details"), std.mem.count(u8, text, "</details>"));
    // The product and its parts open; part 3 under part 2 is a level lower and closed.
    try testing.expect(has(text, "<li><details open><summary>Ship ×2: make it, "));
    try testing.expect(has(text, "<li><details><summary>Plate ×4 (10 in all): "));
    try testing.expect(has(text, "<li><details open><summary>Plate ×6 (10 in all): "));
    try testing.expect(has(text, "Part &lt;b&gt; ×2: make it, 90% cheaper, saving 180.00 ISK"));
    // The plates' run takes 5 ore: 6 of its 10 take 3, and ore's total is 7.
    try testing.expect(has(text, "<li>Ore ×3 (7 in all): bought: nothing makes it. Buy: 30.00 ISK"));
    try testing.expect(has(text, "Odd ×2: no average price, so not compared"));
    try testing.expect(has(text, "Buy: no average price; to haul size not known."));
    try testing.expect(has(text, "form=\"tree-list\" name=\"things\" value=\"3-6.\">Add it to a list</button>"));
    try testing.expect(has(text, "value=\"9-3.\">Add its materials to a list</button>"));
    // A part also goes to a stockpile, through a form of its own after the page's.
    try testing.expect(has(text, "value=\"3-6.\">Add it to a list</button> <button type=\"submit\" form=\"tree-pile\" name=\"things\" value=\"3-6.\">Add it to a stockpile</button>"));
    try testing.expect(has(text, "</form>\n<form id=\"tree-list\" method=\"post\" action=\"/lists/do\">"));
    try testing.expect(has(text, "<form id=\"tree-pile\" method=\"post\" action=\"/stockpiles/do\"><input type=\"hidden\" name=\"do\" value=\"pick\"></form>"));
    // Below the product every part is made its way, so only ore is bought.
    try testing.expect(has(text, "value=\"9-7.\">Add everything to buy below it to a list</button></p>\n</details></li>\n</ul>\n</form>"));
    try testing.expect(has(text, "below 5 percent it reads about the same"));
    try testing.expect(!has(text, "The tree stops here"));
}

test "build tree page: a tree past its share of the page stops, says so, and closes what is open" {
    static.book.clear();
    // Each level takes both parts of the level below: 2^n places at level n.
    var inputs: [32]u8 = undefined;
    var level: u32 = 0;
    while (level < 12) : (level += 1) {
        const first = 2 * level + 1;
        const below = 2 * level + 3;
        const text = try std.fmt.bufPrint(&inputs, "{d}:1,{d}:1", .{ below, below + 1 });
        try addRecipe(first, 1, text);
        try addRecipe(first + 1, 1, text);
    }
    var type_id: u32 = 1;
    while (type_id <= 26) : (type_id += 1) try static.book.addItem(&book_type.testItem(type_id, 18, "Thing", 1_000_000, 100, 0));
    const text = try render(1, 1);
    try testing.expect(has(text, "The tree stops here"));
    try testing.expectEqual(std.mem.count(u8, text, "<details"), std.mem.count(u8, text, "</details>"));
    try testing.expect(!html.layout.formsNest(text));
    const tree_at = std.mem.find(u8, text, "<h4>As a tree</h4>").?;
    const tree_to = std.mem.find(u8, text, "The tree stops here").?;
    try testing.expect(tree_to - tree_at <= tree_bytes_max);
}

test "build tree page: a volume past 64 bits says it is too much, never a wrong number" {
    static.book.clear();
    try addRecipe(1, 1, "9:1");
    const huge: u64 = std.math.maxInt(u64) / 2;
    try static.book.addItem(&book_type.testItem(1, 18, "Ship", 1_000_000, 100, 0));
    try static.book.addItem(&book_type.testItem(9, 18, "Ore", huge, 100, 0));
    const text = try render(1, 3);
    try testing.expect(has(text, "Ore ×3: bought: nothing makes it. Buy: 3.00 ISK; to haul too much to show."));
    try testing.expect(has(text, "to haul its materials too much to show. "));
    try testing.expect(!has(text, "18,446,744"));
}

test "build tree page: a chain past the limits says why there is no tree" {
    static.book.clear();
    try addRecipe(1, 1, "1:1");
    var writer: Writer = .init(&static.buffer);
    const ask: planner_type.Ask = .{ .product = 1, .quantity = 1 };
    try testing.expect(try write(&writer, &static.book, &ask, &static.planner, &static.values));
    try testing.expect(has(writer.written(), "the product taking itself, bought."));
    const unknown: planner_type.Ask = .{ .product = 7, .quantity = 1 };
    writer = .init(&static.buffer);
    try testing.expect(!try write(&writer, &static.book, &unknown, &static.planner, &static.values));
    try testing.expect(has(writer.written(), "The tree can&#39;t be shown"));
}
