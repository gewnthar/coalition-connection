//! The planet planners' page (roadmap core 76), for anyone signed in, worked out from the
//! book and the chain's planner alone: nothing is stored and nothing on it is about a
//! person, so a plan can be bookmarked or sent to someone (planets_address.zig).
//!
//!   The chain: the pilot finds a thing made on planets by name and says how many a day.
//!   For each part, its tier, what it takes an hour to feed the next step (for the thing
//!   itself, what it makes), its factories and how busy they are, and its m³ an hour; then
//!   the raw materials an hour, each with the kinds of planet that have it.
//!
//!   The other way round: the pilot ticks the kinds of planet they have and sees every
//!   thing those can make between them, tier by tier, with its average price, what one
//!   factory makes of it an hour, and the kinds that can make it alone; then, for each kind
//!   not ticked, what it would add.

const std = @import("std");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const by_hand = @import("../industry/by_hand.zig");
const book_type = @import("../industry/book.zig");
const planets = @import("../industry/planets.zig");
const planner_type = @import("../industry/planner.zig");
const address = @import("planets_address.zig");
const build_page = @import("build_page.zig");

const Book = book_type.Book;
const Writer = html.Writer;
const Error = html.render.Error;
const Ask = address.Ask;
const Planner = planner_type.Planner;
const PlanetType = by_hand.PlanetType;

pub const View = struct {
    /// The book; null before the first fill.
    book: ?*const Book,
    /// Works out the chain; used only within one render.
    planner: ?*Planner,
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
    \\<title>Planets - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Planets</h1>
    \\<form method="get" action="/planets/plan">
    \\<h2>What a chain takes</h2>
    \\<p><label>Find a thing made on planets <input type="search" name="q" maxlength="64"
);
const daily_start = html.markup("></label>\n<label>How many a day <input type=\"number\" name=\"n\" min=\"1\" max=\"1000000\" required");
const daily_end = html.markup("></label> <button type=\"submit\">Work it out</button></p>\n");
const hidden_product = html.markup("<input type=\"hidden\" name=\"p\"");
const hidden_end = html.markup(">\n");
const kinds_head = html.markup("<h2>What your planets can make</h2>\n<p>");
const box_start = html.markup("<label><input type=\"checkbox\" name=\"have\"");
const box_checked = html.markup(" checked");
const box_end = html.markup("> ");
const label_end = html.markup("</label>\n");
const kinds_end = html.markup("<button type=\"submit\">Show what they make</button></p>\n");
const form_end = html.markup("</form>\n");
const body_end = html.markup("</body>\n</html>\n");
const too_long = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Planets - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Planets</h1>
    \\<p>This page has more to show than it can hold.</p>
    \\</body>
    \\</html>
    \\
);
const no_book = html.markup("<p>The game's data isn't loaded yet. Look again in a few minutes.</p>\n");
const search_refused = html.markup("<p>A search is 2 to 64 bytes of text. Nothing was searched.</p>\n");
const search_short = html.markup("<p>Type at least two letters of the name.</p>\n");
const none_found = html.markup("<p>Nothing made on planets has that in its name.</p>\n");
const not_planet = html.markup("<p>Nothing in the game's data makes that on planets.</p>\n");
const tick_some = html.markup("<p>Tick the kinds of planet you have.</p>\n");
const list_start = html.markup("<ul>\n");
const item_start = html.markup("<li>");
const item_end = html.markup("</li>\n");
const list_end = html.markup("</ul>\n");
const link_end = html.markup("</a>");
const p_start = html.markup("<p>");
const p_end = html.markup("</p>\n");
const h3_start = html.markup("<h3>");
const h3_end = html.markup("</h3>\n");
const chain_start = html.markup("<table>\n<thead><tr><th>Part</th><th>Tier</th><th>Made in</th><th>An hour, to feed the next step</th><th>Factories</th><th>Busy</th><th>m³ an hour</th></tr></thead>\n<tbody>\n");
const raws_start = html.markup("<table>\n<thead><tr><th>Raw material</th><th>An hour</th><th>m³ an hour</th><th>Planets that have it</th></tr></thead>\n<tbody>\n");
const made_start = html.markup("<table>\n<thead><tr><th>Tier</th><th>Thing</th><th>Average price</th><th>One factory, an hour</th><th>Made alone on</th></tr></thead>\n<tbody>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</tbody>\n</table>\n");

// ---- The page ----------------------------------------------------------------------------

/// Renders the page; a page that overflows is answered with a short page that says so.
pub fn render(buffer: []u8, ask: *const Ask, view: *const View) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len);
    assert(view.book == null or view.planner != null);
    const written = write(buffer, ask, view) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, ask: *const Ask, view: *const View) Error![]const u8 {
    assert(buffer.len > 0);
    assert(ask.daily >= 1 and ask.daily <= planets.daily_max);
    var writer: Writer = .init(buffer);
    var digits: [16]u8 = undefined;
    try writer.raw(page_head);
    try writer.attribute("value", ask.searchSlice());
    try writer.raw(daily_start);
    try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{ask.daily}) catch unreachable);
    try writer.raw(daily_end);
    if (ask.product != 0) {
        try writer.raw(hidden_product);
        try writer.attribute("value", std.fmt.bufPrint(&digits, "{d}", .{ask.product}) catch unreachable);
        try writer.raw(hidden_end);
    }
    if (view.book) |book| {
        // A thing's chain and what the kinds make are worked out against the same survey.
        var survey: planets.Survey = .{};
        const surveyed = if (survey.fill(book)) |_| true else |_| false;
        try writeFound(&writer, book, &survey, ask);
        if (ask.product != 0) try writeChain(&writer, book, if (surveyed) &survey else null, ask, view.planner.?);
        try writeKinds(&writer, ask);
        if (surveyed) try writeMade(&writer, book, &survey, ask) else try writeRefused(&writer, book, &survey);
    } else {
        try writer.raw(no_book);
        try writeKinds(&writer, ask);
    }
    try writer.raw(form_end);
    try writer.raw(body_end);
    return writer.written();
}

/// A link to the page for `product` with the ask's choices, its name as the text.
fn writeLink(writer: *Writer, book: *const Book, ask: *const Ask, product: u32, kinds: u8) Error!void {
    assert(product > 0);
    assert(writer.context == .text);
    var buffer: [address.address_size_max]u8 = undefined;
    try writer.queryLink(address.path, address.write(&buffer, ask, product, kinds));
    try build_page.writeName(writer, book, product);
    try writer.raw(link_end);
}

/// The things made on planets whose name holds the search, those starting with it first.
fn writeFound(writer: *Writer, book: *const Book, survey: *const planets.Survey, ask: *const Ask) Error!void {
    assert(survey.count <= planets.products_max);
    assert(writer.context == .text);
    if (ask.search_refused) return writer.raw(search_refused);
    const needle = ask.searchSlice();
    if (needle.len == 0) return;
    if (needle.len < book_type.search_size_min) return writer.raw(search_short);
    var count: u32 = 0;
    for ([2]bool{ true, false }) |starting| {
        for (survey.slice()) |*product| {
            const at = std.ascii.findIgnoreCase(book.nameOf(product.type_id), needle) orelse continue;
            if ((at == 0) != starting) continue;
            if (count == 0) try writer.raw(list_start);
            count += 1;
            try writer.raw(item_start);
            try writeLink(writer, book, ask, product.type_id, ask.planets);
            try writer.raw(item_end);
        }
    }
    if (count == 0) try writer.raw(none_found) else try writer.raw(list_end);
}

fn writeKinds(writer: *Writer, ask: *const Ask) Error!void {
    assert(writer.context == .text);
    assert(by_hand.planet_types_count == 8);
    try writer.raw(kinds_head);
    for (std.enums.values(PlanetType)) |planet| {
        try writer.raw(box_start);
        try writer.attribute("value", @tagName(planet));
        if (ask.planets & planets.bitOf(planet) != 0) try writer.raw(box_checked);
        try writer.raw(box_end);
        try writer.text(planet.label());
        try writer.raw(label_end);
    }
    try writer.raw(kinds_end);
}

fn writeRefused(writer: *Writer, book: *const Book, survey: *const planets.Survey) Error!void {
    assert(survey.refused_at > 0);
    assert(writer.context == .text);
    try writer.raw(p_start);
    try writer.text("What planets make can't be worked out: the game's data has too many things made on planets, or a chain that loops, at ");
    try build_page.writeName(writer, book, survey.refused_at);
    try writer.text(".");
    try writer.raw(p_end);
}

// ---- The chain ---------------------------------------------------------------------------

/// The chain of the ask's thing; `survey` is null when it was refused, and the kinds that
/// make the thing alone are left out.
fn writeChain(writer: *Writer, book: *const Book, survey: ?*const planets.Survey, ask: *const Ask, planner: *Planner) Error!void {
    assert(ask.product > 0);
    assert(writer.context == .text);
    const recipe = book.recipeOf(ask.product) orelse return writer.raw(not_planet);
    if (recipe.activity != .planet) return writer.raw(not_planet);
    try writer.raw(h3_start);
    try build_page.writeCount(writer, ask.daily);
    try writer.text(" ");
    try build_page.writeName(writer, book, ask.product);
    try writer.text(" a day");
    try writer.raw(h3_end);
    const chain_ask = planets.chainAsk(ask.product, ask.daily);
    planner.plan(book, &chain_ask) catch |err| return writeChainRefused(writer, book, err, planner.refused_at);
    // Every line is worked out once before any is written, so none is cut short.
    for (planner.parts[0..planner.count]) |*part| {
        _ = planets.lineOf(book, &chain_ask, part) catch |err| return writeChainRefused(writer, book, err, part.type_id);
    }
    try writer.raw(p_start);
    try writer.text("A week's worth, everything made and nothing held: factories are rounded up, and Busy says how much of the week they run.");
    if (if (survey) |surveyed| surveyed.of(ask.product) else null) |product| {
        try writer.text(" Made alone on: ");
        try writeKindsOf(writer, product.alone());
        try writer.text(".");
    }
    try writer.raw(p_end);
    try writeParts(writer, book, ask, &chain_ask, planner);
    try writeRaws(writer, book, ask, &chain_ask, planner);
}

fn writeChainRefused(writer: *Writer, book: *const Book, err: planner_type.Error, at: u32) Error!void {
    assert(at > 0);
    assert(writer.context == .text);
    try writer.raw(p_start);
    try writer.text(switch (err) {
        error.ItemsTooMany, error.StepsTooMany => "The chain is too large to work out, at ",
        error.AmountTooLarge => "An amount doesn't fit in 64 bits, at ",
        error.ProductUnknown => "Nothing in the game's data makes it, at ",
    });
    try build_page.writeName(writer, book, at);
    try writer.text(". Ask for fewer.");
    try writer.raw(p_end);
}

/// The made parts, the thing itself first and then from the top tier down.
fn writeParts(writer: *Writer, book: *const Book, ask: *const Ask, chain_ask: *const planner_type.Ask, planner: *const Planner) Error!void {
    assert(planner.order_count == planner.count);
    assert(planner.steps >= 1);
    try writer.raw(chain_start);
    var step: u8 = planner.steps;
    while (step >= 1) : (step -= 1) {
        for (planner.partsInOrder()) |index| {
            const part = &planner.parts[index];
            if (part.how != .made or part.step != step) continue;
            const line = lineOf(book, chain_ask, part);
            try writer.raw(row_start);
            try writeLink(writer, book, ask, part.type_id, ask.planets);
            try writer.raw(cell);
            try build_page.writeCount(writer, part.step);
            try writer.raw(cell);
            try writer.text(planets.Facility.of(@min(part.step, planets.tiers_max)).label());
            try writer.raw(cell);
            try writeHundredths(writer, line.hour_hundredths);
            try writer.raw(cell);
            try build_page.writeCount(writer, line.factories);
            try writer.raw(cell);
            try writeHundredths(writer, line.busy_bp);
            try writer.text("%");
            try writer.raw(cell);
            try writeVolume(writer, line.volume_micro);
            try writer.raw(row_end);
        }
    }
    try writer.raw(table_end);
}

fn writeRaws(writer: *Writer, book: *const Book, ask: *const Ask, chain_ask: *const planner_type.Ask, planner: *const Planner) Error!void {
    assert(planner.order_count == planner.count);
    assert(ask.product > 0);
    try writer.raw(raws_start);
    for (planner.partsInOrder(), 0..) |index, at| {
        assert(at < planner_type.parts_max);
        const part = &planner.parts[index];
        if (part.how != .bought) continue;
        const line = lineOf(book, chain_ask, part);
        try writer.raw(row_start);
        try build_page.writeName(writer, book, part.type_id);
        try writer.raw(cell);
        try writeHundredths(writer, line.hour_hundredths);
        try writer.raw(cell);
        try writeVolume(writer, line.volume_micro);
        try writer.raw(cell);
        const kinds = planets.planetsOfRaw(book, part.type_id);
        if (kinds == 0) try writer.text("No kind of planet") else try writeKindsOf(writer, kinds);
        try writer.raw(row_end);
    }
    try writer.raw(table_end);
}

/// A line `writeChain` already worked out once, so it fits.
fn lineOf(book: *const Book, chain_ask: *const planner_type.Ask, part: *const planner_type.Part) planets.Line {
    assert(part.type_id > 0);
    assert(chain_ask.quantity >= 7);
    return planets.lineOf(book, chain_ask, part) catch unreachable;
}

// ---- What the kinds make -----------------------------------------------------------------

fn writeMade(writer: *Writer, book: *const Book, survey: *const planets.Survey, ask: *const Ask) Error!void {
    assert(survey.count <= planets.products_max);
    assert(writer.context == .text);
    if (ask.planets == 0) return writer.raw(tick_some);
    var count: u32 = 0;
    var tier: u8 = 1;
    while (tier <= planets.tiers_max) : (tier += 1) {
        for (survey.slice()) |*product| {
            if (product.tier != tier or !product.madeBy(ask.planets)) continue;
            if (count == 0) try writer.raw(made_start);
            count += 1;
            try writeMadeRow(writer, book, ask, product);
        }
    }
    if (count == 0) {
        try writer.raw(p_start);
        try writer.text("Those kinds of planet make nothing between them.");
        try writer.raw(p_end);
    } else try writer.raw(table_end);
    try writeAdded(writer, book, survey, ask);
}

fn writeMadeRow(writer: *Writer, book: *const Book, ask: *const Ask, product: *const planets.Product) Error!void {
    assert(product.madeBy(ask.planets));
    assert(writer.context == .text);
    const average = if (book.itemOf(product.type_id)) |item| item.average_cents else null;
    try writer.raw(row_start);
    try build_page.writeCount(writer, product.tier);
    try writer.raw(cell);
    try writeLink(writer, book, ask, product.type_id, ask.planets);
    try writer.raw(cell);
    if (average) |cents| try build_page.writeIsk(writer, cents) else try writer.text("-");
    try writer.raw(cell);
    const value = if (average) |cents| planets.valuePerHour(book.recipeOf(product.type_id).?, cents) else null;
    if (value) |cents| try build_page.writeIsk(writer, cents) else try writer.text("-");
    try writer.raw(cell);
    const alone = product.alone();
    if (alone == 0) try writer.text("None alone") else try writeKindsOf(writer, alone);
    try writer.raw(row_end);
}

/// For each kind not ticked, what it would add to what the ticked kinds make.
fn writeAdded(writer: *Writer, book: *const Book, survey: *const planets.Survey, ask: *const Ask) Error!void {
    assert(ask.planets != 0);
    assert(survey.count <= planets.products_max);
    if (ask.planets == planets.planets_all) return;
    try writer.raw(h3_start);
    try writer.text("What another kind would add");
    try writer.raw(h3_end);
    try writer.raw(list_start);
    for (std.enums.values(PlanetType)) |planet| {
        const bit = planets.bitOf(planet);
        if (ask.planets & bit != 0) continue;
        try writer.raw(item_start);
        try writer.text(planet.label());
        try writer.text(": ");
        var count: u32 = 0;
        for (survey.slice()) |*product| {
            if (!product.madeBy(ask.planets | bit) or product.madeBy(ask.planets)) continue;
            if (count > 0) try writer.text(", ");
            count += 1;
            try writeLink(writer, book, ask, product.type_id, ask.planets | bit);
        }
        if (count == 0) try writer.text("nothing more");
        try writer.raw(item_end);
    }
    try writer.raw(list_end);
}

// ---- Numbers -----------------------------------------------------------------------------

/// The kinds of `kinds`, by name, with commas.
fn writeKindsOf(writer: *Writer, kinds: u8) Error!void {
    assert(kinds != 0);
    assert(writer.context == .text);
    var count: u32 = 0;
    for (std.enums.values(PlanetType)) |planet| {
        if (kinds & planets.bitOf(planet) == 0) continue;
        if (count > 0) try writer.text(", ");
        count += 1;
        try writer.text(planet.label());
    }
}

/// Hundredths with two decimals; basis points as a percent.
fn writeHundredths(writer: *Writer, value: u64) Error!void {
    assert(writer.context == .text);
    try build_page.writeCount(writer, value / 100);
    var buffer: [3]u8 = undefined;
    const decimals = std.fmt.bufPrint(&buffer, ".{d:0>2}", .{value % 100}) catch unreachable;
    assert(decimals.len == buffer.len);
    try writer.text(decimals);
}

fn writeVolume(writer: *Writer, micro: ?u64) Error!void {
    assert(writer.context == .text);
    if (micro) |value| try build_page.writeVolume(writer, value) else try writer.text("Size unknown");
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

const static = struct {
    var book: Book = .{};
    var planner: Planner = .{};
    var buffer: [@import("../constants.zig").login_characters_page_size_max]u8 = undefined;
};

fn renderTarget(target: []const u8) ![]const u8 {
    var ask: Ask = .{};
    address.parse(target, &ask);
    const view: View = .{ .book = &static.book, .planner = &static.planner };
    const written = render(&static.buffer, &ask, &view);
    try testing.expect(std.mem.endsWith(u8, written, "</html>\n"));
    return written;
}

fn has(page: []const u8, text: []const u8) bool {
    return std.mem.find(u8, page, text) != null;
}

test "planets page: 72 Robotics a day, from the top tier down, and the raw materials" {
    try planets.testBook(&static.book, &planets.robotics_chain);
    const page = try renderTarget("/planets/plan?p=9848&n=72&have=plasma");
    try testing.expect(has(page, "<h3>72 Robotics a day</h3>"));
    try testing.expect(has(page, "Made alone on: Plasma."));
    try testing.expect(has(page, "<tr><td><a href=\"/planets/plan?p=9848&amp;n=72&amp;have=plasma\">Robotics</a></td><td>3</td><td>Advanced Industry Facility</td><td>3.00</td><td>1</td><td>100.00%</td><td>18.00 m³</td></tr>"));
    try testing.expect(has(page, "Mechanical Parts</a></td><td>2</td><td>Advanced Industry Facility</td><td>10.00</td><td>2</td>"));
    try testing.expect(has(page, "Reactive Metals</a></td><td>1</td><td>Basic Industry Facility</td>"));
    try testing.expect(has(page, "<tr><td>Base Metals</td><td>12,000.00</td><td>120.00 m³</td><td>Barren, Gas, Lava, Plasma, Storm</td></tr>"));
    // The thing itself comes before its parts.
    try testing.expect(std.mem.find(u8, page, ">Robotics</a></td><td>3").? < std.mem.find(u8, page, ">Mechanical Parts</a></td><td>2").?);
    try testing.expect(has(page, "<input type=\"checkbox\" name=\"have\" value=\"plasma\" checked> Plasma</label>"));
    try testing.expect(has(page, "<input type=\"hidden\" name=\"p\" value=\"9848\">"));
}

test "planets page: what Plasma makes, and what Barren would add" {
    try planets.testBook(&static.book, &planets.robotics_chain);
    const page = try renderTarget("/planets/plan?have=plasma");
    try testing.expect(has(page, "<tr><td>3</td><td><a href=\"/planets/plan?p=9848&amp;n=1&amp;have=plasma\">Robotics</a></td><td>9,848.00 ISK</td><td>29,544.00 ISK</td><td>Plasma</td></tr>"));
    try testing.expect(!has(page, "<td>4</td><td><a"));
    try testing.expect(has(page, "<li>Barren: <a href=\"/planets/plan?p=9900&amp;n=1&amp;have=barren&amp;have=plasma\">Test Node</a></li>"));
    try testing.expect(has(page, "<li>Ice: nothing more</li>"));
    // Tier 1 comes before tier 3.
    try testing.expect(std.mem.find(u8, page, "<tr><td>1</td>").? < std.mem.find(u8, page, "<tr><td>3</td>").?);
}

test "planets page: every kind ticked lists everything and adds nothing; none asks for some" {
    try planets.testBook(&static.book, &planets.robotics_chain);
    const every = try renderTarget("/planets/plan?have=barren&have=gas&have=ice&have=lava&have=oceanic&have=plasma&have=storm&have=temperate");
    try testing.expect(has(every, "<tr><td>4</td><td><a href=\"/planets/plan?p=9900&amp;n=1&amp;have=barren"));
    try testing.expect(has(every, "None alone"));
    try testing.expect(!has(every, "What another kind would add"));
    const none = try renderTarget("/planets/plan");
    try testing.expect(has(none, "Tick the kinds of planet you have."));
    const oceanic = try renderTarget("/planets/plan?have=oceanic");
    try testing.expect(has(oceanic, "Those kinds of planet make nothing between them."));
}

test "planets page: a search lists things made on planets, and a thing made otherwise is named" {
    try planets.testBook(&static.book, &planets.robotics_chain);
    const found = try renderTarget("/planets/plan?q=metals&n=5");
    try testing.expect(has(found, "<li><a href=\"/planets/plan?p=2398&amp;n=5\">Reactive Metals</a></li>"));
    try testing.expect(!has(found, ">Base Metals</a>"));
    try testing.expect(has(try renderTarget("/planets/plan?q=zz"), "Nothing made on planets has that in its name."));
    try testing.expect(has(try renderTarget("/planets/plan?q=z"), "Type at least two letters of the name."));
    try testing.expect(has(try renderTarget("/planets/plan?q=%FF"), "A search is 2 to 64 bytes of text."));
    try testing.expect(has(try renderTarget("/planets/plan?p=2267"), "Nothing in the game's data makes that on planets."));
    var ask: Ask = .{};
    const alone = render(&static.buffer, &ask, &.{ .book = null, .planner = null });
    try testing.expect(has(alone, "The game's data isn't loaded yet."));
    try testing.expect(has(alone, "name=\"have\" value=\"temperate\">"));
}

test "planets page: a survey that loops is named, and the chain is still shown" {
    try planets.testBook(&static.book, &.{
        .{ .id = 1, .name = "Base Metals" },
        .{ .id = 2, .name = "Reactive Metals", .per_run = 20, .time = 1800, .inputs = "1:3000" },
        .{ .id = 3, .name = "Loop A", .per_run = 1, .time = 60, .inputs = "4:1" },
        .{ .id = 4, .name = "Loop B", .per_run = 1, .time = 60, .inputs = "3:1" },
    });
    const page = try renderTarget("/planets/plan?p=2&have=gas");
    try testing.expect(has(page, "or a chain that loops, at Loop A."));
    try testing.expect(has(page, "<h3>1 Reactive Metals a day</h3>"));
    try testing.expect(!has(page, "Made alone on"));
    try testing.expect(has(page, "<tr><td>Base Metals</td><td>17.86</td>"));
}

test "planets page: the largest page, every thing a planet makes listed, fits and is timed" {
    const book = &static.book;
    book.clear();
    // 15 raw materials, then the most things made on planets, each from one of them.
    var raws: [by_hand.planet_raw_names.len]u32 = undefined;
    for (by_hand.planet_raw_names, 0..) |name, at| {
        raws[at] = @intCast(at + 1);
        try book.addItem(&book_type.testItem(raws[at], 1334, name, 10_000, 100, null));
    }
    var text: [32]u8 = undefined;
    var type_id: u32 = 100;
    while (type_id < 100 + planets.products_max) : (type_id += 1) {
        try book.addItem(&book_type.testItem(type_id, 1334, "A thing made on planets, long named", 380_000, 123_456_789, null));
        const inputs = try std.fmt.bufPrint(&text, "{d}:3000", .{raws[type_id % raws.len]});
        _ = try book.addRecipe(&.{ .product = type_id, .source = type_id + 100_000, .activity = .planet, .per_run = 20, .time = 1800, .inputs = inputs, .skills = "" });
    }
    const started = monotonicNs();
    const one = try renderTarget("/planets/plan?q=thing&p=355&n=1000000&have=barren");
    const took = monotonicNs() - started;
    try testing.expect(has(one, "<h3>1,000,000 A thing made on planets, long named a day</h3>"));
    try testing.expect(has(one, "<li>Temperate: <a"));
    // Some 90 KB: every thing listed by the search and again by the kinds that add it.
    try testing.expect(one.len > 80_000);
    // Well under a second even in Debug; the real server builds ReleaseSafe.
    try testing.expect(took < std.time.ns_per_s);
    const every = try renderTarget("/planets/plan?have=barren&have=gas&have=ice&have=lava&have=oceanic&have=plasma&have=storm&have=temperate");
    try testing.expect(!has(every, "more to show than it can hold"));
}

fn monotonicNs() u64 {
    var time: std.os.linux.timespec = undefined;
    const rc = std.os.linux.clock_gettime(.MONOTONIC, &time);
    assert(std.os.linux.errno(rc) == .SUCCESS);
    assert(time.sec >= 0 and time.nsec >= 0);
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}
