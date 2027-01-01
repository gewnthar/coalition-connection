//! The inventory page (roadmap core 71, second part): one table of everything a pilot's
//! characters own, written from one job's rows (src/users/inventory.zig).
//!
//!   `/inventory` takes a GET form: a search (`q`, at most 100 bytes of UTF-8 and 5 words),
//!   a filter (everything, all blueprints, originals or copies), one character or all, a
//!   sort (item, character or place) and the first row (`start`). A row has the item, the
//!   pilot's own name for it, its group, the quantity and how many stacks it sums, the
//!   character and the place: the station, system or structure, then the container or
//!   ship that holds it, by type and own name, with "…" for any steps between. A blueprint
//!   says original, or copy with its runs, and both efficiencies; one that isn't among the
//!   items may be in a running job. A search past its limits is refused with a note, never
//!   cut.
//!
//!   Above the table: how old the oldest shown read is, a line for each character whose
//!   items aren't shown with the reason in My characters' words, and how many characters
//!   are being read now with a link to look again. The page never reloads itself: it has
//!   a search box. Below it: which rows these are of how many, and links to the previous
//!   and next pages that keep the search. A page that fills its buffer ends after a whole
//!   row, and the next link starts at the row after it.
//!
//!   Everything from EVE or the pilot is escaped as any other text.

const std = @import("std");
const fits = @import("../fits.zig");
const assert = std.debug.assert;
const html = @import("../html/root.zig");
const scopes = @import("../sso/scopes.zig");
const parts = @import("../esi/character_parts.zig");
const form = @import("form.zig");
const inv = @import("../users/inventory.zig");
const inv_value = @import("../users/inventory_value.zig");
const mine_page = @import("my_characters_page.zig");

const Job = inv.Job;
const Ask = inv.Ask;
const Who = inv.Who;
const Row = inv.Row;
const Status = mine_page.Status;
const words_max = inv.words_max;
const search_size_max = inv.search_size_max;

pub const path = "/inventory";
/// The highest first row a link may name: past every row a person can have.
pub const start_max: u32 = 100_000_000;
/// Bytes kept free after the rows for the rest of the page.
const tail_reserve: u32 = 8 * 1024;
comptime {
    assert(tail_reserve >= 16 * search_size_max * 3);
    assert(start_max < std.math.maxInt(u32) - inv.rows_max);
}

/// What the page knows besides the job's rows.
pub const View = struct {
    /// Unix seconds now.
    now: i64,
    /// Per character: a read job holds it, or it was asked for now.
    held: *const [inv.who_max]bool,
    /// The search broke its limits: no rows were read.
    refused: bool,
};

/// The query string's question; `refused` when the search breaks its limits. Anything
/// else unknown or malformed is the default.
pub fn parseQuery(query: []const u8, ask: *Ask) bool {
    assert(query.len <= @import("../constants.zig").http_request_size_max);
    ask.* = .{};
    var refused = false;
    var fields = std.mem.splitScalar(u8, query, '&');
    var count: u32 = 0;
    while (fields.next()) |field| : (count += 1) {
        assert(count <= query.len);
        if (std.mem.startsWith(u8, field, "q=")) {
            // The last search named counts, as any other field's.
            refused = !parseSearch(field["q=".len..], ask);
        } else if (std.mem.startsWith(u8, field, "filter=")) {
            ask.filter = std.meta.stringToEnum(inv.Filter, field["filter=".len..]) orelse .all;
        } else if (std.mem.startsWith(u8, field, "sort=")) {
            ask.sort = std.meta.stringToEnum(inv.Sort, field["sort=".len..]) orelse .item;
        } else if (std.mem.startsWith(u8, field, "character=")) {
            ask.character = numberOf(field["character=".len..], inv.id_max) orelse 0;
        } else if (std.mem.startsWith(u8, field, "start=")) {
            ask.start = numberOf(field["start=".len..], start_max) orelse 0;
        }
    }
    assert(ask.word_count <= words_max and ask.search_len <= search_size_max);
    return refused;
}

/// Decimal digits up to `max`; null for anything else.
fn numberOf(digits: []const u8, max: u32) ?u32 {
    assert(max > 0);
    if (digits.len == 0 or digits.len > 10) return null;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return null;
    const value = std.fmt.parseUnsigned(u64, digits, 10) catch return null;
    if (value > max) return null;
    assert(value <= std.math.maxInt(u32));
    return @intCast(value);
}

/// Decodes the search into `ask` and splits it into words; false when it is too long, not
/// UTF-8, badly escaped or has too many words, which leaves no search at all.
fn parseSearch(encoded: []const u8, ask: *Ask) bool {
    assert(ask.word_count == 0 or ask.search_len > 0);
    ask.search_len = 0;
    ask.word_count = 0;
    const decoded = form.decode(encoded, &ask.search) catch return false;
    if (!std.unicode.utf8ValidateSlice(decoded)) return false;
    // Postgres takes no zero byte in a text.
    if (std.mem.findScalar(u8, decoded, 0) != null) return false;
    var at: u32 = 0;
    var count: u8 = 0;
    while (at < decoded.len) {
        assert(count <= words_max);
        if (std.ascii.isWhitespace(decoded[at])) {
            at += 1;
            continue;
        }
        const begin = at;
        while (at < decoded.len and !std.ascii.isWhitespace(decoded[at])) at += 1;
        if (count == words_max) return false;
        ask.word_starts[count] = @intCast(begin);
        ask.word_lens[count] = @intCast(at - begin);
        count += 1;
    }
    ask.search_len = @intCast(decoded.len);
    ask.word_count = count;
    assert(ask.search_len <= search_size_max);
    return true;
}

/// The character's status, in the order My characters checks its reasons, except that a
/// read shown is shown whatever came after it: its rows are in the table.
pub fn status(who: *const Who, held: bool, now: i64) Status {
    assert(who.id > 0);
    assert(who.name_len > 0);
    if (!who.ticked) return .not_ticked;
    if (who.shown_at) |at| return .{ .age = @max(now - at, 0) };
    const granted = who.scopes orelse return .needs_grant;
    if (!parts.wanted(.inventory, true, granted & scopes.known)) return .needs_grant;
    if (who.stored.refused) return .refused;
    return if (held) .not_read_yet else .not_answering;
}

/// Whether opening the page asks for a read of the character now.
pub fn due(who: *const Who, now: i64) bool {
    assert(who.id > 0);
    const granted = (who.scopes orelse return false) & scopes.known;
    const result = parts.wanted(.inventory, who.ticked, granted) and parts.due(.inventory, who.stored, now);
    assert(!result or who.ticked);
    return result;
}

// ---- Words -------------------------------------------------------------------------------

const page_head = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Inventory - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Inventory</h1>
    \\<form method="get" action="/inventory">
    \\<p><label>Search <input type="search" name="q" maxlength="100"
);
const search_end = html.markup("></label>\n<label>Show <select name=\"filter\">");
pub const filter_options = [_][2][]const u8{
    .{ "all", "Everything" }, .{ "blueprints", "All blueprints" },                .{ "originals", "Originals" },
    .{ "copies", "Copies" },  .{ "researching", "Originals with research left" },
};
const sort_options = [_][2][]const u8{ .{ "item", "Item" }, .{ "character", "Character" }, .{ "place", "Place" }, .{ "product", "What it makes" } };
comptime {
    assert(filter_options.len == std.enums.values(inv.Filter).len and sort_options.len == std.enums.values(inv.Sort).len);
}
const filter_end = html.markup("</select></label>\n<label>Character <select name=\"character\"><option value=\"0\">All</option>");
const option_start = html.markup("<option");
const option_selected = html.markup(" selected>");
const option_plain = html.markup(">");
const option_end = html.markup("</option>");
const character_end = html.markup("</select></label>\n<label>Sort by <select name=\"sort\">");
const form_end = html.markup("</select></label>\n<button type=\"submit\">Search</button></p>\n</form>\n");
const refused_note = html.markup("<p>A search is at most 100 bytes of text and 5 words. Nothing was searched.</p>\n");
const none_yet = html.markup("<p>No characters yet.</p>\n");
const oldest_start = html.markup("<p>The oldest read shown is from ");
const sentence_end = html.markup(".</p>\n");
const missing_start = html.markup("<p>");
const missing_middle = html.markup(": not shown, ");
const reading_start = html.markup("<p>Characters being read now: ");
const reading_end = html.markup(". Look again in a minute.</p>\n");
const table_start = html.markup("<table>\n<thead><tr><th>Item</th><th>Name</th><th>Group</th><th>Quantity</th><th>Value</th><th>Character</th><th>Place</th><th>Blueprint</th></tr></thead>\n<tbody>\n");
const row_start = html.markup("<tr><td>");
const cell = html.markup("</td><td>");
const row_end = html.markup("</td></tr>\n");
const table_end = html.markup("</tbody>\n</table>\n");
const no_rows = html.markup("<p>No items to show.</p>\n");
const shown_start = html.markup("<p>Rows ");
const shown_to = html.markup(" to ");
const shown_of = html.markup(" of ");
const shown_end = html.markup(".</p>\n");
const keep_start = html.markup("<form method=\"get\" action=\"/inventory\">\n<input type=\"hidden\" name=\"q\"");
const keep_start_blueprints = html.markup("<form method=\"get\" action=\"/blueprints\">\n<input type=\"hidden\" name=\"q\"");
/// Whose prices these are, said wherever a value is shown.
pub const prices_note = "EVE's average prices, as CCP's ESI gives them for the whole game, not any one market";
const worth_start = html.markup("<p>Worth of these rows: ");
const by_start = html.markup("<table>\n<thead><tr><th>");
const by_middle = html.markup("</th><th>Value</th><th>Left out</th></tr></thead>\n<tbody>\n");
const keep_filter = html.markup(">\n<input type=\"hidden\" name=\"filter\"");
const keep_character = html.markup(">\n<input type=\"hidden\" name=\"character\"");
const keep_sort = html.markup(">\n<input type=\"hidden\" name=\"sort\"");
const keep_start_row = html.markup(">\n<input type=\"hidden\" name=\"start\"");
const keep_again = html.markup(">\n<button type=\"submit\">Look again</button>\n</form>\n");
const keep_previous = html.markup(">\n<button type=\"submit\">Previous page</button>\n</form>\n");
const keep_next = html.markup(">\n<button type=\"submit\">Next page</button>\n</form>\n");
const page_end = html.markup("</body>\n</html>\n");
const body_end = html.markup("</body>\n</html>\n");
const too_long = html.markup(
    \\<!doctype html>
    \\<html lang="en">
    \\<head>
    \\<meta charset="utf-8">
    \\<meta name="viewport" content="width=device-width, initial-scale=1">
    \\
++ html.layout.style_link ++
    \\<title>Inventory - Coalition Connection</title>
    \\</head>
    \\<body>
    \\
++ html.layout.nav ++
    \\<h1>Inventory</h1>
    \\<p>This page has more to show than it can hold.</p>
    \\</body>
    \\</html>
    \\
);

fn failureText(failure: inv.Failure) []const u8 {
    return switch (failure) {
        .too_many_pages => "it has more pages of items or blueprints than are read",
        .changed => "EVE's data changed while it was read",
        .failed => "the last read failed",
    };
}

// ---- The page ----------------------------------------------------------------------------

/// Renders the page from the ended job; a page whose head alone overflows is answered with
/// a short page that says so.
pub fn render(buffer: []u8, job: *const Job, ask: *const Ask, view: *const View) []const u8 {
    assert(buffer.len >= too_long.trusted_bytes.len + tail_reserve);
    assert(job.done and job.failure == null);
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
    try writeReads(&writer, job, ask, view);
    if (view.refused) {
        try writer.raw(body_end);
        return writer.written();
    }
    try writeTotals(&writer, job);
    const shown = try writeRows(&writer, buffer.len - tail_reserve, job);
    try writeFooter(&writer, job, ask, shown);
    return writer.written();
}

pub fn writeOption(writer: *html.Writer, value: []const u8, label: []const u8, selected: bool) html.render.Error!void {
    assert(writer.context == .text);
    assert(value.len > 0);
    try writer.raw(option_start);
    try writer.attribute("value", value);
    if (selected) try writer.raw(option_selected) else try writer.raw(option_plain);
    try writer.text(label);
    try writer.raw(option_end);
}

fn writeForm(writer: *html.Writer, job: *const Job, ask: *const Ask) html.render.Error!void {
    assert(writer.len == 0);
    assert(ask.search_len <= search_size_max);
    try writer.raw(page_head);
    try writer.attribute("value", ask.searchSlice());
    try writer.raw(search_end);
    for (filter_options, 0..) |option, index| try writeOption(writer, option[0], option[1], index == @backingInt(ask.filter));
    try writer.raw(filter_end);
    var digits: [12]u8 = undefined;
    for (job.who[0..job.who_count]) |*who| {
        const id = fits.print(&digits, "{d}", .{who.id});
        try writeOption(writer, id, who.nameSlice(), who.id == ask.character);
    }
    try writer.raw(character_end);
    for (sort_options, 0..) |option, index| try writeOption(writer, option[0], option[1], index == @backingInt(ask.sort));
    try writer.raw(form_end);
}

/// The oldest shown read's age, each character not shown and why, and how many are read.
pub fn writeReads(writer: *html.Writer, job: *const Job, ask: *const Ask, view: *const View) html.render.Error!void {
    assert(job.who_count > 0);
    assert(writer.context == .text);
    var oldest: ?i64 = null;
    var reading: u32 = 0;
    var age: [32]u8 = undefined;
    for (job.who[0..job.who_count], view.held[0..job.who_count]) |*who, held| {
        if (held) reading += 1;
        const value = status(who, held, view.now);
        switch (value) {
            .age => |seconds| oldest = @max(oldest orelse 0, seconds),
            else => {
                try writer.raw(missing_start);
                try writer.text(who.nameSlice());
                try writer.raw(missing_middle);
                try writer.text(mine_page.reasonText(value));
                if (who.failure) |failure| {
                    try writer.text("; ");
                    try writer.text(failureText(failure));
                }
                try writer.raw(sentence_end);
            },
        }
    }
    if (oldest) |seconds| {
        try writer.raw(oldest_start);
        try writer.text(mine_page.ageText(&age, seconds));
        try writer.raw(sentence_end);
    }
    if (reading > 0) try writeReading(writer, reading, ask);
}

fn writeReading(writer: *html.Writer, reading: u32, ask: *const Ask) html.render.Error!void {
    assert(reading > 0);
    assert(writer.context == .text);
    var number: [40]u8 = undefined;
    try writer.raw(reading_start);
    try writer.text(mine_page.grouped(&number, reading));
    try writer.raw(reading_end);
    try writeKeep(writer, ask, ask.start, keep_again);
}

/// A GET form back to the page with `ask`'s search, filter, character and sort, from row
/// `start`: a button, so the search goes back as the browser encodes any form.
pub fn writeKeep(writer: *html.Writer, ask: *const Ask, start: u32, comptime button: html.Markup) html.render.Error!void {
    assert(start <= start_max + inv.rows_max);
    assert(writer.context == .text);
    var digits: [12]u8 = undefined;
    if (ask.page == .blueprints) try writer.raw(keep_start_blueprints) else try writer.raw(keep_start);
    try writer.attribute("value", ask.searchSlice());
    try writer.raw(keep_filter);
    try writer.attribute("value", @tagName(ask.filter));
    try writer.raw(keep_character);
    try writer.attribute("value", fits.print(&digits, "{d}", .{ask.character}));
    try writer.raw(keep_sort);
    try writer.attribute("value", @tagName(ask.sort));
    try writer.raw(keep_start_row);
    try writer.attribute("value", fits.print(&digits, "{d}", .{start}));
    try writer.raw(button);
}

/// A row's worth: none for a copy, which has no value, and none without a price.
pub fn writeValue(writer: *html.Writer, row: *const Row) html.render.Error!void {
    assert(writer.context == .text);
    assert(row.quantity >= 1);
    if (row.runs != null and row.runs.? >= 0) return writer.text("A copy: no value");
    var text: [64]u8 = undefined;
    const cents = row.worth() orelse return writer.text("No price");
    try writer.text(mine_page.isk(&text, cents));
}

/// What a group left out of its worth: rows without a price, and copies.
fn writeLeftOut(writer: *html.Writer, worth: *const inv_value.Worth) html.render.Error!void {
    assert(writer.context == .text);
    assert(worth.cents <= inv_value.worth_max);
    var number: [40]u8 = undefined;
    if (worth.unpriced == 0 and worth.copy_rows == 0) return writer.text("Nothing");
    if (worth.unpriced > 0) {
        try writer.text(mine_page.grouped(&number, worth.unpriced));
        try writer.text(if (worth.unpriced == 1) " row without a price" else " rows without a price");
    }
    if (worth.unpriced > 0 and worth.copy_rows > 0) try writer.text("; ");
    if (worth.copy_rows > 0) {
        try writer.text(mine_page.grouped(&number, worth.copy_rows));
        try writer.text(if (worth.copy_rows == 1) " copy" else " copies");
    }
}

/// The matching rows' worth, then by character and by the places worth the most; nothing
/// when the sums weren't read.
fn writeTotals(writer: *html.Writer, job: *const Job) html.render.Error!void {
    assert(writer.context == .text);
    const totals = &job.totals;
    assert(totals.character_count <= job.who_count and totals.place_count <= inv_value.places_max);
    if (!totals.read) return;
    var text: [64]u8 = undefined;
    try writer.raw(worth_start);
    try writer.text(mine_page.isk(&text, @intCast(totals.all.cents)));
    try writer.text(", at ");
    try writer.text(prices_note);
    try writer.text(". Left out: ");
    try writeLeftOut(writer, &totals.all);
    try writer.raw(sentence_end);
    if (totals.character_count > 0) {
        try writer.raw(by_start);
        try writer.text("Character");
        try writer.raw(by_middle);
        for (totals.characters[0..totals.character_count]) |*one| try writeBy(writer, whoName(job, one.id), &one.worth);
        try writer.raw(table_end);
    }
    if (totals.place_count > 0) {
        try writer.raw(by_start);
        try writer.text("Place (those worth the most)");
        try writer.raw(by_middle);
        for (totals.places[0..totals.place_count]) |*one| try writeBy(writer, one.spotSlice(), &one.worth);
        try writer.raw(table_end);
    }
}

fn writeBy(writer: *html.Writer, label: []const u8, worth: *const inv_value.Worth) html.render.Error!void {
    assert(writer.context == .text);
    assert(worth.cents <= inv_value.worth_max);
    var text: [64]u8 = undefined;
    try writer.raw(row_start);
    try writer.text(label);
    try writer.raw(cell);
    try writer.text(mine_page.isk(&text, @intCast(worth.cents)));
    try writer.raw(cell);
    try writeLeftOut(writer, worth);
    try writer.raw(row_end);
}

/// The rows that fit before `limit`, each whole; returns how many were written.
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
    for (job.rows[0..job.count]) |*row| {
        const before = writer.len;
        writeRow(writer, job, row) catch |err| switch (err) {
            error.BufferFull => {
                writer.len = before;
                writer.context = .text;
                break;
            },
            else => return err,
        };
        shown += 1;
    }
    assert(shown <= job.count);
    writer.buffer = full;
    try writer.raw(table_end);
    return shown;
}

fn writeRow(writer: *html.Writer, job: *const Job, row: *const Row) html.render.Error!void {
    assert(writer.context == .text);
    assert(row.stacks >= 1 and row.quantity >= 1);
    var number: [40]u8 = undefined;
    try writer.raw(row_start);
    try writeTypeName(writer, &row.type_name, row.type_id);
    try writer.raw(cell);
    try writer.text(row.own.slice());
    try writer.raw(cell);
    try writer.text(row.group_name.slice());
    try writer.raw(cell);
    try writer.text(mine_page.grouped(&number, @intCast(row.quantity)));
    if (row.stacks > 1) {
        try writer.text(" in ");
        try writer.text(mine_page.grouped(&number, row.stacks));
        try writer.text(" stacks");
    }
    try writer.raw(cell);
    try writeValue(writer, row);
    try writer.raw(cell);
    try writer.text(whoName(job, row.character_id));
    try writer.raw(cell);
    try writePlace(writer, row);
    try writer.raw(cell);
    try writeBlueprint(writer, row);
    try writer.raw(row_end);
}

pub fn writeTypeName(writer: *html.Writer, name: *const inv.EveName, id: u32) html.render.Error!void {
    assert(id > 0);
    assert(writer.context == .text);
    if (name.len > 0) return writer.text(name.slice());
    var digits: [24]u8 = undefined;
    try writer.text(fits.print(&digits, "Type {d}", .{id}));
}

/// The character's name, from the job's own list; a row's character is always in it.
pub fn whoName(job: *const Job, id: u32) []const u8 {
    assert(id > 0);
    assert(job.who_count <= inv.who_max);
    for (job.who[0..job.who_count]) |*who| {
        if (who.id == id) return who.nameSlice();
    }
    return "";
}

/// The place in words, then the holder: "Jita IV - Moon 4 › … › Crate «Ore»".
pub fn writePlace(writer: *html.Writer, row: *const Row) html.render.Error!void {
    assert(writer.context == .text);
    assert((row.place_id == 0) != row.place.hasId());
    var digits: [24]u8 = undefined;
    const id = fits.print(&digits, "{d}", .{row.place_id});
    switch (row.place) {
        // A structure's name is one of the person's own characters was given, if any.
        .station, .system, .structure => if (row.place_name.len > 0) try writer.text(row.place_name.slice()) else {
            try writer.text(switch (row.place) {
                .station => inv.words.station,
                .system => inv.words.system,
                else => inv.words.structure,
            });
            try writer.text(id);
        },
        .asset_safety => try writer.text(inv.words.asset_safety),
        .flying => try writer.text(inv.words.flying),
        .other => {
            try writer.text(inv.words.other);
            try writer.text(id);
        },
        .unknown => try writer.text(inv.words.unknown),
    }
    if (row.holder_type == 0) return;
    try writer.text(if (row.deeper) " › … › " else " › ");
    try writeTypeName(writer, &row.holder_type_name, row.holder_type);
    if (row.holder_name.len > 0) {
        try writer.text(" «");
        try writer.text(row.holder_name.slice());
        try writer.text("»");
    }
}

pub fn writeBlueprint(writer: *html.Writer, row: *const Row) html.render.Error!void {
    assert(writer.context == .text);
    const runs = row.runs orelse return;
    assert(runs >= -1);
    var text: [96]u8 = undefined;
    comptime assert(fits.longest("Copy, {d} runs left, ME {d}, TE {d}", struct { @TypeOf(runs), @TypeOf(row.material_efficiency), @TypeOf(row.time_efficiency) }) <= text.len);
    const kind = if (runs == -1)
        std.fmt.bufPrint(&text, "Original, ME {d}, TE {d}", .{ row.material_efficiency, row.time_efficiency })
    else
        std.fmt.bufPrint(&text, "Copy, {d} runs left, ME {d}, TE {d}", .{ runs, row.material_efficiency, row.time_efficiency });
    try writer.text(kind catch unreachable);
    if (row.in_job) try writer.text("; may be in a running job");
}

/// Which rows these are of how many, and the buttons that keep the search.
pub fn writeFooter(writer: *html.Writer, job: *const Job, ask: *const Ask, shown: u32) html.render.Error!void {
    assert(shown <= job.count);
    assert(writer.context == .text);
    var number: [40]u8 = undefined;
    if (shown > 0) {
        try writer.raw(shown_start);
        try writer.text(mine_page.grouped(&number, @as(u64, ask.start) + 1));
        try writer.raw(shown_to);
        try writer.text(mine_page.grouped(&number, @as(u64, ask.start) + shown));
        try writer.raw(shown_of);
        try writer.text(mine_page.grouped(&number, job.total));
        try writer.raw(shown_end);
    }
    if (ask.start > 0) try writeKeep(writer, ask, ask.start -| inv.rows_max, keep_previous);
    const next = @as(u64, ask.start) + shown;
    if (shown > 0 and next < job.total and next <= start_max) try writeKeep(writer, ask, @intCast(next), keep_next);
    try writer.raw(page_end);
}

// ---- Tests -------------------------------------------------------------------------------

const testing = std.testing;

test "inventory page: the query names the search, filter, character, sort and start" {
    var ask: Ask = undefined;
    try testing.expect(!parseQuery("q=Large+secure%20%C3%A9&filter=copies&character=90000001&sort=place&start=500", &ask));
    try testing.expectEqualStrings("Large secure é", ask.searchSlice());
    try testing.expectEqual(@as(u8, 3), ask.word_count);
    try testing.expectEqualStrings("secure", ask.word(1));
    try testing.expectEqualStrings("é", ask.word(2));
    try testing.expectEqualStrings("", ask.word(3));
    try testing.expectEqual(inv.Filter.copies, ask.filter);
    try testing.expectEqual(inv.Sort.place, ask.sort);
    try testing.expectEqual(@as(u32, 90000001), ask.character);
    try testing.expectEqual(@as(u32, 500), ask.start);
    // Anything unknown or malformed is the default.
    try testing.expect(!parseQuery("filter=x&character=-1&sort=&start=999999999999&other=1", &ask));
    try testing.expectEqual(inv.Filter.all, ask.filter);
    try testing.expectEqual(@as(u32, 0), ask.character);
    try testing.expectEqual(@as(u32, 0), ask.start);
    try testing.expectEqual(inv.Sort.item, ask.sort);
}

test "inventory page: a search past 100 bytes or 5 words, or not UTF-8, is refused and left out" {
    var ask: Ask = undefined;
    try testing.expect(parseQuery("q=a+b+c+d+e+f", &ask));
    try testing.expectEqual(@as(u8, 0), ask.word_count);
    try testing.expect(!parseQuery("q=+a+b++c+d+e+", &ask));
    try testing.expectEqual(@as(u8, 5), ask.word_count);
    var long: [2 + 101]u8 = @splat('x');
    long[0..2].* = "q=".*;
    try testing.expect(parseQuery(&long, &ask));
    try testing.expectEqual(@as(u8, 0), ask.search_len);
    try testing.expect(!parseQuery(long[0 .. 2 + 100], &ask));
    try testing.expect(parseQuery("q=%FF", &ask));
    try testing.expect(parseQuery("q=a%00b", &ask));
    try testing.expect(parseQuery("q=%G1", &ask));
}

pub fn fillBlank(row: *Row) void {
    assert(@intFromPtr(row) != 0);
    row.* = .{
        .type_id = 1,
        .type_name = .{},
        .group_name = .{},
        .own = .{},
        .character_id = 90000001,
        .place = .station,
        .place_id = 60003760,
        .place_name = .{},
        .holder_type = 0,
        .holder_type_name = .{},
        .holder_name = .{},
        .deeper = false,
        .runs = null,
        .material_efficiency = 0,
        .time_efficiency = 0,
        .in_job = false,
        .quantity = 1,
        .stacks = 1,
        .product_id = 0,
        .product_name = .{},
        .unit_cents = null,
    };
    assert(row.place.hasId());
}

pub fn testJob(job: *Job, ask: *const Ask, rows: u32) void {
    assert(rows <= inv.rows_max);
    assert(ask.word_count <= words_max);
    job.init(7, ask, true);
    job.who_count = 2;
    for (job.who[0..2], [_][]const u8{ "Ann <Bee>", "Cid" }, 0..) |*who, name, index| {
        who.* = .{
            .id = 90000001 + @as(u32, @intCast(index)),
            .name = undefined,
            .name_len = @intCast(name.len),
            .scopes = parts.Part.inventory.scope(),
            .ticked = true,
            .stored = .{},
            .shown_at = if (index == 0) 1_800_000_000 - 7200 else null,
            .failure = if (index == 0) null else .too_many_pages,
        };
        @memcpy(who.name[0..name.len], name);
    }
    for (job.rows[0..rows], 0..) |*row, index| {
        fillBlank(row);
        row.type_id = 34;
        row.quantity = @intCast(index + 1);
        row.stacks = 1;
    }
    job.count = rows;
    job.total = rows + 10;
    job.done = true;
}

test "inventory page: rows, reasons, the oldest read and the buttons that keep the search" {
    var ask: Ask = undefined;
    _ = parseQuery("q=trit+%22x%22&start=500", &ask);
    var job: Job = undefined;
    testJob(&job, &ask, 3);
    var held: [inv.who_max]bool = @splat(false);
    held[1] = true;
    var buffer: [64 * 1024]u8 = undefined;
    const view: View = .{ .now = 1_800_000_000, .held = &held, .refused = false };
    const page = render(&buffer, &job, &ask, &view);
    try testing.expect(std.mem.find(u8, page, "<option value=\"90000001\">Ann &lt;Bee&gt;</option>") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"q\" maxlength=\"100\" value=\"trit &quot;x&quot;\"") != null);
    try testing.expect(std.mem.find(u8, page, "<p>Cid: not shown, not read yet; it has more pages") != null);
    try testing.expect(std.mem.find(u8, page, "The oldest read shown is from 2 h ago.") != null);
    try testing.expect(std.mem.find(u8, page, "Characters being read now: 1.") != null);
    try testing.expect(std.mem.find(u8, page, "<td>Type 34</td>") != null);
    try testing.expect(std.mem.find(u8, page, "Station 60003760") != null);
    try testing.expect(std.mem.find(u8, page, "Rows 501 to 503 of 13.") != null);
    try testing.expect(std.mem.find(u8, page, "name=\"start\" value=\"0\">\n<button type=\"submit\">Previous page") != null);
    try testing.expect(std.mem.find(u8, page, "http-equiv") == null);
    try testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
}

test "inventory page: each row's value, copies and missing prices said, and the totals by character and place" {
    var ask: Ask = .{};
    var job: Job = undefined;
    testJob(&job, &ask, 3);
    job.rows[0].unit_cents = 1_250;
    job.rows[0].quantity = 1_000_000;
    job.rows[2].runs = 5;
    job.totals.read = true;
    job.totals.all = .{ .cents = 1_250_000_000, .unpriced = 1, .copy_rows = 1 };
    job.totals.characters[0] = .{ .id = 90000001, .worth = .{ .cents = 1_250_000_000 } };
    job.totals.character_count = 1;
    job.totals.places[0] = .{ .spot = undefined, .spot_len = 4, .worth = .{ .cents = 5, .unpriced = 2 } };
    @memcpy(job.totals.places[0].spot[0..4], "Jita");
    job.totals.place_count = 1;
    var held: [inv.who_max]bool = @splat(false);
    var buffer: [64 * 1024]u8 = undefined;
    const view: View = .{ .now = 1_800_000_000, .held = &held, .refused = false };
    const page = render(&buffer, &job, &ask, &view);
    try testing.expect(std.mem.find(u8, page, "<td>12,500,000.00 ISK</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<td>No price</td>") != null);
    try testing.expect(std.mem.find(u8, page, "<td>A copy: no value</td>") != null);
    try testing.expect(std.mem.find(u8, page, "Worth of these rows: 12,500,000.00 ISK, at EVE&#39;s average prices") != null);
    try testing.expect(std.mem.find(u8, page, "Left out: 1 row without a price; 1 copy.") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Ann &lt;Bee&gt;</td><td>12,500,000.00 ISK</td><td>Nothing</td></tr>") != null);
    try testing.expect(std.mem.find(u8, page, "<tr><td>Jita</td><td>0.05 ISK</td><td>2 rows without a price</td></tr>") != null);
    // Unread sums say nothing rather than a total of nothing.
    job.totals.read = false;
    const plain = render(&buffer, &job, &ask, &view);
    try testing.expect(std.mem.find(u8, plain, "Worth of these rows") == null);
}

test "inventory page: a page that fills its buffer ends after a whole row, and next starts after it" {
    var ask: Ask = .{};
    var job: Job = undefined;
    testJob(&job, &ask, inv.rows_max);
    var held: [inv.who_max]bool = @splat(false);
    var buffer: [tail_reserve + 6 * 1024]u8 = undefined;
    const view: View = .{ .now = 1_800_000_000, .held = &held, .refused = false };
    const page = render(&buffer, &job, &ask, &view);
    const rows = std.mem.count(u8, page, "<tr><td>");
    try testing.expect(rows > 0 and rows < inv.rows_max);
    var expected: [64]u8 = undefined;
    const next = std.fmt.bufPrint(&expected, "name=\"start\" value=\"{d}\">\n<button type=\"submit\">Next page", .{rows}) catch unreachable;
    try testing.expect(std.mem.find(u8, page, next) != null);
    try testing.expect(std.mem.find(u8, page, "</tbody>\n</table>\n") != null);
    try testing.expect(std.mem.endsWith(u8, page, "</html>\n"));
}

test "inventory page: each place in words, the holder after it, and blueprints" {
    var buffer: [512]u8 = undefined;
    var row: Row = undefined;
    fillBlank(&row);
    const cases = [_]struct { inv.Place, u64, []const u8 }{
        .{ .asset_safety, 0, "Asset safety" },
        .{ .structure, 1035466617946, "A player structure 1035466617946" },
        .{ .flying, 0, "The ship being flown" },
        .{ .other, 5, "Another place 5" },
        .{ .unknown, 0, "An unknown place" },
        .{ .system, 30000142, "System 30000142" },
    };
    for (cases) |case| {
        row.place = case[0];
        row.place_id = case[1];
        var writer: html.Writer = .init(&buffer);
        try writePlace(&writer, &row);
        try testing.expectEqualStrings(case[2], writer.written());
    }
    // A structure a character of the person was given the name of shows it, escaped.
    row.place = .structure;
    row.place_id = 1035466617946;
    @memcpy(row.place_name.bytes[0..9], "Fort <&> ");
    row.place_name.len = 9;
    var named: html.Writer = .init(&buffer);
    try writePlace(&named, &row);
    try testing.expectEqualStrings("Fort &lt;&amp;&gt; ", named.written());
    row.place_name.len = 0;
    row.place = .system;
    row.place_id = 30000142;
    row.holder_type = 3465;
    row.deeper = true;
    @memcpy(row.holder_name.bytes[0..4], "Ore<");
    row.holder_name.len = 4;
    var writer: html.Writer = .init(&buffer);
    try writePlace(&writer, &row);
    try testing.expectEqualStrings("System 30000142 › … › Type 3465 «Ore&lt;»", writer.written());
    row.runs = -1;
    row.material_efficiency = 10;
    writer = .init(&buffer);
    try writeBlueprint(&writer, &row);
    try testing.expectEqualStrings("Original, ME 10, TE 0", writer.written());
    row.runs = 4;
    row.in_job = true;
    writer = .init(&buffer);
    try writeBlueprint(&writer, &row);
    try testing.expectEqualStrings("Copy, 4 runs left, ME 10, TE 0; may be in a running job", writer.written());
}

test "inventory page: a character's reasons come in My characters' order" {
    var who = std.mem.zeroes(Who);
    who.id = 1;
    who.name_len = 1;
    try testing.expectEqual(Status.not_ticked, status(&who, true, 10));
    who.ticked = true;
    try testing.expectEqual(Status.needs_grant, status(&who, true, 10));
    who.scopes = parts.Part.inventory.scope();
    who.stored.refused = true;
    try testing.expectEqual(Status.refused, status(&who, true, 10));
    try testing.expect(!due(&who, 10));
    // A read shown is in the table, refused since or not.
    who.shown_at = 5;
    try testing.expectEqual(Status{ .age = 5 }, status(&who, true, 10));
    who.scopes = 0;
    try testing.expectEqual(Status{ .age = 5 }, status(&who, true, 10));
    who.scopes = parts.Part.inventory.scope();
    who.stored.refused = false;
    who.shown_at = null;
    try testing.expectEqual(Status.not_answering, status(&who, false, 10));
    try testing.expect(due(&who, 10));
}
