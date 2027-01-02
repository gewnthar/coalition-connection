//! The blueprint library (roadmap core 91): every blueprint and reaction formula a pilot's
//! characters own, grouped by what it makes, from the inventory page's own job
//! (src/users/inventory.zig) asked for blueprints sorted by product.
//!
//!   `/blueprints` takes a GET form: a search by name (`q`, as the inventory's), a filter
//!   (all blueprints, originals, copies, or originals with research left to do), one
//!   character or all, and the first row (`start`). Each product heads its group and links
//!   to its Build page; each row says original or copy, both efficiencies, runs left, how
//!   many, the character and the place, and whether it may be in a job now (it isn't among
//!   the items). Above: a line that counts originals, copies and originals not fully
//!   researched (ME 10, TE 20) among the rows the search matches, and the reads' notes as
//!   on the inventory page. Below: which rows these are, and the previous and next pages.
//!
//!   Everything from EVE or the pilot is escaped as any other text.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const inv = @import("../users/inventory.zig");
const inventory_page = @import("inventory_page.zig");
const build_address = @import("build_address.zig");
const mine_page = @import("my_characters_page.zig");
const lists_page = @import("lists_page.zig");

const Job = inv.Job;
const Ask = inv.Ask;
const Row = inv.Row;
const View = inventory_page.View;

pub const path = "/blueprints";
/// Bytes kept free after the rows for the rest of the page.
const tail_reserve: u32 = 8 * 1024;

const page_head = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Blueprints - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Blueprints</h1>
    \\<form method="get" action="/blueprints">
    \\<p><label>Search by name <input type="search" name="q" maxlength="100"
);
const too_long = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Blueprints - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Blueprints</h1>
    \\<p>This page has more to show than it can hold.</p>
    \\</body>
    \\</html>
    \\
);
const search_end = html.markup("></label>\n<label>Show <select name=\"filter\">");
const filter_end = html.markup("</select></label>\n<label>Character <select name=\"character\"><option value=\"0\">All</option>");
const form_end = html.markup("</select></label>\n<button type=\"submit\">Search</button></p>\n</form>\n");
const refused_note = html.markup("<p>A search is at most 100 bytes of text and 5 words. Nothing was searched.</p>\n");
const none_yet = html.markup("<p>No characters yet.</p>\n");
const counts_start = html.markup("<p class=\"note\">");
const counts_end = html.markup("</p>\n");
const table_start = html.markup("<table>\n<thead><tr><th>Blueprint</th><th>Kind</th><th>ME</th><th>TE</th><th>Runs left</th><th>How many</th><th>Character</th><th>Place</th><th>In a job</th><th>To a shopping list</th></tr></thead>\n<tbody>\n");
const group_start = html.markup("<tr><th colspan=\"10\">Makes ");
const link_end = html.markup("</a>");
const group_end = html.markup("</th></tr>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</tbody>\n</table>\n");
const no_rows = html.markup("<p>No blueprints to show.</p>\n");
const body_end = html.markup("</body>\n</html>\n");

/// The filters this page offers: the inventory's, less everything that isn't a blueprint.
const filters = [_]inv.Filter{ .blueprints, .originals, .copies, .researching };

/// The query string's question, as the inventory reads it, made the blueprint library's:
/// blueprints only, by what they make. `refused` when the search breaks its limits.
pub fn parseQuery(query: []const u8, ask: *Ask) bool {
    const refused = inventory_page.parseQuery(query, ask);
    ask.page = .blueprints;
    ask.sort = .product;
    if (ask.filter == .all) ask.filter = .blueprints;
    assert(ask.filter != .all and ask.sort == .product);
    assert(ask.word_count <= inv.words_max);
    return refused;
}

/// Renders the page from the ended job; a page whose head alone overflows is answered with
/// a short page that says so.
pub fn render(buffer: []u8, job: *const Job, ask: *const Ask, view: *const View) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len + tail_reserve);
    assert(job.done and job.failure == null and ask.page == .blueprints);
    const written = write(buffer, job, ask, view) catch {
        @memcpy(buffer[0..too_long.trusted_bytes.len], too_long.trusted_bytes);
        return buffer[0..too_long.trusted_bytes.len];
    };
    assert(written.len > 0);
    return written;
}

fn write(buffer: []u8, job: *const Job, ask: *const Ask, view: *const View) html.render.Error![]const u8 {
    assert(job.who_count <= inv.who_max and job.count <= inv.rows_max);
    assert(buffer.len > tail_reserve);
    var writer: html.Writer = .init(buffer);
    try writeForm(&writer, job, ask);
    if (view.refused) try writer.raw(refused_note);
    if (job.who_count == 0) {
        try writer.raw(none_yet);
        try writer.raw(body_end);
        return writer.written();
    }
    try inventory_page.writeReads(&writer, job, ask, view);
    if (view.refused) {
        try writer.raw(body_end);
        return writer.written();
    }
    try writeCounts(&writer, job);
    const shown = try writeRows(&writer, buffer.len - tail_reserve, job);
    try inventory_page.writeFooter(&writer, job, ask, shown);
    return writer.written();
}

fn writeForm(writer: *html.Writer, job: *const Job, ask: *const Ask) html.render.Error!void {
    assert(writer.len == 0);
    assert(ask.search_len <= inv.search_size_max);
    try writer.raw(page_head);
    try writer.attribute("value", ask.searchSlice());
    try writer.raw(search_end);
    for (filters) |filter| {
        const option = inventory_page.filter_options[@backingInt(filter)];
        try inventory_page.writeOption(writer, option[0], option[1], filter == ask.filter);
    }
    try writer.raw(filter_end);
    var digits: [12]u8 = undefined;
    for (job.who[0..job.who_count]) |*who| {
        const id = fits.print(&digits, "{d}", .{who.id});
        try inventory_page.writeOption(writer, id, who.nameSlice(), who.id == ask.character);
    }
    try writer.raw(form_end);
}

/// Originals, copies and originals not fully researched, among the rows the search matches.
fn writeCounts(writer: *html.Writer, job: *const Job) html.render.Error!void {
    assert(writer.context == .text);
    const totals = &job.totals;
    assert(totals.researching <= totals.originals);
    if (!totals.read) return;
    var number: [40]u8 = undefined;
    try writer.raw(counts_start);
    try writer.text("Originals: ");
    try writer.text(mine_page.grouped(&number, totals.originals));
    try writer.text(". Copies: ");
    try writer.text(mine_page.grouped(&number, totals.copies));
    try writer.text(". Originals not fully researched (below ME 10 or TE 20): ");
    try writer.text(mine_page.grouped(&number, totals.researching));
    try writer.text(". These count what the search shows.");
    try writer.raw(counts_end);
}

/// The rows that fit before `limit`, each whole, each product's first under its heading;
/// returns how many were written.
fn writeRows(writer: *html.Writer, limit: usize, job: *const Job) html.render.Error!u32 {
    assert(limit <= writer.buffer.len);
    assert(job.count <= inv.rows_max);
    if (job.count == 0) {
        try writer.raw(no_rows);
        return 0;
    }
    try writer.raw(table_start);
    if (writer.len > limit) return error.BufferFull;
    const full = writer.buffer;
    // Rows go into the room before `limit`; the rest of the page goes after them.
    writer.buffer = full[0..limit];
    defer writer.buffer = full;
    var shown: u32 = 0;
    var last: ?u32 = null;
    for (job.rows[0..job.count]) |*row| {
        const before = writer.len;
        const heading = last == null or last.? != row.product_id;
        writeRow(writer, job, row, heading) catch |err| switch (err) {
            error.BufferFull => {
                writer.len = before;
                writer.context = .text;
                break;
            },
            else => return err,
        };
        last = row.product_id;
        shown += 1;
    }
    assert(shown <= job.count);
    writer.buffer = full;
    try writer.raw(table_end);
    return shown;
}

fn writeRow(writer: *html.Writer, job: *const Job, row: *const Row, heading: bool) html.render.Error!void {
    assert(writer.context == .text);
    assert(row.stacks >= 1 and row.quantity >= 1);
    if (heading) try writeHeading(writer, row);
    const runs = row.runs orelse -1;
    var number: [40]u8 = undefined;
    try writer.raw(row_start);
    try inventory_page.writeTypeName(writer, &row.type_name, row.type_id);
    if (row.own.len > 0) {
        try writer.text(" «");
        try writer.text(row.own.slice());
        try writer.text("»");
    }
    try writer.raw(cell);
    try writer.text(if (runs == -1) "Original" else "Copy");
    try writer.raw(cell);
    try writer.text(fits.print(&number, "{d}", .{row.material_efficiency}));
    try writer.raw(cell);
    try writer.text(fits.print(&number, "{d}", .{row.time_efficiency}));
    try writer.raw(cell);
    if (runs == -1) try writer.text("Unlimited") else try writer.text(mine_page.grouped(&number, @intCast(runs)));
    try writer.raw(cell);
    try writer.text(mine_page.grouped(&number, @intCast(row.quantity)));
    try writer.raw(cell);
    try writer.text(inventory_page.whoName(job, row.character_id));
    try writer.raw(cell);
    try inventory_page.writePlace(writer, row);
    try writer.raw(cell);
    try writer.text(if (row.in_job) "May be: it isn't among the items" else "No");
    try writer.raw(cell);
    if (row.product_id != 0) try writeRunsForm(writer, row, runs);
    try writer.raw(row_end);
}

const runs_start = html.markup("<form method=\"post\" action=\"/lists/do\"><input type=\"hidden\" name=\"do\" value=\"runs\"><input type=\"hidden\" name=\"product\"");
const runs_me = html.markup("><input type=\"hidden\" name=\"me\"");
const runs_left = html.markup("><input type=\"hidden\" name=\"left\"");
const runs_field = html.markup(std.fmt.comptimePrint("><label>Runs <input type=\"number\" name=\"runs\" min=\"1\" max=\"{d}\" required", .{lists_page.runs_max}));
const runs_end = html.markup("></label> <button type=\"submit\">Add materials</button></form>");

/// A form of its own that sends the materials for the pilot's number of runs at this
/// blueprint's efficiency to a list: a copy's runs left at first, or one run of an
/// original. More than a copy has left is taken, with a note.
fn writeRunsForm(writer: *html.Writer, row: *const Row, runs: i64) html.render.Error!void {
    assert(row.product_id != 0 and row.material_efficiency <= 10);
    assert(runs >= -1);
    var digits: [24]u8 = undefined;
    const left: u64 = if (runs > 0) @intCast(runs) else 0;
    try writer.raw(runs_start);
    try writer.attribute("value", fits.print(&digits, "{d}", .{row.product_id}));
    try writer.raw(runs_me);
    try writer.attribute("value", fits.print(&digits, "{d}", .{row.material_efficiency}));
    try writer.raw(runs_left);
    try writer.attribute("value", fits.print(&digits, "{d}", .{left}));
    try writer.raw(runs_field);
    try writer.attribute("value", fits.print(&digits, "{d}", .{@min(@max(left, 1), lists_page.runs_max)}));
    try writer.raw(runs_end);
}

/// The product's heading, linked to its Build page; one the static data doesn't name says so.
fn writeHeading(writer: *html.Writer, row: *const Row) html.render.Error!void {
    assert(writer.context == .text);
    assert(row.product_id != 0 or row.product_name.len == 0);
    try writer.raw(group_start);
    if (row.product_id == 0) {
        try writer.text("nothing the static data names");
        return writer.raw(group_end);
    }
    try writer.numberedLink(build_address.path ++ "/", row.product_id);
    try inventory_page.writeTypeName(writer, &row.product_name, row.product_id);
    try writer.raw(link_end);
    try writer.raw(group_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "blueprints page: the query is the inventory's, for blueprints by product" {
    var ask: Ask = undefined;
    try testing.expect(!parseQuery("q=rifter&filter=all&sort=place&character=90000001", &ask));
    try testing.expectEqual(inv.Filter.blueprints, ask.filter);
    try testing.expectEqual(inv.Sort.product, ask.sort);
    try testing.expectEqual(inv.Page.blueprints, ask.page);
    try testing.expectEqual(@as(u32, 90000001), ask.character);
    try testing.expect(!parseQuery("filter=researching", &ask));
    try testing.expectEqual(inv.Filter.researching, ask.filter);
    try testing.expect(parseQuery("q=a+b+c+d+e+f", &ask));
    try testing.expectEqual(inv.Page.blueprints, ask.page);
}

test "blueprints page: products head their groups and link to Build; counts and kinds are said" {
    var ask: Ask = undefined;
    _ = parseQuery("q=%3Cb%3E&start=500", &ask);
    var job: Job = undefined;
    inventory_page.testJob(&job, &ask, 3);
    const product_names = [_][]const u8{ "Rifter <x>", "Rifter <x>", "" };
    for (job.rows[0..3], [_]u32{ 587, 587, 0 }, [_]i32{ -1, 7, -1 }, product_names) |*row, product, runs, name| {
        row.runs = runs;
        row.material_efficiency = 10;
        row.time_efficiency = 18;
        row.product_id = product;
        row.product_name = .{};
        @memcpy(row.product_name.bytes[0..name.len], name);
        row.product_name.len = @intCast(name.len);
    }
    job.rows[1].in_job = true;
    job.totals.read = true;
    job.totals.originals = 2;
    job.totals.copies = 1;
    job.totals.researching = 2;
    var held: [inv.who_max]bool = @splat(false);
    var buffer: [64 * 1024]u8 = undefined;
    const view: View = .{ .now = 1_800_000_000, .held = &held, .refused = false };
    const page = render(&buffer, &job, &ask, &view);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, page, "<a href=\"/build/587\">Rifter &lt;x&gt;</a>"));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, page, "<tr><th colspan=\"10\">Makes "));
    try testing.expect(std.mem.find(u8, page, "Makes nothing the static data names") != null);
    try testing.expect(std.mem.find(u8, page, "<td>Original</td><td>10</td><td>18</td><td>Unlimited</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<td>Copy</td><td>10</td><td>18</td><td>7</td><td>2</td>") != null);
    try testing.expect(std.mem.find(u8, page, "May be: it isn&#39;t among the items") != null);
    // Each row with a known product sends its runs' materials to a list, from a form of
    // its own: a copy's runs left at first, one run of an original.
    try testing.expect(std.mem.find(u8, page, "<td>7</td><td>2</td>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"left\" value=\"7\"><label>Runs <input type=\"number\" name=\"runs\" min=\"1\" max=\"1000000\" required value=\"7\"></label> <button type=\"submit\">Add materials</button></form>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"left\" value=\"0\"><label>Runs <input type=\"number\" name=\"runs\" min=\"1\" max=\"1000000\" required value=\"1\">") != null);
    try testing.expect(std.mem.find(u8, page, "value=\"runs\"><input type=\"hidden\" name=\"product\" value=\"587\"><input type=\"hidden\" name=\"me\" value=\"10\">") != null);
    try testing.expect(!html.layout.formsNest(page));
    try testing.expect(std.mem.find(u8, page, "Originals: 2. Copies: 1. Originals not fully researched (below ME 10 or TE 20): 2.") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"researching\">Originals with research left</option>") != null);
    try testing.expect(std.mem.find(u8, page, "<option value=\"all\"") == null);
    try testing.expect(std.mem.find(u8, page, "action=\"/blueprints\">\n<input type=\"hidden\" name=\"q\" value=\"&lt;b&gt;\"") != null);
    try testing.expect(std.mem.find(u8, page, "action=\"/inventory\"") == null);
    try testing.expect(std.mem.find(u8, page, "value=\"&lt;b&gt;\"") != null);
    try testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
}

test "blueprints page: a page that fills its buffer ends after a whole row" {
    var ask: Ask = undefined;
    _ = parseQuery("", &ask);
    var job: Job = undefined;
    inventory_page.testJob(&job, &ask, inv.rows_max);
    for (job.rows[0..inv.rows_max]) |*row| row.runs = -1;
    var held: [inv.who_max]bool = @splat(false);
    var buffer: [tail_reserve + 6 * 1024]u8 = undefined;
    const view: View = .{ .now = 1_800_000_000, .held = &held, .refused = false };
    const page = render(&buffer, &job, &ask, &view);
    const rows = std.mem.count(u8, page, "<tr><td>");
    try testing.expect(rows > 0 and rows < inv.rows_max);
    try testing.expect(std.mem.find(u8, page, "Next page") != null);
    try testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
}
